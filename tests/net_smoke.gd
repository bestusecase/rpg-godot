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
	_test_actor_registry()
	_test_actor_protocol()
	_test_client_actor_registry()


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

	var seeded := NetProtocol.SnapshotTracker.new()
	seeded.seed(5)
	_check(seeded.latest_seq == 5, "world state seeds the snapshot sequence")
	_check(not seeded.accept(5), "a snapshot at the world-state sequence is stale")
	_check(seeded.accept(6), "the next snapshot after world state is applied")


func _test_snapshot_message() -> void:
	var message := NetProtocol.snapshot(4, 240, [{"slot": 0, "pos": [1.0, 2.0, 3.0]}], 13, false)
	_check(message["t"] == "snapshot", "snapshots use the snapshot message type")
	_check(message["ch"] == NetProtocol.CHANNEL_STATE, "snapshots use the frequent-state channel")
	_check(message["seq"] == 4, "snapshots carry a sequence number")
	_check(message["tick"] == 240, "snapshots carry the authoritative tick")
	_check(message["players"][0]["slot"] == 0, "snapshots carry player slots")
	_check(message["enemies_alive"] == 13, "snapshots carry the shared enemy count")
	_check(message["ended"] == false, "snapshots keep the run outcome flag")
	_check(message["actors"] is Array and message["actors"].is_empty(), "snapshots accept actor records")


func _test_actor_registry() -> void:
	var registry := ActorRegistry.new()
	var arrow := ArrowProjectile.new()
	arrow.content_id = &"bow"
	var storm := ArrowStorm.new()
	storm.content_id = &"arrow_storm"

	var first := registry.register(NetProtocol.ACTOR_KIND_ARROW, arrow)
	_check(first != null and first.actor_id == 1, "the first actor gets actor_id 1")
	_check(
		registry.register(NetProtocol.ACTOR_KIND_ARROW, arrow) == first,
		"registering the same node twice keeps one identity"
	)
	var second := registry.register(NetProtocol.ACTOR_KIND_STORM, storm)
	_check(second.actor_id == 2, "actor IDs are monotonic per registration")
	_check(registry.count() == 2, "the registry counts live actors")

	var record := registry.record(first)
	_check(record["actor_id"] == 1, "actor records carry the stable actor_id")
	_check(record["kind"] == NetProtocol.ACTOR_KIND_ARROW, "actor records carry the kind")
	_check(record["content_id"] == "bow", "actor records carry the stable content ID")
	_check(NetProtocol.validate_actor_record(record) == "", "generated actor records are valid")
	_check(record.has("target"), "actor records carry an interpolation target")

	registry.unregister(first.actor_id)
	_check(not registry.has_actor(first.actor_id), "unregister removes the actor")
	var third := registry.register(NetProtocol.ACTOR_KIND_STORM, ArrowStorm.new())
	_check(third.actor_id == 3, "despawned actor IDs are never reused")
	_check(registry.last_issued_id() == 3, "the registry reports the last issued ID")

	_check(NetProtocol.validate_actor_record({}) != "", "records without actor_id are rejected")
	var node_named := record.duplicate(true)
	node_named["name"] = "PlazaGrunt1"
	var encoded := NetProtocol.encode(node_named)
	_check("PlazaGrunt1" in encoded, "test fixture proves the wire check inspects keys")
	_check(not _wire_clean(node_named), "node names fail the identity-free wire check")

	arrow.free()
	storm.free()
	third.node.free()


func _test_actor_protocol() -> void:
	var record := NetProtocol.actor(
		7,
		NetProtocol.ACTOR_KIND_PLAYER,
		"player_default",
		Vector3(1.0, 2.0, 3.0),
		Vector3(0.0, 0.0, 1.0),
		true,
		"normal",
		100.0,
		100.0,
		{"player_slot": 0, "weapon_id": "bow"}
	)
	_check(NetProtocol.validate_actor_record(record) == "", "a generated actor record validates")
	_check(record["pos"] == [1.0, 2.0, 3.0], "actor positions are serialized as three floats")
	_check(record["target"][2] > record["pos"][2], "the interpolation target follows velocity")

	var spawn := NetProtocol.actor_event("spawn", record)
	_check(spawn["t"] == "actor_event", "actor events use their own message type")
	_check(spawn["ch"] == NetProtocol.CHANNEL_RELIABLE, "actor events use the reliable channel")
	_check(spawn["event"] == "spawn", "actor events carry the event name")
	_check(spawn["actor"]["actor_id"] == 7, "actor events carry the full actor record")

	var world := NetProtocol.world_state(9, 480, [], [record], 13, false)
	_check(world["t"] == "world_state", "world state uses its own message type")
	_check(world["ch"] == NetProtocol.CHANNEL_RELIABLE, "world state uses the reliable channel")
	_check(world["seq"] == 9, "world state seeds the snapshot sequence")
	_check(world["actors"].size() == 1, "world state carries the full actor set")
	_check(world["enemies_alive"] == 13, "world state carries the world counters")

	var snapshot := NetProtocol.snapshot(10, 481, [], 13, false, [record])
	_check(snapshot["actors"].size() == 1, "snapshots carry actor records")
	_check(snapshot["ch"] == NetProtocol.CHANNEL_STATE, "snapshots stay on the state channel")

	var welcome := NetProtocol.welcome(2, 7, 42)
	_check(welcome["actor_id"] == 42, "welcome reports the joining actor's stable ID")
	var join := NetProtocol.lifecycle("player_joined", 7, 2, 3, 42)
	_check(join["actor_id"] == 42, "lifecycle join links routing metadata to the actor ID")

	for message in [spawn, world, snapshot, welcome, join]:
		_check(_wire_clean(message), "%s has no node paths or instance IDs" % message["t"])


func _test_client_actor_registry() -> void:
	var registry := ClientActorRegistry.new(100)
	var player := NetProtocol.actor(
		1, "player", "player_default", Vector3.ZERO, Vector3.ZERO, true, "normal", 100.0, 100.0
	)
	var enemy := NetProtocol.actor(
		2, "enemy", "grunt", Vector3(5.0, 0.0, 0.0), Vector3.ZERO, true, "idle", 80.0, 80.0
	)
	registry.apply_world_state({"seq": 10, "actors": [player, enemy]})
	_check(registry.count() == 2, "world state builds the client actor set")
	_check(registry.world_states_applied == 1, "world state applies are counted")
	_check(registry.player_actor_ids() == [1], "client registry exposes actor IDs by kind")
	_check(registry.count_kind("enemy") == 1, "client registry counts enemies")

	registry.apply_snapshot({"seq": 11, "actors": [player, player, enemy]})
	_check(registry.duplicate_records == 1, "duplicate actor IDs inside a snapshot are detected")
	_check(registry.count() == 2, "a duplicate record does not create a second actor")

	var spawned := NetProtocol.actor(
		3, "arrow", "bow", Vector3(1.0, 0.0, 0.0), Vector3(0.0, 0.0, 45.0), true, "flying"
	)
	registry.apply_event(NetProtocol.actor_event("spawn", spawned))
	_check(registry.count() == 3 and registry.has_actor(3), "a reliable spawn adds the actor")

	registry.apply_event(NetProtocol.actor_event("death", enemy))
	var dead := registry.get_actor(2)
	_check(dead != null and not dead.alive, "a reliable death marks the actor dead")
	_check(dead.state == "dead", "a death event reports the dead state")

	registry.apply_event(NetProtocol.actor_event("despawn", spawned))
	_check(not registry.has_actor(3), "a reliable despawn removes the actor")
	registry.apply_event(NetProtocol.actor_event("despawn", spawned))
	_check(registry.unknown_actor_events == 1, "a despawn for a missing actor is detected")
	registry.apply_event(NetProtocol.actor_event("spawn", player))
	_check(registry.duplicate_spawn_events == 1, "a duplicate spawn event is detected")

	registry.apply_snapshot({"seq": 12, "actors": [player]})
	_check(registry.missing_removals == 1, "actors missing from a snapshot converge away")
	_check(not registry.has_actor(2), "the missing dead enemy is removed")
	registry.apply_snapshot({"seq": 13, "actors": [player, spawned]})
	_check(registry.despawned_sightings == 1, "a despawned ID reappearing is detected")
	_check(not registry.has_actor(3), "a despawned ID is not resurrected")

	var moved := NetProtocol.actor(
		1, "player", "player_default", Vector3(2.0, 0.0, 0.0), Vector3(1.0, 0.0, 0.0), true, "normal", 100.0, 100.0
	)
	registry.apply_snapshot({"seq": 14, "actors": [moved]})
	var actor := registry.get_actor(1)
	var interpolation := registry.get_interpolation(1, actor.updated_ms)
	_check(interpolation["previous"] == Vector3.ZERO, "interpolation keeps the previous position")
	_check(interpolation["current"] == Vector3(2.0, 0.0, 0.0), "interpolation keeps the current position")
	_check(interpolation["delay_ms"] == 100, "interpolation delay is configurable")
	_check(interpolation["position"] == Vector3.ZERO, "interpolation starts at the previous position")
	var finished := registry.get_interpolation(1, actor.updated_ms + 100)
	_check(finished["position"] == Vector3(2.0, 0.0, 0.0), "interpolation reaches the current position")
	_check(finished["target"] == Vector3(2.1, 0.0, 0.0), "the server interpolation target is exposed")

	registry.set_interpolation_delay_ms(50)
	_check(registry.get_interpolation(1)["delay_ms"] == 50, "interpolation delay changes per client")


func _wire_clean(message: Dictionary) -> bool:
	var encoded := NetProtocol.encode(message)
	if "res://" in encoded or "NodePath" in encoded or "instance_id" in encoded:
		return false
	for key in ["\"name\":", "\"node\":", "\"path\":"]:
		if key in encoded:
			return false
	return true


func _check(condition: bool, message: String) -> void:
	if condition:
		print("PASS: ", message)
	else:
		failures.append(message)
		printerr("FAIL: ", message)
