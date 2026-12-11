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
var expect_content_version := ""

var joined_flag := false
var welcome: Dictionary = {}
var rejection_code := ""
var rejection_message := ""
var disconnected_flag := false
var disconnect_code := -1
var disconnect_reason := ""
var seen_sequences: Array[int] = []
var lifecycle_events: Array = []
var world_state: Dictionary = {}
var world_state_count := 0
var snapshot_before_world_state := false
var expected_existing_players := 0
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
		"actors":
			await _run_actors()
		"content":
			await _run_content()
		"late-join":
			await _run_actors(true)
		"fight":
			await _run_fight()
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
	client.world_state_applied.connect(_on_world_state)
	client.content_applied.connect(_on_content_applied)
	client.content_staged.connect(_on_content_staged)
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
	_check(
		String(client.rejection.get("reason", "")) == "client_too_new"
			and bool(client.rejection.get("update_required", false)),
		"incompatible protocol carries the update-required reason matrix"
	)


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


## Two-client synchronized reload (#107). Each process records the version it
## activated; the harness runs two of these together and injects a compatible
## candidate and then an incompatible one through the data-deploy state pointer.
func _run_content() -> void:
	await _connect({"sync_content": true})
	await _wait_until(
		func() -> bool: return joined_flag or not rejection_code.is_empty(),
		overall_timeout
	)
	_check(joined_flag, "content client joins before negotiating")
	if not joined_flag:
		return
	_check(client.sync_content, "content negotiation is enabled")
	var deadline := Time.get_ticks_msec() + int(maxf(hold_seconds, 1.0) * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if client.content_version == expect_content_version:
			break
		await get_tree().create_timer(WAIT_STEP).timeout
	_check(
		not expect_content_version.is_empty() \
			and client.content_version == expect_content_version,
		"client activates the negotiated version '%s'" % expect_content_version
	)
	_check(client.content_offers_received >= 1, "client receives the pack offer")
	_check(client.content_ready_sent >= 1, "client acknowledges a staged pack")
	_check(client.content_manifest_bytes > 0, "client receives the manifest and resources")
	_check(client.content_activations >= 1, "client publishes only on server activation")

	# Observe the mismatch window: the harness points the deploy state at a
	# protocol-2 pack after the activation above. The server must keep it
	# staged and this client must stay connected on the compatible version.
	var settle_deadline := Time.get_ticks_msec() + 3000
	while Time.get_ticks_msec() < settle_deadline:
		await get_tree().create_timer(WAIT_STEP).timeout
	_check(
		client.content_version == expect_content_version,
		"client keeps the previous compatible version after a mismatch"
	)
	_check(
		not client.content_versions.has("2.0.0"),
		"client never activates the incompatible protocol-2 pack"
	)
	_check(rejection_code.is_empty(), "mismatch handling does not reject the client")
	_check(not disconnected_flag, "mismatch handling does not drop the client")


func _run_actors(require_existing_player := false) -> void:
	await _connect()
	await _wait_until(func() -> bool: return joined_flag or not rejection_code.is_empty(), overall_timeout)
	_check(joined_flag, "actor probe joins")
	if not joined_flag:
		return
	var own_actor := int(welcome.get("actor_id", -1))
	_check(own_actor > 0, "welcome assigns a stable actor ID")
	await _wait_until(
		func() -> bool:
			return not world_state.is_empty() and client.snapshots_applied >= 2,
		overall_timeout
	)
	_check(not world_state.is_empty(), "reliable world state arrives")
	_check(world_state_count == 1, "world state is sent once per join")
	_check(not snapshot_before_world_state, "world state precedes regular snapshots")
	_check(
		String(world_state.get("ch", "")) == NetProtocol.CHANNEL_RELIABLE,
		"world state uses the reliable channel"
	)
	var records: Array = world_state.get("actors", [])
	_check(records.size() >= 14, "world state carries every enemy and the player")
	var found_self := false
	var other_players := 0
	for record in records:
		if typeof(record) != TYPE_DICTIONARY:
			continue
		_check(NetProtocol.validate_actor_record(record) == "", "world-state actor record is valid")
		var actor_id := int(record.get("actor_id", -1))
		if actor_id == own_actor:
			found_self = true
		elif String(record.get("kind", "")) == NetProtocol.ACTOR_KIND_PLAYER:
			other_players += 1
	_check(found_self, "world state includes the joining actor")
	_check(
		other_players >= expected_existing_players,
		"world state includes %d existing player(s)" % expected_existing_players
	)
	if require_existing_player:
		_check(other_players >= 1, "late join sees an existing player actor")

	var snapshot_actors: Array = client.latest_snapshot.get("actors", [])
	_check(not snapshot_actors.is_empty(), "snapshots carry actor records")
	_check(_snapshot_has_actor(snapshot_actors, own_actor), "snapshots include the local actor")
	_check(
		client.actor_registry.count() >= 14 + expected_existing_players,
		"client registry converges on the replicated actors"
	)
	_check(
		client.actor_registry.player_actor_ids().size() >= 1 + expected_existing_players,
		"client registry exposes player actor IDs"
	)
	_check(client.actor_registry.duplicate_records == 0, "no duplicate actor IDs arrive")
	_check(client.actor_registry.unknown_actor_events == 0, "all actor events name known actors")
	_check(client.actor_registry.missing_removals == 0, "snapshots converge without missing actors")
	_check(client.actor_registry.stale_snapshots == 0, "no stale snapshot reaches the registry")
	_check(client.actor_registry.reuse_violations == 0, "no actor ID is ever reused")
	var interpolation := client.get_interpolation(own_actor)
	_check(not interpolation.is_empty(), "the client exposes an interpolation target")
	_check(int(interpolation.get("delay_ms", 0)) == 100, "interpolation delay defaults to 100 ms")
	_check(_wire_clean(world_state), "world state wire payload has no node identity")
	_check(_wire_clean(client.latest_snapshot), "snapshot wire payload has no node identity")


## Fights a real enemy over WSS: walk toward the nearest enemy (switching to the
## next when a wall stops the walk), swing at it, and prove from replicated state
## alone that the server applied damage to an enemy and that an enemy fought back
## with a windup telegraph.
func _run_fight() -> void:
	await _connect()
	await _wait_until(func() -> bool: return joined_flag or not rejection_code.is_empty(), overall_timeout)
	_check(joined_flag, "fight probe joins")
	if not joined_flag:
		return
	var own_actor := int(welcome.get("actor_id", -1))
	await _wait_until(
		func() -> bool: return client.snapshots_applied >= 2 and not _enemy_ids().is_empty(),
		overall_timeout
	)
	_check(not _enemy_ids().is_empty(), "the world holds an enemy to fight")
	if _enemy_ids().is_empty():
		return
	var ctx := {
		"presses": 0, "target": _nearest_enemy(own_actor, []),
		"tried": [], "anchor": Vector3.ZERO, "anchor_ms": Time.get_ticks_msec(),
	}
	client.set_command_source(func() -> Dictionary:
		return _fight_command(own_actor, ctx)
	)
	var saw_windup := false
	var damaged := -1
	var deadline := Time.get_ticks_msec() + int(maxf(hold_seconds, 10.0) * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if client.awaiting_respawn:
			client.request_respawn("")
		for actor_id in _enemy_ids():
			if client.get_actor(actor_id).state == "windup":
				saw_windup = true
		damaged = int(client.combat.last_damage.get("target", -1))
		if client.combat.damage_events_applied > 0 and damaged != own_actor and saw_windup:
			break
		await get_tree().create_timer(WAIT_STEP).timeout
	client.set_command_source(Callable())
	_check(client.combat.damage_events_applied > 0, "the server reported a damage event to the fighter")
	var is_hurt_enemy := func() -> bool:
		var victim := client.get_actor(damaged)
		return victim != null and victim.kind == NetProtocol.ACTOR_KIND_ENEMY \
			and (not victim.alive or victim.health < victim.max_health)
	await _wait_until(is_hurt_enemy, 2.0)
	_check(is_hurt_enemy.call(), "the fought enemy lost health on the server")
	_check(saw_windup, "an enemy showed a windup telegraph during the fight")


func _enemy_ids() -> Array[int]:
	var ids: Array[int] = []
	for actor_id in client.get_actor_ids():
		var actor := client.get_actor(actor_id)
		if actor != null and actor.kind == NetProtocol.ACTOR_KIND_ENEMY and actor.alive:
			ids.append(actor_id)
	return ids


func _nearest_enemy(own_actor: int, excluded: Array) -> int:
	var me := client.get_actor(own_actor)
	var best := -1
	var best_distance := INF
	for actor_id in _enemy_ids():
		if excluded.has(actor_id):
			continue
		var distance := client.get_actor(actor_id).position.distance_to(me.position)
		if distance < best_distance:
			best_distance = distance
			best = actor_id
	return best


## Faces the target, walks until in reach, then taps the attack button (the
## server swings on a press edge, so it alternates). A walk that makes no
## progress for two seconds moves on to the next-nearest enemy.
func _fight_command(own_actor: int, ctx: Dictionary) -> Dictionary:
	var idle := {"move": Vector2.ZERO, "look": Vector2.ZERO, "buttons": 0}
	var me := client.get_actor(own_actor)
	var enemy := client.get_actor(int(ctx["target"]))
	if me == null or client.awaiting_respawn:
		return idle
	var position: Vector3 = client.get_prediction_state().get("position", me.position)
	if enemy == null or not enemy.alive:
		ctx["target"] = _nearest_enemy(own_actor, ctx["tried"])
		return idle
	var now := Time.get_ticks_msec()
	if position.distance_to(ctx["anchor"]) > 0.6:
		ctx["anchor"] = position
		ctx["anchor_ms"] = now
	elif now - int(ctx["anchor_ms"]) > 2000:
		ctx["tried"].append(int(ctx["target"]))
		ctx["target"] = _nearest_enemy(own_actor, ctx["tried"])
		ctx["anchor_ms"] = now
		return idle
	var offset := enemy.position - position
	offset.y = 0.0
	var yaw := atan2(-offset.x, -offset.z)
	if offset.length() > 2.0:
		return {"move": Vector2(0.0, 1.0), "look": Vector2(yaw, 0.0), "buttons": 0}
	ctx["anchor_ms"] = now
	ctx["presses"] = int(ctx["presses"]) + 1
	var buttons: int = NetProtocol.INPUT_BUTTON_ATTACK if int(ctx["presses"]) % 2 == 0 else 0
	return {"move": Vector2.ZERO, "look": Vector2(yaw, 0.0), "buttons": buttons}


func _snapshot_has_actor(records: Array, actor_id: int) -> bool:
	for record in records:
		if typeof(record) == TYPE_DICTIONARY and int(record.get("actor_id", -1)) == actor_id:
			return true
	return false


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


func _on_content_staged(version: String, ok: bool, code: String) -> void:
	print("CONTENT STAGED ", JSON.stringify({
		"version": version,
		"ok": ok,
		"code": code,
	}))


func _on_content_applied(version: String, fingerprint: String) -> void:
	print("CONTENT ACTIVE ", JSON.stringify({
		"version": version,
		"fingerprint": fingerprint,
	}))


func _on_world_state(message: Dictionary) -> void:
	world_state = message
	world_state_count += 1


func _on_snapshot(snapshot: Dictionary) -> void:
	if world_state.is_empty():
		snapshot_before_world_state = true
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
		elif argument.begins_with("--expect-existing-players="):
			expected_existing_players = int(
				argument.substr("--expect-existing-players=".length())
			)
		elif argument.begins_with("--expect-content-version="):
			expect_content_version = argument.substr(
				"--expect-content-version=".length()
			)
		elif argument == "--tls-unsafe":
			allow_unsafe_tls = true


func _check(condition: bool, message: String) -> void:
	if condition:
		print("PASS: ", message)
	else:
		failures.append(message)
		printerr("FAIL: ", message)
