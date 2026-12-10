extends Node

## Permanent death and dead-archive acceptance test (#97).
##
## Starts the real town simulation, GameServer, and MemoryCharacterStore, then
## drives two authenticated clients to prove:
## - combat death permanently removes only the dying character and archives
##   exactly one record with its name and death time,
## - only the dying client receives the death/menu event, and the menu does not
##   offer a respawn,
## - the town, the surviving player, snapshots, and movement keep running,
## - the archived character cannot rejoin from the menu or a fresh token.
##
## Run: godot --headless --path . res://tests/death_flow_smoke.tscn

const TownScript = preload("res://scripts/town.gd")

const ACCOUNT_A := 1
const AYLA := 101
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

var first: NetworkClient
var second: NetworkClient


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

	var old_actor := int(first.welcome.get("actor_id", -1))
	var teammate_actor := int(second.welcome.get("actor_id", -1))

	await _test_permanent_death(first, second, body_a, body_b, old_actor, teammate_actor)
	await _test_respawn_is_refused(first)
	await _test_dead_character_cannot_rejoin()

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
	# death-menu disconnect releases its admission slot promptly.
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


func _test_permanent_death(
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
	await _wait_until(
		func() -> bool: return int(first_client.death_events_applied) == 1,
		DEFAULT_TIMEOUT
	)
	await _wait(0.3)

	_check(first_client.death_events_applied == 1, "the dying client receives exactly one death menu event")
	_check(int(first_client.death_event.get("death_id", 0)) > 0, "the death menu carries the server death id")
	_check(
		String(first_client.death_event.get("cause", "")) == "combat",
		"the death menu reports the combat cause"
	)
	_check(
		not bool(first_client.death_event.get("can_respawn", true)),
		"the death menu does not offer a respawn"
	)
	_check(
		bool(first_client.death_event.get("archived", false)),
		"the server reports the archive transaction committed"
	)
	_check(not first_client.awaiting_respawn, "a permanent death does not enter a respawn wait")
	_check(second_client.death_events_applied == 0, "no other client receives the death menu event")

	# The living row is gone and exactly one archive record exists.
	_check(store.get_character(AYLA).is_empty(), "death removes the living character from the roster")
	_check(store.has_dead_archive_record(AYLA), "death creates a dead-archive record")
	_check(store.get_dead_archive().size() == 1, "exactly one dead-archive record is created")
	var entry: Dictionary = store.get_dead_archive()[0]
	_check(String(entry.get("name", "")) == "Ayla", "the archive exposes the character name")
	_check(not String(entry.get("died_at", "")).is_empty(), "the archive exposes the death timestamp")
	_check(not store.is_online(ACCOUNT_A), "death releases the archived character's online lease")

	# Every client removes the actor; only the dying client gets a menu.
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

	# The town and the surviving client must keep simulating without a pause,
	# reload, or snapshot interruption.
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
		"the dying client keeps receiving the live town while in the menu"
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


func _test_respawn_is_refused(client: NetworkClient) -> void:
	_check(client.request_respawn() == OK, "the dead client can send a stale respawn request")
	await _wait_until(
		func() -> bool: return not _respawn_events[client.get_instance_id()].is_empty(),
		DEFAULT_TIMEOUT
	)
	var replies: Array = _respawn_events[client.get_instance_id()]
	_check(not replies.is_empty(), "the server answers the stale respawn request")
	if replies.is_empty():
		return
	var reply: Dictionary = replies[0]
	_check(not bool(reply.get("ok", true)), "permanent death refuses a respawn")
	_check(
		String(reply.get("code", "")) == "permanent_death",
		"the refusal carries the permanent_death code"
	)
	_check(_body_for(client) == null, "the refused respawn does not recreate the body")
	_check(store.get_dead_archive().size() == 1, "the stale menu does not duplicate the archive record")


func _test_dead_character_cannot_rejoin() -> void:
	var token := store.issue_game_token(ACCOUNT_A)
	var result: Dictionary = store.enter({
		"game_token": token,
		"character_id": AYLA,
		"protocol": 1,
		"server_id": "death-flow-smoke",
	})
	_check(
		not bool(result.get("ok", true)),
		"the archived character cannot rejoin a fresh server"
	)
	_check(
		String(result.get("code", "")) == "character_not_found",
		"the rejected rejoin reports character_not_found"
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
