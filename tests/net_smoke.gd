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
	_test_actor_state_names()
	_test_actor_protocol()
	_test_client_actor_registry()
	_test_input_commands()
	_test_reserved_swap_bit()
	_test_prediction_reconciliation()
	_test_presence_model()
	_test_character_protocol()
	_test_reconnect_protocol()
	_test_town_protocol()
	_test_content_protocol()
	_test_structured_logging()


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

	# The pre-entry compatibility matrix. Each rejection carries a stable
	# update-required reason and the required/allowed versions the launcher
	# explains; the old specific codes stay for protocol-1 compatibility.
	var current := good.duplicate()
	current["content_sync"] = true
	current["content_schema"] = 1
	current["content_version"] = "1.8.0"
	var current_result := NetProtocol.evaluate_hello(current, 1, NetProtocol.BUILD_VERSION, 1, "1.8.0")
	_check(bool(current_result.get("ok", false)), "the current client passes the full compatibility gate")

	var too_old := current.duplicate()
	too_old["protocol"] = 0
	var old_result := NetProtocol.evaluate_hello(too_old, 1, NetProtocol.BUILD_VERSION, 1, "1.8.0")
	_check(old_result.get("code", "") == "incompatible_protocol", "a too-old protocol is rejected")
	_check(old_result.get("reason", "") == "client_too_old", "the too-old reason is stable")
	_check(
		bool(old_result.get("extra", {}).get("update_required", false)),
		"a too-old client is told an update is required"
	)
	_check(
		int(old_result.get("extra", {}).get("required_protocol", 0)) == 1,
		"the rejection names the required protocol"
	)

	var too_new := current.duplicate()
	too_new["protocol"] = 2
	var new_result := NetProtocol.evaluate_hello(too_new, 1, NetProtocol.BUILD_VERSION, 1, "1.8.0")
	_check(new_result.get("code", "") == "incompatible_protocol", "a too-new protocol is rejected")
	_check(new_result.get("reason", "") == "client_too_new", "the too-new reason is stable")

	var bad_schema := current.duplicate()
	bad_schema["content_schema"] = 2
	var content_result := NetProtocol.evaluate_hello(
		bad_schema, 1, NetProtocol.BUILD_VERSION, 1, "1.8.0"
	)
	_check(content_result.get("code", "") == "incompatible_content", "an incompatible content schema is rejected")
	_check(content_result.get("reason", "") == "content_schema_mismatch", "the content reason is stable")
	_check(
		int(content_result.get("extra", {}).get("required_content_schema", 0)) == 1,
		"the rejection names the required content schema"
	)

	var stale_unsynced := current.duplicate()
	stale_unsynced["content_sync"] = false
	stale_unsynced["content_version"] = "1.7.0"
	var stale_result := NetProtocol.evaluate_hello(
		stale_unsynced, 1, NetProtocol.BUILD_VERSION, 1, "1.8.0"
	)
	_check(
		stale_result.get("code", "") == "incompatible_content"
			and stale_result.get("reason", "") == "content_version_mismatch",
		"a non-syncing stale content version is rejected"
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

	# Reconnect grace reserves the exact identity for the same logical actor.
	var released := registry.release_for_reconnect(third.actor_id)
	_check(released != null, "a disconnect can release an actor for reconnect")
	_check(
		registry.has_reconnect_reservation(third.actor_id)
			and not registry.has_actor(third.actor_id),
		"a reserved ID is inactive but still owned by its character"
	)
	var next := registry.register(NetProtocol.ACTOR_KIND_STORM, ArrowStorm.new())
	_check(next.actor_id == 4, "a reserved ID is never handed to a different actor")
	var restored := registry.reattach(
		third.actor_id, NetProtocol.ACTOR_KIND_STORM, third.node
	)
	_check(
		restored != null and restored.actor_id == third.actor_id,
		"reattach restores the reserved identity"
	)
	_check(
		not registry.has_reconnect_reservation(third.actor_id),
		"reattaching consumes the reservation"
	)
	registry.unregister(third.actor_id)
	next.node.free()

	_check(NetProtocol.validate_actor_record({}) != "", "records without actor_id are rejected")
	var node_named := record.duplicate(true)
	node_named["name"] = "PlazaGrunt1"
	var encoded := NetProtocol.encode(node_named)
	_check("PlazaGrunt1" in encoded, "test fixture proves the wire check inspects keys")
	_check(not _wire_clean(node_named), "node names fail the identity-free wire check")

	arrow.free()
	storm.free()
	third.node.free()


func _test_actor_state_names() -> void:
	var player_states := [
		PlayerCharacter.State.NORMAL,
		PlayerCharacter.State.DODGE,
		PlayerCharacter.State.SKILL,
		PlayerCharacter.State.DEAD,
	]
	var player_names := ["normal", "dodge", "skill", "dead"]
	for index in range(player_states.size()):
		_check(
			ActorRegistry.player_state_name(player_states[index]) == player_names[index],
			"player state %d serializes as '%s'" % [player_states[index], player_names[index]]
		)
	_check(ActorRegistry.player_state_name(999) == "unknown", "unknown player states are explicit")

	var enemy_states := [
		EnemyCharacter.State.CHASE,
		EnemyCharacter.State.WINDUP,
		EnemyCharacter.State.ACTIVE,
		EnemyCharacter.State.RECOVER,
		EnemyCharacter.State.STUN,
		EnemyCharacter.State.CARRIED,
		EnemyCharacter.State.DEAD,
		EnemyCharacter.State.IDLE,
		EnemyCharacter.State.RETURN,
	]
	var enemy_names := [
		"chase", "windup", "active", "recover", "stun",
		"carried", "dead", "idle", "return",
	]
	for index in range(enemy_states.size()):
		_check(
			ActorRegistry.enemy_state_name(enemy_states[index]) == enemy_names[index],
			"enemy state %d serializes as '%s'" % [enemy_states[index], enemy_names[index]]
		)
	_check(ActorRegistry.enemy_state_name(999) == "unknown", "unknown enemy states are explicit")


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
	_check(_actor_record_keys_ok(record), "actor records use only the allowed wire keys")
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
		2, "enemy", "grunt", Vector3(5.0, 0.0, 0.0), Vector3.ZERO, true, "stun", 80.0, 80.0,
		{"status": {
			"weakness_ms": 4200,
			"stun_ms": 600,
			"knockback": [9.0, 0.0, 0.0],
			"carried": false,
			"carrier": 1,
		}}
	)
	registry.apply_world_state({"seq": 10, "actors": [player, enemy]}, 1000)
	_check(registry.count() == 2, "world state builds the client actor set")
	_check(registry.world_states_applied == 1, "world state applies are counted")
	_check(registry.player_actor_ids() == [1], "client registry exposes actor IDs by kind")
	_check(registry.count_kind("enemy") == 1, "client registry counts enemies")
	var status_actor := registry.get_actor(2)
	_check(
		status_actor != null
			and int(status_actor.status.get("weakness_ms", 0)) == 4200
			and int(status_actor.status.get("stun_ms", 0)) == 600
			and int(status_actor.status.get("carrier", -1)) == 1,
		"the client mirrors authoritative weakness, stun, and carrier status"
	)

	_check(
		registry.apply_snapshot({"seq": 11, "actors": [player, player, enemy]}, 1010),
		"a newer snapshot applies"
	)
	_check(registry.duplicate_records == 1, "duplicate actor IDs inside a snapshot are detected")
	_check(registry.count() == 2, "a duplicate record does not create a second actor")
	_check(
		not registry.apply_snapshot({"seq": 11, "actors": [player]}, 1020),
		"a duplicate snapshot sequence is rejected"
	)
	_check(registry.stale_snapshots == 1, "duplicate snapshot sequences are counted")
	_check(
		not registry.apply_snapshot({"seq": 9, "actors": [player]}, 1030),
		"a stale snapshot sequence is rejected"
	)
	_check(registry.stale_snapshots == 2, "stale snapshot sequences are counted")

	var spawned := NetProtocol.actor(
		3, "arrow", "bow", Vector3(1.0, 0.0, 0.0), Vector3(0.0, 0.0, 45.0), true, "flying"
	)
	registry.apply_event(NetProtocol.actor_event("spawn", spawned), 1040)
	_check(registry.count() == 3 and registry.has_actor(3), "a reliable spawn adds the actor")

	registry.apply_event(NetProtocol.actor_event("death", enemy), 1050)
	var dead := registry.get_actor(2)
	_check(dead != null and not dead.alive, "a reliable death marks the actor dead")
	_check(dead.state == "dead", "a death event reports the dead state")

	registry.apply_event(NetProtocol.actor_event("despawn", spawned), 1060)
	_check(not registry.has_actor(3), "a reliable despawn removes the actor")
	registry.apply_event(NetProtocol.actor_event("despawn", spawned), 1070)
	_check(registry.unknown_actor_events == 1, "a despawn for a missing actor is detected")
	registry.apply_event(NetProtocol.actor_event("spawn", player), 1080)
	_check(registry.duplicate_spawn_events == 1, "a duplicate spawn event is detected")

	registry.apply_snapshot({"seq": 12, "actors": [player]}, 1090)
	_check(registry.missing_removals == 1, "actors missing from a snapshot converge away")
	_check(not registry.has_actor(2), "the missing dead enemy is removed")
	registry.apply_snapshot({"seq": 13, "actors": [player, spawned]}, 1100)
	_check(registry.reuse_violations == 1, "an ID at or below the high-water mark cannot return")
	_check(not registry.has_actor(3), "a reused ID is not resurrected")

	# The interpolation segment is refreshed once per delay window and advances
	# from the current sampled point toward the server-provided target.
	var moved := NetProtocol.actor(
		1, "player", "player_default", Vector3(2.0, 0.0, 0.0), Vector3(1.0, 0.0, 0.0), true, "normal", 100.0, 100.0
	)
	registry.apply_snapshot({"seq": 14, "actors": [moved]}, 1200)
	var start := registry.get_interpolation(1, 1200)
	_check(start["previous"] == Vector3.ZERO, "interpolation keeps the previous position")
	_check(start["current"] == Vector3(2.0, 0.0, 0.0), "interpolation keeps the current position")
	_check(start["target"] == Vector3(2.1, 0.0, 0.0), "the server interpolation target is exposed")
	_check(start["delay_ms"] == 100, "interpolation delay defaults to 100 ms")
	_check(start["position"] == Vector3.ZERO, "interpolation starts where the previous segment ended")
	var midpoint := registry.get_interpolation(1, 1250)
	_check(
		midpoint["position"].is_equal_approx(Vector3(1.05, 0.0, 0.0)),
		"interpolation advances toward the server target"
	)

	var moved_again := NetProtocol.actor(
		1, "player", "player_default", Vector3(3.0, 0.0, 0.0), Vector3(1.0, 0.0, 0.0), true, "normal", 100.0, 100.0
	)
	registry.apply_snapshot({"seq": 15, "actors": [moved_again]}, 1230)
	var continued := registry.get_interpolation(1, 1250)
	_check(
		continued["position"].is_equal_approx(Vector3(1.05, 0.0, 0.0)),
		"a snapshot before the delay horizon does not reset the active target"
	)
	_check(continued["target"] == Vector3(3.1, 0.0, 0.0), "the latest server target is exposed")
	var reached := registry.get_interpolation(1, 1300)
	_check(
		reached["position"].is_equal_approx(Vector3(2.1, 0.0, 0.0)),
		"interpolation reaches the target at the delay horizon"
	)
	_check(reached["alpha"] == 1.0, "interpolation alpha reaches one at the target horizon")

	registry.apply_snapshot({"seq": 16, "actors": [moved_again]}, 1300)
	var restarted := registry.get_interpolation(1, 1350)
	_check(
		restarted["position"].is_equal_approx(Vector3(2.6, 0.0, 0.0)),
		"a new delay window interpolates from the reached target"
	)

	# A monotonic high-water mark cannot forget an old ID, regardless of how
	# many later actors spawn and despawn.
	for next_id in range(4, 305):
		var transient := NetProtocol.actor(
			next_id, "arrow", "bow", Vector3.ZERO, Vector3.ZERO, true, "flying"
		)
		registry.apply_event(NetProtocol.actor_event("spawn", transient), 1400 + next_id)
		registry.apply_event(NetProtocol.actor_event("despawn", transient), 1401 + next_id)
	_check(registry.highest_actor_id_seen >= 304, "the never-reuse high-water mark advances")
	registry.apply_snapshot({"seq": 17, "actors": [player, spawned]}, 2000)
	_check(registry.reuse_violations == 2, "an old despawned ID is still detected after 300 actors")
	_check(registry.stale_snapshots == 2, "stale snapshot diagnostics stay stable")
	_check(registry.unknown_actor_events == 1, "unknown event diagnostics stay stable")

	registry.set_interpolation_delay_ms(50)
	_check(registry.get_interpolation(1)["delay_ms"] == 50, "interpolation delay changes per client")


func _test_input_commands() -> void:
	var command := NetProtocol.input_command(
		7, 420, Vector2(0.5, 0.5), Vector2(1.25, -0.1), NetProtocol.INPUT_BUTTON_JUMP
	)
	_check(command["seq"] == 7, "input commands carry a sequence number")
	_check(command["tick"] == 420, "input commands carry a client tick")
	_check(not command.has("pos"), "input commands never carry a position")
	_check(
		NetProtocol.validate_input_command(command, 6, 400) == "",
		"a valid command passes server validation"
	)
	_check(
		NetProtocol.validate_input_command(command, 7, 400) == "stale",
		"a duplicate sequence is classified as stale, not an error"
	)
	var gap := NetProtocol.input_command(
		700, 420, Vector2.ZERO, Vector2.ZERO, 0
	)
	_check(
		NetProtocol.validate_input_command(gap, 6, 400) == "input_sequence_gap",
		"an impossible sequence jump is rejected"
	)
	var future := NetProtocol.input_command(
		8, 900, Vector2.ZERO, Vector2.ZERO, 0
	)
	_check(
		NetProtocol.validate_input_command(future, 7, 400) == "input_tick_ahead",
		"a command tick far ahead of the server is rejected"
	)
	var with_position := command.duplicate(true)
	with_position["pos"] = [1.0, 2.0, 3.0]
	_check(
		NetProtocol.validate_input_command(with_position, 6, 400) == "untrusted_position",
		"a client-supplied position is rejected"
	)
	for outcome_key in ["carry", "carried", "carrier", "stun_time", "knockback", "weakness"]:
		var with_outcome := command.duplicate(true)
		with_outcome[outcome_key] = 1
		_check(
			NetProtocol.validate_input_command(with_outcome, 6, 400) == "untrusted_outcome",
			"a client-supplied %s field is rejected" % outcome_key
		)
	var fast := NetProtocol.input_command(
		8, 420, Vector2(8.0, 8.0), Vector2.ZERO, 0
	)
	_check(
		NetProtocol.validate_input_command(fast, 7, 400) == "impossible_movement",
		"a movement vector above unit length is impossible"
	)
	var bad_look := NetProtocol.input_command(
		8, 420, Vector2.ZERO, Vector2(NAN, 0.0), 0
	)
	_check(
		NetProtocol.validate_input_command(bad_look, 7, 400) == "invalid_look",
		"a non-finite look angle is rejected"
	)

	var newest := NetProtocol.input_command(9, 420, Vector2.ZERO, Vector2.ZERO, 0)
	var older := NetProtocol.input_command(8, 418, Vector2.ZERO, Vector2.ZERO, 0)
	var oldest := NetProtocol.input_command(7, 416, Vector2.ZERO, Vector2.ZERO, 0)
	var message := NetProtocol.input_message([newest, older, oldest])
	_check(message["t"] == "input", "input messages use the input type")
	_check(message["ch"] == NetProtocol.CHANNEL_RELIABLE, "input rides the reliable channel")
	_check(message["seq"] == 9, "the message advertises the newest sequence")
	_check(message["cmds"].size() == 3, "input messages repeat the redundancy window")
	var extracted := NetProtocol.extract_input_commands(message)
	_check(extracted["ok"], "redundant commands are extracted")
	_check(
		extracted["commands"].size() == 3
			and int(extracted["commands"][0]["seq"]) == 7
			and int(extracted["commands"][2]["seq"]) == 9,
		"redundant commands are returned oldest first"
	)

	# Legacy clients still send a single top-level command.
	var legacy := {
		"t": "input", "seq": 10, "tick": 420,
		"move": [0.0, 1.0], "look": [0.0, 0.0], "buttons": 0,
	}
	var legacy_extracted := NetProtocol.extract_input_commands(legacy)
	_check(
		legacy_extracted["ok"] and legacy_extracted["commands"].size() == 1,
		"the legacy single-command input message still parses"
	)
	_check(
		NetProtocol.validate_input_command(legacy, 9, 400) == "",
		"the legacy input command still validates"
	)

	var oversized_window: Array = []
	for index in NetProtocol.INPUT_MAX_REDUNDANCY + 1:
		oversized_window.append(NetProtocol.input_command(
			index + 1, 420, Vector2.ZERO, Vector2.ZERO, 0
		))
	_check(
		not NetProtocol.extract_input_commands({"t": "input", "cmds": oversized_window})["ok"],
		"a redundant window above the cap is rejected"
	)


func _test_reserved_swap_bit() -> void:
	# The former swap button keeps its protocol value so the wire format does
	# not renumber, but it no longer maps to a player intent or weapon change.
	_check(NetProtocol.INPUT_BUTTON_SWAP == 16, "the former swap button keeps its reserved bit")
	_check(
		NetProtocol.button_bit(&"swap_weapon") == NetProtocol.INPUT_BUTTON_SWAP,
		"the protocol still documents the reserved swap bit"
	)
	_check(
		not ActorIntent.ACTIONS.has(&"swap_weapon"),
		"the player intent stream no longer samples swap"
	)
	_check(
		ActorIntent.bit_for(&"swap_weapon") == 0,
		"the reserved protocol bit maps to no player intent"
	)
	var state := PlayerInputState.new()
	state.apply_command({"buttons": NetProtocol.INPUT_BUTTON_SWAP})
	state.begin_tick()
	_check(
		state.just_pressed(NetProtocol.INPUT_BUTTON_SWAP),
		"the reserved bit still round-trips through the input state"
	)
	var intent := ActorIntent.new()
	for action in ActorIntent.ACTIONS:
		intent.press_action(action)
	_check(
		not intent.is_pressed(ActorIntent.SWAP_WEAPON),
		"pressing every sampled intent action never sets the reserved swap bit"
	)


func _test_prediction_reconciliation() -> void:
	var predicted := MovementPrediction.new()
	predicted.reset(Vector3.ZERO)
	var server := MovementPrediction.new()
	server.reset(Vector3.ZERO)
	var deltas := 1.0 / float(NetProtocol.INPUT_HZ)
	var now := 1000
	var render_step_max := 0.0
	var correction_snap_max := 0.0
	var last_render := predicted.render_position(now)
	var delivered := 0
	var server_positions := {}

	for sequence in range(1, 91):
		var command := NetProtocol.input_command(
			sequence,
			sequence * 2,
			Vector2(0.0, 1.0),
			Vector2.ZERO,
			NetProtocol.INPUT_BUTTON_SPRINT if sequence > 30 else 0
		)
		now += int(deltas * 1000.0)
		predicted.push_command(command, deltas, now)
		server.push_command(command, deltas, now)
		server_positions[sequence] = server.position

		# Five snapshots out of every six are delivered, and every third
		# delivery carries a duplicate of an older snapshot. The stale snapshot
		# must not rewind the acknowledgement or replay old history.
		if sequence % 6 == 5:
			continue
		var ack := maxi(sequence - 2, 0)
		var authoritative: Vector3 = server_positions.get(ack, server.position)
		# Small server-side collision/grounding correction, not a teleport.
		var jitter := Vector3(sin(float(sequence)) * 0.05, 0.0, 0.0)
		if sequence % 3 == 0:
			var before_correction := predicted.render_position(now)
			predicted.apply_authoritative(
				{"pos": [authoritative.x + jitter.x, 0.0, authoritative.z]},
				ack,
				now
			)
			var after_correction := predicted.render_position(now)
			correction_snap_max = maxf(
				correction_snap_max,
				after_correction.distance_to(before_correction)
			)
			delivered += 1
		if sequence % 3 == 1 and delivered > 0:
			# Duplicate/stale snapshot: same or older ack, older position.
			var stale_ack := maxi(ack - 1, 0)
			var stale_position: Vector3 = server_positions.get(stale_ack, authoritative)
			predicted.apply_authoritative(
				{"pos": [stale_position.x - 0.2, 0.0, stale_position.z]},
				stale_ack,
				now
			)
		var render := predicted.render_position(now)
		render_step_max = maxf(render_step_max, render.distance_to(last_render))
		last_render = render

	# Drain the final snapshot.
	predicted.apply_authoritative(
		{"pos": [server.position.x, 0.0, server.position.z]},
		90,
		now + 500
	)
	_check(
		predicted.pending_commands() == 0,
		"the acknowledged command history drains"
	)
	_check(
		predicted.position.distance_to(server.position) < 0.05,
		"prediction and the authoritative model agree at the end of the run"
	)
	_check(
		predicted.max_correction < 1.0,
		"corrections stay small under delayed and duplicated snapshots"
	)
	_check(
		correction_snap_max < 0.001,
		"a correction itself is continuous at the instant it is applied"
	)
	_check(
		render_step_max < 0.6,
		"rendered motion stays bounded between commands (%.3f m)" % render_step_max
	)
	_check(predicted.corrections > 0, "the reconciliation path actually ran")
	_check(
		server.position.z < -5.0,
		"the scripted command stream actually moved the model"
	)


func _test_presence_model() -> void:
	var registry := ClientActorRegistry.new(100)
	var local_record := NetProtocol.actor(
		1, "player", "player_default", Vector3.ZERO, Vector3.ZERO, true, "normal",
		72.0, 100.0, {"player_slot": 0, "player_name": "LocalHero"}
	)
	var teammate_record := NetProtocol.actor(
		2, "player", "player_default", Vector3(2.0, 0.0, 0.0), Vector3.ZERO, true,
		"normal", 41.0, 100.0, {"player_slot": 1, "player_name": "Teammate"}
	)
	registry.apply_world_state({"seq": 1, "actors": [local_record, teammate_record]}, 1000)

	var presence := ClientPresence.new()
	presence.bind_local(1, 0, "LocalHero")
	var teammates := presence.teammates(registry)
	_check(teammates.size() == 1, "the local actor is excluded from the teammate roster")
	_check(int(teammates[0]["actor_id"]) == 2, "the teammate is identified by actor ID")
	_check(String(teammates[0]["name"]) == "Teammate", "teammate names are replicated")
	_check(float(teammates[0]["health"]) == 41.0, "teammate health is replicated")
	var local := presence.local_entry(registry)
	_check(int(local["actor_id"]) == 1, "the local HUD binds only the local actor")
	_check(float(local["health"]) == 72.0, "the local health value comes from the local actor")

	# The HUD roster must never overwrite the local health bar with a remote
	# value, and the local row is not duplicated in the teammate list.
	var hud := Hud.new()
	add_child(hud)
	hud.set_health(72.0, 100.0)
	hud.set_presence(teammates)
	_check(is_equal_approx(hud.health_bar.value, 72.0), "presence rows leave the local health bar alone")
	_check(hud.presence_rows.size() == 1, "the HUD shows one teammate row")
	hud.set_presence([])
	_check(hud.presence_rows.is_empty(), "the teammate roster clears when alone")
	hud.queue_free()


func _wire_clean(message: Dictionary) -> bool:
	var encoded := NetProtocol.encode(message)
	if "res://" in encoded or "NodePath" in encoded or "instance_id" in encoded:
		return false
	for key in ["\"name\":", "\"node\":", "\"path\":"]:
		if key in encoded:
			return false
	if message.has("actor") and typeof(message["actor"]) == TYPE_DICTIONARY:
		if not _actor_record_keys_ok(message["actor"]):
			return false
	if message.has("actors") and typeof(message["actors"]) == TYPE_ARRAY:
		for record in message["actors"]:
			if typeof(record) != TYPE_DICTIONARY or not _actor_record_keys_ok(record):
				return false
	return true


func _actor_record_keys_ok(record: Dictionary) -> bool:
	for key in record:
		if key not in NetProtocol.ACTOR_RECORD_KEYS:
			return false
	for key in [
		"actor_id", "kind", "content_id", "pos", "vel", "target", "alive", "state"
	]:
		if not record.has(key):
			return false
	return true


func _test_character_protocol() -> void:
	# Optional authenticated-entry fields are additive within protocol 1.
	var authenticated_hello := {
		"t": "hello",
		"protocol": NetProtocol.PROTOCOL_VERSION,
		"build": NetProtocol.BUILD_VERSION,
		"game_token": "opaque-game-token",
		"character_id": 7,
	}
	_check(
		NetProtocol.verify_hello(authenticated_hello) == "",
		"an authenticated hello stays compatible with protocol 1"
	)

	var welcome := NetProtocol.welcome(0, 4, 15, {
		"id": 7, "name": "Ayla", "body_color": "#aabbcc",
	})
	_check(welcome["character"]["id"] == 7, "welcome carries the authenticated character id")
	_check(welcome["character"]["name"] == "Ayla", "welcome carries the character name")
	_check(not welcome.has("state"), "welcome never carries durable gameplay state")
	_check(
		not NetProtocol.welcome(0, 4, 15).has("character"),
		"an offline welcome omits the optional character identity"
	)

	var saved := NetProtocol.character_saved(true, {"id": 7, "name": "Ayla"})
	_check(saved["t"] == "character_saved", "save acknowledgements use their own message type")
	_check(saved["ch"] == NetProtocol.CHANNEL_RELIABLE, "save acknowledgements are reliable")
	_check(saved["ok"] == true, "a successful save reports ok")
	var failed := NetProtocol.character_saved(false, {}, "invalid_game_token", "expired")
	_check(failed["ok"] == false and failed["code"] == "invalid_game_token", "failures carry a stable code")

	var switched := NetProtocol.character_switched(true, {"id": 8}, 21, 1)
	_check(switched["t"] == "character_switch_result", "switch results use their own message type")
	_check(switched["actor_id"] == 21 and switched["slot"] == 1, "a switch reports the new stable actor")
	_check(
		NetProtocol.character_switched(false, {}, -1, -1, "character_online", "online")["ok"] == false,
		"a rejected switch reports ok false"
	)

	var waypoints := [{
		"id": "town_spawn",
		"name": "Town Spawn",
		"position": [44.0, 0.05, 14.0],
	}]
	var death := NetProtocol.player_death(3, 21, 0, "harbour", {
		"id": 7, "name": "Ayla", "body_color": "#aabbcc",
	}, true, false, waypoints)
	_check(death["t"] == "player_death", "temporary death screens use their own message type")
	_check(death["ch"] == NetProtocol.CHANNEL_RELIABLE, "temporary death screens are reliable")
	_check(death["death_id"] == 3 and death["cause"] == "harbour", "the death screen carries id and cause")
	_check(death["can_respawn"], "the temporary death screen offers a respawn")
	_check(not death["can_switch"], "the death screen does not offer a character switch")
	_check(
		death["waypoints"][0]["id"] == "town_spawn",
		"the death screen carries the server-owned waypoint list"
	)
	_check(not death.has("archived"), "the death screen no longer reports a dead archive")
	_check(
		NetProtocol.player_death(4, 21, 0, "not_a_cause")["cause"] == "combat",
		"an unknown death cause falls back to combat"
	)
	var respawned := NetProtocol.player_respawned(
		true, 25, 0, Vector3(1.0, 2.0, 3.0), {"id": 7, "name": "Ayla"}
	)
	_check(respawned["t"] == "player_respawned", "respawn replies use their own message type")
	_check(respawned["ok"] and respawned["actor_id"] == 25, "a respawn reports its fresh stable actor")
	_check(respawned["position"] == [1.0, 2.0, 3.0], "a respawn reports the server placement")
	_check(
		NetProtocol.player_respawned(false, -1, -1, Vector3.ZERO, {}, "not_dead", "alive")["ok"] == false,
		"a rejected respawn reports ok false and a stable code"
	)

	var cleaned := CharacterStore.whitelist_state({
		"health": 55.0,
		"position": [1.0, 2.0, 3.0],
		"equipped_weapon_id": "bow",
		"skill_cooldowns": {"evasive_shot": 1234, "Bad ID": 9},
		"dodge_charges": 99,
		"deaths": 2,
		"played_seconds": 12.5,
		"combo_index": 4,
		"animation": "attack_2",
		"input_buffer": [1, 2],
	})
	_check(cleaned["health"] == 55.0, "durable health survives the persistence whitelist")
	_check(cleaned["equipped_weapon_id"] == "bow", "a valid weapon stable ID survives the whitelist")
	_check(not cleaned["skill_cooldowns"].has("Bad ID"), "malformed cooldown IDs are dropped")
	_check(cleaned["dodge_charges"] == 64, "dodge charges are clamped to the documented maximum")
	for transient in ["combo_index", "animation", "input_buffer"]:
		_check(not cleaned.has(transient), "transient '%s' never crosses the persistence seam" % transient)


## Ephemeral reconnect capability and reserved-identity resume (#89). The
## protocol stays additive within version 1.
func _test_reconnect_protocol() -> void:
	_check(NetProtocol.RECONNECT_GRACE_MS == 10_000, "the reconnect grace contract is ten seconds")
	var token := NetProtocol.generate_reconnect_token()
	_check(token.length() == 64, "a reconnect token carries 256 bits as hex")
	_check(
		NetProtocol.generate_reconnect_token() != token,
		"each reconnect token is fresh"
	)
	var hashed := NetProtocol.hash_reconnect_token(token)
	_check(hashed.length() == 64 and hashed != token, "only a SHA-256 hash is stored for the token")

	var welcome := NetProtocol.welcome(0, 9, 21, {}, token)
	_check(welcome["reconnect_token"] == token, "welcome carries the owner's reconnect token")
	_check(
		int(welcome["reconnect_grace_ms"]) == NetProtocol.RECONNECT_GRACE_MS,
		"welcome advertises the grace window"
	)
	_check(
		not NetProtocol.welcome(0, 9, 21).has("reconnect_token"),
		"a welcome without a session omits the reconnect token"
	)

	var record := NetProtocol.actor(
		1, NetProtocol.ACTOR_KIND_PLAYER, "player_default",
		Vector3.ZERO, Vector3.ZERO, true, "normal", 100.0, 100.0
	)
	var rejoin := NetProtocol.actor_event("spawn", record, true)
	_check(rejoin["event"] == "spawn" and bool(rejoin["rejoin"]), "a rejoin spawn is marked")
	_check(
		not NetProtocol.actor_event("spawn", record).has("rejoin"),
		"an ordinary spawn stays unchanged"
	)

	var registry := ClientActorRegistry.new(100)
	registry.apply_event(NetProtocol.actor_event("spawn", record), 1000)
	registry.apply_event(NetProtocol.actor_event("despawn", record), 1010)
	registry.apply_event(NetProtocol.actor_event("spawn", record, true), 1020)
	_check(registry.has_actor(1), "a rejoin spawn restores the reserved actor ID")
	_check(registry.rejoin_spawns == 1, "a rejoin spawn is counted separately")
	_check(registry.reuse_violations == 0, "a rejoin spawn is not a reuse violation")
	registry.apply_event(NetProtocol.actor_event("despawn", record), 1030)
	registry.apply_event(NetProtocol.actor_event("spawn", record), 1040)
	_check(registry.reuse_violations == 1, "an unmarked old-ID spawn is still a reuse violation")
	_check(not registry.has_actor(1), "an unmarked reuse is not resurrected")


## Versioned shared town state (#90). The clear deadline and authored enemy
## slots are additive within protocol 1 and ride both in full world state and
## frequent snapshots.
func _test_town_protocol() -> void:
	var slot := NetProtocol.town_enemy_slot(
		3, "archer", Vector3(1.0, 2.0, 3.0), true, 42, Vector3(4.0, 5.0, 6.0)
	)
	_check(slot["slot"] == 3 and slot["content_id"] == "archer", "town slots carry stable index and content ID")
	_check(slot["post"] == [1.0, 2.0, 3.0], "town slots round-trip the authored post")
	_check(slot["alive"] and slot["actor_id"] == 42, "live town slots carry the stable actor ID")
	_check(slot["pos"] == [4.0, 5.0, 6.0], "live town slots carry the authoritative position")
	_check(
		not NetProtocol.town_enemy_slot(0, "grunt", Vector3.ZERO, false).has("actor_id"),
		"dead town slots omit the actor ID"
	)
	_check(
		not NetProtocol.town_enemy_slot(0, "grunt", Vector3.ZERO, false).has("pos"),
		"dead town slots omit the live position"
	)

	var body := NetProtocol.town_snapshot(
		NetProtocol.TOWN_PHASE_COUNTDOWN, 1_800_000, 1_740_000, [slot]
	)
	_check(body["version"] == NetProtocol.TOWN_STATE_VERSION, "town snapshots carry a version")
	_check(body["phase"] == NetProtocol.TOWN_PHASE_COUNTDOWN, "town snapshots carry the clear phase")
	_check(body["respawn_at_ms"] - body["server_now_ms"] == 60_000, "town snapshots carry the absolute deadline")
	_check(body["enemies"].size() == 1, "town snapshots carry the enemy slots")

	var transition := NetProtocol.town_state(body)
	_check(transition["t"] == "town_state", "town transitions use their own message type")
	_check(transition["ch"] == NetProtocol.CHANNEL_RELIABLE, "town transitions are reliable")
	_check(transition["version"] == NetProtocol.TOWN_STATE_VERSION, "town transitions stay versioned")

	var world := NetProtocol.world_state(9, 480, [], [], 0, true, body)
	_check(world["town"]["respawn_at_ms"] == 1_800_000, "world state round-trips the clear deadline")
	var snapshot := NetProtocol.snapshot(10, 481, [], 0, true, [], {}, body)
	_check(snapshot["town"]["enemies"].size() == 1, "snapshots round-trip the enemy slots")
	_check(
		not NetProtocol.world_state(9, 480, [], [], 0, false).has("town"),
		"a caller without town state keeps the old wire shape"
	)
	_check(
		not NetProtocol.snapshot(10, 481, [], 0, false).has("town"),
		"a snapshot without town state keeps the old wire shape"
	)


func _test_content_protocol() -> void:
	var advertisement := NetProtocol.content_advertisement("1.9.0", "abc123", "deadbeef", 1)
	var welcome := NetProtocol.welcome(0, 3, 42, {}, "", NetProtocol.RECONNECT_GRACE_MS, advertisement)
	_check(welcome["content"]["version"] == "1.9.0", "welcome carries the active content version")
	_check(welcome["content"]["fingerprint"] == "abc123", "welcome carries the manifest fingerprint")
	_check(
		not NetProtocol.welcome(0, 3, 42).has("content"),
		"a caller without content keeps the old welcome shape"
	)

	var offer := NetProtocol.content_offer("1.9.0", "abc123", 4, 24000, "update")
	_check(offer["t"] == "content_offer", "content offers use their own message type")
	_check(offer["ch"] == NetProtocol.CHANNEL_RELIABLE, "content offers use the reliable channel")
	_check(offer["chunks"] == 4, "content offers report the chunk count")
	var chunk := NetProtocol.content_chunk("1.9.0", 2, "AAAA")
	_check(chunk["index"] == 2, "content chunks carry their index")
	_check(chunk["version"] == "1.9.0", "content chunks name the version")
	var ready := NetProtocol.content_ready("1.9.0", "abc123", false, "content_incompatible", "no")
	_check(ready["ok"] == false, "content ready carries the staging verdict")
	_check(ready["code"] == "content_incompatible", "content ready carries a stable failure code")
	var activate := NetProtocol.content_activate("1.9.0", "abc123", 4620)
	_check(activate["tick"] == 4620, "content activation carries the shared tick")
	var ack := NetProtocol.content_ack("1.9.0", "abc123")
	_check(ack["fingerprint"] == "abc123", "content ack echoes the fingerprint")
	_check(NetProtocol.content_request()["t"] == "content_request", "late joins can request content")

	var decoded := NetProtocol.decode(NetProtocol.encode(offer))
	_check(decoded.get("ok", false), "content messages round-trip through JSON")
	_check(
		decoded["message"]["fingerprint"] == "abc123",
		"the content fingerprint survives the wire"
	)


func _test_structured_logging() -> void:
	var line := StructuredLog.format_line("rpg-godot-server", "server_ready", {
		"players": 0,
		"session_token": "SESSION-SECRET",
		"game_token": "GAME-SECRET",
		"reconnect_token": "RECONNECT-SECRET",
		"join_code": "JOIN-SECRET",
		"authorization": "Bearer HEADER-SECRET",
		"cookie": "COOKIE-SECRET",
		"message": "password=PASSWORD-SECRET token=URL-SECRET",
		"nested": {"api_key": "API-SECRET", "safe": "visible"},
	})
	var decoded: Variant = JSON.parse_string(line)
	_check(typeof(decoded) == TYPE_DICTIONARY, "structured logs are one JSON object")
	if typeof(decoded) != TYPE_DICTIONARY:
		return
	var record: Dictionary = decoded
	_check(record.get("service", "") == "rpg-godot-server", "structured log names the service")
	_check(record.get("event", "") == "server_ready", "structured log names the event")
	_check(record.has("timestamp") and record.has("level"), "structured log carries time and level")
	for secret in [
		"SESSION-SECRET", "GAME-SECRET", "RECONNECT-SECRET", "JOIN-SECRET",
		"HEADER-SECRET", "COOKIE-SECRET", "PASSWORD-SECRET", "URL-SECRET", "API-SECRET",
	]:
		_check(not line.contains(secret), "structured log redacts %s" % secret)
	_check(
		str(record.get("nested", {}).get("safe", "")) == "visible",
		"structured log keeps non-secret nested fields"
	)


func _check(condition: bool, message: String) -> void:
	if condition:
		print("PASS: ", message)
	else:
		failures.append(message)
		printerr("FAIL: ", message)
