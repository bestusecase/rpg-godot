extends Node

## Pre-entry rejection screens (#243).
##
## Every stable pre-entry rejection code becomes an in-game screen with the
## server's reason and the right actions. Part one scripts each code through the
## shared presenter and asserts the screen text and the visible actions. Part
## two runs the real online client shell against a real server for the full,
## session-expired, and unreachable cases, and checks the lobby admission gate
## leaves the single-use game token unspent when the server is full.
## Lobby expired/revoked is owned by the character screen (#250).
##
## Run: godot --headless --path . res://tests/pre_entry_screens_smoke.tscn

const TownScript = preload("res://scripts/town.gd")
const ClientAppScript = preload("res://scripts/net/client_app.gd")
const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 12.0

var failures: Array[String] = []
var hud: Hud
var quits := 0
var exit_codes: Array[int] = []
var retries := 0
var retry_count := 0
var town: LevelSimulation
var server: GameServer
var store: MemoryCharacterStore


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("PRE-ENTRY SCREENS SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("PRE-ENTRY SCREENS SMOKE FAIL: ", failure)
		print("PRE-ENTRY SCREENS SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	await _scripted_codes()
	await _client_shell_against_a_server()


# Part one: each stable code through the shared presenter.
func _scripted_codes() -> void:
	hud = Hud.new()
	add_child(hud)
	hud.status_quit_requested.connect(func() -> void: quits += 1)
	hud.status_retry_requested.connect(func() -> void: retries += 1)
	await _wait(0.05)

	# code, server message, title, message must contain, retry, quit, auto exit
	var cases := [
		["server_full", "the server is full", "FULL", "the server is full", true, true, false],
		["already_online", "another session is active", "ALREADY", "another session is active", false, true, false],
		["character_online", "another character is already online", "ALREADY ONLINE", "already online", false, true, false],
		["invalid_game_token", "game token is invalid or expired", "SESSION EXPIRED", "sign in again", false, true, true],
		["missing_game_token", "this server requires an authenticated game handoff token", "SESSION EXPIRED", "sign in again", false, true, true],
		["session_expired", "session is invalid or expired", "SESSION EXPIRED", "sign in again", false, true, true],
		["handshake_timeout", "server did not complete the handshake", "CANNOT REACH", "did not complete the handshake", true, true, false],
		["unreachable", "connection failed", "CANNOT REACH", "connection failed", true, true, false],
		["auth_unavailable", "auth service is unreachable", "UNAVAILABLE", "auth service is unreachable", true, true, false],
		["invalid_auth_response", "bad reply", "UNAVAILABLE", "bad reply", true, true, false],
	]
	for case in cases:
		quits = 0
		var code: String = case[0]
		PreEntryScreens.present(hud, code, case[1], 0.35)
		_check(hud.is_status_visible(), "%s shows a screen" % code)
		_check(hud.status_title_label.text.contains(case[2]), "%s title says %s (got %s)" % [code, case[2], hud.status_title_label.text])
		_check(hud.status_message_label.text.to_lower().contains(String(case[3]).to_lower()), "%s shows its reason (got %s)" % [code, hud.status_message_label.text])
		_check(hud.status_retry_button.visible == case[4], "%s retry visibility is %s" % [code, case[4]])
		_check(hud.status_quit_button.visible == case[5], "%s quit visibility is %s" % [code, case[5]])
		if case[6]:
			_check(quits == 0, "%s waits before exiting" % code)
			await _wait_until(func() -> bool: return quits > 0, 2.0)
			_check(quits == 1, "%s exits automatically once" % code)
		else:
			await _wait(0.5)
			_check(quits == 0, "%s stays on screen until the player acts" % code)
		hud.hide_status()

	# Incompatibility never shows a screen: the caller exits for the launcher.
	for code in ["incompatible_protocol", "incompatible_build", "incompatible_content"]:
		_check(PreEntryScreens.exits_immediately(code), "%s exits for the launcher update path" % code)
	_check(not PreEntryScreens.exits_immediately("server_full"), "server_full does not exit immediately")
	# Lobby expired/revoked belongs to the character screen.
	_check(not PreEntryScreens.handles("lobby_expired"), "lobby expiry is left to the character screen")
	hud.queue_free()


# Part two: the real client shell and server.
func _client_shell_against_a_server() -> void:
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	for enemy in town.enemies:
		enemy.set_physics_process(false)
		enemy.global_position = Vector3(-200.0, 0.0, -200.0)

	# Full server without a store: four plain clients, then the shell.
	server = GameServer.new()
	server.simulation = town
	add_child(server)
	server.start({"bind": "127.0.0.1", "port": 0})
	var url := "ws://127.0.0.1:%d" % server.get_actual_port()
	var fillers: Array[NetworkClient] = []
	for index in range(4):
		var filler := NetworkClient.new()
		add_child(filler)
		filler.connect_to(url, {"name": "filler-%d" % index, "auto_input": false})
		fillers.append(filler)
	await _wait_until(func() -> bool:
		for filler in fillers:
			if filler.state != NetworkClient.State.JOINED:
				return false
		return true
	)
	var app: Node = _new_shell(url)
	await _wait_until(func() -> bool: return app.hud != null and app.hud.is_status_visible())
	_check(app.hud.is_status_visible(), "the shell shows a screen when the server is full")
	_check(app.hud.status_title_label.text.contains("FULL"), "the full screen says so")
	_check(app.hud.status_retry_button.visible and app.hud.status_quit_button.visible, "the full screen offers Retry and Quit")
	await _wait(1.0)
	_check(exit_codes.is_empty(), "the full screen does not quit by itself")
	app.hud.status_retry_button.pressed.emit()
	_check(retry_count == 1, "Retry asks the shell to reconnect")
	app.hud.status_quit_button.pressed.emit()
	_check(exit_codes == [0], "Quit exits the process")
	app.queue_free()
	for filler in fillers:
		filler.queue_free()
	server.stop()
	server.queue_free()
	await _wait(0.2)

	# A token server and a shell with no game token: session expired, then exit.
	store = MemoryCharacterStore.new()
	add_child(store)
	store.seed_character(1, 101, "Ayla", "#aabbcc")
	store.select_character(1, 101)
	server = GameServer.new()
	server.simulation = town
	server.character_store = store
	add_child(server)
	server.start({"bind": "127.0.0.1", "port": 0})
	url = "ws://127.0.0.1:%d" % server.get_actual_port()
	app = _new_shell(url, 0.4)
	await _wait_until(func() -> bool: return app.hud != null and app.hud.is_status_visible())
	_check(app.hud.status_title_label.text.contains("SESSION EXPIRED"), "a missing session shows the session-expired screen")
	_check(app.hud.status_message_label.text.to_lower().contains("sign in again"), "the screen tells the player to sign in again")
	_check(not app.hud.status_retry_button.visible and app.hud.status_quit_button.visible, "session expired offers only Quit")
	_check(exit_codes.is_empty(), "session expired waits before exiting")
	await _wait_until(func() -> bool: return not exit_codes.is_empty(), 3.0)
	_check(exit_codes == [0], "session expired exits automatically")
	app.queue_free()

	# Lobby admission leaves the single-use game token unspent on a full server.
	for account in range(2, 6):
		store.seed_character(account, account * 100 + 1, "Char%d" % account, "#aabbcc")
		store.select_character(account, account * 100 + 1)
	var members: Array[NetworkClient] = []
	for account in range(2, 6):
		var member := NetworkClient.new()
		add_child(member)
		member.connect_to(url, {"name": "m%d" % account, "game_token": store.issue_game_token(account), "auto_input": false})
		members.append(member)
	await _wait_until(func() -> bool:
		for member in members:
			if member.state != NetworkClient.State.JOINED:
				return false
		return true
	)
	store.seed_character(6, 601, "Char6", "#aabbcc")
	var spare := store.issue_game_token(6)
	var late := NetworkClient.new()
	add_child(late)
	late.connect_to(url, {"name": "late", "game_token": spare, "lobby": true, "auto_input": false})
	await _wait_until(func() -> bool: return late.rejection_code != "")
	_check(late.rejection_code == "server_full", "a lobby hello on a full server is refused as server_full")
	_check(store.game_tokens.has(spare), "the refused lobby hello leaves the game token unspent")
	late.queue_free()
	for member in members:
		member.queue_free()
	server.stop()
	server.queue_free()
	await _wait(0.2)

	# Unreachable: nothing listens on the port.
	var closed_port := _closed_port()
	app = _new_shell("ws://127.0.0.1:%d" % closed_port)
	await _wait_until(func() -> bool: return app.hud != null and app.hud.is_status_visible(), 15.0)
	_check(app.hud.is_status_visible(), "an unreachable server shows a screen")
	_check(app.hud.status_title_label.text.contains("CANNOT REACH"), "the unreachable screen says so")
	_check(app.hud.status_retry_button.visible and app.hud.status_quit_button.visible, "the unreachable screen offers Retry and Quit")
	_check(exit_codes.is_empty(), "the unreachable screen does not quit by itself")
	app.queue_free()

	# Incompatibility exits for the launcher without a screen.
	app = _new_shell("ws://127.0.0.1:%d" % closed_port)
	app.receive_rejection("incompatible_build", "this client build is not compatible")
	_check(exit_codes == [1], "incompatibility exits with the update code")
	_check(not app.hud.is_status_visible(), "incompatibility shows no recoverable screen")
	app.queue_free()
	await _wait(0.2)
	town.queue_free()


func _new_shell(url: String, exit_delay := 8.0) -> Node:
	var app: Node = ClientAppScript.new()
	app.connect_url = url
	app.exit_delay_seconds = exit_delay
	exit_codes = []
	retry_count = 0
	app.exit_requested.connect(func(code: int) -> void: exit_codes.append(code))
	app.retry_requested.connect(func() -> void: retry_count += 1)
	add_child(app)
	return app


func _closed_port() -> int:
	var probe := TCPServer.new()
	probe.listen(0, "127.0.0.1")
	var port := probe.get_local_port()
	probe.stop()
	return port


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
