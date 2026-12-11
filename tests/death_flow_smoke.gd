extends Node

## Temporary death and waypoint-respawn acceptance test (#233).
##
## Starts the real town simulation, GameServer, and MemoryCharacterStore, then
## drives two authenticated clients to prove:
## - combat death keeps the living character, its roster slot, and its lease,
## - only the dying client receives the respawnable death event with the
##   server-owned waypoint list,
## - an unknown waypoint and a respawn while alive are refused,
## - respawning at the town waypoint restores full health and placement,
## - the surviving player and the town keep running throughout,
## - a second death works and no archive path is involved.
##
## Run: godot --headless --path . res://tests/death_flow_smoke.tscn

const TownScript = preload("res://scripts/town.gd")

const ACCOUNT_A := 1
const AYLA := 101
const ACCOUNT_B := 2
const BRAN := 201

const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0
const ARMED_COOLDOWN_S := 6.0

var store: MemoryCharacterStore
var town: LevelSimulation
var server: GameServer
var clients: Array[NetworkClient] = []
var failures: Array[String] = []

var _death_events: Dictionary = {}
var _respawn_events: Dictionary = {}
var _spawn_events: Dictionary = {}
var _despawn_events: Dictionary = {}

var first: NetworkClient
var second: NetworkClient

var _armed_skill_slot := -1
var _death_msec := 0


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("DEATH FLOW SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("DEATH FLOW SMOKE FAIL: ", failure)
		print("DEATH FLOW SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	store = MemoryCharacterStore.new()
	store.name = "CharacterStore"
	add_child(store)
	_seed_roster()
	await _start_world()
	if server == null:
		return

	first = await _connect_client("death-first", ACCOUNT_A, AYLA)
	second = await _connect_client("death-second", ACCOUNT_B, BRAN)
	if first == null or second == null:
		await _shutdown()
		return

	var body_a := _body_for(first)
	var body_b := _body_for(second)
	_check(body_a != null and body_b != null, "both authenticated clients own authoritative bodies")
	if body_a == null or body_b == null:
		await _shutdown()
		return

	_arm_pre_death_state(body_a)
	var old_actor := int(first.welcome.get("actor_id", -1))
	var teammate_actor := int(second.welcome.get("actor_id", -1))
	var max_health := body_a.max_health

	await _test_temporary_death(first, second, body_a, body_b, old_actor, teammate_actor)
	await _test_unknown_waypoint_is_refused(first)
	await _test_waypoint_respawn(first, max_health)
	await _test_respawn_while_alive_is_refused(second)
	await _test_second_death_and_default_waypoint(first)

	await _shutdown()


func _seed_roster() -> void:
	store.seed_character(ACCOUNT_A, AYLA, "Ayla", "#aabbcc", {
		"health": 80.0,
		"position": [44.0, 0.05, 11.0],
		"equipped_weapon_id": "greatsword",
		"deaths": 2,
		"played_seconds": 30.0,
	})
	store.seed_character(ACCOUNT_B, BRAN, "Bran", "#112233", {
		"health": 100.0,
		"position": [48.0, 0.05, 6.0],
		"equipped_weapon_id": "greatsword",
		"deaths": 0,
		"played_seconds": 10.0,
	})
	store.select_character(ACCOUNT_A, AYLA)
	store.select_character(ACCOUNT_B, BRAN)


func _start_world() -> void:
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	# Park the authored town enemies: this scenario owns the two players and
	# must not be disturbed by wandering melee while it proves the death flow.
	for enemy in town.enemies:
		enemy.set_physics_process(false)
		enemy.global_position = Vector3(-200.0, 0.0, -200.0)
	server = GameServer.new()
	server.simulation = town
	server.character_store = store
	# This scenario proves death, not the reconnect grace. Shorten it so a
	# death-screen disconnect releases its admission slot promptly.
	server.reconnect_grace_ms = 250
	add_child(server)
	var error := server.start({
		"bind": "127.0.0.1",
		"port": 0,
		"handshake_timeout": 2.0,
		"server_id": "death-flow-smoke",
	})
	_check(error == OK, "real GameServer starts with the character store (%s)" % error_string(error))
	await _wait(0.1)


func _test_temporary_death(
	first_client: NetworkClient,
	second_client: NetworkClient,
	body_a: PlayerCharacter,
	body_b: PlayerCharacter,
	old_actor: int,
	teammate_actor: int
) -> void:
	var snapshots_before := second_client.latest_snapshot_seq
	var snapshots_a_before := first_client.latest_snapshot_seq
	var ticks_before := town.simulation_ticks
	var b_position_before := body_b.global_position

	body_a.take_damage(body_a.max_health + 1.0, body_a.global_position, "combat")
	_death_msec = Time.get_ticks_msec()
	await _wait_until(
		func() -> bool: return int(first_client.death_events_applied) == 1,
		DEFAULT_TIMEOUT
	)
	await _wait(0.3)

	_check(first_client.death_events_applied == 1, "the dying client receives exactly one death event")
	_check(int(first_client.death_event.get("death_id", 0)) > 0, "the death event carries the server death id")
	_check(
		String(first_client.death_event.get("cause", "")) == "combat",
		"the death event reports the combat cause"
	)
	_check(
		bool(first_client.death_event.get("can_respawn", false)),
		"the death event offers a respawn"
	)
	_check(first_client.awaiting_respawn, "the dying client enters a respawn wait")
	_check(second_client.death_events_applied == 0, "no other client receives the death event")

	var waypoints: Array = first_client.death_event.get("waypoints", [])
	_check(waypoints.size() == 1, "the server advertises exactly one waypoint")
	if waypoints.size() == 1:
		var waypoint: Dictionary = waypoints[0]
		_check(String(waypoint.get("id", "")) == "town_spawn", "the waypoint carries its stable ID")
		_check(String(waypoint.get("name", "")) == "Town Spawn", "the waypoint carries its display name")
		var raw: Variant = waypoint.get("position", [])
		_check(
			typeof(raw) == TYPE_ARRAY and (raw as Array).size() == 3,
			"the waypoint carries a world position"
		)

	# The character, roster slot, and lease all survive.
	_check(not store.get_character(AYLA).is_empty(), "death keeps the living character in the roster")
	_check(store.is_online(ACCOUNT_A), "death keeps the character's online lease")
	_check(server.get_player_count() == 2, "death keeps the dying connection admitted")
	var saved: Dictionary = store.get_character(AYLA).get("state", {})
	_check(float(saved.get("health", 0.0)) > 0.0, "the saved state never records a dead body")

	# Every client removes the actor; only the dying client gets a death event.
	_check(
		not second_client.actor_registry.has_actor(old_actor),
		"other clients lose the dead player's actor"
	)
	_check(
		not first_client.actor_registry.has_actor(old_actor),
		"the dying client also loses its own actor"
	)
	_check(
		server.actors.get_binding(old_actor) == null,
		"the authoritative registry removed the dead actor"
	)
	_check(
		_event_count(_despawn_events, second_client, old_actor) == 1,
		"other clients receive exactly one despawn for the dead player"
	)

	# The town and the surviving client keep simulating.
	await _wait_until(
		func() -> bool:
			return (
				second_client.latest_snapshot_seq > snapshots_before
				and first_client.latest_snapshot_seq > snapshots_a_before
				and town.simulation_ticks > ticks_before
			),
		DEFAULT_TIMEOUT
	)
	_check(
		second_client.latest_snapshot_seq > snapshots_before,
		"the surviving client keeps receiving snapshots while one player is dead"
	)
	_check(
		first_client.latest_snapshot_seq > snapshots_a_before,
		"the dying client keeps receiving the live town while on the death screen"
	)
	_check(town.simulation_ticks > ticks_before, "the authoritative simulation keeps ticking")
	_check(not get_tree().paused, "a player death never pauses the shared scene tree")
	_check(body_b.is_alive(), "the surviving player stays alive")
	_check(
		second_client.actor_registry.has_actor(teammate_actor),
		"the surviving player's actor remains replicated"
	)

	# The survivor keeps moving, not just receiving idle state.
	second_client.auto_input = true
	second_client.set_command_source(func() -> Dictionary:
		return {"move": Vector2(0.0, 1.0), "look": Vector2.ZERO, "buttons": 0}
	)
	await _wait(0.5)
	second_client.set_command_source(Callable())
	var moved := body_b.global_position.distance_to(b_position_before)
	_check(moved > 0.2, "the surviving player's authoritative body keeps moving (%.2f m)" % moved)
	_check(town.enemies_alive == 15, "the town roster is not reset by a player death")


## Gives the first body a state that differs from its last durable save: a
## different weapon and helmet, a running skill cooldown, and a spent dodge. A
## respawn that restored the saved baseline (or froze the dead body) would show.
func _arm_pre_death_state(body: PlayerCharacter) -> void:
	_check(body.equip_item("bow").ok, "the first body equips the bow before dying")
	_check(body.equip_item("iron_helm").ok, "the first body equips the iron helm before dying")
	var weapon: WeaponDef = body.weapons[body.active_weapon_index]
	_armed_skill_slot = 0
	var skill_id := String(weapon.skills.skills[_armed_skill_slot].id)
	var now_ms := server.clock.now_ms()
	body._moveset.apply_skill_deadlines(
		{skill_id: now_ms + int(ARMED_COOLDOWN_S * 1000.0)}, now_ms
	)
	body._moveset.restore_dodge_state(0, 0.0, 0.0)


## The respawned body must carry the pre-death loadout and the cooldowns and
## dodge recharge must have advanced by the time spent dead.
func _check_pre_death_state_survived(body: PlayerCharacter) -> void:
	var dead_s := float(Time.get_ticks_msec() - _death_msec) / 1000.0
	_check(body.get_active_weapon_id() == &"bow", "the pre-death weapon survives the respawn")
	_check(
		body.get_equipment().get_equipped_id(EquipmentDef.Slot.HELMET) == "iron_helm",
		"the pre-death cosmetics survive the respawn"
	)
	var remaining := float(body.get_skill_remaining()[_armed_skill_slot])
	_check(
		remaining > 0.0 and remaining <= ARMED_COOLDOWN_S - dead_s * 0.8,
		"the skill cooldown advanced during the dead time (%.2fs left after %.2fs dead)"
		% [remaining, dead_s]
	)
	_check(
		remaining >= ARMED_COOLDOWN_S - dead_s - 0.6,
		"the cooldown is not skipped past the dead time (%.2fs left)" % remaining
	)
	_check(
		body.get_dodge_charges() > 0 or body.get_dodge_recharge_ratio() > 0.15,
		"the dodge recharge advanced during the dead time (%.2f)" % body.get_dodge_recharge_ratio()
	)


func _test_unknown_waypoint_is_refused(client: NetworkClient) -> void:
	var before: int = _respawn_events[client.get_instance_id()].size()
	_check(client.request_respawn("not_a_waypoint") == OK, "the dead client can ask for a waypoint")
	await _wait_until(
		func() -> bool: return _respawn_events[client.get_instance_id()].size() > before,
		DEFAULT_TIMEOUT
	)
	var replies: Array = _respawn_events[client.get_instance_id()]
	if replies.size() <= before:
		_check(false, "the server answers an unknown waypoint")
		return
	var reply: Dictionary = replies[before]
	_check(not bool(reply.get("ok", true)), "an unknown waypoint is refused")
	_check(
		String(reply.get("code", "")) == "unknown_waypoint",
		"the refusal carries the unknown_waypoint code"
	)
	_check(client.awaiting_respawn, "a refused waypoint keeps the death screen open")
	_check(_body_for(client) == null, "a refused waypoint does not recreate the body")


func _test_waypoint_respawn(client: NetworkClient, max_health: float) -> void:
	var before: int = _respawn_events[client.get_instance_id()].size()
	_check(client.request_respawn("town_spawn") == OK, "the dead client asks for the town waypoint")
	await _wait_until(
		func() -> bool: return _respawn_events[client.get_instance_id()].size() > before,
		DEFAULT_TIMEOUT
	)
	var replies: Array = _respawn_events[client.get_instance_id()]
	if replies.size() <= before:
		_check(false, "the server answers the waypoint respawn")
		return
	var reply: Dictionary = replies[before]
	_check(bool(reply.get("ok", false)), "the waypoint respawn succeeds")
	_check(not client.awaiting_respawn, "a successful respawn clears the death wait")

	var body := _body_for(client)
	_check(body != null, "a successful respawn recreates the authoritative body")
	if body == null:
		return
	var expected := TownPosts.position("player_east_gate")
	_check(
		body.global_position.distance_to(expected) < 0.5,
		"the body returns at the content waypoint"
	)
	_check(is_equal_approx(body.health, max_health), "the body returns at full health")
	_check(body.invulnerable, "the body has brief spawn protection")
	_check(
		int(client.welcome.get("actor_id", -1)) > 0,
		"the respawn issues a stable actor identity"
	)
	_check(
		client.actor_registry.has_actor(int(client.welcome.get("actor_id", -1))),
		"the client rebuilds the respawned actor"
	)

	# The server persists full health at the chosen waypoint immediately.
	await _wait_until(
		func() -> bool: return _saved_health_is(max_health),
		DEFAULT_TIMEOUT
	)
	var state: Dictionary = store.get_character(AYLA).get("state", {})
	var position: Array = state.get("position", [])
	_check(
		position.size() == 3
		and Vector3(float(position[0]), float(position[1]), float(position[2])).distance_to(expected) < 0.5,
		"the saved state records the waypoint position"
	)
	_check(int(state.get("deaths", 0)) >= 3, "the lifetime death count increments")
	_check(
		float(state.get("played_seconds", 0.0)) > 30.5,
		"lifetime playtime keeps counting through life and the dead time"
	)
	_check_pre_death_state_survived(body)


func _test_respawn_while_alive_is_refused(client: NetworkClient) -> void:
	var before: int = _respawn_events[client.get_instance_id()].size()
	_check(client.request_respawn("town_spawn") == OK, "a living client can send a respawn request")
	await _wait_until(
		func() -> bool: return _respawn_events[client.get_instance_id()].size() > before,
		DEFAULT_TIMEOUT
	)
	var replies: Array = _respawn_events[client.get_instance_id()]
	if replies.size() <= before:
		_check(false, "the server answers a living respawn request")
		return
	var reply: Dictionary = replies[before]
	_check(not bool(reply.get("ok", true)), "a respawn while alive is refused")
	_check(String(reply.get("code", "")) == "not_dead", "the refusal carries the not_dead code")


func _test_second_death_and_default_waypoint(client: NetworkClient) -> void:
	var body := _body_for(client)
	if body == null:
		_check(false, "the respawned body exists for a second death")
		return
	body.invulnerable = false
	body.take_damage(body.max_health + 1.0, body.global_position, "harbour")
	await _wait_until(
		func() -> bool: return int(client.death_events_applied) == 2,
		DEFAULT_TIMEOUT
	)
	_check(client.death_events_applied == 2, "a second death produces a second death event")
	var before: int = _respawn_events[client.get_instance_id()].size()
	_check(client.request_respawn() == OK, "the dead client can ask for the default waypoint")
	await _wait_until(
		func() -> bool: return _respawn_events[client.get_instance_id()].size() > before,
		DEFAULT_TIMEOUT
	)
	var replies: Array = _respawn_events[client.get_instance_id()]
	_check(
		replies.size() > before and bool(replies[before].get("ok", false)),
		"the default waypoint respawn succeeds"
	)
	_check(_body_for(client) != null, "the second respawn recreates the body")


func _connect_client(label: String, account_id: int, character_id: int) -> NetworkClient:
	var client := NetworkClient.new()
	client.client_name = label
	var client_id := client.get_instance_id()
	_death_events[client_id] = []
	_respawn_events[client_id] = []
	_spawn_events[client_id] = []
	_despawn_events[client_id] = []
	clients.append(client)
	add_child(client)
	client.player_death_received.connect(_on_death.bind(client_id))
	client.player_respawned.connect(_on_respawn.bind(client_id))
	client.actor_spawned.connect(_on_actor_event.bind(client_id, _spawn_events))
	client.actor_despawned.connect(_on_actor_event.bind(client_id, _despawn_events))

	var error := client.connect_to(
		"ws://127.0.0.1:%d" % server.get_actual_port(),
		{
			"name": label,
			"auto_input": false,
			"game_token": store.issue_game_token(account_id),
			"character_id": character_id,
		}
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


func _saved_health_is(health: float) -> bool:
	var state: Dictionary = store.get_character(AYLA).get("state", {})
	return is_equal_approx(float(state.get("health", 0.0)), health)


func _body_for(client: NetworkClient) -> PlayerCharacter:
	if client == null or client.state != NetworkClient.State.JOINED:
		return null
	var slot := int(client.welcome.get("slot", -1))
	if not town.player_slots.has(slot):
		return null
	var body: PlayerCharacter = town.player_slots[slot]
	return body if is_instance_valid(body) else null


func _event_count(events: Dictionary, client: NetworkClient, actor_id: int) -> int:
	var count := 0
	for message in events.get(client.get_instance_id(), []):
		if int(message.get("actor", {}).get("actor_id", -1)) == actor_id:
			count += 1
	return count


func _on_death(event: Dictionary, client_id: int) -> void:
	_death_events[client_id].append(event.duplicate(true))


func _on_respawn(event: Dictionary, client_id: int) -> void:
	_respawn_events[client_id].append(event.duplicate(true))


func _on_actor_event(event: Dictionary, client_id: int, events: Dictionary) -> void:
	events[client_id].append(event.duplicate(true))


func _check(condition: bool, message: String) -> void:
	if not condition:
		failures.append(message)


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func _wait_until(predicate: Callable, timeout := DEFAULT_TIMEOUT) -> void:
	var elapsed := 0.0
	while elapsed < timeout:
		if predicate.call():
			return
		await get_tree().create_timer(WAIT_STEP).timeout
		elapsed += WAIT_STEP


func _shutdown() -> void:
	for client in clients:
		if is_instance_valid(client):
			client.queue_free()
	clients.clear()
	if server != null:
		server.stop()
		server.queue_free()
		server = null
	if town != null:
		town.queue_free()
		town = null
	await _wait(0.1)
