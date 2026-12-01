extends Node

## Scripted WSS client used by the process-level harness. Each scenario prints
## named PASS/FAIL lines and finishes with `CLIENT PROBE: PASS` or exits
## nonzero.
##
## Run through the harness, or directly:
##   godot --headless --path . res://tests/net/wss_client_probe.tscn -- \
##     --probe=join --url=wss://127.0.0.1:9443 --tls-unsafe

const DEFAULT_TIMEOUT := 12.0
const WAIT_STEP := 0.02

var client: NetworkClient
var scenario := ""
var target_url := ""
var allow_unsafe_tls := false
var protocol_override := NetProtocol.PROTOCOL_VERSION
var build_override := NetProtocol.BUILD_VERSION
var hold_seconds := 5.0
var overall_timeout := DEFAULT_TIMEOUT

var joined_flag := false
var welcome: Dictionary = {}
var rejection_code := ""
var rejection_message := ""
var disconnected_flag := false
var disconnect_code := -1
var disconnect_reason := ""
var seen_sequences: Array[int] = []
var lifecycle_events: Array = []
var out_of_order_snapshot := false
var last_seen_sequence := -1

var failures: Array[String] = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	await _finish()
	print("")
	if failures.is_empty():
		print("CLIENT PROBE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("CLIENT PROBE FAIL: ", failure)
		print("CLIENT PROBE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	_parse_args()
	if target_url.is_empty():
		_check(false, "probe has a server URL")
		return

	match scenario:
		"join":
			await _run_join()
		"reconnect":
			await _run_join()
		"hold":
			await _run_hold()
		"incompatible":
			await _run_incompatible()
		"timeout":
			await _run_timeout()
		"oversize":
			await _run_oversize()
		"input-rate":
			await _run_input_rate()
		"full":
			await _run_full()
		_:
			_check(false, "known probe scenario (got '%s')" % scenario)


func _connect(options: Dictionary = {}) -> void:
	client = NetworkClient.new()
	client.client_name = "probe-%s-%d" % [scenario, OS.get_process_id()]
	add_child(client)
	client.joined.connect(_on_joined)
	client.rejected.connect(_on_rejected)
	client.disconnected.connect(_on_disconnected)
	client.snapshot_applied.connect(_on_snapshot)
	client.lifecycle_received.connect(_on_lifecycle)
	var merged := {
		"allow_unsafe_tls": allow_unsafe_tls,
		"protocol": protocol_override,
		"build": build_override,
		"name": client.client_name,
	}
	for key in options:
		merged[key] = options[key]
	var error := client.connect_to(target_url, merged)
	_check(error == OK, "client connection starts (%s)" % error_string(error))


func _run_join() -> void:
	await _connect()
	await _wait_until(func() -> bool: return joined_flag or not rejection_code.is_empty(), overall_timeout)
	_check(joined_flag, "server accepts the version handshake")
	_check(rejection_code.is_empty(), "join has no rejection")
	if not joined_flag:
		return
	_check(int(welcome.get("protocol", -1)) == NetProtocol.PROTOCOL_VERSION, "welcome protocol matches")
	_check(String(welcome.get("build", "")) == NetProtocol.BUILD_VERSION, "welcome build matches")
	var rates: Dictionary = welcome.get("rates", {})
	_check(int(rates.get("simulation", 0)) == 60, "welcome advertises 60 Hz simulation")
	_check(int(rates.get("input", 0)) == 30, "welcome advertises 30 Hz input")
	_check(int(rates.get("snapshot", 0)) == 20, "welcome advertises 20 Hz snapshots")
	var slot := int(welcome.get("slot", -1))
	_check(slot >= 0 and slot < NetProtocol.MAX_PLAYERS, "welcome assigns a character slot")

	await _wait_until(
		func() -> bool: return client.snapshots_applied >= 3 or not rejection_code.is_empty(),
		overall_timeout
	)
	_check(client.snapshots_applied >= 3, "frequent-state snapshots arrive")
	_check(client.latest_snapshot_seq > 0, "snapshot sequence advances")
	_check(int(client.latest_snapshot.get("tick", 0)) > 0, "snapshot carries a live simulation tick")
	_check(not out_of_order_snapshot, "snapshot sequences are monotonic")
	_check(client.snapshots_dropped == 0, "no snapshots are dropped on a healthy link")
	_check(lifecycle_events.size() > 0, "reliable lifecycle events arrive")
	if not lifecycle_events.is_empty():
		var first_event: Dictionary = lifecycle_events[0]
		_check(
			String(first_event.get("ch", "")) == NetProtocol.CHANNEL_RELIABLE,
			"lifecycle events use the reliable channel"
		)

	await _wait_until(func() -> bool: return client.inputs_sent >= 1, 2.0)
	_check(client.inputs_sent >= 1, "client sends 30 Hz input after joining")


func _run_hold() -> void:
	await _connect()
	await _wait_until(func() -> bool: return joined_flag or not rejection_code.is_empty(), overall_timeout)
	_check(joined_flag, "hold client joins")
	if not joined_flag:
		return
	var deadline := Time.get_ticks_msec() + int(hold_seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if not rejection_code.is_empty() or disconnected_flag:
			break
		await get_tree().create_timer(WAIT_STEP).timeout
	_check(rejection_code.is_empty(), "hold client stays accepted at 30 Hz input")
	_check(client.inputs_sent > 0, "hold client sends input")
	_check(client.snapshots_applied > 0, "hold client receives snapshots")


func _run_incompatible() -> void:
	await _connect({"protocol": NetProtocol.PROTOCOL_VERSION + 1})
	await _wait_until(func() -> bool: return not rejection_code.is_empty(), overall_timeout)
	_check(rejection_code == "incompatible_protocol", "incompatible protocol is rejected")
	_check(not joined_flag, "incompatible client never receives a welcome")
	_check(not welcome.has("slot"), "incompatible client never enters a character slot")


func _run_timeout() -> void:
	await _connect({"send_hello": false})
	await _wait_until(func() -> bool: return disconnected_flag, overall_timeout)
	_check(disconnected_flag, "server closes a silent handshake")
	_check(not joined_flag, "silent handshake never receives a welcome")
	_check(
		disconnect_reason.contains("handshake")
			or disconnect_code == NetProtocol.CLOSE_POLICY
			or rejection_code == "handshake_timeout",
		"silent handshake is closed for policy"
	)
	_check(
		rejection_code.is_empty() or rejection_code == "handshake_timeout",
		"silent handshake reports the timeout reason"
	)


func _run_oversize() -> void:
	await _connect()
	await _wait_until(func() -> bool: return joined_flag or not rejection_code.is_empty(), overall_timeout)
	_check(joined_flag, "oversize probe joins before sending")
	if not joined_flag:
		return
	var padding := "x".repeat(NetProtocol.MAX_MESSAGE_BYTES + 1024)
	var error := client.send_raw_text(JSON.stringify({
		"t": "input",
		"seq": 999999,
		"padding": padding,
	}))
	_check(error == OK, "oversize probe writes the message")
	await _wait_until(func() -> bool: return disconnected_flag, overall_timeout)
	_check(disconnected_flag, "server closes a client that exceeds the message cap")


func _run_input_rate() -> void:
	await _connect()
	await _wait_until(func() -> bool: return joined_flag or not rejection_code.is_empty(), overall_timeout)
	_check(joined_flag, "input-rate probe joins before bursting")
	if not joined_flag:
		return
	for index in 60:
		client.send_input_now()
	await _wait_until(
		func() -> bool: return not rejection_code.is_empty() or disconnected_flag,
		overall_timeout
	)
	_check(rejection_code == "input_rate", "server rejects a burst above 30 Hz input")


func _run_full() -> void:
	await _connect()
	await _wait_until(
		func() -> bool: return not rejection_code.is_empty() or disconnected_flag,
		overall_timeout
	)
	_check(rejection_code == "server_full", "fifth connection receives server_full")
	_check(not joined_flag, "full server never receives a welcome")
	_check(not welcome.has("slot"), "full server never enters a character slot")


func _on_joined(message: Dictionary) -> void:
	joined_flag = true
	welcome = message
	print(
		"CLIENT JOINED ",
		JSON.stringify({
			"probe": scenario,
			"slot": message.get("slot", -1),
			"protocol": message.get("protocol", -1),
		})
	)


func _on_rejected(code: String, message: String) -> void:
	rejection_code = code
	rejection_message = message


func _on_disconnected(code: int, reason: String) -> void:
	disconnected_flag = true
	disconnect_code = code
	disconnect_reason = reason


func _on_lifecycle(message: Dictionary) -> void:
	lifecycle_events.append(message)


func _on_snapshot(snapshot: Dictionary) -> void:
	var sequence := int(snapshot.get("seq", -1))
	if sequence <= last_seen_sequence:
		out_of_order_snapshot = true
	last_seen_sequence = sequence
	seen_sequences.append(sequence)


func _finish() -> void:
	if client != null and client.state != NetworkClient.State.CLOSED:
		client.close()
		var deadline := Time.get_ticks_msec() + 1000
		while Time.get_ticks_msec() < deadline and not disconnected_flag:
			await get_tree().create_timer(WAIT_STEP).timeout


func _wait_until(predicate: Callable, seconds: float) -> void:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if bool(predicate.call()):
			return
		await get_tree().create_timer(WAIT_STEP).timeout


func _parse_args() -> void:
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--probe="):
			scenario = argument.substr("--probe=".length())
		elif argument.begins_with("--url="):
			target_url = argument.substr("--url=".length())
		elif argument.begins_with("--protocol="):
			protocol_override = int(argument.substr("--protocol=".length()))
		elif argument.begins_with("--build="):
			build_override = argument.substr("--build=".length())
		elif argument.begins_with("--hold-seconds="):
			hold_seconds = float(argument.substr("--hold-seconds=".length()))
		elif argument.begins_with("--timeout="):
			overall_timeout = float(argument.substr("--timeout=".length()))
		elif argument == "--tls-unsafe":
			allow_unsafe_tls = true


func _check(condition: bool, message: String) -> void:
	if condition:
		print("PASS: ", message)
	else:
		failures.append(message)
		printerr("FAIL: ", message)
