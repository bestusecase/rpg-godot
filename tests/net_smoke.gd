extends Node

## Protocol and channel policy tests.
## Run: godot --headless --path . res://tests/net_smoke.tscn

var failures: Array[String] = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("NET SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("NET SMOKE FAIL: ", failure)
		print("NET SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	_test_rate_targets()
	_test_message_round_trip()
	_test_message_size_limit()
	_test_hello_versions()
	_test_rejection_and_welcome()
	_test_lifecycle_message()
	_test_input_rate_limiter()
	_test_snapshot_tracker()
	_test_snapshot_message()


func _test_rate_targets() -> void:
	_check(NetProtocol.SIMULATION_HZ == 60, "authoritative simulation targets 60 Hz")
	_check(NetProtocol.INPUT_HZ == 30, "client input targets 30 Hz")
	_check(NetProtocol.SNAPSHOT_HZ == 20, "state snapshots target 20 Hz")
	_check(NetProtocol.rates()["input"] == 30, "welcome advertises the input rate")
	_check(NetProtocol.rates()["snapshot"] == 20, "welcome advertises the snapshot rate")


func _test_message_round_trip() -> void:
	var decoded := NetProtocol.decode(NetProtocol.encode({
		"t": "hello",
		"protocol": 1,
		"build": "0.1.0",
	}))
	_check(decoded.get("ok", false), "a protocol message round-trips")
	_check(decoded["message"]["t"] == "hello", "the round trip keeps the message type")


func _test_message_size_limit() -> void:
	var oversized := NetProtocol.decode("x".repeat(NetProtocol.MAX_MESSAGE_BYTES + 1))
	_check(not oversized.get("ok", true), "messages over the byte cap are rejected")
	_check(oversized.get("error", "") == "message_too_large", "oversized messages report the limit")
	_check(NetProtocol.MAX_MESSAGE_BYTES < 64 * 1024, "the message cap stays small")


func _test_hello_versions() -> void:
	var good := {
		"t": "hello",
		"protocol": NetProtocol.PROTOCOL_VERSION,
		"build": NetProtocol.BUILD_VERSION,
	}
	_check(NetProtocol.verify_hello(good) == "", "matching protocol and build are accepted")

	var bad_protocol := good.duplicate()
	bad_protocol["protocol"] = NetProtocol.PROTOCOL_VERSION + 1
	_check(
		NetProtocol.verify_hello(bad_protocol) == "incompatible_protocol",
		"an incompatible protocol is rejected"
	)

	var bad_build := good.duplicate()
	bad_build["build"] = "9.9.9"
	_check(
		NetProtocol.verify_hello(bad_build) == "incompatible_build",
		"an incompatible build is rejected"
	)

	_check(
		NetProtocol.verify_hello({"t": "input"}) == "handshake_required",
		"character entry requires the handshake first"
	)


func _test_rejection_and_welcome() -> void:
	var rejection := NetProtocol.reject("incompatible_protocol", "update required", {
		"protocol": NetProtocol.PROTOCOL_VERSION,
		"build": NetProtocol.BUILD_VERSION,
	})
	_check(rejection["t"] == "reject", "rejection uses the reject message type")
	_check(rejection["code"] == "incompatible_protocol", "rejection keeps its reason code")
	_check(rejection["ch"] == NetProtocol.CHANNEL_RELIABLE, "rejections use the reliable channel")

	var welcome := NetProtocol.welcome(2, 7)
	_check(welcome["t"] == "welcome", "welcome uses the welcome message type")
	_check(welcome["slot"] == 2, "welcome carries the assigned character slot")
	_check(welcome["connection"] == 7, "welcome carries the connection id")
	_check(welcome["ch"] == NetProtocol.CHANNEL_RELIABLE, "welcome uses the reliable channel")
	_check(welcome["rates"]["simulation"] == 60, "welcome carries all channel rates")


func _test_lifecycle_message() -> void:
	var message := NetProtocol.lifecycle("player_joined", 3, 1, 2)
	_check(message["t"] == "lifecycle", "lifecycle uses its own message type")
	_check(message["ch"] == NetProtocol.CHANNEL_RELIABLE, "lifecycle uses the reliable channel")
	_check(message["event"] == "player_joined", "lifecycle carries the event name")
	_check(message["slot"] == 1, "lifecycle carries the affected slot")


func _test_input_rate_limiter() -> void:
	var limiter := NetProtocol.RateLimiter.new(NetProtocol.INPUT_HZ, NetProtocol.INPUT_BURST)
	for index in NetProtocol.INPUT_BURST:
		_check(limiter.allow(1000), "burst input %d is allowed" % (index + 1))
	_check(not limiter.allow(1000), "input beyond the burst is rejected")

	var sustained := NetProtocol.RateLimiter.new(NetProtocol.INPUT_HZ, NetProtocol.INPUT_BURST)
	var rejected := 0
	for index in 300:
		if not sustained.allow(index * 33):
			rejected += 1
	_check(rejected == 0, "a 30 Hz input stream is accepted for five seconds")

	var refilled := NetProtocol.RateLimiter.new(NetProtocol.INPUT_HZ, NetProtocol.INPUT_BURST)
	for index in NetProtocol.INPUT_BURST:
		refilled.allow(0)
	_check(not refilled.allow(0), "an empty bucket rejects immediately")
	var accepted := 0
	for index in 30:
		if refilled.allow(1000):
			accepted += 1
	_check(accepted == 30, "one second of quiet refills one second of input")


func _test_snapshot_tracker() -> void:
	var tracker := NetProtocol.SnapshotTracker.new()
	_check(tracker.accept(1), "the first snapshot is applied")
	_check(tracker.accept(2), "a newer snapshot is applied")
	_check(not tracker.accept(2), "a duplicate snapshot is dropped")
	_check(not tracker.accept(1), "an older snapshot is dropped as stale")
	_check(tracker.latest_seq == 2, "the tracker keeps the newest sequence")
	_check(tracker.applied == 2, "the tracker counts applied snapshots")
	_check(tracker.stale == 2, "the tracker counts stale snapshots")


func _test_snapshot_message() -> void:
	var message := NetProtocol.snapshot(4, 240, [{"slot": 0, "pos": [1.0, 2.0, 3.0]}], 13, false)
	_check(message["t"] == "snapshot", "snapshots use the snapshot message type")
	_check(message["ch"] == NetProtocol.CHANNEL_STATE, "snapshots use the frequent-state channel")
	_check(message["seq"] == 4, "snapshots carry a sequence number")
	_check(message["tick"] == 240, "snapshots carry the authoritative tick")
	_check(message["players"][0]["slot"] == 0, "snapshots carry player slots")
	_check(message["enemies_alive"] == 13, "snapshots carry the shared enemy count")


func _check(condition: bool, message: String) -> void:
	if condition:
		print("PASS: ", message)
	else:
		failures.append(message)
		printerr("FAIL: ", message)
