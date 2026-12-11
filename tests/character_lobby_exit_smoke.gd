extends Node

## Character screen exit on an expired or revoked lobby (#250).
##
## A scripted lobby client (the real NetworkClient against a real GameServer
## over the in-memory store on a fake clock) drives the shared character
## screen into each stale-lobby state: expired, logged out, and reset. The
## screen must show the reason, stop being interactive apart from Quit, and
## request the process exit by itself after the fixed delay, or at once on Quit.
##
## Run: godot --headless --path . res://tests/character_lobby_exit_smoke.tscn

const TownScript = preload("res://scripts/town.gd")
const ACCOUNT := 1
const AYLA := 101
const EXIT_DELAY := 0.4
const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0

var failures: Array[String] = []
var now_ms := 9_000_000
var store: MemoryCharacterStore
var town: LevelSimulation
var server: GameServer
var client: NetworkClient
var screen: CharacterSelect
var quits := 0
var exit_started_msec := 0


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("CHARACTER LOBBY EXIT SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("CHARACTER LOBBY EXIT SMOKE FAIL: ", failure)
		print("CHARACTER LOBBY EXIT SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	store = MemoryCharacterStore.new()
	store.clock_ms = func() -> int: return now_ms
	add_child(store)
	store.seed_character(ACCOUNT, AYLA, "Ayla", "#aabbcc")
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

	# Expired: the next lobby command discovers the lapsed token.
	await _open_screen()
	var calls_before := store.lobby_calls
	now_ms += store.lobby_ttl_ms() + 1
	client.request_lobby("lobby_list")
	await _wait_until(func() -> bool: return screen.is_closed(), DEFAULT_TIMEOUT)
	_check(screen.is_closed(), "an expired lobby closes the screen")
	_check(screen.closed_code == "lobby_expired", "the expired reason is lobby_expired")
	_check(String(screen.snapshot().status).to_lower().contains("expired"), "the expired reason is visible")
	_check_dead_screen("expired")
	_check(quits == 0, "the screen waits before exiting")
	await _wait_until(func() -> bool: return quits > 0, DEFAULT_TIMEOUT)
	_check(quits == 1, "the screen requests the process exit automatically once")
	_check(store.lobby_calls == calls_before + 1, "the dead screen sent no further lobby commands")
	await _close_screen()

	# Revoked by logout: entering is refused by a server reject, not a lobby state.
	await _open_screen()
	store.revoke_lobbies(ACCOUNT, CharacterStore.LOBBY_LOGGED_OUT)
	screen.enter_character(AYLA)
	await _wait_until(func() -> bool: return screen.is_closed(), DEFAULT_TIMEOUT)
	_check(screen.closed_code == "lobby_logged_out", "a logged-out lobby closes via the entry rejection")
	_check(String(screen.snapshot().status).to_lower().contains("signed out"), "the logout reason is visible")
	_check_dead_screen("logged out")
	await _wait_until(func() -> bool: return quits > 0, DEFAULT_TIMEOUT)
	_check(quits == 1, "the logged-out screen exits automatically")
	await _close_screen()

	# Revoked by password reset, with an immediate Quit before the delay.
	await _open_screen()
	store.revoke_lobbies(0, CharacterStore.LOBBY_RESET)
	client.request_lobby("lobby_list")
	await _wait_until(func() -> bool: return screen.is_closed(), DEFAULT_TIMEOUT)
	_check(screen.closed_code == "lobby_reset", "a reset lobby closes the screen")
	_check(String(screen.snapshot().status).to_lower().contains("password"), "the reset reason is visible")
	_check(screen.quit_available(), "Quit stays available on the dead screen")
	screen.press_quit()
	_check(quits == 1, "Quit exits immediately")
	await _wait(EXIT_DELAY + 0.3)
	_check(quits == 1, "the automatic exit does not fire a second time after Quit")
	await _close_screen()

	await _shutdown()


func _open_screen() -> void:
	quits = 0
	client = NetworkClient.new()
	client.client_name = "exit-client"
	add_child(client)
	screen = CharacterSelect.new()
	screen.exit_delay_seconds = EXIT_DELAY
	add_child(screen)
	screen.setup(client)
	screen.quit_requested.connect(func() -> void: quits += 1)
	var error := client.connect_to("ws://127.0.0.1:%d" % server.get_actual_port(), {
		"name": "exit-client",
		"game_token": store.issue_game_token(ACCOUNT),
		"lobby": true,
		"auto_input": false,
	})
	_check(error == OK, "a lobby client connects")
	await _wait_until(func() -> bool: return not client.lobby_state.is_empty(), DEFAULT_TIMEOUT)
	_check(not screen.is_closed(), "a live lobby leaves the screen interactive")
	_check(int(screen.snapshot().card_count) > 0, "a live lobby shows the roster")


func _close_screen() -> void:
	screen.queue_free()
	client.queue_free()
	await _wait(0.2)


func _check_dead_screen(label: String) -> void:
	_check(int(screen.snapshot().card_count) == 0, "the %s screen offers no characters" % label)
	_check(not bool(screen.snapshot().create_form_visible) and not bool(screen.snapshot().delete_form_visible), "the %s screen has no open dialogs" % label)
	var before := store.lobby_calls
	screen.enter_character(AYLA)
	screen.open_create_form()
	_check(not bool(screen.snapshot().create_form_visible), "the %s screen cannot open the create form" % label)
	_check(store.lobby_calls == before, "the %s screen sends nothing" % label)


func _shutdown() -> void:
	if server != null:
		server.stop()
		server.queue_free()
		server = null
	if town != null:
		town.queue_free()
		town = null
	await _wait(0.1)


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
