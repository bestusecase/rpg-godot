class_name HandoffClient
extends Node

## Reads the launcher's one-shot handoff descriptor, validates it, and performs
## the HELLO exchange over loopback TCP.
##
## The descriptor path arrives as a user argument: `--handoff-file=<path>`.
## The token is never accepted from argv or the environment. Add this node to
## the scene tree before awaiting handshake().

signal handshake_succeeded
signal handshake_failed(reason: String)

const SUPPORTED_VERSION := 1
const PROTOCOL := "rpg-godot-handoff-v1"
const HOST := "127.0.0.1"
const DEFAULT_TIMEOUT_MS := 10000
const MAX_DESCRIPTOR_BYTES := 4096
const MAX_RESPONSE_BYTES := 64

## Short-lived auth-service token for the game handshake. Empty for offline
## launches or when the launcher did not include one. The HELLO exchange still
## uses only the local handoff token above.
var game_token := ""
var game_token_expires_at := 0

var _token := ""
var _peer: StreamPeerTCP


## Performs the handshake. Returns true on OK and emits exactly one of
## handshake_succeeded or handshake_failed.
func handshake(descriptor_path: String = "") -> bool:
	var result: Dictionary = await _perform(descriptor_path)
	if bool(result.get("ok", false)):
		handshake_succeeded.emit()
	else:
		handshake_failed.emit(str(result.get("reason", "handoff failed")))
	return bool(result.get("ok", false))


func _perform(descriptor_path: String) -> Dictionary:
	game_token = ""
	game_token_expires_at = 0

	var path := descriptor_path
	if path.is_empty():
		path = _descriptor_path_from_args()
	if path.is_empty():
		return _failure("missing --handoff-file argument")

	var descriptor := _read_descriptor(path)
	if descriptor.is_empty():
		return _failure("handoff descriptor is missing or unreadable")

	var validation_error := _validate_descriptor(descriptor)
	if not validation_error.is_empty():
		return _failure(validation_error)

	_token = str(descriptor.get("token", ""))
	var port := int(descriptor.get("port", 0))
	var deadline := Time.get_ticks_msec() + DEFAULT_TIMEOUT_MS
	_peer = StreamPeerTCP.new()

	var connect_error := _peer.connect_to_host(HOST, port)
	if connect_error != OK:
		_close_peer()
		return _failure("could not start the local handoff connection")

	while _peer.get_status() == StreamPeerTCP.STATUS_CONNECTING:
		if Time.get_ticks_msec() >= deadline:
			_close_peer()
			return _failure("timed out connecting to the local handoff")
		await get_tree().create_timer(0.01).timeout
		_peer.poll()

	if _peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		_close_peer()
		return _failure("local handoff connection was refused")

	var hello := "HELLO %s %s\n" % [PROTOCOL, _token]
	var write_error := _peer.put_data(hello.to_utf8_buffer())
	if write_error != OK:
		_close_peer()
		return _failure("could not send the local handshake")

	var received := PackedByteArray()
	var response := ""
	while Time.get_ticks_msec() < deadline:
		_peer.poll()
		var available := _peer.get_available_bytes()
		if available > 0:
			var chunk: Array = _peer.get_partial_data(available)
			if chunk[0] != OK:
				break
			received.append_array(chunk[1])
			response = received.get_string_from_utf8()
			if response.contains("\n") or received.size() > MAX_RESPONSE_BYTES:
				break
		await get_tree().create_timer(0.01).timeout

	_close_peer()
	var line := response.strip_edges()
	if line == "OK":
		game_token = str(descriptor.get("game_token", ""))
		game_token_expires_at = int(descriptor.get("game_token_expires_at", 0))
		return {"ok": true}
	if line == "DENY":
		return _failure("local handoff was denied")
	return _failure("local handoff returned an unexpected response")


func _descriptor_path_from_args() -> String:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--handoff-file="):
			return arg.substr("--handoff-file=".length())
	return ""


func _read_descriptor(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return {}
	if file.get_length() > MAX_DESCRIPTOR_BYTES:
		file.close()
		return {}
	var text := file.get_as_text()
	file.close()
	var parsed: Variant = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return {}
	return parsed as Dictionary


func _validate_descriptor(descriptor: Dictionary) -> String:
	var version_value: Variant = descriptor.get("version")
	if typeof(version_value) not in [TYPE_INT, TYPE_FLOAT]:
		return "handoff descriptor has no version"
	if int(version_value) != SUPPORTED_VERSION:
		return "unsupported handoff descriptor version"

	if str(descriptor.get("protocol", "")) != PROTOCOL:
		return "unexpected handoff protocol"

	var token_value: Variant = descriptor.get("token")
	if typeof(token_value) != TYPE_STRING or str(token_value).is_empty():
		return "handoff descriptor is missing a token"

	var port_value: Variant = descriptor.get("port")
	if typeof(port_value) not in [TYPE_INT, TYPE_FLOAT]:
		return "handoff descriptor has no port"
	var port := int(port_value)
	if port < 1 or port > 65535:
		return "handoff descriptor has an invalid port"

	var expiry_value: Variant = descriptor.get("expires_at")
	if typeof(expiry_value) not in [TYPE_INT, TYPE_FLOAT]:
		return "handoff descriptor has no expiry"
	if float(expiry_value) <= Time.get_unix_time_from_system():
		return "handoff token expired"

	# The auth-service game token is optional. Offline launches omit it. It is
	# exposed after a successful HELLO but is never part of the HELLO protocol.
	var game_token_value: Variant = descriptor.get("game_token")
	if game_token_value != null:
		if typeof(game_token_value) != TYPE_STRING or str(game_token_value).is_empty():
			return "handoff descriptor has an invalid game token"
		var game_expiry_value: Variant = descriptor.get("game_token_expires_at")
		if typeof(game_expiry_value) not in [TYPE_INT, TYPE_FLOAT]:
			return "handoff descriptor has no game token expiry"
		if int(game_expiry_value) <= 0:
			return "handoff descriptor has an invalid game token expiry"

	return ""


func _close_peer() -> void:
	if _peer != null:
		_peer.disconnect_from_host()
		_peer = null
	_token = ""


func _failure(reason: String) -> Dictionary:
	return {"ok": false, "reason": reason}
