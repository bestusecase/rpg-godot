extends Node

## Shared melee combat and co-op targeting acceptance test (#83).
##
## Starts the real town simulation and GameServer, then drives two real
## NetworkClients to prove:
## - the local swing animates from the input edge before the server confirms,
## - the server decides hit/miss, damage, cooldowns, enemy health, and death,
## - every client converges on identical enemy health and one death event,
## - the first attacker claims an enemy and a later attacker cannot steal it,
## - deterministic first-visible acquisition uses stable player-slot order,
## - a brief line-of-sight break is held, then retargets or returns to post,
## - offline/detached bodies are ignored by targeting,
## - dead enemies cannot be hit again,
## - players cannot damage each other,
## - one authoritative damage/death event is applied per hit/kill.
##
## Run: godot --headless --path . res://tests/shared_melee_smoke.tscn

const TownScript = preload("res://scripts/town.gd")

const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0

var town: LevelSimulation
var server: GameServer
var clients: Array[NetworkClient] = []
var failures: Array[String] = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("SHARED MELEE SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("SHARED MELEE SMOKE FAIL: ", failure)
		print("SHARED MELEE SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	await _start_world()
	if server == null:
		return

	var first := await _connect_client("melee-first", {
		"auto_input": true,
		"input_delay_ms": 120,
	})
	var second := await _connect_client("melee-second", {"auto_input": true})
	if first == null or second == null:
		return

	var body_a: PlayerCharacter = town.player_slots.get(0)
	var body_b: PlayerCharacter = town.player_slots.get(1)
	_check(body_a != null and body_b != null, "both clients own authoritative player bodies")
	if body_a == null or body_b == null:
		return

	await _test_server_authoritative_swing(first, second, body_a)
	await _test_friendly_fire(first, body_a, body_b)
	await _test_first_attacker_claim(body_a, body_b)
	await _test_first_visible_acquisition(first, body_a, body_b)
	await _test_los_grace_retarget_and_return(body_a, body_b)
	await _test_dead_target_and_single_events(first, second, body_a)
	await _test_offline_and_disconnected(first, second, body_a, body_b)

	await _shutdown()


func _start_world() -> void:
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	# Park the authored town enemies: this test owns the combatants it places.
	for enemy in town.enemies:
		enemy.set_physics_process(false)
		enemy.global_position = Vector3(-200.0, 0.0, -200.0)
	server = GameServer.new()
	server.simulation = town
	add_child(server)
	var error := server.start({
		"bind": "127.0.0.1",
		"port": 0,
		"handshake_timeout": 2.0,
	})
	_check(error == OK, "real GameServer starts on loopback (%s)" % error_string(error))
	await _wait(0.1)


func _connect_client(label: String, options: Dictionary) -> NetworkClient:
	var client := NetworkClient.new()
	client.client_name = label
	clients.append(client)
	add_child(client)
	var merged := {"name": label}
	for key in options:
		merged[key] = options[key]
	var error := client.connect_to(
		"ws://127.0.0.1:%d" % server.get_actual_port(),
		merged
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
		func() -> bool: return not client.latest_world_state.is_empty(),
		DEFAULT_TIMEOUT
	)
	return client


func _spawn_target(node_name: String, position: Vector3) -> EnemyCharacter:
	var enemy := town.spawn_enemy(node_name, position, "grunt")
	enemy.set_physics_process(false)
	enemy.set_post(position)
	return enemy


## End-to-end: the local client animates immediately, the server owns the hit,
## both clients see the same health, and the first attacker claims the enemy.
func _test_server_authoritative_swing(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	var enemy := _spawn_target("MeleeTarget", Vector3(44.0, 0.05, 12.2))
	await _wait_until(
		func() -> bool: return server.actors.get_by_node(enemy) != null,
		DEFAULT_TIMEOUT
	)
	var binding := server.actors.get_by_node(enemy)
	_check(binding != null, "the controlled enemy receives a stable actor id")
	if binding == null:
		return
	var target_actor := binding.actor_id
	var health_before := enemy.health

	await _release_attack(first)
	var predicted_before := first.combat.predicted_swings
	var confirmed_before := first.combat.confirmed_swings
	first.set_command_source(func() -> Dictionary:
		return {"move": Vector2.ZERO, "look": Vector2.ZERO,
			"buttons": NetProtocol.INPUT_BUTTON_ATTACK}
	)
	await _wait_until(
		func() -> bool: return first.combat.predicted_swings > predicted_before,
		2.0
	)
	var predicted_state := first.combat.get_local_swing_state()
	_check(
		first.combat.predicted_swings > predicted_before,
		"the local swing starts from the input edge"
	)
	_check(bool(predicted_state.get("active", false)), "the predicted swing is animating")
	_check(
		int(predicted_state.get("swing_id", -1)) == -1
			or not bool(predicted_state.get("confirmed", false)),
		"the predicted swing is visible before server confirmation"
	)
	_check(
		first.combat.confirmed_swings == confirmed_before,
		"the delayed link has not confirmed the swing yet"
	)

	await _wait_until(
		func() -> bool:
			return first.combat.confirmed_swings > confirmed_before \
				and first.combat.damage_events_applied > 0,
		DEFAULT_TIMEOUT
	)
	first.set_command_source(func() -> Dictionary:
		return {"move": Vector2.ZERO, "look": Vector2.ZERO, "buttons": 0}
	)
	var local_swing := first.combat.get_local_swing_state()
	_check(
		bool(local_swing.get("confirmed", false)),
		"the server confirms the swing the client predicted"
	)
	_check(
		int(local_swing.get("swing_id", -1)) > 0,
		"the confirmation carries the authoritative swing id"
	)
	_check(
		first.combat.damage_events_applied == 1,
		"one attack applies exactly one damage event"
	)
	_check(
		first.combat.damage_events_applied == second.combat.damage_events_applied,
		"both clients receive the same number of damage events"
	)
	_check(
		first.combat.last_damage.get("target", -1) == target_actor,
		"the damage event names the stable enemy actor id"
	)
	_check(
		is_equal_approx(float(first.combat.last_damage.get("amount", 0.0)),
			health_before - enemy.health),
		"the damage event amount matches the authoritative health delta"
	)
	_check(
		is_equal_approx(first.combat.health_for(target_actor), enemy.health),
		"the attacker mirrors the authoritative enemy health"
	)
	_check(
		first.combat.health_for(target_actor) == second.combat.health_for(target_actor),
		"both clients see identical enemy health"
	)
	_check(
		enemy.health < health_before,
		"the server applied the damage to the authoritative enemy"
	)
	_check(
		enemy.get_target() == body_a,
		"the enemy locks onto the first player that damages it"
	)
	_check(enemy.is_claimed(), "the enemy records the first-attacker claim")

	# Snapshots converge both clients on the same enemy record as well.
	await _wait_until(
		func() -> bool:
			var a := first.get_actor(target_actor)
			var b := second.get_actor(target_actor)
			return a != null and b != null and is_equal_approx(a.health, enemy.health) \
				and is_equal_approx(b.health, enemy.health),
		DEFAULT_TIMEOUT
	)
	var actor_first := first.get_actor(target_actor)
	var actor_second := second.get_actor(target_actor)
	_check(
		actor_first != null and actor_second != null
			and actor_first.health == actor_second.health,
		"snapshots keep identical enemy health on both clients"
	)

	# Park the controlled enemy so later placements cannot be hit by accident.
	enemy.global_position = Vector3(20.0, 0.05, -30.0)
	enemy.set_post(enemy.global_position)


func _test_friendly_fire(
	first: NetworkClient, body_a: PlayerCharacter, body_b: PlayerCharacter
) -> void:
	# The enemy is parked far away; the second player stands inside the
	# greatsword's 2.4 m light sphere. A server swing must not touch them.
	var health_before := body_b.health
	var confirmed_before := first.combat.confirmed_swings
	var damage_before := first.combat.damage_events_applied
	var teammate_damage_before := 0
	for client in clients:
		if client.state == NetworkClient.State.JOINED:
			teammate_damage_before = maxi(
				teammate_damage_before, client.combat.damage_events_applied
			)
	await _release_attack(first)
	first.set_command_source(func() -> Dictionary:
		return {"move": Vector2.ZERO, "look": Vector2.ZERO,
			"buttons": NetProtocol.INPUT_BUTTON_ATTACK}
	)
	await _wait_until(
		func() -> bool: return first.combat.confirmed_swings > confirmed_before,
		DEFAULT_TIMEOUT
	)
	await _release_attack(first)
	await _wait(0.2)
	_check(
		first.combat.damage_events_applied == damage_before,
		"a server swing with no target is a confirmed miss, not damage"
	)
	_check(
		first.combat.last_swing.get("swing_id", -1) > 0,
		"the miss still produces the authoritative swing confirmation"
	)
	_check(
		is_equal_approx(body_b.health, health_before),
		"a player swing cannot damage another player"
	)
	var damage_after := 0
	for client in clients:
		if client.state == NetworkClient.State.JOINED:
			damage_after = maxi(damage_after, client.combat.damage_events_applied)
	_check(
		damage_after == teammate_damage_before,
		"no client applies damage for the missed swing"
	)
	var enemy_targets := body_a.get_enemy_targets()
	var player_entries := 0
	for entry in enemy_targets:
		if entry is PlayerCharacter:
			player_entries += 1
	_check(
		player_entries == 0,
		"the player attack target list contains enemies only"
	)
	var teammate_actor := -1
	var teammate_binding := server.actors.get_by_node(body_b)
	if teammate_binding != null:
		teammate_actor = teammate_binding.actor_id
	var friendly_health_losses := 0
	for client in clients:
		if client.state != NetworkClient.State.JOINED or teammate_actor <= 0:
			continue
		var teammate := client.get_actor(teammate_actor)
		if teammate != null and teammate.alive and teammate.health < teammate.max_health:
			friendly_health_losses += 1
	_check(friendly_health_losses == 0, "no client observes friendly-fire health loss")


func _test_first_attacker_claim(body_a: PlayerCharacter, body_b: PlayerCharacter) -> void:
	var enemy := _spawn_target("ClaimTarget", Vector3(30.0, 0.05, -20.0))
	await _wait(0.1)
	enemy.apply_hit(1.0, 0.0, Vector3.ZERO, "light", body_b)
	_check(enemy.get_target() == body_b, "the first attacker claims the enemy")
	enemy.apply_hit(1.0, 0.0, Vector3.ZERO, "light", body_a)
	_check(
		enemy.get_target() == body_b,
		"a later attacker cannot steal a live first-attacker claim"
	)
	enemy.global_position = Vector3(20.0, 0.05, -32.0)


## With several visible players the enemy must pick the lowest stable slot, not
## whichever node happens to come first in the scene tree.
func _test_first_visible_acquisition(
	_first: NetworkClient, body_a: PlayerCharacter, body_b: PlayerCharacter
) -> void:
	var enemy := _spawn_target("AcquireTarget", Vector3(44.0, 0.05, 20.0))
	body_a.set_physics_process(false)
	body_b.set_physics_process(false)
	body_a.targetable = true
	body_b.targetable = true
	body_a.global_position = Vector3(44.0, 0.05, 23.0)
	body_b.global_position = Vector3(47.0, 0.05, 23.0)
	await _wait(0.1)
	enemy.advance_awareness(0.016)
	_check(enemy.is_aggroed(), "an unclaimed enemy acquires a visible player")
	_check(
		enemy.get_target() == body_a,
		"acquisition is deterministic by player slot, not scene order"
	)
	enemy.global_position = Vector3(20.0, 0.05, -34.0)


func _test_los_grace_retarget_and_return(
	body_a: PlayerCharacter, body_b: PlayerCharacter
) -> void:
	var enemy := _spawn_target("LosTarget", Vector3(44.0, 0.05, 20.0))
	var post := enemy.global_position
	body_a.global_position = Vector3(44.0, 0.05, 23.0)
	body_b.global_position = Vector3(49.0, 0.05, 23.0)
	await _wait(0.1)

	# Acquire the first slot, then block the sight line to that player only.
	enemy.advance_awareness(0.016)
	_check(enemy.get_target() == body_a, "the LOS test starts with the slot-0 target")
	var wall := _add_wall(Vector3(44.0, 1.5, 21.5), Vector3(2.0, 3.0, 0.6))
	await _wait(0.1)
	_check(enemy.has_line_of_sight_to(body_a) == false, "the wall breaks line of sight")
	_check(enemy.has_line_of_sight_to(body_b), "the teammate stays visible around the wall")

	# A brief interruption is held instead of dropping the target.
	for _step in 25:
		enemy.advance_awareness(0.1)
	_check(enemy.is_aggroed(), "the enemy holds aggro through a brief sight break")
	_check(enemy.get_target() == body_a, "the target is held through the sight grace")

	# After more than three seconds it reacquires the other visible player.
	for _step in 7:
		enemy.advance_awareness(0.1)
	_check(
		enemy.get_target() == body_b,
		"after more than three seconds without sight it retargets a visible player"
	)
	_check(enemy.is_aggroed(), "retargeting keeps the enemy engaged")

	# Break the new sight line too. With nobody visible it returns to its post.
	var wall_b := _add_wall(Vector3(47.0, 1.5, 21.5), Vector3(2.0, 3.0, 0.6))
	await _wait(0.1)
	_check(
		enemy.has_line_of_sight_to(body_b) == false,
		"the second wall breaks the retarget line of sight"
	)
	enemy.global_position = post + Vector3(1.5, 0.0, 0.0)
	for _step in 45:
		enemy.advance_awareness(0.1)
	_check(enemy.is_returning(), "with nobody visible the enemy returns to its post")
	_check(not enemy.is_claimed(), "returning clears the first-attacker claim")
	# Clear the sight test's geometry and players so the return path is the only
	# active behaviour, then let the real body walk it.
	body_a.global_position = Vector3(0.0, 0.05, -30.0)
	body_b.global_position = Vector3(2.0, 0.05, -30.0)
	if is_instance_valid(wall):
		wall.queue_free()
	if is_instance_valid(wall_b):
		wall_b.queue_free()
	await _wait(0.1)
	enemy.move_speed = 3.6
	enemy.set_physics_process(true)
	await _wait_until(
		func() -> bool:
			return enemy.is_idle() \
				and enemy.global_position.distance_to(enemy.get_post_position()) < 1.2,
		6.0
	)
	_check(enemy.is_idle(), "the returning enemy resumes idle at its post")
	_check(
		enemy.global_position.distance_to(enemy.get_post_position()) < 1.2,
		"the enemy physically returns to its original post"
	)
	enemy.set_physics_process(false)
	body_a.global_position = Vector3(0.0, 0.05, -30.0)
	body_b.global_position = Vector3(2.0, 0.05, -30.0)


## A lethal hit must produce exactly one damage and one death event on each
## client, and a dead enemy must reject every later hit.
func _test_dead_target_and_single_events(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	var enemy := _spawn_target("KillTarget", Vector3(30.0, 0.05, -20.0))
	await _wait(0.1)
	var binding := server.actors.get_by_node(enemy)
	if binding == null:
		_check(false, "the kill target is registered")
		return
	var target_actor := binding.actor_id
	var damage_before := first.combat.damage_events_applied
	var death_before := first.combat.death_events_applied
	var damage_before_second := second.combat.damage_events_applied
	var death_before_second := second.combat.death_events_applied

	enemy.health = 5.0
	enemy.apply_hit(20.0, 0.0, Vector3.ZERO, "light", body_a)
	await _wait_until(
		func() -> bool:
			return first.combat.death_events_applied > death_before \
				and second.combat.death_events_applied > death_before_second,
		DEFAULT_TIMEOUT
	)
	_check(
		first.combat.damage_events_applied == damage_before + 1,
		"the lethal hit produces exactly one damage event"
	)
	_check(
		second.combat.damage_events_applied == damage_before_second + 1,
		"the teammate receives exactly one damage event"
	)
	_check(
		first.combat.death_events_applied == death_before + 1,
		"the kill produces exactly one death event"
	)
	_check(
		second.combat.death_events_applied == death_before_second + 1,
		"the teammate receives exactly one death event"
	)
	_check(enemy.health == 0.0 and not enemy.is_alive(), "the authoritative enemy is dead")
	_check(
		int(first.combat.last_death.get("target", -1)) == target_actor,
		"the death event names the dead actor"
	)
	_check(
		first.combat.last_death.get("death_id", -1) == second.combat.last_death.get("death_id", -2),
		"both clients apply the same authoritative death"
	)

	# A dead body rejects additional damage and never emits a second event.
	var events_before := first.combat.damage_events_applied
	var deaths_before := first.combat.death_events_applied
	enemy.apply_hit(20.0, 0.0, Vector3.ZERO, "light", body_a)
	await _wait(0.2)
	_check(enemy.health == 0.0, "a dead enemy keeps zero health")
	_check(
		first.combat.damage_events_applied == events_before,
		"a dead target rejects further damage events"
	)
	_check(
		first.combat.death_events_applied == deaths_before,
		"a dead target cannot produce a second death event"
	)

	# Replayed wire events are ignored on the client.
	var duplicated_damage: Dictionary = first.combat.last_damage.duplicate(true)
	duplicated_damage["event"] = "damage"
	var duplicate_count := first.combat.duplicate_events
	_check(
		not first.combat.apply_event(duplicated_damage),
		"a replayed damage event is rejected"
	)
	_check(
		first.combat.damage_events_applied == events_before,
		"a replayed damage event does not change health"
	)
	var duplicated_death: Dictionary = first.combat.last_death.duplicate(true)
	duplicated_death["event"] = "death"
	_check(not first.combat.apply_event(duplicated_death), "a replayed death event is rejected")
	_check(
		first.combat.duplicate_events >= duplicate_count + 2,
		"duplicate wire events are counted"
	)

	# The server-side log itself refuses duplicate hits and deaths.
	var log := CombatAuthority.new()
	var swing := log.begin_swing(1, "light", "greatsword", 10)
	var first_hit := log.record_damage(
		int(swing["swing_id"]), 1, target_actor, 12.0, 68.0, 80.0, 10
	)
	var second_hit := log.record_damage(
		int(swing["swing_id"]), 1, target_actor, 12.0, 68.0, 80.0, 10
	)
	_check(not first_hit.is_empty(), "the combat log records the first hit")
	_check(second_hit.is_empty(), "the combat log suppresses a duplicate hit")
	var later_hit := log.record_damage(
		int(swing["swing_id"]), 1, target_actor, 12.0, 56.0, 80.0, 10
	)
	_check(
		not later_hit.is_empty(),
		"a real later hit with changed health is not mistaken for a duplicate"
	)
	var first_death := log.record_death(int(first_hit["hit_id"]), 1, target_actor, 10)
	var second_death := log.record_death(int(first_hit["hit_id"]), 1, target_actor, 10)
	_check(not first_death.is_empty(), "the combat log records the first death")
	_check(second_death.is_empty(), "the combat log suppresses a duplicate death")


## Offline placeholder bodies are not valid targets. A detached live body stops
## being the target and the enemy reacquires a visible player.
func _test_offline_and_disconnected(
	first: NetworkClient,
	second: NetworkClient,
	body_a: PlayerCharacter,
	body_b: PlayerCharacter
) -> void:
	var offline := town.spawn_player_slot(3, Vector3(44.0, 0.05, 18.0), false)
	offline.set_physics_process(false)
	offline.targetable = false
	var enemy := _spawn_target("OfflineTarget", Vector3(44.0, 0.05, 16.0))
	body_a.global_position = Vector3(0.0, 0.05, -30.0)
	body_b.global_position = Vector3(2.0, 0.05, -30.0)
	await _wait(0.1)
	enemy.advance_awareness(0.04)
	_check(
		enemy.get_target() != offline and not enemy.is_aggroed(),
		"an offline body cannot be acquired or targeted"
	)

	# The same body becomes eligible only when the authority marks it online.
	offline.targetable = true
	enemy.advance_awareness(0.04)
	_check(
		enemy.get_target() == offline,
		"target eligibility follows the authority's targetable flag"
	)
	enemy.force_state(EnemyCharacter.State.IDLE)
	town.despawn_player_slot(3)
	offline.targetable = false

	# A live target that disconnects is dropped and the enemy reacquires.
	var detach_enemy := _spawn_target("DetachTarget", Vector3(44.0, 0.05, 16.0))
	body_a.global_position = Vector3(44.0, 0.05, 18.0)
	body_b.global_position = Vector3(46.0, 0.05, 18.0)
	await _wait(0.1)
	detach_enemy.claim_target(body_a)
	detach_enemy.force_state(EnemyCharacter.State.CHASE)
	_check(detach_enemy.get_target() == body_a, "the detach test starts targeting player one")

	first.close()
	await _wait_until(
		func() -> bool: return first.state == NetworkClient.State.CLOSED,
		DEFAULT_TIMEOUT
	)
	await _wait(0.1)
	_check(not is_instance_valid(body_a), "the disconnected body leaves the world")
	detach_enemy.advance_awareness(0.04)
	_check(
		detach_enemy.get_target() == body_b,
		"a disconnected body is replaced by a visible living player"
	)
	_check(second.rejection_code.is_empty(), "the remaining client stays connected")


## Releases the attack bit and lets one command tick sample it, so the next
## press is a true rising edge on both the client and the server.
func _release_attack(client: NetworkClient) -> void:
	client.set_command_source(func() -> Dictionary:
		return {"move": Vector2.ZERO, "look": Vector2.ZERO, "buttons": 0}
	)
	await _wait(0.15)


func _add_wall(position: Vector3, size: Vector3) -> StaticBody3D:
	var wall := StaticBody3D.new()
	wall.name = "MeleeLosWall"
	wall.collision_layer = 1
	wall.collision_mask = 0
	var shape := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = size
	shape.shape = box
	wall.add_child(shape)
	town.add_child(wall)
	wall.global_position = position
	return wall


func _shutdown() -> void:
	for client in clients:
		if client != null and client.state != NetworkClient.State.CLOSED:
			client.close()
	await _wait(0.2)
	if server != null:
		server.stop()
	if town != null:
		town.queue_free()
	await _wait(0.1)


func _wait_until(predicate: Callable, seconds: float) -> void:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if bool(predicate.call()):
			return
		await get_tree().create_timer(WAIT_STEP).timeout


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds, true, false, true).timeout


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
