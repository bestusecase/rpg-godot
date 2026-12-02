extends Node

## Authoritative bow projectile acceptance test (#84).
##
## Starts the real town simulation and GameServer, joins two real NetworkClients,
## and proves:
## - the server owns arrow travel, cover, the first enemy hit, damage, and death,
## - two clients receive the same stable arrow actor and one damage/death per hit,
## - a clear shot damages the first enemy and stops before the second,
## - cover blocks the arrow and the client's predicted hit is corrected,
## - per-weapon skill cooldowns are authoritative (a second press is ignored),
## - clients sample smooth tracers from spawn/velocity/authoritative snapshots,
## - hit, expiry, and disconnect all despawn the arrow and converge the registry,
## - a forged damage/hit command is rejected instead of trusted.
##
## Run: godot --headless --path . res://tests/projectile_smoke.tscn

const TownScript = preload("res://scripts/town.gd")
const ArrowScript = preload("res://scripts/arrow.gd")

const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0
const TEST_HEIGHT := 60.0
const ARROW_SPEED := 45.0

var town: LevelSimulation
var server: GameServer
var clients: Array[NetworkClient] = []
var failures: Array[String] = []
var despawn_counts: Dictionary = {}
var presentation: ClientProjectilePresentation


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("PROJECTILE SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("PROJECTILE SMOKE FAIL: ", failure)
		print("PROJECTILE SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	await _start_world()
	if server == null:
		return

	var first := await _connect_client("projectile-first", {"auto_input": true})
	var second := await _connect_client("projectile-second", {"auto_input": true})
	if first == null or second == null:
		return

	var body_a: PlayerCharacter = town.player_slots.get(0)
	var body_b: PlayerCharacter = town.player_slots.get(1)
	_check(body_a != null and body_b != null, "both clients own authoritative player bodies")
	if body_a == null or body_b == null:
		return
	await _isolate_bodies(body_a, body_b)
	await _equip_bow(first, body_a)

	_test_forged_outcome_rejected()

	var front := await _spawn_target("ProjectileFront", _lane_position(-6.0))
	var behind := await _spawn_target("ProjectileBehind", _lane_position(-8.0))
	await _test_first_hit_and_shared_damage(first, second, body_a, front, behind)
	await _test_cover_and_predicted_hit_correction(first, second, body_a, front)
	await _test_lethal_hit_single_events(first, second, body_a, front)
	await _test_skill_cooldown_authority(first, second, body_a)
	await _test_smooth_tracer_and_expiry(first, second, body_a)
	await _test_disconnect_cleanup(first, second, body_a)
	await _test_forged_input_disconnects()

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
	var actor_id := int(record.get("actor_id", -1))
	var key := "%s:%d" % [label, actor_id]
	despawn_counts[key] = int(despawn_counts.get(key, 0)) + 1


func _isolate_bodies(body_a: PlayerCharacter, body_b: PlayerCharacter) -> void:
	for body in [body_a, body_b]:
		body.set_physics_process(true)
		body.gravity = 0.0
		body.velocity = Vector3.ZERO
		body.global_position = Vector3(0.0, TEST_HEIGHT, 0.0)
	body_b.global_position = Vector3(30.0, TEST_HEIGHT, 0.0)
	# The body may still carry the previous tick's ground velocity after a
	# teleport. Let one floor query run, then clear it so the floating fixture
	# stays level for the rest of the scenario.
	await get_tree().physics_frame
	await get_tree().physics_frame
	body_a.global_position = Vector3(0.0, TEST_HEIGHT, 0.0)
	body_b.global_position = Vector3(30.0, TEST_HEIGHT, 0.0)
	body_a.velocity = Vector3.ZERO
	body_b.velocity = Vector3.ZERO


func _lane_position(z: float) -> Vector3:
	return Vector3(0.0, TEST_HEIGHT, z)


func _neutral_command() -> Dictionary:
	return {"move": Vector2.ZERO, "look": Vector2.ZERO, "buttons": 0}


func _equip_bow(client: NetworkClient, body: PlayerCharacter) -> void:
	# Online equipment commands are deliberately deferred, so the test arms the
	# authoritative body through the public local equipment contract. The
	# replicated actor record then carries the bow ID to the clients.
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
	_check(String(body.get_active_weapon_id()) == "bow", "the bow is equipped on the server body")
	_check(_local_weapon_id(client) == "bow", "the client sees the authoritative bow weapon")


func _local_weapon_id(client: NetworkClient) -> String:
	var actor := client.actor_registry.get_actor(client.presence.local_actor_id)
	return String(actor.weapon_id) if actor != null else ""


func _spawn_target(node_name: String, position: Vector3) -> EnemyCharacter:
	var enemy := town.spawn_enemy(node_name, position, "grunt")
	enemy.set_physics_process(false)
	enemy.set_post(position)
	await _wait_until(
		func() -> bool: return server.actors.get_by_node(enemy) != null,
		DEFAULT_TIMEOUT
	)
	return enemy


func _actor_id_for(node: Node) -> int:
	var binding := server.actors.get_by_node(node)
	return binding.actor_id if binding != null else -1


## Releases the attack bit, waits for the current swing to finish, then presses
## once through the real client command stream so the server sees a true edge.
func _fire_once(client: NetworkClient, body: PlayerCharacter) -> void:
	client.set_command_source(_neutral_command)
	await _wait(0.2)
	await _wait_until(func() -> bool: return not body.is_attacking(), 3.0)
	client.set_command_source(func() -> Dictionary:
		return {
			"move": Vector2.ZERO,
			"look": Vector2.ZERO,
			"buttons": NetProtocol.INPUT_BUTTON_ATTACK,
		}
	)
	await _wait_until(func() -> bool: return body.is_attacking(), 2.0)
	await _wait(0.06)
	client.set_command_source(_neutral_command)


func _press_skill(client: NetworkClient, slot: int) -> void:
	var bit := NetProtocol.INPUT_BUTTON_SKILL_1 << (slot - 1)
	client.set_command_source(func() -> Dictionary:
		return {"move": Vector2.ZERO, "look": Vector2.ZERO, "buttons": bit}
	)
	await _wait(0.14)
	client.set_command_source(_neutral_command)
	await _wait(0.12)


## The first target takes the hit and the arrow dies there; the second enemy
## standing directly behind is never touched. Both clients see one damage event
## and the same stable arrow actor.
func _test_first_hit_and_shared_damage(
	first: NetworkClient,
	second: NetworkClient,
	body_a: PlayerCharacter,
	front: EnemyCharacter,
	behind: EnemyCharacter
) -> void:
	var front_actor := _actor_id_for(front)
	await _wait_until(
		func() -> bool:
			return first.get_actor(front_actor) != null \
				and second.get_actor(front_actor) != null,
		DEFAULT_TIMEOUT
	)
	var front_health := front.health
	var damage_before_first := first.combat.damage_events_applied
	var damage_before_second := second.combat.damage_events_applied
	var predicted_before := first.projectiles.predicted_hits
	var confirmed_before := first.projectiles.confirmed_hits

	await _fire_once(first, body_a)
	await _wait_until(
		func() -> bool:
			return first.combat.damage_events_applied > damage_before_first \
				and second.combat.damage_events_applied > damage_before_second,
		DEFAULT_TIMEOUT
	)
	var arrow_actor := int(first.projectiles.last_projectile.get("actor_id", -1))
	_check(arrow_actor > 0, "the server assigns the arrow a stable actor id")
	_check(
		int(second.projectiles.last_projectile.get("actor_id", -1)) == arrow_actor,
		"both clients receive the same projectile launch actor id"
	)
	_check(
		String(first.projectiles.last_projectile.get("content_id", "")) == "bow",
		"the projectile event carries the bow content id"
	)
	_check(
		int(first.projectiles.last_projectile.get("attacker", -1)) > 0,
		"the projectile event names the authoritative shooter"
	)
	_check(
		front.health < front_health,
		"the first enemy takes authoritative arrow damage"
	)
	_check(behind.health == behind.max_health, "the arrow stops at the first enemy")
	_check(
		first.combat.damage_events_applied == damage_before_first + 1,
		"the attacker receives exactly one damage event"
	)
	_check(
		second.combat.damage_events_applied == damage_before_second + 1,
		"the teammate receives exactly one damage event for the same hit"
	)
	_check(
		first.combat.health_for(front_actor) == second.combat.health_for(front_actor),
		"both clients converge on identical enemy health"
	)
	_check(
		first.projectiles.confirmed_shots >= 1,
		"the authoritative launch confirms the local predicted shot"
	)
	_check(
		first.projectiles.last_correction < 2.0,
		"the predicted launch is corrected onto the authoritative spawn"
	)
	_check(
		first.projectiles.predicted_hits > predicted_before,
		"the local client predicted a reticle hit from the input edge"
	)
	_check(
		first.projectiles.confirmed_hits > confirmed_before,
		"the server damage result confirms the predicted hit"
	)
	_check(
		String(first.projectiles.last_hit_feedback.get("state", "")) == "confirmed",
		"predicted hit feedback is reconciled as confirmed"
	)

	await _wait_until(
		func() -> bool:
			return server.actors.count_kind("arrow") == 0 \
				and first.actor_registry.count_kind("arrow") == 0 \
				and second.actor_registry.count_kind("arrow") == 0,
		DEFAULT_TIMEOUT
	)
	_check(server.actors.count_kind("arrow") == 0, "the hit arrow is removed from the server registry")
	_check(
		int(despawn_counts.get("projectile-first:%d" % arrow_actor, 0)) == 1,
		"the attacker client receives one arrow despawn after the hit"
	)
	_check(
		int(despawn_counts.get("projectile-second:%d" % arrow_actor, 0)) == 1,
		"the teammate client receives the same arrow despawn"
	)


## Cover between the shooter and the enemy stops the authoritative arrow. The
## client still predicts a hit (it cannot see cover) and the server despawn must
## correct that feedback to "no damage".
func _test_cover_and_predicted_hit_correction(
	first: NetworkClient,
	second: NetworkClient,
	body_a: PlayerCharacter,
	front: EnemyCharacter
) -> void:
	var front_actor := _actor_id_for(front)
	var wall := _add_wall(Vector3(0.0, TEST_HEIGHT + 1.0, -3.0), Vector3(3.0, 4.0, 0.6))
	await _wait(0.15)
	var health_before := front.health
	var damage_before_first := first.combat.damage_events_applied
	var damage_before_second := second.combat.damage_events_applied
	var predicted_before := first.projectiles.predicted_hits
	var rejected_before := first.projectiles.rejected_hits

	await _fire_once(first, body_a)
	await _wait(0.6)
	_check(
		front.health == health_before,
		"world cover blocks the authoritative arrow"
	)
	_check(
		first.combat.damage_events_applied == damage_before_first,
		"a blocked arrow produces no attacker damage event"
	)
	_check(
		second.combat.damage_events_applied == damage_before_second,
		"no client applies damage for the blocked arrow"
	)
	_check(
		first.projectiles.predicted_hits > predicted_before,
		"the client still predicts a hit through cover"
	)
	_check(
		first.projectiles.rejected_hits > rejected_before,
		"the authoritative despawn corrects the predicted hit"
	)
	_check(
		String(first.projectiles.last_hit_feedback.get("state", "")) == "corrected",
		"the corrected feedback reason is exposed to presentation"
	)
	_check(
		String(first.projectiles.last_hit_feedback.get("reason", "")) == "despawn_without_damage",
		"the correction names the missing server damage"
	)
	await _wait_until(
		func() -> bool: return server.actors.count_kind("arrow") == 0,
		DEFAULT_TIMEOUT
	)

	# Removing the wall lets the next shot resolve and confirms the prediction.
	wall.queue_free()
	await _wait(0.2)
	var confirmed_before := first.projectiles.confirmed_hits
	await _fire_once(first, body_a)
	await _wait_until(
		func() -> bool: return front.health < health_before,
		DEFAULT_TIMEOUT
	)
	_check(front.health < health_before, "the same shot lands once cover is gone")
	_check(
		first.projectiles.confirmed_hits > confirmed_before,
		"the clear-shot prediction reconciles as confirmed"
	)


## A lethal arrow must produce one damage and one death event on each client.
func _test_lethal_hit_single_events(
	first: NetworkClient,
	second: NetworkClient,
	body_a: PlayerCharacter,
	front: EnemyCharacter
) -> void:
	var front_actor := _actor_id_for(front)
	front.health = 5.0
	var damage_before_first := first.combat.damage_events_applied
	var damage_before_second := second.combat.damage_events_applied
	var death_before_first := first.combat.death_events_applied
	var death_before_second := second.combat.death_events_applied

	await _fire_once(first, body_a)
	await _wait_until(
		func() -> bool:
			return first.combat.death_events_applied > death_before_first \
				and second.combat.death_events_applied > death_before_second,
		DEFAULT_TIMEOUT
	)
	_check(
		first.combat.damage_events_applied == damage_before_first + 1,
		"the lethal arrow produces exactly one damage event for the attacker"
	)
	_check(
		second.combat.damage_events_applied == damage_before_second + 1,
		"the lethal arrow produces exactly one damage event for the teammate"
	)
	_check(
		first.combat.death_events_applied == death_before_first + 1,
		"the kill produces exactly one death event for the attacker"
	)
	_check(
		second.combat.death_events_applied == death_before_second + 1,
		"the kill produces exactly one death event for the teammate"
	)
	_check(front.health == 0.0 and not front.is_alive(), "the authoritative enemy is dead")
	_check(
		int(first.combat.last_death.get("target", -1)) == front_actor,
		"the death event names the killed enemy actor"
	)
	_check(
		first.combat.last_death.get("death_id", -1) == second.combat.last_death.get("death_id", -2),
		"both clients apply the same authoritative death id"
	)


## Skill cooldowns live on the authoritative body. A second client press inside
## the Evasive Shot cooldown cannot launch another arrow.
func _test_skill_cooldown_authority(
	first: NetworkClient,
	second: NetworkClient,
	body_a: PlayerCharacter
) -> void:
	first.set_command_source(_neutral_command)
	await _wait_until(func() -> bool: return not body_a.is_attacking(), 3.0)
	await _wait_until(
		func() -> bool:
			return body_a.state == PlayerCharacter.State.NORMAL \
				and server.actors.count_kind("arrow") == 0,
		5.0
	)
	var shots_before := int(server.describe()["metrics"]["projectile_shots"])
	var client_events_before := first.projectiles.projectile_events_applied
	await _press_skill(first, 1)
	await _wait_until(
		func() -> bool:
			return int(server.describe()["metrics"]["projectile_shots"]) > shots_before,
		DEFAULT_TIMEOUT
	)
	var shots_after := int(server.describe()["metrics"]["projectile_shots"])
	_check(shots_after == shots_before + 1, "the first skill press launches one arrow")
	_check(
		first.projectiles.projectile_events_applied > client_events_before,
		"the client receives the skill arrow launch event"
	)
	_check(
		body_a.get_skill_remaining()[0] > 0.0,
		"the authoritative body starts the skill cooldown"
	)
	await _wait(0.4)
	await _press_skill(first, 1)
	await _wait(0.4)
	_check(
		int(server.describe()["metrics"]["projectile_shots"]) == shots_after,
		"a second press inside the cooldown cannot launch another arrow"
	)
	_check(
		body_a.get_skill_remaining()[0] > 0.0,
		"the skill remains on cooldown in the authoritative body"
	)


## A server arrow crossing open air must render a continuous tracer on both
## clients, then expire cleanly from the registry and every client.
func _test_smooth_tracer_and_expiry(
	first: NetworkClient,
	second: NetworkClient,
	body_a: PlayerCharacter
) -> void:
	await _wait_until(
		func() -> bool: return server.actors.count_kind("arrow") == 0,
		6.0
	)
	var arrow: ArrowProjectile = ArrowScript.new()
	arrow.content_id = &"bow"
	arrow.direction = Vector3.RIGHT
	arrow.speed = ARROW_SPEED
	arrow.damage = 0.0
	arrow.lifetime = 0.8
	arrow.attacker = body_a
	town.add_child(arrow)
	arrow.global_position = Vector3(0.0, TEST_HEIGHT, 0.0)
	await _wait_until(
		func() -> bool: return server.actors.get_by_node(arrow) != null,
		DEFAULT_TIMEOUT
	)
	var arrow_actor := _actor_id_for(arrow)
	_check(arrow_actor > 0, "an in-flight server arrow has a stable actor id")
	await _wait_until(
		func() -> bool:
			return first.get_actor(arrow_actor) != null \
				and second.get_actor(arrow_actor) != null,
		DEFAULT_TIMEOUT
	)
	_check(
		first.get_actor(arrow_actor) != null and second.get_actor(arrow_actor) != null,
		"both clients see the in-flight arrow actor"
	)

	var tracer_state := second.get_projectile_tracer(arrow_actor)
	_check(
		not tracer_state.is_empty() and bool(tracer_state.get("authoritative", false)),
		"the client tracer state samples the authoritative arrow actor"
	)

	presentation = ClientProjectilePresentation.new()
	presentation.client = second
	add_child(presentation)
	await _wait(0.1)
	_check(presentation.visual_count() >= 1, "the client presentation draws a tracer per arrow")
	_check(
		presentation.get_visual(arrow_actor) != null,
		"the tracer node is keyed by the stable arrow actor id"
	)

	var last_first := Vector3.ZERO
	var last_second := Vector3.ZERO
	var last_ms := -1
	var travelled := 0.0
	var max_step := 0.0
	var samples := 0
	while is_instance_valid(arrow) and samples < 40:
		var now := Time.get_ticks_msec()
		var first_position := first.projectiles.sample_position(arrow_actor, now)
		var second_position := second.projectiles.sample_position(arrow_actor, now)
		if last_ms >= 0:
			var dt := maxf(float(now - last_ms) / 1000.0, 0.001)
			var step := first_position.distance_to(last_first)
			max_step = maxf(max_step, step)
			travelled += step
			_check(
				step <= ARROW_SPEED * dt * 1.6 + 0.05,
				"the tracer advances smoothly between frames (step %.3f)" % step
			)
		_check(
			first_position.distance_to(second_position) < 2.0,
			"both clients sample the same tracer position"
		)
		last_first = first_position
		last_second = second_position
		last_ms = now
		samples += 1
		await get_tree().physics_frame
	if presentation != null and is_instance_valid(presentation):
		presentation.queue_free()
		presentation = null
	_check(samples > 5, "the tracer was sampled over several frames")
	_check(travelled > 1.0, "the tracer actually advances along the arrow path")
	_check(max_step < 5.0, "no tracer frame jumps across the whole arrow path")

	await _wait_until(
		func() -> bool: return not server.actors.has_actor(arrow_actor),
		DEFAULT_TIMEOUT
	)
	_check(
		not is_instance_valid(arrow),
		"an expired arrow frees its server node"
	)
	_check(
		not server.actors.has_actor(arrow_actor),
		"an expired arrow leaves the server registry"
	)
	await _wait_until(
		func() -> bool:
			return first.get_actor(arrow_actor) == null \
				and second.get_actor(arrow_actor) == null,
		DEFAULT_TIMEOUT
	)
	_check(
		first.get_actor(arrow_actor) == null and second.get_actor(arrow_actor) == null,
		"every client removes the expired arrow actor"
	)
	_check(
		int(despawn_counts.get("projectile-second:%d" % arrow_actor, 0)) == 1,
		"clients receive the expiry despawn event"
	)


## Disconnecting a shooter retires its in-flight arrows immediately; no ghost
## actor lingers on the server or the remaining client.
func _test_disconnect_cleanup(
	first: NetworkClient,
	second: NetworkClient,
	body_a: PlayerCharacter
) -> void:
	await _wait_until(
		func() -> bool: return server.actors.count_kind("arrow") == 0,
		6.0
	)
	var arrow: ArrowProjectile = ArrowScript.new()
	arrow.content_id = &"bow"
	arrow.direction = Vector3.BACK
	arrow.speed = ARROW_SPEED
	arrow.damage = 0.0
	arrow.lifetime = 5.0
	arrow.attacker = body_a
	arrow.owner_connection_id = int(first.welcome.get("connection", -1))
	town.add_child(arrow)
	arrow.global_position = Vector3(0.0, TEST_HEIGHT, 0.0)
	await _wait_until(
		func() -> bool: return server.actors.get_by_node(arrow) != null,
		DEFAULT_TIMEOUT
	)
	var arrow_actor := _actor_id_for(arrow)
	await _wait_until(
		func() -> bool: return second.get_actor(arrow_actor) != null,
		DEFAULT_TIMEOUT
	)
	_check(arrow_actor > 0, "the disconnect test arrow has a stable actor id")
	_check(second.get_actor(arrow_actor) != null, "the teammate sees the arrow before the disconnect")

	var arrow_instance_id := arrow.get_instance_id()
	first.close()
	await _wait_until(
		func() -> bool: return first.state == NetworkClient.State.CLOSED,
		DEFAULT_TIMEOUT
	)
	await _wait_until(
		func() -> bool:
			return not is_instance_id_valid(arrow_instance_id) \
				and server.actors.count_kind("arrow") == 0,
		DEFAULT_TIMEOUT
	)
	_check(not is_instance_valid(arrow), "a disconnect frees the ex-owner's live arrow")
	_check(
		not server.actors.has_actor(arrow_actor),
		"a disconnect retires the arrow from the server registry"
	)
	_check(
		not is_instance_valid(body_a),
		"the disconnected player body leaves the world"
	)
	_check(
		server.actors.find_player_slot(0) == null,
		"the disconnected player actor is not left behind"
	)
	await _wait_until(
		func() -> bool: return second.get_actor(arrow_actor) == null,
		DEFAULT_TIMEOUT
	)
	_check(
		second.get_actor(arrow_actor) == null,
		"the remaining client removes the disconnected arrow"
	)
	_check(
		int(despawn_counts.get("projectile-second:%d" % arrow_actor, 0)) == 1,
		"the remaining client receives the disconnect despawn"
	)
	_check(
		second.state == NetworkClient.State.JOINED,
		"the remaining client stays connected"
	)


func _test_forged_outcome_rejected() -> void:
	var forged := NetProtocol.input_command(1, 0, Vector2.ZERO, Vector2.ZERO, 0)
	forged["damage"] = 999.0
	_check(
		NetProtocol.validate_input_command(forged, 0, 0) == "untrusted_outcome",
		"an input command carrying a damage value is rejected"
	)
	var forged_hit := NetProtocol.input_command(2, 0, Vector2.ZERO, Vector2.ZERO, 0)
	forged_hit["hit_id"] = 7
	_check(
		NetProtocol.validate_input_command(forged_hit, 1, 0) == "untrusted_outcome",
		"an input command carrying a final hit id is rejected"
	)


## End-to-end: a real client that sends a forged damage field is disconnected
## with the stable rejection code instead of the value being trusted.
func _test_forged_input_disconnects() -> void:
	var forger := await _connect_client("projectile-forger", {"auto_input": false})
	if forger == null:
		return
	var command := NetProtocol.input_command(1, 0, Vector2.ZERO, Vector2.ZERO, 0)
	command["damage"] = 500.0
	var error := forger.send_raw_text(NetProtocol.encode(NetProtocol.input_message([command])))
	_check(error == OK, "the forged input message is sent to the real server")
	await _wait_until(
		func() -> bool:
			return forger.rejection_code == "untrusted_outcome" \
				or forger.state == NetworkClient.State.CLOSED,
		DEFAULT_TIMEOUT
	)
	_check(
		forger.rejection_code == "untrusted_outcome",
		"the server rejects a client-supplied damage outcome"
	)


func _add_wall(position: Vector3, size: Vector3) -> StaticBody3D:
	var wall := StaticBody3D.new()
	wall.name = "ProjectileCoverWall"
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
