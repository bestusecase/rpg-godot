extends Node

## Per-player temporary death and environmental danger acceptance test (#88).
##
## Starts the real town simulation, GameServer, and MemoryCharacterStore, then
## drives two authenticated clients to prove:
## - combat death removes only the dying player's actor for everyone else,
## - only the dying client receives the death/menu event,
## - other clients keep receiving snapshots, moving, and simulating,
## - the harbour kill plane kills only the player that fell,
## - the server owns respawn placement and assigns a fresh stable actor,
## - a dead character can rejoin or switch to a living replacement without the
##   living character being archived or deleted.
##
## Run: godot --headless --path . res://tests/death_flow_smoke.tscn

const TownScript = preload("res://scripts/town.gd")

const ACCOUNT_A := 1
const AYLA := 101
const AYLA_ALT := 102
const ACCOUNT_B := 2
const BRAN := 201

const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0

var store: MemoryCharacterStore
var town: LevelSimulation
var server: GameServer
var clients: Array[NetworkClient] = []
var failures: Array[String] = []

var _death_events: Dictionary = {}
var _respawn_events: Dictionary = {}
var _spawn_events: Dictionary = {}
var _despawn_events: Dictionary = {}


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

	var first := await _connect_client("death-first", ACCOUNT_A, AYLA)
	var second := await _connect_client("death-second", ACCOUNT_B, BRAN)
	if first == null or second == null:
		await _shutdown()
		return

	var body_a := _body_for(first)
	var body_b := _body_for(second)
	_check(body_a != null and body_b != null, "both authenticated clients own authoritative bodies")
	if body_a == null or body_b == null:
		await _shutdown()
		return

	var old_actor := int(first.welcome.get("actor_id", -1))
	var teammate_actor := int(second.welcome.get("actor_id", -1))

	await _test_combat_death(first, second, body_a, body_b, old_actor, teammate_actor)
	await _test_respawn(first, second, old_actor, teammate_actor)
	await _test_harbour_death(first, second, teammate_actor)
	first = await _test_rejoin_without_archive(first, second)
	if first == null:
		await _shutdown()
		return
	await _test_temporary_replacement(first, second, teammate_actor)

	await _shutdown()


func _seed_roster() -> void:
	store.seed_character(ACCOUNT_A, AYLA, "Ayla", "#aabbcc", {
		"health": 80.0,
		"position": [44.0, 0.05, 11.0],
		"equipped_weapon_id": "greatsword",
		"deaths": 2,
		"played_seconds": 30.0,
	})
	store.seed_character(ACCOUNT_A, AYLA_ALT, "Ayla Alt", "#445566", {
		"health": 100.0,
		"position": [46.0, 0.05, 8.0],
		"equipped_weapon_id": "bow",
		"deaths": 0,
		"played_seconds": 5.0,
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
	# This scenario proves death and rejoining, not the ten-second reconnect
	# grace. Shorten it so a death-menu disconnect releases the lease promptly.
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


func _test_combat_death(
	first: NetworkClient,
	second: NetworkClient,
	body_a: PlayerCharacter,
	body_b: PlayerCharacter,
	old_actor: int,
	teammate_actor: int
) -> void:
	var snapshots_before := second.latest_snapshot_seq
	var snapshots_a_before := first.latest_snapshot_seq
	var ticks_before := town.simulation_ticks
	var b_position_before := body_b.global_position

	body_a.take_damage(body_a.max_health + 1.0, body_a.global_position, "combat")
	await _wait_until(
		func() -> bool: return int(first.death_events_applied) == 1,
		DEFAULT_TIMEOUT
	)
	await _wait(0.3)

	_check(first.death_events_applied == 1, "the dying client receives exactly one death menu event")
	_check(int(first.death_event.get("death_id", 0)) > 0, "the death menu carries the server death id")
	_check(
		String(first.death_event.get("cause", "")) == "combat",
		"the death menu reports the combat cause"
	)
	_check(bool(first.death_event.get("can_respawn", false)), "the death menu offers a temporary respawn")
	_check(first.awaiting_respawn, "the dying client enters the temporary death menu")
	_check(second.death_events_applied == 0, "no other client receives the death menu event")
	_check(
		not second.actor_registry.has_actor(old_actor),
		"other clients lose the dead player's actor"
	)
	_check(
		not first.actor_registry.has_actor(old_actor),
		"the dying client also loses its own actor"
	)
	_check(
		server.actors.get_binding(old_actor) == null,
		"the authoritative registry removed the dead actor"
	)
	_check(
		_event_count(_despawn_events, second, old_actor) == 1,
		"other clients receive exactly one despawn for the dead player"
	)

	# The town and the surviving client must keep simulating without a pause,
	# reload, or snapshot interruption.
	await _wait_until(
		func() -> bool:
			return (
				second.latest_snapshot_seq > snapshots_before
				and first.latest_snapshot_seq > snapshots_a_before
				and town.simulation_ticks > ticks_before
			),
		DEFAULT_TIMEOUT
	)
	_check(
		second.latest_snapshot_seq > snapshots_before,
		"the surviving client keeps receiving snapshots while one player is dead"
	)
	_check(
		first.latest_snapshot_seq > snapshots_a_before,
		"the dying client keeps receiving the live town while in the menu"
	)
	_check(town.simulation_ticks > ticks_before, "the authoritative simulation keeps ticking")
	_check(not get_tree().paused, "a player death never pauses the shared scene tree")
	_check(body_b.is_alive(), "the surviving player stays alive")
	_check(
		second.actor_registry.has_actor(teammate_actor),
		"the surviving player's actor remains replicated"
	)

	# The survivor keeps moving, not just receiving idle state.
	second.auto_input = true
	second.set_command_source(func() -> Dictionary:
		return {"move": Vector2(0.0, 1.0), "look": Vector2.ZERO, "buttons": 0}
	)
	await _wait(0.5)
	second.set_command_source(Callable())
	var moved := body_b.global_position.distance_to(b_position_before)
	_check(moved > 0.2, "the surviving player's authoritative body keeps moving (%.2f m)" % moved)
	_check(town.enemies_alive == 15, "the town roster is not reset by a player death")


func _test_respawn(
	first: NetworkClient,
	second: NetworkClient,
	old_actor: int,
	teammate_actor: int
) -> void:
	var slot := int(first.welcome.get("slot", -1))
	var expected_position := town.get_player_spawn_position(slot)
	var death_count := first.death_events_applied
	_check(first.request_respawn() == OK, "the dying client can request a temporary respawn")
	await _wait_until(
		func() -> bool: return int(first.respawn_events_applied) == 1,
		DEFAULT_TIMEOUT
	)
	_check(first.respawn_events_applied == 1, "the server answers the respawn request")
	_check(not first.awaiting_respawn, "a successful respawn closes the death menu")

	var new_actor := int(first.welcome.get("actor_id", -1))
	_check(new_actor > old_actor, "respawn assigns a fresh stable actor, never a reused id")
	_check(new_actor != old_actor, "the old dead actor id is retired")
	var body := _body_for(first)
	_check(body != null, "the server owns a body after respawn")
	if body == null:
		return
	_check(body.is_alive(), "the respawned character is alive")
	_check(body.health == body.max_health, "respawn restores a living health value")
	_check(
		body.global_position.distance_to(expected_position) < 1.0,
		"the server owns respawn placement at the slot spawn"
	)
	_check(first.death_events_applied == death_count, "respawning does not emit another death event")
	_check(second.death_events_applied == 0, "the teammate still receives no death menu event")

	await _wait_until(
		func() -> bool: return second.actor_registry.has_actor(new_actor),
		DEFAULT_TIMEOUT
	)
	_check(
		second.actor_registry.has_actor(new_actor),
		"the teammate learns the respawned actor through a spawn event"
	)
	_check(
		_event_count(_spawn_events, second, new_actor) >= 1,
		"the teammate receives the reliable spawn for the fresh actor"
	)
	_check(
		(
			store.get_character(AYLA).get("name", "") == "Ayla"
			and store.is_online(ACCOUNT_A)
		),
		"respawn keeps the living character attached and online"
	)


func _test_harbour_death(
	first: NetworkClient, second: NetworkClient, teammate_actor: int
) -> void:
	var body := _body_for(first)
	_check(body != null, "the respawned character exists before the harbour test")
	if body == null:
		return
	var falling_actor := int(first.welcome.get("actor_id", -1))
	var snapshots_before := second.latest_snapshot_seq
	var ticks_before := town.simulation_ticks
	body.global_position = Vector3(0.0, -5.0, 0.0)
	body.velocity = Vector3.ZERO

	await _wait_until(
		func() -> bool: return int(first.death_events_applied) == 2,
		DEFAULT_TIMEOUT
	)
	await _wait(0.2)
	_check(first.death_events_applied == 2, "the harbour fall emits exactly one more death event")
	_check(
		String(first.death_event.get("cause", "")) == "harbour",
		"the harbour death reports the environmental cause"
	)
	_check(second.death_events_applied == 0, "the teammate is not shown the harbour death menu")
	_check(
		not second.actor_registry.has_actor(falling_actor),
		"only the falling player's actor is removed"
	)
	_check(
		second.actor_registry.has_actor(teammate_actor),
		"the non-falling player keeps its actor"
	)
	await _wait_until(
		func() -> bool:
			return second.latest_snapshot_seq > snapshots_before \
				and town.simulation_ticks > ticks_before,
		DEFAULT_TIMEOUT
	)
	_check(second.latest_snapshot_seq > snapshots_before, "the town keeps sending snapshots after the harbour death")
	_check(town.simulation_ticks > ticks_before, "the town keeps ticking after the harbour death")


func _test_rejoin_without_archive(
	first: NetworkClient, second: NetworkClient
) -> NetworkClient:
	_check(first.awaiting_respawn, "the harbour death leaves the character in the temporary menu")
	var stored_before := store.get_character(AYLA)
	_check(not stored_before.is_empty(), "the living character still exists before rejoin")
	_check(store.is_online(ACCOUNT_A), "the character lease is still held while in the menu")

	first.close()
	await _wait_until(
		func() -> bool:
			return first.state == NetworkClient.State.CLOSED \
				and not store.is_online(ACCOUNT_A),
		DEFAULT_TIMEOUT
	)
	var stored_after := store.get_character(AYLA)
	_check(not stored_after.is_empty(), "disconnecting from the death menu does not archive the character")
	_check(
		String(stored_after.get("name", "")) == "Ayla",
		"the living character keeps its identity through a death-menu disconnect"
	)
	var stored_state: Dictionary = stored_after.get("state", {})
	_check(
		int(stored_state.get("deaths", 0)) >= 4,
		"the lifetime death count accumulates without deleting the character"
	)
	var saved_position: Array = stored_state.get("position", [])
	_check(
		saved_position.size() == 3 and float(saved_position[1]) > -1.0,
		"the saved rejoin position is not the bottom of the harbour"
	)

	var rejoined := await _connect_client("death-rejoin", ACCOUNT_A, AYLA)
	_check(rejoined != null, "the dead character can rejoin with a fresh game token")
	if rejoined == null:
		return null
	var body := _body_for(rejoined)
	_check(body != null and body.is_alive(), "the rejoined character is alive")
	_check(
		store.get_character(AYLA).get("name", "") == "Ayla" and store.is_online(ACCOUNT_A),
		"rejoin attaches the same living character without deletion"
	)
	return rejoined


func _test_temporary_replacement(
	first: NetworkClient, second: NetworkClient, teammate_actor: int
) -> void:
	var body := _body_for(first)
	_check(body != null, "the rejoined character exists before the replacement test")
	if body == null:
		return
	# Die once more, then choose a different living character from the menu.
	body.take_damage(body.max_health + 1.0, body.global_position, "combat")
	var deaths_before := first.death_events_applied
	await _wait_until(
		func() -> bool: return int(first.death_events_applied) == deaths_before + 1,
		DEFAULT_TIMEOUT
	)
	_check(first.awaiting_respawn, "the third death opens the temporary menu again")
	var deaths_before_switch := first.death_events_applied

	var results: Array = []
	first.character_switched.connect(func(result: Dictionary) -> void: results.append(result))
	_check(
		first.request_character_switch(AYLA_ALT) == OK,
		"a dead character can choose a temporary living replacement"
	)
	await _wait_until(func() -> bool: return not results.is_empty(), DEFAULT_TIMEOUT)
	_check(
		not results.is_empty() and bool(results[0].get("ok", false)),
		"the replacement switch succeeds from the death menu"
	)
	_check(first.awaiting_respawn == false, "a successful switch closes the death menu")
	_check(first.death_events_applied == deaths_before_switch, "switching does not emit an extra death event")
	_check(
		not store.get_character(AYLA).is_empty(),
		"the outgoing dead character is saved, not archived or deleted"
	)
	_check(
		not store.get_character(AYLA_ALT).is_empty() and store.is_online(ACCOUNT_A),
		"the replacement living character is attached and online"
	)
	var replacement := _body_for(first)
	_check(replacement != null and replacement.is_alive(), "the replacement character spawns alive")
	_check(int(first.character_id) == AYLA_ALT, "the client identity follows the replacement character")
	_check(second.death_events_applied == 0, "the teammate never receives a death menu event")
	_check(second.actor_registry.has_actor(teammate_actor), "the teammate keeps simulating through the switch")
	await _wait_until(
		func() -> bool: return second.actor_registry.count_kind("player") == 2,
		DEFAULT_TIMEOUT
	)
	_check(
		second.actor_registry.count_kind("player") == 2,
		"the teammate sees the replacement actor without a world reload"
	)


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


func _on_actor_event(message: Dictionary, client_id: int, target: Dictionary) -> void:
	target[client_id].append(message.duplicate(true))


func _shutdown() -> void:
	for client in clients.duplicate():
		if client != null and client.state != NetworkClient.State.CLOSED:
			client.close()
	await _wait(0.25)
	if server != null:
		server.stop()
		server.queue_free()
	if town != null:
		town.queue_free()
	if store != null:
		store.queue_free()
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
