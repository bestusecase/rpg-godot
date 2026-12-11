extends Node

## Server-brokered character lobby acceptance test (#234).
##
## Exercises the two-phase entry over the real WSS server and in-memory store:
## a game token becomes a lobby token, the roster lists, creation selects the
## new character, duplicate names and the three-character limit are refused,
## selection and typed-name deletion update the roster, entering attaches only
## the chosen character, a consumed lobby token is useless, and one online
## character per account is enforced at attachment.
##
## Run: godot --headless --path . res://tests/character_lobby_smoke.tscn

const TownScript = preload("res://scripts/town.gd")
const ACCOUNT := 1
const AYLA := 101
const BRAN := 102
const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0

var store: MemoryCharacterStore
var town: LevelSimulation
var server: GameServer
var failures: Array[String] = []
var client: NetworkClient
var states: Array = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("CHARACTER LOBBY SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("CHARACTER LOBBY SMOKE FAIL: ", failure)
		print("CHARACTER LOBBY SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	store = MemoryCharacterStore.new()
	add_child(store)
	store.seed_character(ACCOUNT, AYLA, "Ayla", "#aabbcc")
	store.seed_character(ACCOUNT, BRAN, "Bran", "#112233")
	store.select_character(ACCOUNT, AYLA)

	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	for enemy in town.enemies:
		enemy.set_physics_process(false)
		enemy.global_position = Vector3(-200.0, 0.0, -200.0)
	server = GameServer.new()
	server.simulation = town
	server.character_store = store
	add_child(server)
	_check(server.start({"bind": "127.0.0.1", "port": 0}) == OK, "the lobby server starts")

	client = NetworkClient.new()
	client.client_name = "lobby-client"
	add_child(client)
	client.lobby_state_received.connect(func(state: Dictionary) -> void:
		states.append(state.duplicate(true))
	)
	var token := store.issue_game_token(ACCOUNT)
	var error := client.connect_to("ws://127.0.0.1:%d" % server.get_actual_port(), {
		"name": "lobby-client",
		"game_token": token,
		"lobby": true,
		"sync_content": true,
		# No local pack identity forces a content mismatch, so the client wants
		# the server's pack as soon as it sees a welcome.
		"content_manifest_path": "res://tests/.missing-content-pack/manifest.json",
		"auto_input": false,
	})
	_check(error == OK, "the lobby client connects")
	await _wait_until(func() -> bool: return client.state == NetworkClient.State.JOINED, DEFAULT_TIMEOUT)
	_check(client.state == NetworkClient.State.JOINED, "the lobby handshake joins")
	await _wait_until(func() -> bool: return not states.is_empty(), DEFAULT_TIMEOUT)
	_check(not states.is_empty(), "the server returns the initial roster")
	# Content sync waits for the entry welcome; asking from the lobby would be refused.
	await _wait(0.3)
	_check(client.state == NetworkClient.State.JOINED, "a content-syncing client stays in the lobby")
	if states.is_empty():
		await _shutdown()
		return
	var initial: Dictionary = states[0]
	_check(bool(initial.get("ok", false)), "the lobby opens")
	_check(int(initial.get("limit", 0)) == 3, "the lobby explains the three-character limit")
	_check((initial.get("characters", []) as Array).size() == 2, "the lobby lists the account roster")
	_check(int(initial.get("selected_id", 0)) == AYLA, "the lobby marks the saved selection")
	_check(not client.lobby_state.has("lobby_token"), "the lobby token never reaches the client")

	# Create selects the new character immediately.
	var before := states.size()
	_check(client.request_lobby_create("Cyra", "#cc8844") == OK, "the client creates a character")
	await _next_state(before)
	var created: Dictionary = states[-1]
	_check(bool(created.get("ok", false)), "creation succeeds")
	_check((created.get("characters", []) as Array).size() == 3, "creation fills the third slot")
	var new_id := int(created.get("selected_id", 0))
	_check(new_id > 0 and new_id != AYLA and new_id != BRAN, "creation selects the new character")

	# The in-memory store applies the one shared rule set; the auth character
	# service stays the authoritative validator for real accounts.
	for bad_name in ["Ay", "A".repeat(17), "Ayla!", "Ay\tla"]:
		_check(not CharacterStore.is_valid_character_name(bad_name), "'%s' is not a valid name" % bad_name.c_escape())
	for good_name in ["Ayla", "O'Neil-3", "  Cyra  ", "A".repeat(16)]:
		_check(CharacterStore.is_valid_character_name(good_name), "'%s' is a valid name" % good_name)
	for bad_color in ["", "red", "#12", "#12345", "#gggggg", "#1234567890"]:
		_check(not CharacterStore.is_valid_body_color(bad_color), "'%s' is not a valid body colour" % bad_color)
	for good_color in ["#abc", "#AABBCC", "#aabbccdd"]:
		_check(CharacterStore.is_valid_body_color(good_color), "'%s' is a valid body colour" % good_color)

	# Duplicate name and the full roster are refused inline with stable codes.
	before = states.size()
	client.request_lobby_create("ayla", "#112233")
	await _next_state(before)
	_check(
		String(states[-1].get("code", "")) == "duplicate_character_name",
		"a duplicate name is refused with its stable code"
	)
	_check(not bool(states[-1].get("ok", true)), "the duplicate refusal reports ok false")
	before = states.size()
	client.request_lobby_create("Dara", "#112233")
	await _next_state(before)
	_check(
		String(states[-1].get("code", "")) == "character_limit_reached",
		"the full roster explains the limit"
	)

	# Selection updates the saved selection.
	before = states.size()
	client.request_lobby_select(AYLA)
	await _next_state(before)
	_check(int(states[-1].get("selected_id", 0)) == AYLA, "selection updates the saved id")

	# Deleting requires the typed name and frees the slot.
	before = states.size()
	client.request_lobby_delete(new_id, "wrong")
	await _next_state(before)
	_check(
		String(states[-1].get("code", "")) == "character_name_mismatch",
		"a wrong typed name is refused"
	)
	before = states.size()
	client.request_lobby_delete(new_id, "Cyra")
	await _next_state(before)
	_check((states[-1].get("characters", []) as Array).size() == 2, "typed deletion frees the slot")

	# Enter attaches only the chosen character.
	before = states.size()
	_check(client.request_lobby_enter(AYLA) == OK, "the client enters with the chosen character")
	await _wait_until(
		func() -> bool:
			return int(client.welcome.get("slot", -1)) >= 0 and not client.latest_world_state.is_empty(),
		DEFAULT_TIMEOUT
	)
	_check(int(client.welcome.get("slot", -1)) >= 0, "lobby entry assigns an admission slot")
	_check(
		int(client.welcome.get("character", {}).get("id", 0)) == AYLA,
		"welcome carries the chosen character"
	)
	_check(town.player_slots.has(int(client.welcome.get("slot", -1))), "the chosen body is authoritative")
	_check(not client.welcome.get("reconnect_token", "").is_empty(), "entry issues a reconnect token")

	# A consumed lobby token is useless.
	var stale := await store.lobby_enter("lobby-token-stale", AYLA)
	_check(not bool(stale.get("ok", true)), "an unknown lobby token is refused")
	_check(
		String(stale.get("code", "")) == "invalid_lobby_token",
		"the stale lobby token carries its stable code"
	)

	# The one-online rule is enforced at attachment, not just in the UI.
	var second_token := store.issue_game_token(ACCOUNT)
	var second_lobby: Dictionary = await store.begin_lobby({
		"game_token": second_token, "protocol": 1, "server_id": "lobby-smoke",
	})
	_check(bool(second_lobby.get("ok", false)), "a second lobby opens for the same account")
	var online: Dictionary = await store.lobby_enter(
		String(second_lobby.get("lobby_token", "")), BRAN
	)
	_check(not bool(online.get("ok", true)), "a second character cannot enter while one is online")
	_check(
		String(online.get("code", "")) == "character_online",
		"the second entry carries character_online"
	)

	await _shutdown()


func _next_state(before: int) -> void:
	await _wait_until(func() -> bool: return states.size() > before, DEFAULT_TIMEOUT)


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func _wait_until(predicate: Callable, timeout := DEFAULT_TIMEOUT) -> void:
	var elapsed := 0.0
	while elapsed < timeout:
		if predicate.call():
			return
		await get_tree().create_timer(WAIT_STEP).timeout
		elapsed += WAIT_STEP


func _check(condition: bool, message: String) -> void:
	if condition:
		print("ok - ", message)
	else:
		failures.append(message)
		printerr("FAIL - ", message)


func _shutdown() -> void:
	if client != null:
		client.queue_free()
	if server != null:
		server.stop()
		server.queue_free()
		server = null
	if town != null:
		town.queue_free()
		town = null
	await _wait(0.1)
