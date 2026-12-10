class_name GameAdminSocket
extends RefCounted

## Loopback-only, read-only diagnostics socket for the dedicated server.
##
## The game WebSocket protocol never carries an administrative command. Ops
## tooling connects to this separate TCP listener and sends one JSON line:
##
##     {"command":"status"}\n
##
## The server answers with one framed line and closes the connection:
##
##     RPG_GODOT_ADMIN {"ok":true,"command":"status","status":{...}}\n
##
## The socket is disabled unless the operator starts the server with
## `--admin-port`. A non-loopback `--admin-bind` is refused during startup, so
## this surface can never be exposed publicly by accident. The payload is the
## same `describe()` document the server prints in its SERVER READY line.

const RESPONSE_PREFIX := "RPG_GODOT_ADMIN "
const MAX_REQUEST_BYTES := 4096
const CLIENT_TIMEOUT_MS := 5000
## Keep the connection open briefly after the reply so the kernel can flush the
## response before the close.
const RESPONSE_LINGER_MS := 100
const MAX_PENDING_CLIENTS := 8


class Client:
	extends RefCounted

	var peer: StreamPeerTCP = null
	var accepted_ms := 0
	var buffer := PackedByteArray()
	var close_at_ms := 0
	var replied := false


var _tcp: TCPServer = null
var _bind_address := ""
var _port := 0
var _clients: Array[Client] = []


## True only for the loopback names this socket accepts. The main game listener
## may bind publicly; the admin listener may not.
static func is_loopback_bind(host: String) -> bool:
	var normalized := host.strip_edges().to_lower()
	return (
		normalized == "127.0.0.1"
		or normalized == "localhost"
		or normalized == "::1"
		or normalized.begins_with("127.")
	)


func start(bind_address: String, port: int) -> Error:
	if _tcp != null:
		return ERR_ALREADY_IN_USE
	if not is_loopback_bind(bind_address):
		return ERR_INVALID_PARAMETER
	_bind_address = bind_address
	_tcp = TCPServer.new()
	var listen_error := _tcp.listen(port, bind_address)
	if listen_error != OK:
		_tcp = null
		return listen_error
	_port = _tcp.get_local_port()
	return OK


func is_running() -> bool:
	return _tcp != null


func bind_address() -> String:
	return _bind_address


func port() -> int:
	return _port


## Stable description for the SERVER READY document and operators.
func describe() -> Dictionary:
	return {
		"enabled": _tcp != null,
		"bind": _bind_address,
		"port": _port,
	}


func stop() -> void:
	for client in _clients:
		if client.peer != null:
			client.peer.disconnect_from_host()
	_clients.clear()
	if _tcp != null:
		_tcp.stop()
		_tcp = null


## Accepts connections and answers at most one status request per connection.
## `status_provider` is called only when a complete request arrives, so the
## expensive diagnostics document is not rebuilt on every physics tick.
func poll(now_ms: int, status_provider: Callable) -> void:
	if _tcp == null:
		return

	var accepted := 0
	while _tcp.is_connection_available() and accepted < MAX_PENDING_CLIENTS:
		var peer := _tcp.take_connection()
		accepted += 1
		if peer == null:
			continue
		peer.set_no_delay(true)
		var client := Client.new()
		client.peer = peer
		client.accepted_ms = now_ms
		_clients.append(client)

	var keep: Array[Client] = []
	for client in _clients:
		if client.peer == null:
			continue
		client.peer.poll()
		var status := client.peer.get_status()

		if client.replied:
			if status != StreamPeerTCP.STATUS_CONNECTED or now_ms >= client.close_at_ms:
				client.peer.disconnect_from_host()
				continue
			keep.append(client)
			continue

		if status != StreamPeerTCP.STATUS_CONNECTED:
			client.peer.disconnect_from_host()
			continue
		if now_ms - client.accepted_ms > CLIENT_TIMEOUT_MS:
			client.peer.disconnect_from_host()
			continue

		var available := client.peer.get_available_bytes()
		if available > 0:
			var chunk: Array = client.peer.get_data(available)
			if int(chunk[0]) == OK:
				client.buffer.append_array(chunk[1] as PackedByteArray)

		if client.buffer.size() > MAX_REQUEST_BYTES:
			_respond(client, now_ms, {"ok": false, "error": "request_too_large"})
			keep.append(client)
			continue

		var newline := client.buffer.find(10)
		if newline < 0:
			keep.append(client)
			continue

		var line := client.buffer.slice(0, newline).get_string_from_utf8()
		client.buffer = PackedByteArray()
		_handle_request(client, now_ms, line, status_provider)
		keep.append(client)

	_clients = keep


func _handle_request(
	client: Client, now_ms: int, line: String, status_provider: Callable
) -> void:
	var trimmed := line.strip_edges()
	if trimmed.is_empty():
		_respond(client, now_ms, {"ok": false, "error": "empty_request"})
		return

	var parsed: Variant = JSON.parse_string(trimmed)
	if typeof(parsed) != TYPE_DICTIONARY:
		_respond(client, now_ms, {"ok": false, "error": "invalid_request"})
		return

	var command := str((parsed as Dictionary).get("command", ""))
	if command != "status":
		_respond(client, now_ms, {"ok": false, "error": "unknown_command"})
		return

	var status: Variant = status_provider.call()
	if typeof(status) != TYPE_DICTIONARY:
		_respond(client, now_ms, {"ok": false, "error": "status_unavailable"})
		return

	_respond(client, now_ms, {
		"ok": true,
		"command": "status",
		"status": status,
	})


func _respond(client: Client, now_ms: int, body: Dictionary) -> void:
	client.replied = true
	client.close_at_ms = now_ms + RESPONSE_LINGER_MS
	var payload := RESPONSE_PREFIX + JSON.stringify(body) + "\n"
	var write_error := client.peer.put_data(payload.to_utf8_buffer())
	if write_error != OK:
		client.close_at_ms = now_ms
