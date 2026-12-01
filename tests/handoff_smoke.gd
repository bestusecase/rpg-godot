extends Node

## Headless handshake smoke test.
## Run: godot --headless --path . res://tests/handoff_smoke.tscn

const HandoffClientScript = preload("res://scripts/net/handoff_client.gd")
const HandoffBootstrapScript = preload("res://scripts/net/handoff_bootstrap.gd")
const PROTOCOL := "rpg-godot-handoff-v1"
const TEST_TIMEOUT_MS := 5000

var failures: Array[String] = []
var temp_dirs: Array[String] = []

var success_signals := 0
var failure_signals := 0
var last_failure := ""

var _fake_thread: Thread
var _fake_mutex := Mutex.new()
var _fake_port := 0
var _fake_error := ""
var _fake_hello := ""


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	_cleanup_temp_dirs()
	print("")
	if failures.is_empty():
		print("HANDOFF SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("HANDOFF SMOKE FAIL: ", failure)
		print("HANDOFF SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	await _test_missing_descriptor()
	await _test_expired_descriptor()
	await _test_wrong_token()
	await _test_valid_token()
	await _test_game_token_descriptor()
	await _test_invalid_game_token_descriptor()
	await _test_online_bootstrap_requires_game_token()
	await _test_online_bootstrap_rejects_expired_game_token()
	await _test_online_bootstrap_accepts_live_game_token()
	await _test_offline_bootstrap_accepts_no_game_token()
	await _test_offline_bootstrap_accepts_a_game_token()


func _test_missing_descriptor() -> void:
	var directory := _make_temp_dir()
	var path := directory.path_join("missing.json")
	_reset_signals()
	var client := _new_client()
	var ok: bool = await client.handshake(path)
	_check(not ok, "missing descriptor is rejected")
	_check(success_signals == 0, "missing descriptor emits no success")
	_check(failure_signals == 1, "missing descriptor emits one failure")
	_check(last_failure.contains("descriptor"), "missing descriptor gives a descriptor error")
	await _free_client(client)


func _test_expired_descriptor() -> void:
	var directory := _make_temp_dir()
	var path := _write_descriptor(
		directory,
		1,
		"expired-token",
		int(Time.get_unix_time_from_system()) - 5
	)
	_reset_signals()
	var client := _new_client()
	var ok: bool = await client.handshake(path)
	_check(not ok, "expired descriptor is rejected")
	_check(success_signals == 0, "expired descriptor emits no success")
	_check(failure_signals == 1, "expired descriptor emits one failure")
	_check(last_failure.contains("expired"), "expired descriptor gives an expiry error")
	await _free_client(client)


func _test_wrong_token() -> void:
	var directory := _make_temp_dir()
	var expected_token := "expected-%d" % Time.get_ticks_usec()
	var wrong_token := "wrong-%d" % Time.get_ticks_usec()
	var port := _start_fake_server(expected_token)
	var path := _write_descriptor(
		directory,
		port,
		wrong_token,
		int(Time.get_unix_time_from_system()) + 60
	)
	_reset_signals()
	var client := _new_client()
	var ok: bool = await client.handshake(path)
	var hello := _finish_fake_server()

	_check(not ok, "wrong token is rejected")
	_check(success_signals == 0, "wrong token emits no success")
	_check(failure_signals == 1, "wrong token emits one failure")
	_check(last_failure.contains("denied"), "wrong token reports a denial")
	_check(not last_failure.contains(wrong_token), "failure reason does not echo the token")
	_check(hello.begins_with("HELLO " + PROTOCOL + " "), "fake server received a HELLO")
	_check(hello.split(" ", false).size() == 3, "HELLO has three fields")
	await _free_client(client)


func _test_valid_token() -> void:
	var directory := _make_temp_dir()
	var token := "valid-%d" % Time.get_ticks_usec()
	var port := _start_fake_server(token)
	var path := _write_descriptor(
		directory,
		port,
		token,
		int(Time.get_unix_time_from_system()) + 60
	)
	_reset_signals()
	var client := _new_client()
	var ok: bool = await client.handshake(path)
	var hello := _finish_fake_server()

	_check(ok, "valid descriptor and token are accepted")
	_check(success_signals == 1, "valid handshake emits one success")
	_check(failure_signals == 0, "valid handshake emits no failure")
	_check(hello.begins_with("HELLO " + PROTOCOL + " "), "fake server received a HELLO")
	_check(not last_failure.contains(token), "success path did not record a token failure")
	_check(client.game_token.is_empty(), "offline descriptor exposes no game token")
	_check(client.game_token_expires_at == 0, "offline descriptor exposes no game token expiry")
	await _free_client(client)


func _test_game_token_descriptor() -> void:
	var directory := _make_temp_dir()
	var token := "valid-%d" % Time.get_ticks_usec()
	var game_token := "game-token-%d" % Time.get_ticks_usec()
	var game_expiry := int(Time.get_unix_time_from_system()) + 60
	var port := _start_fake_server(token)
	var path := _write_descriptor(
		directory,
		port,
		token,
		int(Time.get_unix_time_from_system()) + 60,
		game_token,
		game_expiry
	)
	_reset_signals()
	var client := _new_client()
	var ok: bool = await client.handshake(path)
	var hello := _finish_fake_server()

	_check(ok, "descriptor with a game token still completes the handshake")
	_check(success_signals == 1, "game token descriptor emits one success")
	_check(client.game_token == game_token, "handoff client exposes the game token")
	_check(client.game_token_expires_at == game_expiry, "handoff client exposes the game token expiry")
	_check(hello.begins_with("HELLO " + PROTOCOL + " "), "game token is not added to HELLO")
	_check(hello.split(" ", false).size() == 3, "HELLO still has exactly three fields")
	_check(not hello.contains(game_token), "HELLO does not contain the game token")
	await _free_client(client)


func _test_invalid_game_token_descriptor() -> void:
	var directory := _make_temp_dir()
	var path := _write_malformed_game_token_descriptor(directory)
	_reset_signals()
	var client := _new_client()
	var ok: bool = await client.handshake(path)

	_check(not ok, "malformed game token field is rejected")
	_check(success_signals == 0, "malformed game token emits no success")
	_check(failure_signals == 1, "malformed game token emits one failure")
	_check(last_failure.contains("game token"), "malformed game token gives a game-token error")
	_check(client.game_token.is_empty(), "failed handshake exposes no game token")
	await _free_client(client)


func _test_online_bootstrap_requires_game_token() -> void:
	var directory := _make_temp_dir()
	var token := "missing-game-%d" % Time.get_ticks_usec()
	var port := _start_fake_server(token)
	var path := _write_descriptor(
		directory,
		port,
		token,
		int(Time.get_unix_time_from_system()) + 60
	)
	var bootstrap := _new_bootstrap()
	var error: String = await bootstrap.perform(path, "online")
	_finish_fake_server()

	_check(not error.is_empty(), "online bootstrap rejects a missing game token")
	_check(error.contains("game token"), "missing game token gives a game-token error")
	_check(bootstrap.game_token.is_empty(), "failed online bootstrap keeps no game token")
	_check(bootstrap.game_token_expires_at == 0, "failed online bootstrap keeps no game token expiry")
	await _free_client(bootstrap)


func _test_online_bootstrap_rejects_expired_game_token() -> void:
	var directory := _make_temp_dir()
	var token := "expired-game-%d" % Time.get_ticks_usec()
	var game_token := "expired-game-token-%d" % Time.get_ticks_usec()
	var port := _start_fake_server(token)
	var path := _write_descriptor(
		directory,
		port,
		token,
		int(Time.get_unix_time_from_system()) + 60,
		game_token,
		int(Time.get_unix_time_from_system()) - 5
	)
	var bootstrap := _new_bootstrap()
	var error: String = await bootstrap.perform(path, "online")
	_finish_fake_server()

	_check(not error.is_empty(), "online bootstrap rejects an expired game token")
	_check(error.contains("expired"), "expired game token gives an expiry error")
	_check(not error.contains(game_token), "expired game token error does not echo the token")
	_check(bootstrap.game_token.is_empty(), "expired game token is not exposed")
	await _free_client(bootstrap)


func _test_online_bootstrap_accepts_live_game_token() -> void:
	var directory := _make_temp_dir()
	var token := "live-game-%d" % Time.get_ticks_usec()
	var game_token := "live-game-token-%d" % Time.get_ticks_usec()
	var game_expiry := int(Time.get_unix_time_from_system()) + 60
	var port := _start_fake_server(token)
	var path := _write_descriptor(
		directory,
		port,
		token,
		int(Time.get_unix_time_from_system()) + 60,
		game_token,
		game_expiry
	)
	var bootstrap := _new_bootstrap()
	var error: String = await bootstrap.perform(path, "online")
	_finish_fake_server()

	_check(error.is_empty(), "online bootstrap accepts a live game token")
	_check(bootstrap.game_token == game_token, "online bootstrap retains the game token")
	_check(bootstrap.game_token_expires_at == game_expiry, "online bootstrap retains the game token expiry")
	await _free_client(bootstrap)


func _test_offline_bootstrap_accepts_no_game_token() -> void:
	var directory := _make_temp_dir()
	var token := "offline-game-%d" % Time.get_ticks_usec()
	var port := _start_fake_server(token)
	var path := _write_descriptor(
		directory,
		port,
		token,
		int(Time.get_unix_time_from_system()) + 60
	)
	var bootstrap := _new_bootstrap()
	var error: String = await bootstrap.perform(path, "offline")
	_finish_fake_server()

	_check(error.is_empty(), "offline bootstrap accepts a descriptor without a game token")
	_check(bootstrap.game_token.is_empty(), "offline bootstrap exposes no game token")
	_check(bootstrap.game_token_expires_at == 0, "offline bootstrap exposes no game token expiry")
	await _free_client(bootstrap)


## The launcher's offline stack still issues a real auth-service game token so
## the local authoritative server can attach a persistent character. Offline
## mode must not discard that token merely because it does not require one.
func _test_offline_bootstrap_accepts_a_game_token() -> void:
	var directory := _make_temp_dir()
	var token := "offline-live-%d" % Time.get_ticks_usec()
	var game_token := "offline-game-token-%d" % Time.get_ticks_usec()
	var game_expiry := int(Time.get_unix_time_from_system()) + 60
	var port := _start_fake_server(token)
	var path := _write_descriptor(
		directory,
		port,
		token,
		int(Time.get_unix_time_from_system()) + 60,
		game_token,
		game_expiry
	)
	var bootstrap := _new_bootstrap()
	var error: String = await bootstrap.perform(path, "offline")
	_finish_fake_server()

	_check(error.is_empty(), "offline bootstrap accepts a live game token")
	_check(bootstrap.game_token == game_token, "offline bootstrap retains the game token")
	_check(
		bootstrap.game_token_expires_at == game_expiry,
		"offline bootstrap retains the game token expiry"
	)
	await _free_client(bootstrap)


func _new_bootstrap() -> Node:
	var bootstrap: Node = HandoffBootstrapScript.new()
	add_child(bootstrap)
	return bootstrap


func _new_client() -> HandoffClient:
	var client: HandoffClient = HandoffClientScript.new()
	add_child(client)
	client.handshake_succeeded.connect(_on_success)
	client.handshake_failed.connect(_on_failure)
	return client


func _free_client(client: Node) -> void:
	client.queue_free()
	await get_tree().process_frame


func _on_success() -> void:
	success_signals += 1


func _on_failure(reason: String) -> void:
	failure_signals += 1
	last_failure = reason


func _reset_signals() -> void:
	success_signals = 0
	failure_signals = 0
	last_failure = ""


func _start_fake_server(expected_token: String) -> int:
	_fake_mutex.lock()
	_fake_port = 0
	_fake_error = ""
	_fake_hello = ""
	_fake_mutex.unlock()

	var ready := Semaphore.new()
	_fake_thread = Thread.new()
	var start_error := _fake_thread.start(_serve_fake.bind(expected_token, ready))
	_check(start_error == OK, "fake handoff server thread starts")
	if start_error != OK:
		return 0

	ready.wait()
	_fake_mutex.lock()
	var port := _fake_port
	var fake_error := _fake_error
	_fake_mutex.unlock()
	_check(fake_error.is_empty(), "fake handoff server listens on loopback")
	_check(port > 0, "fake handoff server has a port")
	return port


func _serve_fake(expected_token: String, ready: Semaphore) -> void:
	var server := TCPServer.new()
	var listen_error := server.listen(0, "127.0.0.1")
	_fake_mutex.lock()
	_fake_port = server.get_local_port() if listen_error == OK else 0
	_fake_error = "" if listen_error == OK else "listen failed: %s" % error_string(listen_error)
	_fake_mutex.unlock()
	ready.post()

	if listen_error != OK:
		return

	var deadline := Time.get_ticks_msec() + TEST_TIMEOUT_MS
	while not server.is_connection_available() and Time.get_ticks_msec() < deadline:
		OS.delay_msec(5)

	if not server.is_connection_available():
		_set_fake_error("timed out waiting for the client")
		server.stop()
		return

	var connection := server.take_connection()
	var received := PackedByteArray()
	var text := ""
	while Time.get_ticks_msec() < deadline:
		var available := connection.get_available_bytes()
		if available > 0:
			var chunk: Array = connection.get_partial_data(available)
			if chunk[0] != OK:
				break
			received.append_array(chunk[1])
			text = received.get_string_from_utf8()
			if text.contains("\n"):
				break
		OS.delay_msec(5)

	_fake_mutex.lock()
	_fake_hello = text.strip_edges()
	_fake_mutex.unlock()

	var fields := text.strip_edges().split(" ", false)
	var accepted := (
		fields.size() == 3
		and fields[0] == "HELLO"
		and fields[1] == PROTOCOL
		and fields[2] == expected_token
	)
	connection.put_data(("OK\n" if accepted else "DENY\n").to_utf8_buffer())
	OS.delay_msec(20)
	connection.disconnect_from_host()
	server.stop()


func _finish_fake_server() -> String:
	if _fake_thread != null:
		_fake_thread.wait_to_finish()
		_fake_thread = null
	_fake_mutex.lock()
	var hello := _fake_hello
	var fake_error := _fake_error
	_fake_mutex.unlock()
	_check(fake_error.is_empty(), "fake handoff server completed without error")
	return hello


func _set_fake_error(message: String) -> void:
	_fake_mutex.lock()
	_fake_error = message
	_fake_mutex.unlock()


func _write_descriptor(
	directory: String,
	port: int,
	token: String,
	expires_at: int,
	game_token := "",
	game_token_expires_at := 0
) -> String:
	var payload := {
		"version": 1,
		"port": port,
		"token": token,
		"protocol": PROTOCOL,
		"expires_at": expires_at,
	}
	if not game_token.is_empty():
		payload["game_token"] = game_token
		payload["game_token_expires_at"] = game_token_expires_at
	return _write_payload(directory, payload)


func _write_malformed_game_token_descriptor(directory: String) -> String:
	return _write_payload(directory, {
		"version": 1,
		"port": 1,
		"token": "unused-token",
		"protocol": PROTOCOL,
		"expires_at": int(Time.get_unix_time_from_system()) + 60,
		"game_token": 42,
		"game_token_expires_at": int(Time.get_unix_time_from_system()) + 60,
	})


func _write_payload(directory: String, payload: Dictionary) -> String:
	var path := directory.path_join("handoff.json")
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		_check(false, "test descriptor is written")
		return ""
	file.store_string(JSON.stringify(payload) + "\n")
	file.close()
	return path


func _make_temp_dir() -> String:
	var directory := OS.get_temp_dir().path_join(
		"rpg-godot-handoff-smoke-%d-%d" % [Time.get_ticks_usec(), randi()]
	)
	var create_error := DirAccess.make_dir_recursive_absolute(directory)
	if create_error != OK:
		_check(false, "temporary test directory is created")
		return OS.get_temp_dir()
	temp_dirs.append(directory)
	return directory


func _cleanup_temp_dirs() -> void:
	for directory in temp_dirs:
		var access := DirAccess.open(directory)
		if access != null:
			for file in access.get_files():
				DirAccess.remove_absolute(directory.path_join(file))
		DirAccess.remove_absolute(directory)
	temp_dirs.clear()


func _check(condition: bool, message: String) -> void:
	if condition:
		print("PASS: ", message)
	else:
		failures.append(message)
		printerr("FAIL: ", message)
