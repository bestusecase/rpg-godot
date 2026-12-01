extends Node

## Town clear, shared countdown, reconnect, and timed respawn scenario (#90).
##
## Starts the real town simulation and GameServer on loopback, joins two real
## clients, clears the current content-driven roster, and proves:
## - one shared sixty-second deadline is visible to both clients,
## - the deadline survives a client disconnect and token reconnect,
## - the world keeps ticking and is never paused or reloaded,
## - the authored roster respawns in place after the deadline,
## - respawn posts are valid, non-overlapping, and avoid active players,
## - a versioned town snapshot carries the deadline and enemy slots in
##   snapshots, world state, and reliable transition messages.
##
## Run: godot --headless --path . res://tests/town_clear_smoke.tscn

const TownScript = preload("res://scripts/town.gd")
const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0
const COUNTDOWN_TOLERANCE_MS := 3_000

var clock: ServerClock
var town: LevelSimulation
var server: GameServer
var clients: Array[NetworkClient] = []
var failures: Array[String] = []
var roster: Array[Dictionary] = []
var countdown_deadline := 0
var countdown_actor_id := -1
var countdown_slot := -1
var nav_region_id := 0


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("TOWN CLEAR SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("TOWN CLEAR SMOKE FAIL: ", failure)
		print("TOWN CLEAR SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	await _start_world()
	if server == null:
		return
	var first := await _connect_client("clear-one")
	var second := await _connect_client("clear-two")
	if first == null or second == null:
		await _shutdown()
		return

	await _test_initial_town_snapshot(first, second)
	await _test_clear_starts_one_shared_countdown(first, second)
	await _test_reconnect_keeps_deadline(first, second)
	await _test_respawn_avoids_players_and_round_trips(first, second)

	await _shutdown()


func _start_world() -> void:
	clock = ServerClock.new()
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	_check(town.content != null, "town resolves validated content")
	roster = town.get_enemy_roster()
	_check(roster.size() == 15, "the authored roster has the current fifteen enemies")
	_check(town.enemies.size() == roster.size(), "the captured roster matches the spawned slots")
	var archetypes := {}
	for spec in roster:
		archetypes[str(spec.get("content_id", ""))] = true
	for required in ["grunt", "brute", "dagger", "archer", "summoner"]:
		_check(archetypes.has(required), "the roster includes the %s archetype" % required)

	server = GameServer.new()
	server.simulation = town
	server.clock = clock
	add_child(server)
	var error := server.start({
		"bind": "127.0.0.1",
		"port": 0,
		"handshake_timeout": 2.0,
		"server_id": "town-clear-smoke",
	})
	_check(error == OK, "real GameServer starts on loopback (%s)" % error_string(error))
	if error != OK:
		return
	_check(
		town.town_rules != null
			and server.town_clear_respawn_ms == town.town_rules.clear_countdown_ms,
		"the shared countdown length comes from live town rules"
	)
	_check(
		server.describe().get("town_respawn_cooldown_ms", -1)
			== town.town_rules.respawn_cooldown_ms,
		"the server reports the live respawn cooldown"
	)
	nav_region_id = town.get_node("Navigation").get_instance_id()
	await _wait(0.1)


func _connect_client(label: String) -> NetworkClient:
	var client := NetworkClient.new()
	client.client_name = label
	clients.append(client)
	add_child(client)
	var error := client.connect_to(
		"ws://127.0.0.1:%d" % server.get_actual_port(),
		{"name": label, "auto_input": false}
	)
	_check(error == OK, "%s connection starts (%s)" % [label, error_string(error)])
	await _wait_until(
		func() -> bool:
			return client.state == NetworkClient.State.JOINED \
				or client.state == NetworkClient.State.CLOSED,
		DEFAULT_TIMEOUT
	)
	_check(client.state == NetworkClient.State.JOINED, "%s joins the real server" % label)
	if client.state != NetworkClient.State.JOINED:
		return null
	await _wait_until(
		func() -> bool:
			return not client.latest_world_state.is_empty() \
				and not client.latest_town_state.is_empty() \
				and client.snapshots_applied > 0,
		DEFAULT_TIMEOUT
	)
	return client


func _test_initial_town_snapshot(first: NetworkClient, second: NetworkClient) -> void:
	for client in [first, second]:
		var state: Dictionary = client.get_town_state()
		_check(int(state.get("version", -1)) == NetProtocol.TOWN_STATE_VERSION, "%s receives versioned town state" % client.client_name)
		_check(String(state.get("phase", "")) == NetProtocol.TOWN_PHASE_ACTIVE, "%s sees an active town before the clear" % client.client_name)
		_check(state.get("enemies", []).size() == roster.size(), "%s receives every authored enemy slot" % client.client_name)
		_check(int(state.get("respawn_at_ms", -1)) == 0, "%s has no deadline before the clear" % client.client_name)
	var snapshot_town: Dictionary = second.latest_snapshot.get("town", {})
	_check(not snapshot_town.is_empty(), "regular snapshots carry the town snapshot")
	_check(int(snapshot_town.get("version", -1)) == NetProtocol.TOWN_STATE_VERSION, "the snapshot town payload is versioned")


func _test_clear_starts_one_shared_countdown(
	first: NetworkClient, second: NetworkClient
) -> void:
	var first_body := _body_for(first)
	var second_body := _body_for(second)
	_check(first_body != null and second_body != null, "both clients own authoritative bodies")
	if first_body == null or second_body == null:
		return

	# Occupy an authored post on purpose. The respawn pass must move that slot
	# away from the active player rather than placing the enemy on top of them.
	first_body.set_physics_process(false)
	first_body.velocity = Vector3.ZERO
	var occupied_post: Vector3 = roster[0].get("post", Vector3.ZERO)
	first_body.global_position = occupied_post
	second_body.set_physics_process(false)
	second_body.velocity = Vector3.ZERO

	var ticks_before := town.simulation_ticks
	for enemy in town.enemies.duplicate():
		enemy.set_physics_process(false)
		enemy.apply_hit(enemy.max_health + 1000.0, 0.0, Vector3.ZERO, "finisher")

	await _wait_until(
		func() -> bool:
			return String(server.get_town_state().get("phase", "")) == NetProtocol.TOWN_PHASE_COUNTDOWN,
		DEFAULT_TIMEOUT
	)
	await _wait_until(
		func() -> bool:
			return _town_phase(first) == NetProtocol.TOWN_PHASE_COUNTDOWN \
				and _town_phase(second) == NetProtocol.TOWN_PHASE_COUNTDOWN,
		DEFAULT_TIMEOUT
	)
	_check(town.enemies_alive == 0, "clearing the roster empties the town")
	_check(town.ended and town.run_outcome == "clear", "the clear outcome is recorded")
	_check(not get_tree().paused, "the clear never pauses the world")
	_check(town.simulation_ticks > ticks_before, "the simulation keeps ticking during the countdown")

	var server_state := server.get_town_state()
	countdown_deadline = int(server_state.get("respawn_at_ms", 0))
	_check(countdown_deadline > 0, "the server owns a positive absolute respawn deadline")
	var remaining := countdown_deadline - int(server_state.get("server_now_ms", 0))
	_check(
		remaining <= town.town_rules.clear_countdown_ms \
			and remaining > town.town_rules.clear_countdown_ms - COUNTDOWN_TOLERANCE_MS,
		"the shared countdown starts at sixty seconds (%d ms)" % remaining
	)
	_check(
		int(first.get_town_state().get("respawn_at_ms", 0)) == countdown_deadline,
		"the first client sees the authoritative deadline"
	)
	_check(
		int(second.get_town_state().get("respawn_at_ms", 0)) == countdown_deadline,
		"the second client sees the same shared deadline"
	)
	_check(
		first.get_town_countdown_ms() > 0 and second.get_town_countdown_ms() > 0,
		"the countdown is visible through both clients"
	)
	_check(
		first.get_town_countdown_ms() <= town.town_rules.clear_countdown_ms,
		"the client-visible countdown is bounded by the shared deadline"
	)
	_check(
		first.get_town_state().get("enemies", []).size() == roster.size(),
		"the cleared snapshot still round-trips every enemy slot"
	)
	for slot in first.get_town_state().get("enemies", []):
		_check(not bool(slot.get("alive", true)), "cleared enemy slot %d is marked dead" % int(slot.get("slot", -1)))

	countdown_actor_id = int(first.welcome.get("actor_id", -1))
	countdown_slot = int(first.welcome.get("slot", -1))
	await _wait_until(
		func() -> bool:
			return _enemy_actor_count(first) == 0 and _enemy_actor_count(second) == 0,
		DEFAULT_TIMEOUT
	)
	_check(_enemy_actor_count(first) == 0, "the cleared enemy actors despawn for the first client")
	_check(_enemy_actor_count(second) == 0, "the cleared enemy actors despawn for the second client")
	_check(_all_actor_count(first, 2), "the first client sees both players and no enemy actors")
	_check(_all_actor_count(second, 2), "the second client sees both players and no enemy actors")


func _test_reconnect_keeps_deadline(first: NetworkClient, second: NetworkClient) -> void:
	var token := first.reconnect_token
	var body_before := _body_for(first)
	_check(not token.is_empty(), "the first client holds an ephemeral reconnect token")
	_check(body_before != null, "the reconnecting character owns a body before the drop")

	first.close()
	await _wait_until(
		func() -> bool:
			return first.state == NetworkClient.State.CLOSED \
				and server.get_reconnect_reservation_count() == 1,
		DEFAULT_TIMEOUT
	)
	await _wait(0.2)
	_check(
		String(server.get_town_state().get("phase", "")) == NetProtocol.TOWN_PHASE_COUNTDOWN,
		"the server countdown survives the client disconnect"
	)
	_check(
		int(server.get_town_state().get("respawn_at_ms", 0)) == countdown_deadline,
		"the absolute deadline is unchanged while the client is offline"
	)
	_check(town.enemies_alive == 0 and town.ended, "the town stays cleared during the reconnect window")

	_check(first.can_reconnect(), "the closed client can resume with its token")
	_check(first.reconnect() == OK, "the reconnect transport opens")
	await _wait_until(
		func() -> bool: return first.state == NetworkClient.State.JOINED,
		DEFAULT_TIMEOUT
	)
	_check(first.state == NetworkClient.State.JOINED, "the reconnect token reattaches the session")
	if first.state != NetworkClient.State.JOINED:
		return
	await _wait_until(
		func() -> bool:
			return not first.latest_world_state.is_empty() \
				and not first.latest_town_state.is_empty(),
		DEFAULT_TIMEOUT
	)
	_check(
		int(first.welcome.get("actor_id", -1)) == countdown_actor_id,
		"the reconnect restores the same stable actor"
	)
	_check(
		int(first.welcome.get("slot", -1)) == countdown_slot,
		"the reconnect restores the same admission slot"
	)
	_check(
		int(first.get_town_state().get("respawn_at_ms", 0)) == countdown_deadline,
		"the reconnected client reads the original deadline from world state"
	)
	_check(
		String(first.get_town_state().get("phase", "")) == NetProtocol.TOWN_PHASE_COUNTDOWN,
		"the reconnected client remains in the shared countdown phase"
	)
	_check(
		first.get_town_countdown_ms() > 0,
		"the reconnected client still sees a live countdown"
	)
	_check(
		int(second.get_town_state().get("respawn_at_ms", 0)) == countdown_deadline,
		"the other client keeps the same deadline across the reconnect"
	)
	_check(
		int(server.get_town_state().get("respawn_at_ms", 0)) == countdown_deadline,
		"the server never restarts the countdown on reconnect"
	)


func _test_respawn_avoids_players_and_round_trips(
	first: NetworkClient, second: NetworkClient
) -> void:
	var first_body := _body_for(first)
	var second_body := _body_for(second)
	_check(first_body != null and second_body != null, "both players are active when the deadline expires")
	if first_body == null or second_body == null:
		return
	first_body.set_physics_process(false)
	second_body.set_physics_process(false)
	var actor_ids_before := _enemy_actor_ids(server)

	clock.advance_ms(town.town_rules.clear_countdown_ms + 1)
	await _wait_until(
		func() -> bool:
			return String(server.get_town_state().get("phase", "")) == NetProtocol.TOWN_PHASE_ACTIVE \
				and town.enemies_alive == town.get_enemy_roster().size(),
		DEFAULT_TIMEOUT
	)
	await _wait_until(
		func() -> bool:
			return _town_phase(first) == NetProtocol.TOWN_PHASE_ACTIVE \
				and _town_phase(second) == NetProtocol.TOWN_PHASE_ACTIVE,
		DEFAULT_TIMEOUT
	)

	var refreshed_roster := town.get_enemy_roster()
	_check(town.enemies_alive == refreshed_roster.size(), "the full roster respawns after the deadline")
	_check(town.enemies.size() == refreshed_roster.size(), "every authored slot owns one live enemy")
	_check(not town.ended and town.run_outcome == "", "the respawn clears the AREA CLEARED outcome")
	_check(
		town.get_node("Navigation").get_instance_id() == nav_region_id,
		"the respawn keeps the same navigation region"
	)
	_check(_body_for(first) != null and _body_for(second) != null, "the respawn keeps both players alive")
	_check(
		int(server.get_town_state().get("respawn_at_ms", 0)) == 0,
		"the deadline clears once the roster respawns"
	)

	var active_players := town.get_living_players()
	var occupied: Array[Vector3] = []
	var expected := {}
	for spec in refreshed_roster:
		expected[str(spec.get("content_id", ""))] = int(expected.get(str(spec.get("content_id", "")), 0)) + 1
	var actual := {}
	for enemy in town.enemies:
		actual[str(enemy.tunables_id)] = int(actual.get(str(enemy.tunables_id), 0)) + 1
		_check(
			town.is_valid_enemy_post(enemy.global_position),
			"%s respawns on valid ground" % enemy.name
		)
		for body in active_players:
			var delta := body.global_position - enemy.global_position
			_check(
				Vector2(delta.x, delta.z).length() >= town.town_rules.respawn_min_player_distance_m - 0.05,
				"%s respawns away from active player %s (%.2f m)"
				% [enemy.name, body.name, Vector2(delta.x, delta.z).length()]
			)
		for other in occupied:
			var delta := other - enemy.global_position
			_check(
				Vector2(delta.x, delta.z).length() >= LevelSimulation.RESPAWN_MIN_ENEMY_SEPARATION - 0.05,
				"%s does not overlap another respawn" % enemy.name
			)
		occupied.append(enemy.global_position)
	_check(actual == expected, "the current content-driven archetype counts are restored")
	_check(
		town.is_valid_enemy_post(
			town.enemies[0].global_position,
			occupied.slice(1)
		),
		"the respawn validator accepts the generated post set"
	)
	_check(
		not _enemy_actor_ids(server).is_empty() and _enemy_actor_ids(server) != actor_ids_before,
		"respawned enemies receive fresh stable actor IDs"
	)

	# The wire snapshot round-trips the same authored slots and the live state.
	await _wait_until(
		func() -> bool:
			return _enemy_actor_count(first) == refreshed_roster.size() \
				and _enemy_actor_count(second) == refreshed_roster.size(),
		DEFAULT_TIMEOUT
	)
	_check(
		_enemy_actor_count(first) == refreshed_roster.size(),
		"the first client receives every respawned enemy actor"
	)
	_check(
		_enemy_actor_count(second) == refreshed_roster.size(),
		"the second client receives every respawned enemy actor"
	)
	for client in [first, second]:
		var state: Dictionary = client.get_town_state()
		_check(
			String(state.get("phase", "")) == NetProtocol.TOWN_PHASE_ACTIVE,
			"%s sees the active town after respawn" % client.client_name
		)
		_check(
			int(state.get("version", -1)) == NetProtocol.TOWN_STATE_VERSION,
			"%s keeps the versioned town snapshot" % client.client_name
		)
		var slots: Array = state.get("enemies", [])
		_check(slots.size() == refreshed_roster.size(), "%s receives every respawned slot" % client.client_name)
		for index in range(mini(slots.size(), refreshed_roster.size())):
			var slot: Dictionary = slots[index]
			var spec: Dictionary = refreshed_roster[index]
			_check(
				int(slot.get("slot", -1)) == index and int(spec.get("slot", -2)) == index,
				"enemy slot %d keeps its stable roster index" % index
			)
			_check(
				String(slot.get("content_id", "")) == String(spec.get("content_id", "")),
				"enemy slot %d round-trips its content ID" % index
			)
			_check(bool(slot.get("alive", false)), "enemy slot %d reports alive after respawn" % index)
			_check(int(slot.get("actor_id", -1)) > 0, "enemy slot %d carries its stable actor ID" % index)
			_check(
				(slot.get("post", []) as Array).size() == 3,
				"enemy slot %d round-trips its authored post" % index
			)
			_check(
				(slot.get("pos", []) as Array).size() == 3,
				"enemy slot %d round-trips its live position" % index
			)
		_check(
			_wire_clean(state),
			"%s town snapshot has no node names or paths" % client.client_name
		)


func _town_phase(client: NetworkClient) -> String:
	return String(client.get_town_state().get("phase", ""))


func _body_for(client: NetworkClient) -> PlayerCharacter:
	if client == null or client.state != NetworkClient.State.JOINED:
		return null
	var slot := int(client.welcome.get("slot", -1))
	if not town.player_slots.has(slot):
		return null
	var body: PlayerCharacter = town.player_slots[slot]
	return body if is_instance_valid(body) else null


func _enemy_actor_count(client: NetworkClient) -> int:
	return client.actor_registry.count_kind(NetProtocol.ACTOR_KIND_ENEMY)


func _all_actor_count(client: NetworkClient, count: int) -> bool:
	return client.actor_registry.count() == count


func _enemy_actor_ids(server_ref: GameServer) -> Array[int]:
	var ids: Array[int] = []
	for binding in server_ref.actors.bindings():
		if binding.kind == NetProtocol.ACTOR_KIND_ENEMY:
			ids.append(binding.actor_id)
	return ids


func _wire_clean(message: Dictionary) -> bool:
	var encoded := NetProtocol.encode(message)
	if "res://" in encoded or "NodePath" in encoded or "instance_id" in encoded:
		return false
	for key in ["\"name\":", "\"node\":", "\"path\":"]:
		if key in encoded:
			return false
	return true


func _shutdown() -> void:
	for client in clients:
		if client != null and client.state != NetworkClient.State.CLOSED:
			client.close()
	await _wait(0.25)
	if server != null:
		server.stop()
		server.queue_free()
	if town != null:
		town.queue_free()
	await _wait(0.1)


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
