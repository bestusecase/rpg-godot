extends Node

## Movement authority and presence acceptance test (#82).
##
## Starts the real town simulation and GameServer, then uses real
## NetworkClients to prove:
## - sequenced commands move the authoritative body with no client position,
## - delayed, duplicated, and out-of-order inputs still converge,
## - the local prediction rewinds/replays without a visible snap,
## - remote players interpolate at the intended buffer,
## - the HUD presence model excludes the local actor and exposes teammate
##   names and health,
## - the server rejects impossible movement and any client-supplied position.
##
## Run: godot --headless --path . res://tests/movement_authority_smoke.tscn

const TownScript = preload("res://scripts/town.gd")

const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0

var town: LevelSimulation
var server: GameServer
var clients: Array[NetworkClient] = []
var failures: Array[String] = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("MOVEMENT AUTHORITY SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("MOVEMENT AUTHORITY SMOKE FAIL: ", failure)
		print("MOVEMENT AUTHORITY SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	await _start_world()
	if server == null:
		return

	var local := await _connect_client("movement-local", {
		"auto_input": true,
		"synthetic_move": Vector2(0.0, 1.0),
		"input_delay_ms": 70,
		"duplicate_inputs": true,
		"reorder_inputs": true,
	})
	var remote := await _connect_client("movement-remote", {"auto_input": false})
	if local == null or remote == null:
		return

	await _test_authoritative_movement(local)
	await _test_prediction_convergence(local)
	await _test_responsive_controls(local)
	await _test_remote_interpolation(local, remote)
	await _test_presence(local, remote)
	await _test_rejected_commands(local)

	await _shutdown()


func _start_world() -> void:
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	for enemy in town.enemies:
		enemy.set_physics_process(false)
	server = GameServer.new()
	server.simulation = town
	add_child(server)
	var error := server.start({
		"bind": "127.0.0.1",
		"port": 0,
		"handshake_timeout": 2.0,
	})
	_check(error == OK, "real GameServer starts on loopback (%s)" % error_string(error))
	await _wait(0.1)


func _connect_client(label: String, options: Dictionary) -> NetworkClient:
	var client := NetworkClient.new()
	client.client_name = label
	clients.append(client)
	add_child(client)
	var merged := {"name": label}
	for key in options:
		merged[key] = options[key]
	var error := client.connect_to(
		"ws://127.0.0.1:%d" % server.get_actual_port(),
		merged
	)
	_check(error == OK, "%s connection starts (%s)" % [label, error_string(error)])
	await _wait_until(
		func() -> bool:
			return client.state == NetworkClient.State.JOINED \
				or client.state == NetworkClient.State.CLOSED,
		DEFAULT_TIMEOUT
	)
	_check(client.state == NetworkClient.State.JOINED, "%s joins the real server" % label)
	_check(client.rejection_code.is_empty(), "%s is not rejected" % label)
	if client.state != NetworkClient.State.JOINED:
		return null
	await _wait_until(
		func() -> bool: return not client.latest_world_state.is_empty(),
		DEFAULT_TIMEOUT
	)
	return client


func _test_authoritative_movement(client: NetworkClient) -> void:
	var slot := int(client.welcome.get("slot", -1))
	var body: PlayerCharacter = town.player_slots.get(slot)
	_check(body != null, "the server owns the client's authoritative body")
	if body == null:
		return
	var start := body.global_position
	await _wait_until(
		func() -> bool:
			return server.describe()["metrics"]["input_commands"] >= 10,
		DEFAULT_TIMEOUT
	)
	await _wait(1.2)
	if not is_instance_valid(body):
		_check(false, "the authoritative body stays alive under valid commands")
		return
	var moved := body.global_position - start
	_check(
		Vector2(moved.x, moved.z).length() > 1.0,
		"sequenced commands move the authoritative body (%.2f m)"
			% Vector2(moved.x, moved.z).length()
	)
	_check(moved.z < -0.5, "forward intent moves the body along its look direction")
	_check(
		absf(moved.x) < absf(moved.z),
		"sideways drift stays small against the commanded forward axis"
	)
	var metrics: Dictionary = server.describe()["metrics"]
	_check(int(metrics["input_rejections"]) == 0, "valid commands never trip input rejection")
	_check(int(metrics["input_duplicates"]) > 0, "duplicated and reordered commands are ignored, not fatal")
	_check(client.rejection_code.is_empty(), "the lossy test client stays connected")
	_check(client.snapshots_dropped == 0, "snapshots stay monotonic on the lossy link")


func _test_prediction_convergence(client: NetworkClient) -> void:
	# Sample the render position every physics frame. Corrections must be spread
	# over the smoothing window: a visible snap would show up as one large step.
	var last_render: Vector3 = client.prediction.render_position(Time.get_ticks_msec())
	var max_step := 0.0
	var samples := 0
	var deadline := Time.get_ticks_msec() + 1500
	while Time.get_ticks_msec() < deadline:
		await get_tree().physics_frame
		var now := Time.get_ticks_msec()
		var render: Vector3 = client.prediction.render_position(now)
		max_step = maxf(max_step, render.distance_to(last_render))
		last_render = render
		samples += 1
	_check(samples > 30, "prediction sampled across many physics frames")
	_check(max_step < 0.5, "corrections never snap the rendered position (%.3f m)" % max_step)

	await _wait_until(
		func() -> bool: return client.prediction.last_acked_seq >= 5,
		DEFAULT_TIMEOUT
	)
	_check(
		client.prediction.last_acked_seq >= 5,
		"server acknowledges the newest applied input sequence"
	)
	_check(
		client.prediction.pending_commands() <= NetProtocol.INPUT_REDUNDANCY + 1,
		"prediction replays only the unacknowledged command window"
	)
	_check(
		client.prediction.last_error < 0.35,
		"prediction converges to the authoritative position (%.3f m)"
			% client.prediction.last_error
	)
	_check(
		client.prediction.max_correction < 1.5,
		"server corrections stay within the smoothing budget (%.3f m)"
			% client.prediction.max_correction
	)


func _test_responsive_controls(client: NetworkClient) -> void:
	var slot := int(client.welcome.get("slot", -1))
	var body: PlayerCharacter = town.player_slots.get(slot)
	_check(body != null, "the responsive-controls body is still alive")
	if body == null:
		return

	# Sprint is a held button; the authoritative body must reach sprint speed.
	var controls := {
		"move": Vector2(0.0, 1.0),
		"buttons": NetProtocol.INPUT_BUTTON_SPRINT,
	}
	client.set_command_source(func() -> Dictionary: return controls)
	await _wait(0.8)
	var speed := Vector2(body.velocity.x, body.velocity.z).length()
	_check(
		speed > body.walk_speed + 0.5,
		"sprint commands reach sprint speed under injected latency (%.2f m/s)" % speed
	)

	# Dodge is an edge-triggered button delivered in the same command stream.
	controls["buttons"] = NetProtocol.INPUT_BUTTON_DODGE | NetProtocol.INPUT_BUTTON_SPRINT
	await _wait_until(
		func() -> bool: return body.state == PlayerCharacter.State.DODGE,
		2.0
	)
	_check(
		body.state == PlayerCharacter.State.DODGE,
		"dodge commands enter the authoritative dodge state"
	)
	controls["buttons"] = 0
	await _wait_until(
		func() -> bool:
			return body.state == PlayerCharacter.State.NORMAL and body.is_on_floor(),
		3.0
	)

	# Jump is edge-triggered too and must launch the body promptly.
	controls["buttons"] = NetProtocol.INPUT_BUTTON_JUMP
	await _wait_until(
		func() -> bool: return body.velocity.y > 0.1 or not body.is_on_floor(),
		2.0
	)
	_check(
		body.velocity.y > 0.1 or not body.is_on_floor(),
		"jump commands launch the authoritative body"
	)
	controls["buttons"] = 0
	await _wait_until(func() -> bool: return body.is_on_floor(), 3.0)
	# Restore the steady forward walk for the remaining interpolation checks.
	controls["move"] = Vector2(0.0, 1.0)
	client.set_command_source(func() -> Dictionary:
		return {"move": Vector2(0.0, 1.0), "look": Vector2.ZERO, "buttons": 0}
	)


func _test_remote_interpolation(local: NetworkClient, remote: NetworkClient) -> void:
	var local_actor := int(local.welcome.get("actor_id", -1))
	await _wait_until(
		func() -> bool: return remote.actor_registry.has_actor(local_actor),
		DEFAULT_TIMEOUT
	)
	_check(remote.actor_registry.has_actor(local_actor), "remote client mirrors the moving player")
	var actor := remote.actor_registry.get_actor(local_actor)
	if actor == null or actor.interpolation_started_ms < 0:
		_check(false, "remote actor has an active interpolation segment")
		return
	var base := actor.interpolation_started_ms
	var first := remote.get_interpolation(local_actor, base + 20)
	var second := remote.get_interpolation(local_actor, base + 70)
	_check(not first.is_empty(), "remote actor exposes an interpolation segment")
	if first.is_empty() or second.is_empty():
		return
	_check(
		int(first.get("delay_ms", 0)) == NetProtocol.INTERPOLATION_DELAY_MS,
		"remote interpolation uses the intended 100 ms buffer"
	)
	_check(
		(first["position"] as Vector3).distance_to(second["position"]) > 0.01,
		"remote interpolation advances between snapshots"
	)
	_check(
		float(second.get("alpha", 0.0)) > float(first.get("alpha", 0.0)),
		"interpolation alpha advances toward the server target"
	)


func _test_presence(local: NetworkClient, remote: NetworkClient) -> void:
	var local_actor := int(local.welcome.get("actor_id", -1))
	var remote_actor := int(remote.welcome.get("actor_id", -1))
	var local_teammates := local.get_teammates()
	var remote_teammates := remote.get_teammates()
	_check(
		not _contains_actor(local_teammates, local_actor),
		"the local actor is never listed as its own teammate"
	)
	_check(
		_contains_actor(local_teammates, remote_actor),
		"the local HUD sees the teammate by actor ID"
	)
	var teammate := _entry_for(local_teammates, remote_actor)
	_check(
		String(teammate.get("name", "")) == "movement-remote",
		"teammate names come from the replicated player name"
	)
	_check(
		float(teammate.get("health", -1.0)) == 100.0,
		"teammate health is replicated for the roster"
	)
	var local_entry := local.get_local_presence()
	_check(
		int(local_entry.get("actor_id", -1)) == local_actor,
		"the local HUD binds the local actor record only"
	)
	_check(
		String(local_entry.get("name", "")) == "movement-local",
		"the local HUD shows the local player name"
	)
	_check(
		not _contains_actor(remote_teammates, remote_actor),
		"each client excludes its own actor from its roster"
	)
	_check(
		_contains_actor(remote_teammates, local_actor),
		"the remote client sees the moving player as its teammate"
	)


func _test_rejected_commands(moving_client: NetworkClient) -> void:
	# The server never trusts a client position, even an unused one.
	var position_attacker := await _connect_client("movement-position", {"auto_input": false})
	if position_attacker != null:
		var tick := town.simulation_ticks
		position_attacker.send_raw_text(NetProtocol.encode({
			"t": "input",
			"seq": 1,
			"tick": tick,
			"move": [0.0, 0.0],
			"look": [0.0, 0.0],
			"buttons": 0,
			"pos": [0.0, 0.0, 0.0],
		}))
		await _wait_until(
			func() -> bool: return not position_attacker.rejection_code.is_empty(),
			DEFAULT_TIMEOUT
		)
		_check(
			position_attacker.rejection_code == "untrusted_position",
			"a client-supplied position is rejected as untrusted"
		)
		_check(
			not position_attacker.welcome.is_empty()
				or position_attacker.rejection_code == "untrusted_position",
			"the position rejection is a protocol error, not a handshake race"
		)

	# A movement vector longer than unit length is impossible intent.
	var move_attacker := await _connect_client("movement-impossible", {"auto_input": false})
	if move_attacker != null:
		var tick := town.simulation_ticks
		move_attacker.send_raw_text(NetProtocol.encode({
			"t": "input",
			"seq": 1,
			"tick": tick,
			"move": [8.0, 8.0],
			"look": [0.0, 0.0],
			"buttons": 0,
		}))
		await _wait_until(
			func() -> bool: return not move_attacker.rejection_code.is_empty(),
			DEFAULT_TIMEOUT
		)
		_check(
			move_attacker.rejection_code == "impossible_movement",
			"an impossible movement vector is rejected"
		)

	await _wait(0.2)
	_check(moving_client.rejection_code.is_empty(), "rejections target only the offending clients")
	_check(server.get_player_count() == 2, "valid clients keep their character slots")


func _shutdown() -> void:
	for client in clients:
		if client != null and client.state != NetworkClient.State.CLOSED:
			client.close()
	await _wait(0.2)
	if server != null:
		server.stop()
	if town != null:
		town.queue_free()
	await _wait(0.1)


func _contains_actor(entries: Array, actor_id: int) -> bool:
	return not _entry_for(entries, actor_id).is_empty()


func _entry_for(entries: Array, actor_id: int) -> Dictionary:
	for entry in entries:
		if typeof(entry) == TYPE_DICTIONARY and int(entry.get("actor_id", -1)) == actor_id:
			return entry
	return {}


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
