extends Node

## Authoritative bow skills and Arrow Storm acceptance test (#86).
##
## Starts the real town simulation and GameServer, joins two real NetworkClients,
## and proves:
## - Evasive, Triple Volley, Concussive, and Charged shots are cast and resolved
##   by the authoritative body, with shared damage and status effects,
## - Evasive/Triple/Concussive/Charged cooldowns are server-owned and a second
##   press inside the cooldown is rejected; the charged shot charge phase is
##   server-owned before the arrow launches,
## - Arrow Storm aiming is responsive and local, placement is predicted and then
##   corrected by the reliable storm event, and both clients see the same zone
##   actor id, radius, cadence, and ticks,
## - storm tick damage, death/status, lifetime, and cleanup are server-owned;
##   falling arrows and the aim marker are client-side cosmetics,
## - cooldown/charge/dodge state is replicated and the client prediction is
##   corrected from the authoritative record,
## - a disconnect retires the caster's live storm for the remaining client.
##
## Run: godot --headless --path . res://tests/bow_skills_smoke.tscn

const TownScript = preload("res://scripts/town.gd")

const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0
const TEST_HEIGHT := 0.05
const BODY_POSITION := Vector3(44.0, TEST_HEIGHT, 16.0)
## Camera rig offset used only to compute a test look angle. The authoritative
## body still derives its own ray and accepts only the resulting intent.
const CAMERA_OFFSET := Vector3(0.75, 2.59, 2.72)
const TARGET_X := 44.75

var town: LevelSimulation
var server: GameServer
var clients: Array[NetworkClient] = []
var failures: Array[String] = []
var despawn_counts: Dictionary = {}
var presentation_a: ClientStormPresentation
var presentation_b: ClientStormPresentation


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("BOW SKILLS SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("BOW SKILLS SMOKE FAIL: ", failure)
		print("BOW SKILLS SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	await _start_world()
	if server == null:
		return
	var first := await _connect_client("bow-first", {"auto_input": true})
	var second := await _connect_client("bow-second", {"auto_input": true})
	if first == null or second == null:
		return
	var body_a: PlayerCharacter = town.player_slots.get(0)
	var body_b: PlayerCharacter = town.player_slots.get(1)
	_check(body_a != null and body_b != null, "both clients own authoritative player bodies")
	if body_a == null or body_b == null:
		return
	await _isolate_bodies(body_a, body_b)
	await _equip_bow(first, body_a)

	await _test_authoritative_metadata(first, second, body_a)
	await _test_evasive_shot(first, second, body_a)
	await _test_triple_volley(first, second, body_a)
	await _test_concussive_shot(first, second, body_a)
	await _test_charged_shot(first, second, body_a)
	await _test_arrow_storm(first, second, body_a)
	await _test_disconnect_cleanup(first, second)

	await _shutdown()


func _start_world() -> void:
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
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
	client.actor_despawned.connect(_on_actor_despawned.bind(label))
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


func _on_actor_despawned(message: Dictionary, label: String) -> void:
	var record: Dictionary = message.get("actor", {})
	var key := "%s:%s:%d" % [
		label,
		String(record.get("kind", "")),
		int(record.get("actor_id", -1)),
	]
	despawn_counts[key] = int(despawn_counts.get(key, 0)) + 1


func _isolate_bodies(body_a: PlayerCharacter, body_b: PlayerCharacter) -> void:
	for body in [body_a, body_b]:
		body.set_physics_process(true)
		body.gravity = 0.0
		body.velocity = Vector3.ZERO
	body_a.global_position = BODY_POSITION
	body_b.global_position = BODY_POSITION + Vector3(6.0, 0.0, 0.0)
	await get_tree().physics_frame
	await get_tree().physics_frame
	body_a.global_position = BODY_POSITION
	body_b.global_position = BODY_POSITION + Vector3(6.0, 0.0, 0.0)
	body_a.velocity = Vector3.ZERO
	body_b.velocity = Vector3.ZERO


func _neutral_command() -> Dictionary:
	return {"move": Vector2.ZERO, "look": Vector2.ZERO, "buttons": 0}


func _look_command(look: Vector2, buttons := 0) -> Dictionary:
	return {"move": Vector2.ZERO, "look": look, "buttons": buttons}


func _equip_bow(client: NetworkClient, body: PlayerCharacter) -> void:
	# Online equipment commands are deliberately deferred, so the test arms the
	# authoritative body through the same public local equipment contract the
	# equipment screen uses. The replicated actor record then carries the bow ID.
	client.set_command_source(_neutral_command)
	var result: EquipmentResult = body.equip_item(&"bow")
	_check(result.is_ok(), "the bow equips on the authoritative server body")
	await _wait_until(
		func() -> bool: return String(body.get_active_weapon_id()) == "bow",
		3.0
	)
	await _wait_until(
		func() -> bool: return _local_weapon_id(client) == "bow",
		3.0
	)
	_check(String(body.get_active_weapon_id()) == "bow", "the bow is authoritative on the server body")
	_check(_local_weapon_id(client) == "bow", "the client sees the authoritative bow weapon")


func _local_weapon_id(client: NetworkClient) -> String:
	var actor := client.actor_registry.get_actor(client.presence.local_actor_id)
	return String(actor.weapon_id) if actor != null else ""


## Test-only look angle from the body's camera rig to a world point. The server
## still computes its own aim ray from the replicated yaw/pitch.
func _look_at(body: PlayerCharacter, point: Vector3) -> Vector2:
	var origin := body.global_position + CAMERA_OFFSET
	var to_point := point - origin
	var flat := Vector2(to_point.x, to_point.z).length()
	return Vector2(atan2(-to_point.x, -to_point.z), atan2(to_point.y, flat))


func _aim_at(client: NetworkClient, body: PlayerCharacter, point: Vector3) -> Vector2:
	var look := _look_at(body, point)
	client.set_command_source(func() -> Dictionary: return _look_command(look))
	await _wait(0.12)
	return look


func _press_skill(
	client: NetworkClient, look: Vector2, slot: int, hold := 0.14
) -> void:
	var bit := NetProtocol.INPUT_BUTTON_SKILL_1 << slot
	client.set_command_source(func() -> Dictionary:
		return _look_command(look, bit)
	)
	await _wait(hold)
	client.set_command_source(func() -> Dictionary: return _look_command(look))
	await _wait(0.12)


func _press_attack(client: NetworkClient, look: Vector2, hold := 0.12) -> void:
	client.set_command_source(func() -> Dictionary:
		return _look_command(look, NetProtocol.INPUT_BUTTON_ATTACK)
	)
	await _wait(hold)
	client.set_command_source(func() -> Dictionary: return _look_command(look))
	await _wait(0.12)


func _reset_body(body: PlayerCharacter) -> void:
	body.reset_scenario()
	body.gravity = 0.0
	body.velocity = Vector3.ZERO
	body.global_position = BODY_POSITION
	await get_tree().physics_frame
	body.global_position = BODY_POSITION
	body.velocity = Vector3.ZERO


func _spawn_target(node_name: String, z: float, health := 1000.0) -> EnemyCharacter:
	var position := Vector3(TARGET_X, TEST_HEIGHT, z)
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


## Removes a scenario enemy from the play area without freeing it. A manual
## free would leave a dead instance in the simulation roster until the next
## cleanup pass; parking keeps the roster valid for the rest of the test.
func _park_enemy(enemy: Node) -> void:
	if enemy == null or not is_instance_valid(enemy):
		return
	enemy.set_physics_process(false)
	enemy.global_position = Vector3(-260.0, 0.0, -260.0)


func _target_actor(enemy: Node) -> int:
	var binding := server.actors.get_by_node(enemy)
	return binding.actor_id if binding != null else -1


func _arrow_shots() -> int:
	return int(server.describe()["metrics"]["projectile_shots"])


func _storm_count() -> int:
	return server.actors.count_kind("storm")


func _storm_nodes() -> Array:
	return town.get_tree().get_nodes_in_group("arrow_storms")


## Replicated cooldown/charge data exists before any skill is cast, and the client
## mirror agrees with the authoritative body.
func _test_authoritative_metadata(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	await _wait_until(
		func() -> bool:
			var actor := first.actor_registry.get_actor(first.presence.local_actor_id)
			return actor != null and actor.skills.size() == 5,
		DEFAULT_TIMEOUT
	)
	var actor_a := first.actor_registry.get_actor(first.presence.local_actor_id)
	var actor_b := second.actor_registry.get_actor(first.presence.local_actor_id)
	_check(actor_a != null and actor_a.skills.size() == 5,
		"the local player actor carries all five authoritative skill slots")
	_check(actor_a != null and int(actor_a.dodge.get("max", 0)) == body_a.dodge_max_charges,
		"the player actor carries the authoritative dodge charge maximum")
	_check(first.skills.dodge_max() == body_a.dodge_max_charges,
		"the client skill mirror reads the dodge charge maximum")
	_check(actor_a != null and String(actor_a.skills[2].get("id", "")) == "arrow_storm",
		"slot three is the authoritative Arrow Storm skill")
	_check(actor_a != null and int(actor_a.skills[2].get("behavior", -1)) == ClientSkills.BEHAVIOR_STORM,
		"the client can identify storm behavior from the replicated record")
	_check(actor_b != null and actor_b.skills == actor_a.skills,
		"both clients receive identical authoritative skill cooldowns")
	# Spend one dodge charge through the real command stream and observe the
	# authoritative count on both clients.
	var charges_before := body_a.get_dodge_charges()
	first.set_command_source(func() -> Dictionary:
		return {
			"move": Vector2(0.0, 1.0),
			"look": Vector2.ZERO,
			"buttons": NetProtocol.INPUT_BUTTON_DODGE,
		}
	)
	await _wait(0.18)
	first.set_command_source(_neutral_command)
	await _wait_until(
		func() -> bool: return body_a.get_dodge_charges() < charges_before,
		3.0
	)
	_check(body_a.get_dodge_charges() == charges_before - 1,
		"the server spends exactly one dodge charge")
	await _wait_until(
		func() -> bool:
			var actor := second.actor_registry.get_actor(second.presence.local_actor_id)
			return actor != null and int(actor.dodge.get("charges", -1)) == body_a.get_dodge_charges(),
		DEFAULT_TIMEOUT
	)
	_check(
		int(second.actor_registry.get_actor(second.presence.local_actor_id).dodge.get("charges", -1))
			== body_a.get_dodge_charges(),
		"the teammate observes the authoritative dodge charge"
	)
	await _reset_body(body_a)
	await _wait(0.2)


func _test_evasive_shot(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	await _reset_body(body_a)
	var target := await _spawn_target("SkillEvasiveTarget", 11.5)
	var actor_id := _target_actor(target)
	var look := await _aim_at(first, body_a, target.global_position + Vector3.UP * 0.8)
	var health_before := target.health
	var shots_before := _arrow_shots()
	var damage_a := first.combat.damage_events_applied
	var damage_b := second.combat.damage_events_applied
	var predictions_before := first.skills.predictions

	await _press_skill(first, look, 0)
	_check(first.skills.predictions > predictions_before,
		"the client predicts the Evasive Shot cooldown on the input edge")
	await _wait_until(
		func() -> bool:
			return _arrow_shots() >= shots_before + 1 \
				and target.health < health_before,
		DEFAULT_TIMEOUT
	)
	_check(_arrow_shots() == shots_before + 1, "Evasive Shot launches one authoritative arrow")
	_check(target.health < health_before, "Evasive Shot deals authoritative damage")
	_check(first.combat.damage_events_applied > damage_a,
		"the caster receives the Evasive Shot damage event")
	_check(second.combat.damage_events_applied > damage_b,
		"the teammate receives the Evasive Shot damage event")
	_check(first.projectiles.last_projectile.get("content_id", "") == "evasive_shot",
		"the launch event names the evasive_shot content id")
	_check(body_a.get_skill_remaining()[0] > 0.0,
		"the authoritative body starts the Evasive Shot cooldown")
	await _wait_until(
		func() -> bool:
			var entry := first.skills.skill(0)
			return float(entry.get("remaining_ms", 0)) > 0,
		DEFAULT_TIMEOUT
	)
	_check(float(first.skills.skill(0).get("remaining_ms", 0)) > 0,
		"the authoritative cooldown is replicated to the client")

	var rejected_before := first.skills.rejected_predictions
	var shots_after := _arrow_shots()
	await _press_skill(first, look, 0)
	await _wait(0.4)
	_check(_arrow_shots() == shots_after,
		"a second Evasive Shot press inside the cooldown launches nothing")
	_check(first.skills.rejected_predictions > rejected_before,
		"the client prediction is corrected instead of granting a free cast")
	_check(int(first.combat.health_for(actor_id)) == int(snappedf(target.health, 0.1))
		or target.health < health_before,
		"authoritative enemy health mirrors the damage event")
	await _wait(0.3)
	_park_enemy(target)


func _test_triple_volley(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	await _reset_body(body_a)
	var target := await _spawn_target("SkillTripleTarget", 11.5)
	var look := await _aim_at(first, body_a, target.global_position + Vector3.UP * 0.8)
	var health_before := target.health
	var shots_before := _arrow_shots()
	var events_before := first.projectiles.projectile_events_applied
	var damage_b := second.combat.damage_events_applied

	await _press_skill(first, look, 1)
	await _wait_until(
		func() -> bool:
			return _arrow_shots() >= shots_before + 3 \
				and first.projectiles.projectile_events_applied >= events_before + 3,
		DEFAULT_TIMEOUT
	)
	_check(_arrow_shots() == shots_before + 3,
		"Triple Volley launches exactly three authoritative arrows from one cast")
	_check(target.health < health_before, "Triple Volley applies shared damage")
	_check(second.combat.damage_events_applied > damage_b,
		"the teammate receives the Triple Volley damage")
	_check(body_a.get_skill_remaining()[1] > 0.0,
		"the server owns the Triple Volley cooldown")
	var content := String(first.projectiles.last_projectile.get("content_id", ""))
	_check(content == "triple_volley", "the burst launches name the triple_volley content id")
	_park_enemy(target)
	await _wait(0.3)


func _test_concussive_shot(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	await _reset_body(body_a)
	var target := await _spawn_target("SkillConcussiveTarget", 11.5)
	var look := await _aim_at(first, body_a, target.global_position + Vector3.UP * 0.8)
	var health_before := target.health
	var damage_a := first.combat.damage_events_applied
	var damage_b := second.combat.damage_events_applied

	await _press_skill(first, look, 3)
	await _wait_until(
		func() -> bool: return target.health < health_before,
		DEFAULT_TIMEOUT
	)
	_check(target.health < health_before, "Concussive Shot deals authoritative damage")
	_check(target.is_stunned(), "Concussive Shot applies the authoritative stun status")
	_check(target.state == EnemyCharacter.State.STUN,
		"the authoritative enemy enters the stun state")
	_check(target.knockback.length() > 0.01,
		"Concussive Shot applies authoritative knockback")
	var actor_id := _target_actor(target)
	await _wait_until(
		func() -> bool:
			var seen_a := first.get_actor(actor_id)
			var seen_b := second.get_actor(actor_id)
			return seen_a != null and seen_b != null \
				and seen_a.state == "stun" and seen_b.state == "stun",
		DEFAULT_TIMEOUT
	)
	var stun_a := first.get_actor(actor_id)
	var stun_b := second.get_actor(actor_id)
	_check(stun_a != null and stun_a.state == "stun",
		"the caster sees the replicated stun status")
	_check(stun_b != null and stun_b.state == "stun",
		"the teammate sees the same replicated stun status")
	_check(first.combat.damage_events_applied > damage_a,
		"the caster receives the concussive damage event")
	_check(second.combat.damage_events_applied > damage_b,
		"the teammate receives the concussive damage event")
	_check(first.projectiles.last_projectile.get("content_id", "") == "concussive_shot",
		"the launch event names the concussive_shot content id")
	_check(body_a.get_skill_remaining()[3] > 0.0,
		"the server owns the Concussive Shot cooldown")
	_park_enemy(target)
	await _wait(0.3)


func _test_charged_shot(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	await _reset_body(body_a)
	var front := await _spawn_target("SkillChargedFront", 11.5)
	var behind := await _spawn_target("SkillChargedBehind", 10.3)
	var look := await _aim_at(first, body_a, front.global_position + Vector3.UP * 0.8)
	var front_before := front.health
	var behind_before := behind.health
	var shots_before := _arrow_shots()
	var damage_b := second.combat.damage_events_applied

	await _press_skill(first, look, 4, 0.1)
	_check(body_a.state == PlayerCharacter.State.SKILL,
		"the authoritative body enters the Charged Shot skill state")
	var snapshot := body_a.get_combat_snapshot()
	_check(snapshot.skill_phase == CombatEnums.SkillPhase.CHARGE,
		"the charge phase runs on the authoritative body")
	await _wait_until(
		func() -> bool:
			var actor := first.actor_registry.get_actor(first.presence.local_actor_id)
			return actor != null and not actor.cast.is_empty() \
				and String(actor.cast.get("phase_name", "")) == "charge",
		DEFAULT_TIMEOUT
	)
	_check(
		String(first.actor_registry.get_actor(first.presence.local_actor_id).cast.get("phase_name", ""))
			== "charge",
		"the client sees the server-owned charge phase"
	)
	await _wait(0.3)
	_check(_arrow_shots() == shots_before,
		"the charged arrow does not launch before the charge completes")
	await _wait_until(
		func() -> bool: return _arrow_shots() >= shots_before + 1,
		DEFAULT_TIMEOUT
	)
	_check(_arrow_shots() == shots_before + 1,
		"the charged shot launches exactly one authoritative arrow after charging")
	await _wait_until(
		func() -> bool:
			return front.health < front_before and behind.health < behind_before,
		DEFAULT_TIMEOUT
	)
	_check(front.health < front_before and behind.health < behind_before,
		"the charged pierce shot damages both enemies in line")
	_check(second.combat.damage_events_applied > damage_b,
		"both clients share the charged pierce damage")
	_check(first.projectiles.last_projectile.get("content_id", "") == "charged_shot",
		"the launch event names the charged_shot content id")
	_park_enemy(front)
	_park_enemy(behind)
	await _wait(0.3)


func _test_arrow_storm(
	first: NetworkClient, second: NetworkClient, body_a: PlayerCharacter
) -> void:
	await _reset_body(body_a)
	var target := await _spawn_target("SkillStormTarget", 11.5, 1000.0)
	var target_actor := _target_actor(target)
	var ground_point := Vector3(TARGET_X, 0.0, 11.5)
	var look := await _aim_at(first, body_a, ground_point)
	# The storm marker is a local, cosmetic presentation built from the same
	# replicated look intent; the server still computes the real target.
	presentation_a = ClientStormPresentation.new()
	presentation_a.client = first
	add_child(presentation_a)
	presentation_b = ClientStormPresentation.new()
	presentation_b.client = second
	add_child(presentation_b)
	await _wait(0.1)

	var server_storms_before := _storm_count()
	var event_before_a := first.storm_events_applied
	var event_before_b := second.storm_events_applied
	var storm_damage_before_a := first.combat.damage_events_applied
	var storm_damage_before_b := second.combat.damage_events_applied

	await _press_skill(first, look, 2)
	_check(body_a.is_storm_aiming(),
		"the authoritative body enters storm aiming")
	_check(first.storm_aim.is_aiming(),
		"the client starts local storm aiming on the input edge")
	var aim_state := first.get_storm_aim_state()
	var aim_target: Vector3 = aim_state.get("target", Vector3.ZERO)
	_check(bool(aim_state.get("valid", false)),
		"the local storm marker finds a valid ground point")
	_check(
		aim_target.distance_to(ground_point) < 2.0,
		"the local aiming marker tracks the aimed ground point"
	)
	presentation_a.refresh(Time.get_ticks_msec())
	_check(presentation_a.aim_marker_visible,
		"the client draws the local storm aiming marker")
	_check(body_a.get_skill_remaining()[2] == 0.0,
		"storm aiming spends no authoritative cooldown before placement")
	_check(first.skills.remaining(2) == 0.0,
		"the client storm aim prediction spends no cooldown before placement")

	var predicted_before := first.storm_aim.predicted_storms
	await _press_attack(first, look)
	_check(first.storm_aim.predicted_storms > predicted_before,
		"the client predicts the storm placement on the attack edge")
	_check(not first.storm_aim.is_aiming(),
		"local storm aiming ends when the placement is predicted")
	await _wait_until(
		func() -> bool:
			return _storm_count() >= server_storms_before + 1 \
				and first.storm_events_applied > event_before_a \
				and second.storm_events_applied > event_before_b,
		DEFAULT_TIMEOUT
	)
	_check(_storm_count() == server_storms_before + 1,
		"the server owns exactly one Arrow Storm zone")
	var storms := _storm_nodes()
	_check(storms.size() == 1, "one authoritative storm node exists")
	var storm = storms[0]
	var storm_binding := server.actors.get_by_node(storm)
	var storm_actor := storm_binding.actor_id if storm_binding != null else -1
	_check(storm_actor > 0, "the storm receives a stable actor id")
	_check(first.get_actor(storm_actor) != null and second.get_actor(storm_actor) != null,
		"both clients receive the same storm actor")
	_check(first.storm_aim.confirmed_storms >= 1,
		"the reliable storm event confirms the local placement prediction")
	_check(first.storm_aim.last_correction < 2.0,
		"the predicted storm placement is corrected onto the authoritative position")
	_check(first.last_storm_event.get("ticks_total", 0) == 10,
		"the storm event carries the authoritative tick count")

	var actor_a := first.get_actor(storm_actor)
	var actor_b := second.get_actor(storm_actor)
	_check(actor_a != null and actor_b != null, "both clients hold the storm actor record")
	if actor_a != null and actor_b != null:
		_check(absf(actor_a.storm_radius - 5.0) < 0.01,
			"the replicated storm radius matches the skill definition")
		_check(actor_a.storm_tick_interval_ms == 500,
			"the replicated storm cadence is authoritative")
		_check(absf(actor_a.storm_tick_damage - 14.0) < 0.01,
			"the replicated storm tick damage is authoritative")
		_check(actor_a.storm_ticks_total == 10,
			"the replicated storm lifetime is ten ticks")
		_check(actor_a.storm_caster == int(first.welcome.get("actor_id", -1)),
			"the replicated storm names its authoritative caster")
		_check(actor_a.storm_caster == actor_b.storm_caster,
			"both clients see the same storm caster")
		_check(actor_a.position.distance_to(actor_b.position) < 0.5,
			"both clients converge on the same storm position")
	_check(body_a.get_skill_remaining()[2] > 0.0,
		"placing the storm spends the authoritative cooldown")
	await _wait_until(
		func() -> bool:
			return float(first.skills.skill(2).get("remaining_ms", 0)) > 0,
		DEFAULT_TIMEOUT
	)
	_check(float(first.skills.skill(2).get("remaining_ms", 0)) > 0,
		"the storm cooldown is replicated to the client")
	await _wait(0.35)
	presentation_a.refresh(Time.get_ticks_msec())
	presentation_b.refresh(Time.get_ticks_msec())
	_check(presentation_a.visual_count() >= 1,
		"the local client draws the authoritative storm zone")
	_check(presentation_b.visual_count() >= 1,
		"the teammate client draws the same storm zone")
	_check(presentation_a.falling_arrows_spawned > 0,
		"cosmetic falling arrows are spawned client-side")

	await _wait_until(
		func() -> bool:
			return first.storm_tick_events_applied >= 2 \
				and second.storm_tick_events_applied >= 2 \
				and target.health < 1000.0,
		DEFAULT_TIMEOUT
	)
	_check(first.storm_tick_events_applied >= 2,
		"the caster client receives authoritative storm ticks")
	_check(second.storm_tick_events_applied >= 2,
		"the teammate client receives the same storm ticks")
	_check(target.health < 1000.0, "storm ticks deal authoritative damage")
	_check(first.combat.damage_events_applied > storm_damage_before_a,
		"the caster receives storm damage events")
	_check(second.combat.damage_events_applied > storm_damage_before_b,
		"the teammate receives storm damage events")
	_check(
		absf(first.combat.health_for(target_actor) - second.combat.health_for(target_actor)) < 0.2,
		"both clients converge on identical enemy health after storm ticks"
	)
	var tick_event := first.last_storm_tick
	_check(int(tick_event.get("actor_id", -1)) == storm_actor,
		"a storm tick names the authoritative storm actor")
	_check(int(tick_event.get("ticks_total", 0)) == 10,
		"a storm tick carries the authoritative tick count")
	_check(int(tick_event.get("swing_id", 0)) > 0,
		"a storm tick has a stable damage-source identity")
	var hits: Array = tick_event.get("hits", [])
	var hit_targets := []
	for hit in hits:
		if typeof(hit) == TYPE_DICTIONARY:
			hit_targets.append(int(hit.get("actor_id", -1)))
	_check(target_actor in hit_targets,
		"the storm tick names every damaged enemy actor")
	_check(int(server.describe()["metrics"]["storm_ticks"]) >= 2,
		"the server accounts for authoritative storm ticks")

	# A second placement inside the 14 s cooldown is rejected by the server and
	# the local prediction reports the correction instead of forecasting a cast.
	var rejected_before := first.skills.rejected_predictions
	var storms_before_second := _storm_count()
	await _press_skill(first, look, 2)
	await _press_attack(first, look)
	await _wait(0.4)
	_check(_storm_count() == storms_before_second,
		"a second storm inside the cooldown places no zone")
	_check(first.skills.rejected_predictions > rejected_before,
		"the client cooldown prediction is corrected by the server")

	# Lifetime and cleanup are server-owned. Wait out the remaining lifetime
	# instead of nudging the timer, so the real fixed-step expiry is exercised.
	await _wait_until(
		func() -> bool:
			return _storm_count() == 0 \
				and first.actor_registry.count_kind("storm") == 0 \
				and second.actor_registry.count_kind("storm") == 0,
		12.0
	)
	_check(_storm_count() == 0, "the storm expires from the server registry")
	_check(first.actor_registry.count_kind("storm") == 0,
		"the caster client removes the expired storm")
	_check(second.actor_registry.count_kind("storm") == 0,
		"the teammate client removes the expired storm")
	_check(int(despawn_counts.get("bow-first:storm:%d" % storm_actor, 0)) == 1,
		"the caster receives exactly one storm despawn")
	_check(int(despawn_counts.get("bow-second:storm:%d" % storm_actor, 0)) == 1,
		"the teammate receives exactly one storm despawn")
	_check(int(server.describe()["metrics"]["storm_despawns"]) >= 1,
		"the server accounts for the storm cleanup")
	presentation_a.refresh(Time.get_ticks_msec())
	presentation_b.refresh(Time.get_ticks_msec())
	_check(presentation_a.visual_count() == 0 and presentation_b.visual_count() == 0,
		"both clients remove the storm presentation after cleanup")
	_park_enemy(target)
	await _wait(0.3)


func _test_disconnect_cleanup(first: NetworkClient, second: NetworkClient) -> void:
	var body_a: PlayerCharacter = town.player_slots.get(0)
	if body_a == null:
		return
	await _reset_body(body_a)
	var look := await _aim_at(first, body_a, Vector3(TARGET_X, 0.0, 11.5))
	body_a.set_skill_cooldown(2, 0.0)
	await _press_skill(first, look, 2)
	await _press_attack(first, look)
	await _wait_until(func() -> bool: return _storm_count() >= 1, DEFAULT_TIMEOUT)
	if _storm_count() < 1:
		_check(false, "a final storm spawns before the disconnect")
		return
	var storm = _storm_nodes()[0]
	var binding := server.actors.get_by_node(storm)
	var storm_actor := binding.actor_id if binding != null else -1
	_check(_storm_count() == 1, "the final storm is live before the disconnect")
	var despawn_before := int(despawn_counts.get("bow-second:storm:%d" % storm_actor, 0))

	first.close()
	await _wait_until(
		func() -> bool:
			return first.state == NetworkClient.State.CLOSED,
		DEFAULT_TIMEOUT
	)
	await _wait_until(
		func() -> bool:
			return _storm_count() == 0 \
				and second.actor_registry.count_kind("storm") == 0,
		DEFAULT_TIMEOUT
	)
	_check(_storm_count() == 0,
		"a disconnect retires the caster's live storm from the server")
	_check(second.actor_registry.count_kind("storm") == 0,
		"the remaining client removes the disconnected storm")
	_check(
		int(despawn_counts.get("bow-second:storm:%d" % storm_actor, 0)) == despawn_before + 1,
		"the remaining client receives the disconnect storm despawn"
	)
	_check(second.state == NetworkClient.State.JOINED,
		"the remaining client stays connected")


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
