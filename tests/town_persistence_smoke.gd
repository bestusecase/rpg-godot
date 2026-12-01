extends Node

## Durable town timeline across a simulated server restart (#98).
##
## Starts the real town simulation and GameServer against a shared
## MemoryTownStore that models the auth service's single SQLite timeline row.
## Proves:
## - a cleared town writes the versioned roster, health/alive state, and the
##   absolute respawn deadline before the process stops,
## - a restart restores the same phase and remaining deadline instead of
##   restarting the timer,
## - a deadline that elapsed while the server was down respawns the authored
##   roster immediately at safe posts away from active players,
## - no scene reload is required to apply the restored timeline,
## - a partial-damage timeline restores enemy health.
##
## Run: godot --headless --path . res://tests/town_persistence_smoke.tscn

const TownScript = preload("res://scripts/town.gd")

const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0
const HEALTH_TOLERANCE := 0.2

var store: MemoryTownStore
var clock: ServerClock
var town: LevelSimulation
var server: GameServer
var failures: Array[String] = []
var roster: Array[Dictionary] = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("TOWN PERSISTENCE SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("TOWN PERSISTENCE SMOKE FAIL: ", failure)
		print("TOWN PERSISTENCE SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	store = MemoryTownStore.new()
	store.name = "TownStore"
	add_child(store)
	clock = ServerClock.new()
	await _start_world()
	if server == null:
		return

	await _test_first_run_persists_partial_state()
	await _test_restart_restores_partial_state()
	await _test_restart_restores_countdown_deadline()
	await _test_restart_during_countdown_keeps_remaining_time()
	await _test_elapsed_deadline_respawns_at_safe_posts()
	await _shutdown()


func _start_world() -> void:
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	_check(town.content != null, "the town resolves validated content")
	roster = town.get_enemy_roster()
	_check(roster.size() == 15, "the authored roster has the current fifteen enemies")
	for enemy in town.enemies:
		enemy.set_physics_process(false)

	server = GameServer.new()
	server.simulation = town
	server.town_store = store
	server.clock = clock
	add_child(server)
	var error := server.start({
		"bind": "127.0.0.1",
		"port": 0,
		"handshake_timeout": 2.0,
		"server_id": "town-persistence-smoke",
	})
	_check(error == OK, "the real GameServer starts with the town store (%s)" % error_string(error))
	if error != OK:
		return
	await _wait_until(func() -> bool: return server.is_town_restored(), DEFAULT_TIMEOUT)
	_check(server.is_town_restored(), "the server finishes its startup town restore")


func _test_first_run_persists_partial_state() -> void:
	var first := _enemy_for_slot(0)
	var second := _enemy_for_slot(1)
	_check(first != null and second != null, "the first roster slots own live enemies")
	if first == null or second == null:
		return
	first.apply_hit(first.max_health + 1000.0, 0.0, Vector3.ZERO, "finisher")
	second.apply_hit(11.0, 0.0, Vector3.ZERO, "light")
	var damaged_health := second.health
	_check(damaged_health > 0.0 and damaged_health < second.max_health, "one roster enemy survives at reduced health")

	var saved := await server.flush_town_state()
	_check(bool(saved.get("ok", false)), "the server writes the town timeline")
	_check(store.save_calls > 0, "the write reaches the durable store")
	var stored: Dictionary = store.stored
	_check(int(stored.get("version", -1)) == NetProtocol.TOWN_STATE_VERSION, "the stored timeline is versioned")
	_check(String(stored.get("phase", "")) == NetProtocol.TOWN_PHASE_ACTIVE, "an uncleared town stores the active phase")
	_check(int(stored.get("respawn_at_ms", -1)) == 0, "the active phase stores no deadline")
	var slots: Array = stored.get("enemies", [])
	_check(slots.size() == roster.size(), "the stored timeline keeps every authored roster slot")
	if slots.size() != roster.size():
		return
	_check(
		not bool(slots[0].get("alive", true)) and float(slots[0].get("health", -1)) == 0.0,
		"the killed slot is stored dead with zero health"
	)
	_check(
		bool(slots[1].get("alive", false))
			and absf(float(slots[1].get("health", 0.0)) - damaged_health) <= HEALTH_TOLERANCE,
		"the surviving slot stores its authoritative health"
	)
	_check(
		not ("actor_id" in slots[0]) and not ("pos" in slots[0]),
		"runtime actor identity and position are not persisted"
	)
	_check(int(stored.get("respawn_at_ms", -1)) == 0, "no absolute deadline is invented while active")


func _test_restart_restores_partial_state() -> void:
	var expected_alive := town.enemies_alive
	var expected_health := _enemy_for_slot(1).health
	await _restart_world()

	var state := server.get_town_state()
	_check(String(state.get("phase", "")) == NetProtocol.TOWN_PHASE_ACTIVE, "a restart keeps the active phase")
	_check(int(state.get("respawn_at_ms", -1)) == 0, "a restart keeps the active deadline at zero")
	_check(town.enemies_alive == expected_alive, "a restart restores the surviving roster count")
	_check(_enemy_for_slot(0) == null, "the dead roster slot stays dead after a restart")
	var restored := _enemy_for_slot(1)
	_check(restored != null, "the surviving roster slot is restored after a restart")
	if restored != null:
		_check(
			absf(restored.health - expected_health) <= HEALTH_TOLERANCE,
			"enemy health survives a restart (%.1f, want %.1f)" % [restored.health, expected_health]
		)
		_check(
			town.is_valid_enemy_post(restored.global_position),
			"the restored living enemy stands on a valid post"
		)
	_check(not town.ended and town.run_outcome == "", "a partially damaged town is not marked cleared")

	# Re-applying the persisted document to the live simulation is an in-place
	# restore: geometry, navmesh, players, and the simulation tick stay put.
	var nav_id := town.get_node("Navigation").get_instance_id()
	var ticks_before := town.simulation_ticks
	town.restore_town_state(store.stored.get("enemies", []), false)
	_check(
		town.get_node("Navigation").get_instance_id() == nav_id,
		"restoring the timeline keeps the same navigation region"
	)
	await _wait(0.1)
	_check(
		town.simulation_ticks > ticks_before,
		"restoring the timeline does not stop or reload the world tick"
	)
	_check(town.enemies_alive == expected_alive, "the in-place restore keeps the restored roster count")


func _test_restart_restores_countdown_deadline() -> void:
	for enemy in town.enemies.duplicate():
		enemy.set_physics_process(false)
		enemy.apply_hit(enemy.max_health + 1000.0, 0.0, Vector3.ZERO, "finisher")
	await _wait_until(
		func() -> bool:
			return String(server.get_town_state().get("phase", "")) == NetProtocol.TOWN_PHASE_COUNTDOWN,
		DEFAULT_TIMEOUT
	)
	_check(town.enemies_alive == 0, "clearing the restored town empties it")
	var deadline := int(server.get_town_state().get("respawn_at_ms", 0))
	_check(deadline > 0, "the clear starts an absolute deadline")
	var saved := await server.flush_town_state()
	_check(bool(saved.get("ok", false)), "the cleared timeline is persisted")
	var stored: Dictionary = store.stored
	_check(String(stored.get("phase", "")) == NetProtocol.TOWN_PHASE_COUNTDOWN, "the countdown phase is stored")
	_check(int(stored.get("respawn_at_ms", 0)) == deadline, "the absolute deadline is stored unchanged")
	for slot in stored.get("enemies", []):
		_check(not bool(slot.get("alive", true)), "every stored slot is dead during the countdown")

	await _restart_world()
	var state := server.get_town_state()
	_check(String(state.get("phase", "")) == NetProtocol.TOWN_PHASE_COUNTDOWN, "a restart restores the countdown phase")
	_check(int(state.get("respawn_at_ms", 0)) == deadline, "a restart keeps the original absolute deadline")
	_check(town.enemies_alive == 0 and town.ended, "a restart keeps the town cleared and ended")
	_check(
		int(state.get("server_now_ms", 0)) < deadline,
		"the restored deadline is still in the future"
	)
	for slot in state.get("enemies", []):
		_check(not bool(slot.get("alive", true)), "the restored countdown has no living enemies")


func _test_restart_during_countdown_keeps_remaining_time() -> void:
	var deadline := int(server.get_town_state().get("respawn_at_ms", 0))
	clock.advance_ms(20_000)
	await _restart_world()
	var state := server.get_town_state()
	_check(String(state.get("phase", "")) == NetProtocol.TOWN_PHASE_COUNTDOWN, "a mid-countdown restart stays cleared")
	_check(int(state.get("respawn_at_ms", 0)) == deadline, "a mid-countdown restart subtracts elapsed time, never resets it")
	_check(
		int(state.get("server_now_ms", 0)) > deadline - NetProtocol.TOWN_CLEAR_RESPAWN_MS + 19_000,
		"the same absolute deadline now has less time remaining"
	)


func _test_elapsed_deadline_respawns_at_safe_posts() -> void:
	var deadline := int(server.get_town_state().get("respawn_at_ms", 0))
	_check(deadline > 0, "the countdown still owns a deadline before the elapsed restart")
	await _stop_world()
	clock.advance_ms(maxi(1_000, deadline - clock.now_ms() + 1_000))

	# Occupy an authored post with an active player before the server restores.
	# The elapsed-deadline restore must choose another valid post for that slot.
	roster = []
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	roster = town.get_enemy_roster()
	var blocker := town.spawn_player_slot(0, roster[0].get("post", Vector3.ZERO), false)
	_check(blocker != null, "an active player body occupies an authored post before the restart")
	if blocker != null:
		blocker.set_physics_process(false)

	server = GameServer.new()
	server.simulation = town
	server.town_store = store
	server.clock = clock
	add_child(server)
	var error := server.start({
		"bind": "127.0.0.1",
		"port": 0,
		"handshake_timeout": 2.0,
		"server_id": "town-persistence-smoke",
	})
	_check(error == OK, "the restarted server accepts the elapsed deadline")
	if error != OK:
		return
	await _wait_until(func() -> bool: return server.is_town_restored(), DEFAULT_TIMEOUT)

	var state := server.get_town_state()
	_check(String(state.get("phase", "")) == NetProtocol.TOWN_PHASE_ACTIVE, "an elapsed deadline restores an active town")
	_check(int(state.get("respawn_at_ms", -1)) == 0, "an elapsed deadline clears the stored deadline")
	_check(town.enemies_alive == roster.size(), "an elapsed deadline respawns the full authored roster")
	_check(not town.ended and town.run_outcome == "", "the immediate respawn clears the AREA CLEARED outcome")
	_check(
		server.describe().get("metrics", {}).get("town_elapsed_respawns", 0) >= 1,
		"the elapsed-restart respawn is counted"
	)
	var occupied: Array[Vector3] = []
	if blocker != null:
		for enemy in town.enemies:
			var delta := blocker.global_position - enemy.global_position
			_check(
				Vector2(delta.x, delta.z).length() >= LevelSimulation.RESPAWN_MIN_PLAYER_DISTANCE - 0.05,
				"%s respawns away from the active player (%.2f m)"
				% [enemy.name, Vector2(delta.x, delta.z).length()]
			)
	for enemy in town.enemies:
		_check(town.is_valid_enemy_post(enemy.global_position), "%s respawns on valid ground" % enemy.name)
		for other in occupied:
			var delta := other - enemy.global_position
			_check(
				Vector2(delta.x, delta.z).length() >= LevelSimulation.RESPAWN_MIN_ENEMY_SEPARATION - 0.05,
				"%s does not overlap another restored respawn" % enemy.name
			)
		occupied.append(enemy.global_position)

	# The next write converges the durable row to the active phase.
	var saved := await server.flush_town_state()
	_check(bool(saved.get("ok", false)), "the elapsed respawn is written back")
	_check(String(store.stored.get("phase", "")) == NetProtocol.TOWN_PHASE_ACTIVE, "the stored phase is active after restart")
	_check(int(store.stored.get("respawn_at_ms", -1)) == 0, "the stored deadline is cleared after restart")


func _restart_world() -> void:
	await _stop_world()
	await _start_world()


func _stop_world() -> void:
	if server != null:
		server.stop()
		server.queue_free()
		server = null
	if town != null:
		town.queue_free()
		town = null
	await _wait(0.3)


func _enemy_for_slot(slot_index: int) -> EnemyCharacter:
	for spec in roster:
		if int(spec.get("slot", -1)) != slot_index:
			continue
		var enemy: EnemyCharacter = town.enemy_slots.get(str(spec.get("name", "")), null)
		if enemy != null and is_instance_valid(enemy) and enemy.is_alive():
			return enemy
		return null
	return null


func _shutdown() -> void:
	await _stop_world()


func _wait_until(predicate: Callable, seconds: float) -> void:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if bool(predicate.call()):
			return
		await get_tree().create_timer(WAIT_STEP, true, false, true).timeout


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds, true, false, true).timeout


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
