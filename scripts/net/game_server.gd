class_name GameServer
extends Node

## Authoritative WSS server for the dedicated town simulation.
##
## One `WebSocketPeer` per client runs over a raw `TCPServer` (TLS when a
## certificate is configured). The server owns:
##
## - the handshake and build/protocol gate before any character exists,
## - the four-character capacity limit and explicit server-full rejection,
## - handshake deadlines, message-size bounds, and per-client input rate limits,
## - the reliable lifecycle channel and sequenced 20 Hz snapshot channel.
##
## There is deliberately no scene reload or quit path when the last client
## leaves: the simulation keeps ticking with zero players.

signal server_ready(info: Dictionary)
signal client_joined(info: Dictionary)
signal client_left(info: Dictionary)
signal client_rejected(connection_id: int, code: String)

const MAX_CHARACTERS := NetProtocol.MAX_PLAYERS
const STATE_HANDSHAKING := 0
const STATE_ACTIVE := 1
const STATE_CLOSING := 2

## Above this queued outbound size a snapshot is skipped. The client would drop
## it as stale anyway; skipping keeps the frequent-state channel fresh.
const MAX_SNAPSHOT_BACKLOG_BYTES := 32 * 1024
const MAX_ACCEPTS_PER_TICK := 8
const CLOSE_FALLBACK_MS := 1000


class Connection:
	extends RefCounted

	var id := 0
	var ws: WebSocketPeer
	var tls: StreamPeerTLS = null
	var accepted_ms := 0
	var state := STATE_HANDSHAKING
	var slot := -1
	var limiter: NetProtocol.RateLimiter = null
	var last_input_seq := -1
	var close_at_ms := 0
	var close_sent := false
	var close_reason := ""
	var name := ""


@export var bind_address := "127.0.0.1"
@export var port := NetProtocol.DEFAULT_PORT
@export var handshake_timeout := NetProtocol.DEFAULT_HANDSHAKE_TIMEOUT
@export var tls_cert_path := ""
@export var tls_key_path := ""

## The server ticks the existing LevelSimulation. A town server supplies the
## concrete level; a bare GameServer without a simulation rejects character
## entry instead of inventing a second world.
var simulation: LevelSimulation = null

var _tcp: TCPServer
var _tls_options: TLSOptions
var _tls_certificate: X509Certificate
var _tls_key: CryptoKey
var _tls_mode := "none"
var _connections: Dictionary = {}
var _sessions: Dictionary = {}
var _next_connection_id := 1
var _snapshot_accumulator := 0.0
var _snapshot_seq := 0
var _running := false
var _actual_port := 0
var _metrics := {
	"connections": 0,
	"joins": 0,
	"leaves": 0,
	"rejected": 0,
	"inputs": 0,
	"input_rejections": 0,
	"snapshots_sent": 0,
	"snapshots_dropped": 0,
}


func _ready() -> void:
	set_physics_process(true)


## Starts listening. Returns OK only after the socket is bound; callers print
## the ready line from `describe()` or wait for `server_ready`.
func start(config: Dictionary = {}) -> Error:
	if _running:
		return ERR_ALREADY_IN_USE
	if simulation == null:
		printerr("SERVER CONFIG FAIL: no authoritative simulation assigned")
		return ERR_UNCONFIGURED

	bind_address = str(config.get("bind", bind_address))
	port = int(config.get("port", port))
	handshake_timeout = maxf(
		0.1, float(config.get("handshake_timeout", handshake_timeout))
	)
	tls_cert_path = str(config.get("tls_cert", tls_cert_path))
	tls_key_path = str(config.get("tls_key", tls_key_path))

	var tls_error := _configure_tls()
	if not tls_error.is_empty():
		printerr("SERVER CONFIG FAIL: ", tls_error)
		return ERR_CANT_OPEN

	_tcp = TCPServer.new()
	var listen_error := _tcp.listen(port, bind_address)
	if listen_error != OK:
		printerr(
			"SERVER CONFIG FAIL: could not listen on %s:%d (%s)"
			% [bind_address, port, error_string(listen_error)]
		)
		return listen_error

	_actual_port = _tcp.get_local_port()
	_running = true
	var ready_info := describe()
	print("SERVER READY ", JSON.stringify(ready_info))
	server_ready.emit(ready_info)
	return OK


## Stops accepting and closes every tracked peer. Used by tests and clean
## shutdown; normal operation never calls this when the last player leaves.
func stop() -> void:
	if not _running:
		return
	_running = false
	for connection_id in _connections.keys():
		if _connections.has(connection_id):
			_destroy_connection(_connections[connection_id], "shutdown")
	_connections.clear()
	_sessions.clear()
	if _tcp != null:
		_tcp.stop()
		_tcp = null


func _physics_process(delta: float) -> void:
	if not _running:
		return
	_accept_connections()
	for connection_id in _connections.keys():
		if _connections.has(connection_id):
			_poll_connection(_connections[connection_id])
	if _sessions.is_empty():
		return
	_snapshot_accumulator += delta
	var interval := 1.0 / float(NetProtocol.SNAPSHOT_HZ)
	if _snapshot_accumulator < interval:
		return
	_snapshot_accumulator = maxf(_snapshot_accumulator - interval, 0.0)
	_broadcast_snapshot()


func _accept_connections() -> void:
	var accepted := 0
	while _tcp != null and _tcp.is_connection_available() and accepted < MAX_ACCEPTS_PER_TICK:
		var stream := _tcp.take_connection()
		accepted += 1
		if stream == null:
			continue
		stream.set_no_delay(true)

		var connection := Connection.new()
		connection.id = _next_connection_id
		_next_connection_id += 1
		connection.accepted_ms = Time.get_ticks_msec()
		connection.ws = WebSocketPeer.new()
		connection.ws.inbound_buffer_size = NetProtocol.MAX_MESSAGE_BYTES
		connection.ws.outbound_buffer_size = 64 * 1024
		connection.ws.max_queued_packets = 128
		connection.ws.heartbeat_interval = NetProtocol.HEARTBEAT_SECONDS

		var accept_error := OK
		if _tls_options != null:
			connection.tls = StreamPeerTLS.new()
			accept_error = connection.tls.accept_stream(stream, _tls_options)
			if accept_error == OK:
				accept_error = connection.ws.accept_stream(connection.tls)
		else:
			accept_error = connection.ws.accept_stream(stream)
		if accept_error != OK:
			printerr(
				"SERVER ACCEPT FAIL: connection %d (%s)"
				% [connection.id, error_string(accept_error)]
			)
			continue

		_connections[connection.id] = connection
		_metrics["connections"] = int(_metrics["connections"]) + 1


func _poll_connection(connection: Connection) -> void:
	var now := Time.get_ticks_msec()

	if connection.tls != null:
		connection.tls.poll()
		var tls_status := connection.tls.get_status()
		if (
			tls_status == StreamPeerTLS.STATUS_DISCONNECTED
			or tls_status == StreamPeerTLS.STATUS_ERROR
		):
			_destroy_connection(connection, "tls_disconnected")
			return

	connection.ws.poll()
	var ws_state := connection.ws.get_ready_state()

	if ws_state == WebSocketPeer.STATE_CLOSED:
		if connection.ws.get_close_code() == NetProtocol.CLOSE_TOO_BIG:
			_note_rejection(connection, "message_too_large")
		_destroy_connection(connection, "closed")
		return

	if (
		connection.state == STATE_HANDSHAKING
		and now - connection.accepted_ms >= int(handshake_timeout * 1000.0)
	):
		_reject(connection, "handshake_timeout", "handshake did not complete in time")
		return

	if connection.state == STATE_CLOSING:
		if connection.close_sent:
			if now >= connection.close_at_ms + CLOSE_FALLBACK_MS:
				_destroy_connection(connection, "close_timeout")
			return
		if now < connection.close_at_ms:
			return
		if ws_state == WebSocketPeer.STATE_OPEN:
			connection.ws.close(NetProtocol.CLOSE_POLICY, connection.close_reason)
			connection.close_sent = true
			connection.close_at_ms = now + CLOSE_FALLBACK_MS
		else:
			_destroy_connection(connection, "closed_before_open")
		return

	if ws_state != WebSocketPeer.STATE_OPEN:
		return

	while connection.ws.get_available_packet_count() > 0:
		if not _connections.has(connection.id):
			return
		var packet := connection.ws.get_packet()
		if packet.size() > NetProtocol.MAX_MESSAGE_BYTES:
			_reject(connection, "message_too_large", "message exceeded the byte cap")
			return
		var decoded := NetProtocol.decode(packet.get_string_from_utf8())
		if not bool(decoded.get("ok", false)):
			_reject(connection, "bad_message", str(decoded.get("error", "invalid message")))
			return
		_handle_message(connection, decoded["message"])
		if connection.state == STATE_CLOSING:
			return


func _handle_message(connection: Connection, message: Dictionary) -> void:
	if connection.state == STATE_HANDSHAKING:
		_handle_hello(connection, message)
		return
	if connection.state == STATE_ACTIVE:
		_handle_active_message(connection, message)


func _handle_hello(connection: Connection, message: Dictionary) -> void:
	var hello_error := NetProtocol.verify_hello(message)
	if not hello_error.is_empty():
		var extra := {
			"expected_protocol": NetProtocol.PROTOCOL_VERSION,
			"expected_build": NetProtocol.BUILD_VERSION,
			"client_protocol": message.get("protocol", null),
			"client_build": message.get("build", null),
		}
		_reject(connection, hello_error, "this client is not compatible with the server", extra)
		return
	if _sessions.size() >= MAX_CHARACTERS:
		_reject(
			connection,
			"server_full",
			"the server already has four active characters",
			{"max_players": MAX_CHARACTERS}
		)
		return
	_accept_session(connection, message)


func _accept_session(connection: Connection, message: Dictionary) -> void:
	var slot := _first_free_slot()
	if slot < 0:
		_reject(connection, "server_full", "the server is full", {"max_players": MAX_CHARACTERS})
		return

	connection.state = STATE_ACTIVE
	connection.slot = slot
	connection.name = _clean_name(message.get("name", ""))
	connection.limiter = NetProtocol.RateLimiter.new(
		NetProtocol.INPUT_HZ, NetProtocol.INPUT_BURST
	)
	_sessions[connection.id] = connection
	simulation.spawn_player_slot(
		slot, simulation.get_player_spawn_position(slot), false
	)

	_send(connection, NetProtocol.welcome(slot, connection.id))
	var info := {
		"connection": connection.id,
		"slot": slot,
		"players": _sessions.size(),
		"name": connection.name,
	}
	print("SERVER JOIN ", JSON.stringify(info))
	client_joined.emit(info)
	_broadcast_lifecycle("player_joined", connection.id, slot, _sessions.size())
	_metrics["joins"] = int(_metrics["joins"]) + 1


func _handle_active_message(connection: Connection, message: Dictionary) -> void:
	var message_type := String(message.get("t", ""))
	if message_type != "input":
		_reject(connection, "bad_message", "unexpected message type '%s'" % message_type)
		return

	if not connection.limiter.allow(Time.get_ticks_msec()):
		_metrics["input_rejections"] = int(_metrics["input_rejections"]) + 1
		_reject(
			connection,
			"input_rate",
			"input exceeded the %d Hz allowance" % NetProtocol.INPUT_HZ
		)
		return

	var sequence: Variant = message.get("seq")
	if typeof(sequence) != TYPE_INT and typeof(sequence) != TYPE_FLOAT:
		_reject(connection, "bad_input", "input has no sequence number")
		return
	var input_sequence := int(sequence)
	if input_sequence <= connection.last_input_seq:
		_reject(connection, "bad_input", "input sequence is not increasing")
		return
	connection.last_input_seq = input_sequence
	_metrics["inputs"] = int(_metrics["inputs"]) + 1


func _broadcast_snapshot() -> void:
	_snapshot_seq += 1
	var message := _build_snapshot()
	for connection_id in _sessions:
		var connection: Connection = _sessions[connection_id]
		if connection.ws.get_current_outbound_buffered_amount() > MAX_SNAPSHOT_BACKLOG_BYTES:
			_metrics["snapshots_dropped"] = int(_metrics["snapshots_dropped"]) + 1
			continue
		if _send(connection, message) == OK:
			_metrics["snapshots_sent"] = int(_metrics["snapshots_sent"]) + 1


func _build_snapshot() -> Dictionary:
	var players: Array = []
	for slot in range(MAX_CHARACTERS):
		if not simulation.player_slots.has(slot):
			continue
		var body: PlayerCharacter = simulation.player_slots[slot]
		if not is_instance_valid(body):
			continue
		players.append({
			"slot": slot,
			"pos": [
				snappedf(body.global_position.x, 0.01),
				snappedf(body.global_position.y, 0.01),
				snappedf(body.global_position.z, 0.01),
			],
			"health": snappedf(body.health, 0.1),
			"alive": body.is_alive(),
		})
	return NetProtocol.snapshot(
		_snapshot_seq,
		simulation.simulation_ticks,
		players,
		simulation.enemies_alive,
		simulation.ended
	)


func _broadcast_lifecycle(event: String, connection_id: int, slot: int, count: int) -> void:
	var message := NetProtocol.lifecycle(event, connection_id, slot, count)
	for session_id in _sessions:
		_send(_sessions[session_id], message)


func _first_free_slot() -> int:
	for slot in range(MAX_CHARACTERS):
		var used := false
		for session_id in _sessions:
			if int(_sessions[session_id].slot) == slot:
				used = true
				break
		if not used:
			return slot
	return -1


func _clean_name(value: Variant) -> String:
	if typeof(value) != TYPE_STRING:
		return ""
	var cleaned := String(value).strip_edges()
	if cleaned.length() > NetProtocol.MAX_NAME_LENGTH:
		cleaned = cleaned.substr(0, NetProtocol.MAX_NAME_LENGTH)
	return cleaned


func _send(connection: Connection, message: Dictionary) -> Error:
	if connection.ws == null:
		return ERR_UNCONFIGURED
	if connection.ws.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return ERR_UNCONFIGURED
	return connection.ws.send_text(NetProtocol.encode(message))


func _reject(
	connection: Connection, code: String, detail: String, extra: Dictionary = {}
) -> void:
	var message := NetProtocol.reject(code, detail, extra)
	if connection.ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
		connection.ws.send_text(NetProtocol.encode(message))
	_note_rejection(connection, code)
	connection.close_reason = code
	if connection.state == STATE_ACTIVE:
		_detach_character(connection)
	connection.state = STATE_CLOSING
	connection.close_at_ms = Time.get_ticks_msec() + NetProtocol.CLOSE_FLUSH_MS
	connection.close_sent = false


func _note_rejection(connection: Connection, code: String) -> void:
	_metrics["rejected"] = int(_metrics["rejected"]) + 1
	print(
		"SERVER REJECT ",
		JSON.stringify({
			"connection": connection.id,
			"code": code,
			"players": _sessions.size(),
		})
	)
	client_rejected.emit(connection.id, code)


func _detach_character(connection: Connection) -> void:
	if connection.slot < 0:
		return
	var slot := connection.slot
	connection.slot = -1
	_sessions.erase(connection.id)
	if simulation != null:
		simulation.despawn_player_slot(slot)
	var info := {
		"connection": connection.id,
		"slot": slot,
		"players": _sessions.size(),
	}
	print("SERVER LEAVE ", JSON.stringify(info))
	client_left.emit(info)
	_metrics["leaves"] = int(_metrics["leaves"]) + 1
	_broadcast_lifecycle("player_left", connection.id, slot, _sessions.size())


func _destroy_connection(connection: Connection, reason: String) -> void:
	if not _connections.has(connection.id):
		return
	if connection.state == STATE_ACTIVE:
		_detach_character(connection)
	_connections.erase(connection.id)
	if connection.tls != null:
		var status := connection.tls.get_status()
		if (
			status == StreamPeerTLS.STATUS_HANDSHAKING
			or status == StreamPeerTLS.STATUS_CONNECTED
		):
			connection.tls.disconnect_from_stream()
	connection.ws = null
	if reason != "closed" and reason != "shutdown":
		print(
			"SERVER CLOSE ",
			JSON.stringify({"connection": connection.id, "reason": reason})
		)


func _configure_tls() -> String:
	_tls_options = null
	_tls_certificate = null
	_tls_key = null
	_tls_mode = "none"
	if tls_cert_path.is_empty() and tls_key_path.is_empty():
		return ""
	if tls_cert_path.is_empty() or tls_key_path.is_empty():
		return "both --tls-cert and --tls-key are required"

	var certificate := X509Certificate.new()
	var cert_error := certificate.load(tls_cert_path)
	if cert_error != OK:
		return "could not load TLS certificate '%s' (%s)" % [
			tls_cert_path, error_string(cert_error)
		]
	var key := CryptoKey.new()
	var key_error := key.load(tls_key_path)
	if key_error != OK:
		return "could not load TLS key '%s' (%s)" % [
			tls_key_path, error_string(key_error)
		]
	_tls_certificate = certificate
	_tls_key = key
	_tls_options = TLSOptions.server(key, certificate)
	_tls_mode = "file"
	return ""


## Stable diagnostics for the ready line and tests. Used by CI and operations.
func describe() -> Dictionary:
	return {
		"bind": bind_address,
		"port": _actual_port if _actual_port > 0 else port,
		"tls": _tls_options != null,
		"tls_mode": _tls_mode,
		"protocol": NetProtocol.PROTOCOL_VERSION,
		"build": NetProtocol.BUILD_VERSION,
		"rates": NetProtocol.rates(),
		"max_players": MAX_CHARACTERS,
		"players": _sessions.size(),
		"connections": _connections.size(),
		"simulation_ticks": simulation.simulation_ticks if simulation != null else 0,
		"metrics": _metrics.duplicate(),
	}


func get_player_count() -> int:
	return _sessions.size()


func get_actual_port() -> int:
	return _actual_port


func is_running() -> bool:
	return _running
