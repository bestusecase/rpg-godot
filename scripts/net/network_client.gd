class_name NetworkClient
extends Node

## Scripted or playable client for the WSS server.
##
## It performs the build/protocol handshake before accepting any snapshot,
## sends input at 30 Hz, and applies only newer frequent-state snapshots. The
## stable actor registry is built from the reliable world state, updated by
## reliable spawn/death/despawn events, and converged by snapshots. The client
## never trusts its own position as authoritative: prediction, movement
## authority, and remote actor rendering arrive in later tickets.

signal joined(welcome: Dictionary)
signal rejected(code: String, message: String)
signal disconnected(code: int, reason: String)
signal snapshot_applied(snapshot: Dictionary)
signal lifecycle_received(message: Dictionary)
signal world_state_applied(world_state: Dictionary)
signal actor_event_received(message: Dictionary)
signal actor_spawned(message: Dictionary)
signal actor_died(message: Dictionary)
signal actor_despawned(message: Dictionary)

enum State { IDLE, CONNECTING, HANDSHAKING, JOINED, CLOSED }

const DEFAULT_HANDSHAKE_TIMEOUT := 5.0

var state := State.IDLE
var url := ""
var welcome: Dictionary = {}
var latest_snapshot: Dictionary = {}
var latest_snapshot_seq := -1
var latest_world_state: Dictionary = {}
var latest_world_state_seq := -1
## Registry of replicated actors keyed by stable actor ID.
var actor_registry := ClientActorRegistry.new()
## Configurable interpolation delay used to smooth previous/current positions.
var interpolation_delay_ms := NetProtocol.INTERPOLATION_DELAY_MS
var snapshots_applied := 0
var snapshots_dropped := 0
var inputs_sent := 0
var input_seq := 0
var rejection_code := ""
var rejection_message := ""
var close_code := -1
var close_reason := ""

## Test and launcher overrides. Production callers leave these at the build
## defaults so the server can reject a mismatched binary.
var protocol_override := NetProtocol.PROTOCOL_VERSION
var build_override := NetProtocol.BUILD_VERSION
var send_hello := true
var auto_input := true
var client_name := "scripted-client"

var _peer: WebSocketPeer
var _handshake_timeout := DEFAULT_HANDSHAKE_TIMEOUT
var _deadline_ms := 0
var _input_accumulator := 0.0
var _tracker := NetProtocol.SnapshotTracker.new()
var _closing := false
var _closed_emitted := false


func _ready() -> void:
	set_physics_process(true)


## Starts a connection. `options` may carry `allow_unsafe_tls` (test only),
## `protocol`, `build`, `send_hello`, `auto_input`, `name`, and
## `handshake_timeout`.
func connect_to(target_url: String, options: Dictionary = {}) -> Error:
	if _peer != null:
		return ERR_ALREADY_IN_USE
	url = target_url
	protocol_override = int(options.get("protocol", NetProtocol.PROTOCOL_VERSION))
	build_override = str(options.get("build", NetProtocol.BUILD_VERSION))
	send_hello = bool(options.get("send_hello", true))
	auto_input = bool(options.get("auto_input", true))
	client_name = str(options.get("name", client_name))
	_handshake_timeout = float(
		options.get("handshake_timeout", DEFAULT_HANDSHAKE_TIMEOUT)
	)
	# A new connection always starts from the documented default unless the
	# caller explicitly overrides it for this connection.
	interpolation_delay_ms = int(
		options.get("interpolation_delay_ms", NetProtocol.INTERPOLATION_DELAY_MS)
	)
	actor_registry.set_interpolation_delay_ms(interpolation_delay_ms)
	actor_registry.clear()
	_tracker = NetProtocol.SnapshotTracker.new()
	latest_world_state = {}
	latest_world_state_seq = -1

	_peer = WebSocketPeer.new()
	_peer.inbound_buffer_size = NetProtocol.MAX_MESSAGE_BYTES
	_peer.outbound_buffer_size = 64 * 1024
	_peer.max_queued_packets = 128
	_peer.heartbeat_interval = NetProtocol.HEARTBEAT_SECONDS

	# The unsafe option exists only for the self-signed local harness. A public
	# wss:// connection uses the platform trust store.
	var tls_options := TLSOptions.client()
	if bool(options.get("allow_unsafe_tls", false)):
		tls_options = TLSOptions.client_unsafe()
	var error := _peer.connect_to_url(url, tls_options)
	if error != OK:
		_peer = null
		state = State.IDLE
		return error
	state = State.CONNECTING
	_deadline_ms = Time.get_ticks_msec() + int(_handshake_timeout * 1000.0)
	_closing = false
	_closed_emitted = false
	return OK


## Requests a normal close. The connection finishes its close handshake on the
## next poll so the server can detach the character cleanly.
func close(code: int = NetProtocol.CLOSE_NORMAL, reason: String = "client closed") -> void:
	if _peer == null:
		return
	_closing = true
	if _peer.get_ready_state() == WebSocketPeer.STATE_OPEN:
		_peer.close(code, reason)


## Sends one input immediately, bypassing the 30 Hz accumulator. Scripted
## probes use this to exercise the server's rate limiter.
func send_input_now() -> Error:
	if state != State.JOINED or _peer == null or _closing:
		return ERR_UNCONFIGURED
	return _send_input()


## Escape hatch for the message-size probe. Normal callers never use it.
func send_raw_text(text: String) -> Error:
	if _peer == null or _peer.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return ERR_UNCONFIGURED
	return _peer.send_text(text)


func _physics_process(delta: float) -> void:
	if _peer == null:
		return
	_peer.poll()
	var ws_state := _peer.get_ready_state()

	if ws_state == WebSocketPeer.STATE_CLOSED:
		_finish_closed()
		return

	if ws_state == WebSocketPeer.STATE_OPEN and state == State.CONNECTING:
		if send_hello:
			_send_hello()
		state = State.HANDSHAKING

	if ws_state == WebSocketPeer.STATE_OPEN or ws_state == WebSocketPeer.STATE_CLOSING:
		# Drain queued messages while the close handshake finishes so a final
		# rejection is not lost.
		while _peer.get_available_packet_count() > 0:
			_handle_packet(_peer.get_packet())
			if _peer == null:
				return
		if state == State.JOINED and not _closing and ws_state == WebSocketPeer.STATE_OPEN:
			_tick_input(delta)
			return
		if (
			(state == State.CONNECTING or state == State.HANDSHAKING)
			and not _closing
			and Time.get_ticks_msec() >= _deadline_ms
		):
			_fail_handshake("handshake_timeout", "server did not complete the handshake")
		return

	if state == State.CONNECTING or state == State.HANDSHAKING:
		if not _closing and Time.get_ticks_msec() >= _deadline_ms:
			_fail_handshake("handshake_timeout", "server did not complete the handshake")


func _send_hello() -> void:
	_peer.send_text(NetProtocol.encode({
		"t": "hello",
		"protocol": protocol_override,
		"build": build_override,
		"name": client_name,
	}))


func _handle_packet(packet: PackedByteArray) -> void:
	if packet.size() > NetProtocol.MAX_MESSAGE_BYTES:
		_fail_handshake("message_too_large", "server message exceeded the byte cap")
		return
	var decoded := NetProtocol.decode(packet.get_string_from_utf8())
	if not bool(decoded.get("ok", false)):
		_fail_handshake("bad_message", str(decoded.get("error", "invalid message")))
		return
	var message: Dictionary = decoded["message"]
	match String(message.get("t", "")):
		"welcome":
			_handle_welcome(message)
		"reject":
			_handle_rejection(message)
		"snapshot":
			_handle_snapshot(message)
		"world_state":
			_handle_world_state(message)
		"actor_event":
			_handle_actor_event(message)
		"lifecycle":
			lifecycle_received.emit(message)
		_:
			pass


func _handle_welcome(message: Dictionary) -> void:
	if state != State.HANDSHAKING:
		return
	if int(message.get("protocol", -1)) != NetProtocol.PROTOCOL_VERSION:
		_fail_handshake("incompatible_protocol", "server welcome has a different protocol")
		return
	if String(message.get("build", "")) != NetProtocol.BUILD_VERSION:
		_fail_handshake("incompatible_build", "server welcome has a different build")
		return
	welcome = message
	state = State.JOINED
	_input_accumulator = 0.0
	joined.emit(message)


func _handle_rejection(message: Dictionary) -> void:
	rejection_code = String(message.get("code", "rejected"))
	rejection_message = String(message.get("message", "server rejected the client"))
	rejected.emit(rejection_code, rejection_message)
	close(NetProtocol.CLOSE_NORMAL, "rejected")


func _handle_snapshot(message: Dictionary) -> void:
	if state != State.JOINED:
		return
	var sequence_value: Variant = message.get("seq")
	if typeof(sequence_value) != TYPE_INT and typeof(sequence_value) != TYPE_FLOAT:
		return
	var sequence := int(sequence_value)
	if not _tracker.accept(sequence):
		snapshots_dropped = _tracker.stale
		return
	snapshots_applied = _tracker.applied
	snapshots_dropped = _tracker.stale
	latest_snapshot_seq = _tracker.latest_seq
	latest_snapshot = message
	actor_registry.apply_snapshot(message)
	snapshot_applied.emit(message)


## Reliable full-world state arrives once after the welcome and before regular
## snapshots. It replaces the client actor set without reloading or resetting
## any local scene.
func _handle_world_state(message: Dictionary) -> void:
	if state != State.JOINED:
		return
	latest_world_state = message
	latest_world_state_seq = int(message.get("seq", -1))
	actor_registry.apply_world_state(message)
	# Every snapshot generated after this world state has a newer sequence.
	_tracker.seed(latest_world_state_seq)
	world_state_applied.emit(message)


func _handle_actor_event(message: Dictionary) -> void:
	if state != State.JOINED:
		return
	actor_registry.apply_event(message)
	actor_event_received.emit(message)
	match String(message.get("event", "")):
		"spawn":
			actor_spawned.emit(message)
		"death":
			actor_died.emit(message)
		"despawn":
			actor_despawned.emit(message)


func get_actor_ids() -> Array[int]:
	return actor_registry.ids()


func get_actor_count() -> int:
	return actor_registry.count()


func get_actor(actor_id: int) -> ClientActorRegistry.Actor:
	return actor_registry.get_actor(actor_id)


func get_interpolation(actor_id: int, now_ms: int = -1) -> Dictionary:
	return actor_registry.get_interpolation(actor_id, now_ms)


func _tick_input(delta: float) -> void:
	if not auto_input:
		return
	var interval := 1.0 / float(NetProtocol.INPUT_HZ)
	_input_accumulator += delta
	if _input_accumulator < interval:
		return
	# One input per physics tick is plenty; the accumulator carries the rest
	# instead of bursting after a stall.
	_input_accumulator = minf(_input_accumulator - interval, interval)
	_send_input()


func _send_input() -> Error:
	input_seq += 1
	var error := _peer.send_text(NetProtocol.encode({
		"t": "input",
		"seq": input_seq,
		"move": [0.0, 0.0],
		"look": [0.0, 0.0],
		"buttons": 0,
	}))
	if error == OK:
		inputs_sent += 1
	return error


func _fail_handshake(code: String, message: String) -> void:
	if _closing:
		return
	rejection_code = code
	rejection_message = message
	rejected.emit(code, message)
	close(NetProtocol.CLOSE_POLICY, code)


func _finish_closed() -> void:
	close_code = _peer.get_close_code()
	close_reason = _peer.get_close_reason()
	state = State.CLOSED
	_peer = null
	if _closed_emitted:
		return
	_closed_emitted = true
	disconnected.emit(close_code, close_reason)


func describe() -> Dictionary:
	return {
		"state": state,
		"url": url,
		"slot": welcome.get("slot", -1),
		"protocol": NetProtocol.PROTOCOL_VERSION,
		"build": NetProtocol.BUILD_VERSION,
		"snapshots_applied": snapshots_applied,
		"snapshots_dropped": snapshots_dropped,
		"latest_snapshot_seq": latest_snapshot_seq,
		"world_states_applied": actor_registry.world_states_applied,
		"latest_world_state_seq": latest_world_state_seq,
		"actor_id": int(welcome.get("actor_id", -1)),
		"actors": actor_registry.count(),
		"duplicate_records": actor_registry.duplicate_records,
		"missing_removals": actor_registry.missing_removals,
		"stale_snapshots": actor_registry.stale_snapshots,
		"reuse_violations": actor_registry.reuse_violations,
		"inputs_sent": inputs_sent,
		"rejection": rejection_code,
	}
