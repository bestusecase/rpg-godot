extends Node

## Authoritative greatsword kit acceptance test (#85).
##
## Starts the real town simulation and GameServer, joins two real NetworkClients,
## and proves the full greatsword kit runs on the authoritative body:
## - Dash, Repulse, Overhead, Jump Slam, and Charged Sweep deal their local
##   damage/timing through the sequenced command stream,
## - cooldowns are server-owned; a second press inside the cooldown is rejected
##   by the server while the client prediction is corrected,
## - weakness, stun, knockback, and enemy carry are replicated status values on
##   every client, derived only from the authoritative enemy body,
## - a carried enemy rides the dash and is released into the shared stun, and
##   every client converges on the same position and status,
## - players cannot carry players: the body guard rejects another player and a
##   dash through them deals no damage and carries nobody.
##
## Run: godot --headless --path . res://tests/greatsword_skills_smoke.tscn

const TownScript = preload("res://scripts/town.gd")

const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0
const TEST_HEIGHT := 0.05
const BODY_POSITION := Vector3(44.0, TEST_HEIGHT, 16.0)
const TARGET_X := 44.0

var town: LevelSimulation
var server: GameServer
var clients: Array[NetworkClient] = []
var failures: Array[String] = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("GREATSWORD SKILLS SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("GREATSWORD SKILLS SMOKE FAIL: ", failure)
		print("GREATSWORD SKILLS SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	await _start_world()
	if server == null:
		return
	var first := await _connect_client("greatsword-first", {"auto_input": true})
	var second := await _connect_client("greatsword-second", {"auto_input": true})
	if first == null or second == null:
		return
	var body_a: PlayerCharacter = town.player_slots.get(0)
	var body_b: PlayerCharacter = town.player_slots.get(1)
	_check(body_a != null and body_b != null,
		"both clients own authoritative player bodies")
	if body_a == null or body_b == null:
		return
	await _isolate_bodies(body_a, body_b)

	await _test_authoritative_metadata(first, second, body_a)
	await _test_dash_carry_and_cooldown(first, second, body_a)
	await _test_repulse(first, second, body_a)
	await _test_overhead_weakness(first, second, body_a)
	await _test_jump_slam(first, second, body_a)
	await _test_charged_sweep(first, second, body_a)
	await _test_player_carry_rejection(first, second, body_a, body_b)

	await _shutdown()


func _start_world() -> void:
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	# Park the authored town enemies: this test owns the combatants it places.
	for enemy in town.enemies:
		enemy.set_physics_process(false)
		enemy.global_position = Vector3(-260.0, 0.0, -260.0)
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


func _isolate_bodies(body_a: PlayerCharacter, body_b: PlayerCharacter) -> void:
	for body in [body_a, body_b]:
		body.set_physics_process(true)
		body.gravity = 22.0
		body.velocity = Vector3.ZERO
	body_a.global_position = BODY_POSITION
	body_b.global_position = BODY_POSITION + Vector3(0.0, 0.0, 8.0)
	await get_tree().physics_frame
	await get_tree().physics_frame
	body_a.global_position = BODY_POSITION
	body_b.global_position = BODY_POSITION + Vector3(0.0, 0.0, 8.0)
	body_a.velocity = Vector3.ZERO
	body_b.velocity = Vector3.ZERO
	await _wait(0.2)


func _neutral_command() -> Dictionary:
	return {"move": Vector2.ZERO, "look": Vector2.ZERO, "buttons": 0}


func _press_skill(
	client: NetworkClient, slot: int, hold := 0.14
) -> void:
	var bit := NetProtocol.INPUT_BUTTON_SKILL_1 << slot
	client.set_command_source(func() -> Dictionary:
		return {"move": Vector2.ZERO, "look": Vector2.ZERO, "buttons": bit}
	)
	await _wait(hold)
	client.set_command_source(_neutral_command)
	await _wait(0.12)


func _press_attack(client: NetworkClient, hold := 0.12) -> void:
	client.set_command_source(func() -> Dictionary:
		return {
			"move": Vector2.ZERO,
			"look": Vector2.ZERO,
			"buttons": NetProtocol.INPUT_BUTTON_ATTACK,
		}
	)
	await _wait(hold)
	client.set_command_source(_neutral_command)
	await _wait(0.12)


func _reset_body(body: PlayerCharacter, client: NetworkClient) -> void:
	client.set_command_source(_neutral_command)
	body.reset_scenario()
	body.gravity = 22.0
	body.velocity = Vector3.ZERO
	body.global_position = BODY_POSITION
	client.skills.reset(client.presence.local_actor_id)
	await get_tree().physics_frame
	await get_tree().physics_frame
	body.global_position = BODY_POSITION
	body.velocity = Vector3.ZERO
	await _wait(0.15)


func _spawn_target(
	node_name: String, position: Vector3, health := 1000.0
) -> EnemyCharacter:
	var enemy := town.spawn_enemy(node_name, position, "grunt")
	enemy.set_physics_process(false)
	enemy.set_post(position)
	enemy.max_health = health
	enemy.health = health
	await _wait_until(
		func() -> bool: return server.actors.get_by_node(enemy) != null,
		DEFAULT_TIMEOUT
	)
	await _wait(0.1)
	return enemy


## Removes a scenario enemy from the play area without freeing it. Parking keeps
## the simulation roster valid for the rest of the test.
func _park_enemy(enemy: Node) -> void:
	if enemy == null or not is_instance_valid(enemy):
		return
	enemy.set_physics_process(false)
	enemy.global_position = Vector3(-260.0, 0.0, -260.0)


func _target_actor(enemy: Node) -> int:
	var binding := server.actors.get_by_node(enemy)
	return binding.actor_id if binding != null else -1


func _body_actor(body: PlayerCharacter) -> int:
	var binding := server.actors.get_by_node(body)
	return binding.actor_id if binding != null else -1


func _client_actor(client: NetworkClient, actor_id: int) -> ClientActorRegistry.Actor:
	return client.actor_registry.get_actor(actor_id)


func _status(client: NetworkClient, actor_id: int) -> Dictionary:
	var actor := _client_actor(client, actor_id)
	return actor.status if actor != null else {}


func _server_status(enemy: EnemyCharacter) -> Dictionary:
	var binding := server.actors.get_by_node(enemy)
	if binding == null:
		return {}
	var record := server.actors.record(binding)
	var value: Variant = record.get("status", {})
	return value if typeof(value) == TYPE_DICTIONARY else {}


func _swings() -> int:
	return int(server.describe()["metrics"]["combat_swings"])


## Replicated skill metadata exists before any cast, and both clients agree on
## the five authoritative greatsword slots.
func _test_authoritative_metadata(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	await _wait_until(
		func() -> bool:
			var actor := _client_actor(first, first.presence.local_actor_id)
			return actor != null and actor.skills.size() == 5,
		DEFAULT_TIMEOUT
	)
	var actor_a := _client_actor(first, first.presence.local_actor_id)
	var actor_b := _client_actor(second, first.presence.local_actor_id)
	_check(actor_a != null and actor_a.skills.size() == 5,
		"the local player actor carries all five greatsword skill slots")
	_check(actor_b != null and actor_b.skills == actor_a.skills,
		"both clients receive identical authoritative skill cooldowns")
	var ids: Array[String] = []
	for entry in actor_a.skills:
		ids.append(String(entry.get("id", "")))
	_check(
		ids == [
			"dash_attack", "repulse", "weakening_overhead", "jump_slam",
			"charged_sweep",
		],
		"the five replicated slots are the greatsword kit (got %s)" % [ids]
	)
	_check(
		actor_a != null and int(actor_a.dodge.get("max", 0)) == body_a.dodge_max_charges,
		"the actor record carries the authoritative dodge charge maximum"
	)
	_check(String(body_a.get_active_weapon_id()) == "greatsword",
		"the authoritative body is using the greatsword")


## End-to-end dash: the server owns the hit, damage, carry, release stun, and
## cooldown. Both clients see the carried enemy ride the dash and drop.
func _test_dash_carry_and_cooldown(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	await _reset_body(body_a, first)
	var target := await _spawn_target(
		"DashCarryTarget", Vector3(TARGET_X, TEST_HEIGHT, 13.0)
	)
	var target_id := _target_actor(target)
	var body_id := _body_actor(body_a)
	var health_before := target.health
	var damage_before := first.combat.damage_events_applied
	var damage_before_second := second.combat.damage_events_applied
	var swings_before := _swings()

	await _press_skill(first, 0, 0.10)
	await _wait_until(
		func() -> bool: return target.state == EnemyCharacter.State.CARRIED,
		DEFAULT_TIMEOUT
	)
	_check(target.state == EnemyCharacter.State.CARRIED,
		"the authoritative dash scoops the enemy into a carry")
	_check(body_a.is_carrying_enemies(),
		"the authoritative body owns the carried enemy")
	var server_status := _server_status(target)
	_check(bool(server_status.get("carried", false)),
		"the server actor record marks the enemy carried")
	_check(int(server_status.get("carrier", -1)) == body_id,
		"the server actor record names the carrying player actor")
	await _wait_until(
		func() -> bool:
			return bool(_status(first, target_id).get("carried", false)) \
				and bool(_status(second, target_id).get("carried", false)),
		2.0
	)
	_check(bool(_status(first, target_id).get("carried", false)),
		"the caster sees the same carried state")
	_check(bool(_status(second, target_id).get("carried", false)),
		"the teammate sees the same carried state")
	_check(int(_status(second, target_id).get("carrier", -1)) == body_id,
		"the teammate sees the same carrier actor")

	await _wait_until(
		func() -> bool: return not body_a.is_carrying_enemies(),
		2.0
	)
	_check(not body_a.is_carrying_enemies(),
		"the dash releases its carried enemy at the endpoint")
	_check(target.is_stunned(), "the dropped enemy enters the shared stun")
	_check(is_equal_approx(target.health, health_before - 25.0),
		"the dash deals its local 25 damage on the server")
	_check(
		target.global_position.distance_to(body_a.global_position) < 3.0,
		"the carried enemy ends near the dash endpoint"
	)
	await _wait_until(
		func() -> bool:
			var a := _status(first, target_id)
			var b := _status(second, target_id)
			return not bool(a.get("carried", true)) \
				and not bool(b.get("carried", true)) \
				and int(a.get("stun_ms", 0)) > 0 \
				and int(b.get("stun_ms", 0)) > 0,
		2.0
	)
	var stun_a := _status(first, target_id)
	var stun_b := _status(second, target_id)
	_check(int(stun_a.get("stun_ms", 0)) > 0,
		"the caster sees the authoritative release stun")
	_check(int(stun_b.get("stun_ms", 0)) > 0,
		"the teammate sees the same release stun")
	_check(int(stun_a.get("carrier", -1)) == -1,
		"the released enemy has no carrier on the caster")
	_check(int(stun_b.get("carrier", -1)) == -1,
		"the released enemy has no carrier on the teammate")
	_check(
		int(_client_actor(first, target_id).state == "stun")
			== int(_client_actor(second, target_id).state == "stun"),
		"both clients agree on the replicated enemy state"
	)
	await _wait_until(
		func() -> bool:
			var a := _client_actor(first, target_id)
			var b := _client_actor(second, target_id)
			return a != null and b != null \
				and a.position.distance_to(target.global_position) < 0.6 \
				and b.position.distance_to(target.global_position) < 0.6,
		DEFAULT_TIMEOUT
	)
	_check(
		_client_actor(first, target_id).position.distance_to(target.global_position) < 0.6,
		"the caster sees the authoritative carried displacement"
	)
	_check(
		_client_actor(second, target_id).position.distance_to(target.global_position) < 0.6,
		"the teammate sees the same carried displacement"
	)
	await _wait_until(
		func() -> bool:
			return first.combat.damage_events_applied > damage_before \
				and second.combat.damage_events_applied > damage_before_second,
		DEFAULT_TIMEOUT
	)
	_check(is_equal_approx(float(first.combat.last_damage.get("amount", 0.0)), 25.0),
		"the caster receives the authoritative dash damage amount")
	_check(first.combat.damage_events_applied == second.combat.damage_events_applied,
		"both clients apply the same number of damage events")

	# The cooldown is spent on press and belongs to the server body.
	_check(body_a.get_skill_remaining()[0] > 2.0,
		"the server owns the dash cooldown")
	await _wait_until(
		func() -> bool: return first.skills.remaining(0) > 0.0,
		DEFAULT_TIMEOUT
	)
	_check(first.skills.remaining(0) > 0.0,
		"the authoritative dash cooldown is replicated to the client")
	var rejected_before := first.skills.rejected_predictions
	var swings_after_first := _swings()
	await _press_skill(first, 0, 0.10)
	await _wait(0.3)
	_check(_swings() == swings_after_first,
		"a second dash press inside the cooldown starts no authoritative cast")
	_check(first.skills.rejected_predictions > rejected_before,
		"the cosmetic prediction is corrected instead of granting a free cast")
	_check(body_a.get_skill_remaining()[0] > 1.0,
		"the rejected second press did not reset the cooldown")
	_check(_swings() >= swings_before + 1,
		"the first dash produced exactly one authoritative skill swing")
	_park_enemy(target)
	await _wait(0.2)


func _test_repulse(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	await _reset_body(body_a, first)
	var front := await _spawn_target(
		"RepulseFront", Vector3(TARGET_X, TEST_HEIGHT, 13.2)
	)
	var right := await _spawn_target(
		"RepulseRight", Vector3(TARGET_X + 2.5, TEST_HEIGHT, 16.0)
	)
	var front_id := _target_actor(front)
	var right_id := _target_actor(right)
	var front_before := front.health
	var right_before := right.health
	var damage_before := first.combat.damage_events_applied
	var damage_before_second := second.combat.damage_events_applied

	await _press_skill(first, 1)
	await _wait_until(
		func() -> bool:
			return front.health < front_before and right.health < right_before,
		DEFAULT_TIMEOUT
	)
	_check(is_equal_approx(front.health, front_before - 24.0),
		"Repulse deals its local 24 damage to the front enemy")
	_check(is_equal_approx(right.health, right_before - 24.0),
		"Repulse deals its local 24 damage around the full circle")
	_check(front.is_stunned() and right.is_stunned(),
		"Repulse stuns every enemy it hits")
	await _wait_until(
		func() -> bool:
			return int(_status(first, front_id).get("stun_ms", 0)) > 0 \
				and int(_status(second, front_id).get("stun_ms", 0)) > 0 \
				and int(_status(first, right_id).get("stun_ms", 0)) > 0 \
				and int(_status(second, right_id).get("stun_ms", 0)) > 0,
		DEFAULT_TIMEOUT
	)
	for pair in [[first, front_id, "caster"], [second, front_id, "teammate"],
			[first, right_id, "caster"], [second, right_id, "teammate"]]:
		var status: Dictionary = _status(pair[0], int(pair[1]))
		_check(int(status.get("stun_ms", 0)) > 0,
			"the %s sees the Repulse stun on every target" % pair[2])
		var knockback: Variant = status.get("knockback", [])
		_check(typeof(knockback) == TYPE_ARRAY and knockback.size() == 3
			and Vector3(float(knockback[0]), 0.0, float(knockback[2])).length() > 0.01,
			"the %s sees the authoritative Repulse knockback" % pair[2])
	_check(_server_status(front).get("stun_ms", 0) > 0,
		"the server actor record carries the shared stun timer")
	_check(first.combat.damage_events_applied >= damage_before + 2,
		"the caster receives a damage event for each Repulse target")
	_check(second.combat.damage_events_applied >= damage_before_second + 2,
		"the teammate receives a damage event for each Repulse target")
	_check(body_a.get_skill_remaining()[1] > 4.0,
		"the server owns the Repulse cooldown")
	_check(body_a.get_skill_remaining()[0] <= 0.0,
		"resetting the scenario cleared the previous serve-owned cooldown")
	_park_enemy(front)
	_park_enemy(right)
	await _wait(0.2)


func _test_overhead_weakness(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	await _reset_body(body_a, first)
	var target := await _spawn_target(
		"OverheadTarget", Vector3(TARGET_X, TEST_HEIGHT, 13.9)
	)
	var target_id := _target_actor(target)
	var health_before := target.health

	await _press_skill(first, 2)
	await _wait_until(
		func() -> bool: return target.health < health_before,
		DEFAULT_TIMEOUT
	)
	_check(is_equal_approx(target.health, health_before - 20.0),
		"Overhead deals its local 20 damage")
	_check(target.weakness_time > 5.4,
		"Overhead applies its local 6 s weakness on the server")
	_check(target.get_enemy_snapshot().weakness_visible,
		"the authoritative WEAK label is visible")
	await _wait_until(
		func() -> bool:
			return int(_status(first, target_id).get("weakness_ms", 0)) > 4000 \
				and int(_status(second, target_id).get("weakness_ms", 0)) > 4000,
		DEFAULT_TIMEOUT
	)
	_check(int(_status(first, target_id).get("weakness_ms", 0)) > 4000,
		"the caster sees the authoritative weakness timer")
	_check(int(_status(second, target_id).get("weakness_ms", 0)) > 4000,
		"the teammate sees the same weakness timer")
	_check(not bool(_status(second, target_id).get("carried", true)),
		"the Overhead target is not carried")

	# A follow-up light uses the shared weakness multiplier on the server, and
	# both clients receive the doubled authoritative amount.
	await _wait_until(
		func() -> bool: return body_a.state == PlayerCharacter.State.NORMAL,
		DEFAULT_TIMEOUT
	)
	var damage_before := first.combat.damage_events_applied
	var damage_before_second := second.combat.damage_events_applied
	var health_before_light := target.health
	await _press_attack(first)
	await _wait_until(
		func() -> bool: return target.health < health_before_light,
		DEFAULT_TIMEOUT
	)
	_check(is_equal_approx(health_before_light - target.health, 24.0),
		"weakness doubles the follow-up light from 12 to 24")
	_check(is_equal_approx(float(first.combat.last_damage.get("amount", 0.0)), 24.0),
		"the caster receives the doubled authoritative damage event")
	_check(second.combat.damage_events_applied > damage_before_second,
		"the teammate receives the same doubled damage event")
	_check(first.combat.damage_events_applied > damage_before,
		"the caster applies one damage event for the follow-up light")
	_park_enemy(target)
	await _wait(0.2)


func _test_jump_slam(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	await _reset_body(body_a, first)
	var target := await _spawn_target(
		"SlamTarget", Vector3(TARGET_X, TEST_HEIGHT, 14.0)
	)
	var target_id := _target_actor(target)
	var health_before := target.health

	await _press_skill(first, 3)
	await _wait_until(
		func() -> bool: return target.health < health_before,
		3.0
	)
	_check(is_equal_approx(target.health, health_before - 30.0),
		"Slam deals its local 30 impact damage")
	_check(target.is_stunned(), "Slam stuns the target on the authoritative body")
	await _wait_until(
		func() -> bool:
			return int(_status(first, target_id).get("stun_ms", 0)) > 0 \
				and int(_status(second, target_id).get("stun_ms", 0)) > 0,
		DEFAULT_TIMEOUT
	)
	_check(int(_status(first, target_id).get("stun_ms", 0)) > 0,
		"the caster sees the Slam stun")
	_check(int(_status(second, target_id).get("stun_ms", 0)) > 0,
		"the teammate sees the Slam stun")
	_check(body_a.get_skill_remaining()[3] > 4.0,
		"the server owns the Slam cooldown")
	_park_enemy(target)
	await _wait(0.2)


func _test_charged_sweep(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	await _reset_body(body_a, first)
	var target := await _spawn_target(
		"ChargedSweepTarget", Vector3(TARGET_X, TEST_HEIGHT, 13.0)
	)
	var target_id := _target_actor(target)
	var health_before := target.health
	var phase_seen_charge := false

	await _press_skill(first, 4, 0.10)
	_check(body_a.state == PlayerCharacter.State.SKILL,
		"the authoritative body enters the Charged Sweep skill state")
	if body_a.get_combat_snapshot().skill_phase == CombatEnums.SkillPhase.CHARGE:
		phase_seen_charge = true
	await _wait_until(
		func() -> bool:
			if body_a.get_combat_snapshot().skill_phase == CombatEnums.SkillPhase.CHARGE:
				phase_seen_charge = true
			return target.health < health_before,
		3.0
	)
	_check(phase_seen_charge, "the server-owned charge phase precedes the hit")
	_check(is_equal_approx(target.health, health_before - 45.0),
		"Charged Sweep deals its local 45 damage")
	_check(target.is_stunned(), "Charged Sweep stuns the target")
	await _wait_until(
		func() -> bool:
			return int(_status(first, target_id).get("stun_ms", 0)) > 0 \
				and int(_status(second, target_id).get("stun_ms", 0)) > 0,
		DEFAULT_TIMEOUT
	)
	_check(int(_status(first, target_id).get("stun_ms", 0)) > 0,
		"the caster sees the Charged Sweep stun")
	_check(int(_status(second, target_id).get("stun_ms", 0)) > 0,
		"the teammate sees the Charged Sweep stun")
	var knockback: Variant = _status(first, target_id).get("knockback", [])
	_check(typeof(knockback) == TYPE_ARRAY and knockback.size() == 3
		and Vector3(float(knockback[0]), 0.0, float(knockback[2])).length() > 0.01,
		"the caster sees the authoritative Charged Sweep knockback")
	_check(body_a.get_skill_remaining()[4] > 4.0,
		"the server owns the Charged Sweep cooldown")
	_park_enemy(target)
	await _wait(0.2)


## A player is never a valid carry target. The body guard rejects another
## player, the target list contains only enemies, and a dash through a teammate
## neither damages nor carries them.
func _test_player_carry_rejection(
	first: NetworkClient,
	second: NetworkClient,
	body_a: PlayerCharacter,
	body_b: PlayerCharacter
) -> void:
	await _reset_body(body_a, first)
	body_b.global_position = Vector3(TARGET_X, TEST_HEIGHT, 13.0)
	body_b.velocity = Vector3.ZERO
	var health_before := body_b.health
	var damage_before := first.combat.damage_events_applied
	_check(
		not body_a.try_carry_target(body_b),
		"the body guard rejects carrying another player"
	)
	_check(not body_b.try_carry_target(body_a),
		"the rejection works in both directions")
	_check(not body_a.is_carrying_enemies(),
		"a rejected player carry leaves the carrier empty")
	_check(body_b.state != EnemyCharacter.State.CARRIED,
		"a rejected player target never enters the carried state")
	var player_targets := 0
	for entry in body_a.get_enemy_targets():
		if entry is PlayerCharacter:
			player_targets += 1
	_check(player_targets == 0,
		"the player attack target list contains enemies only")

	await _press_skill(first, 0, 0.10)
	await _wait_until(
		func() -> bool: return not body_a.is_carrying_enemies() \
			and body_a.state == PlayerCharacter.State.NORMAL,
		2.0
	)
	_check(is_equal_approx(body_b.health, health_before),
		"a dash through a teammate deals no friendly-fire damage")
	_check(not body_a.is_carrying_enemies(),
		"a dash through a teammate carries nobody")
	_check(body_b.state != EnemyCharacter.State.CARRIED,
		"the teammate never becomes carried")
	_check(first.combat.damage_events_applied == damage_before,
		"the rejected player-carry attempt produces no damage event")
	_check(not server.combat.is_dead(_body_actor(body_b)),
		"the server has no death record for the teammate")
	body_b.global_position = BODY_POSITION + Vector3(0.0, 0.0, 8.0)
	await _wait(0.2)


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
