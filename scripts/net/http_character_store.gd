class_name HTTPCharacterStore
extends CharacterStore

## Auth-service-backed character store for the dedicated game server.
##
## The game server is configured with a loopback auth base URL. Entry consumes
## the single-use game handoff token; every later call presents the opaque run
## token in the Authorization header. The account session token never reaches
## this process and the auth database is never opened directly.
##
## All five operations map to the auth service's /api/v1/game/* endpoints. The
## auth service validates the token, enforces one online character per account,
## and persists durable state transactionally. A transport failure is reported
## as `auth_unavailable`; the server rejects the entering client rather than
## admitting an unpersisted character.

const REQUEST_TIMEOUT := 5.0

var base_url := ""
var server_id := ""

var _lobby_ttl_ms := LOBBY_TTL_MS


func _init(auth_base_url: String = "", game_server_id: String = "") -> void:
	base_url = auth_base_url.trim_suffix("/")
	server_id = game_server_id


func requires_token() -> bool:
	return true


func enter(request: Dictionary) -> Dictionary:
	var response := await _post("/api/v1/game/enter", "", {
		"game_token": str(request.get("game_token", "")),
		"character_id": int(request.get("character_id", 0)),
		"protocol": int(request.get("protocol", 0)),
		"server_id": str(request.get("server_id", server_id)),
	})
	if not bool(response.get("ok", false)):
		return response
	var body: Dictionary = response["body"]
	var character: Variant = body.get("character")
	if typeof(character) != TYPE_DICTIONARY:
		return _failure("invalid_auth_response", "entry response has no character")
	return {
		"ok": true,
		"token": str(body.get("token", "")),
		"account_id": int(body.get("account_id", 0)),
		"expires_at": str(body.get("expires_at", "")),
		"character": character,
	}


func save(run_token: String, state: Dictionary) -> Dictionary:
	return await _state_call("/api/v1/game/save", run_token, {"state": state})


func lobby_ttl_ms() -> int:
	return _lobby_ttl_ms


func begin_lobby(request: Dictionary) -> Dictionary:
	var response := await _post("/api/v1/game/lobby", "", {
		"game_token": str(request.get("game_token", "")),
		"protocol": int(request.get("protocol", 0)),
		"server_id": str(request.get("server_id", server_id)),
	})
	if not bool(response.get("ok", false)):
		return response
	var body: Dictionary = response["body"]
	# The auth service owns the lobby lifetime; adopt what it reports.
	var reported_ttl_ms := int(body.get("expires_in_ms", 0))
	if reported_ttl_ms > 0:
		_lobby_ttl_ms = reported_ttl_ms
	return {
		"ok": true,
		"lobby_token": str(body.get("lobby_token", "")),
		"account_id": int(body.get("account_id", 0)),
		"characters": body.get("characters", []),
		"selected_id": int(body.get("selected_id", 0)),
		"limit": int(body.get("limit", 0)),
	}


func lobby_list(lobby_token: String) -> Dictionary:
	return await _lobby_call("/api/v1/game/lobby/list", lobby_token, {})


func lobby_create(lobby_token: String, name: String, body_color: String) -> Dictionary:
	return await _lobby_call("/api/v1/game/lobby/create", lobby_token, {
		"name": name,
		"body_color": body_color,
	})


func lobby_select(lobby_token: String, character_id: int) -> Dictionary:
	return await _lobby_call("/api/v1/game/lobby/select", lobby_token, {
		"character_id": character_id,
	})


func lobby_delete(lobby_token: String, character_id: int, name: String) -> Dictionary:
	return await _lobby_call("/api/v1/game/lobby/delete", lobby_token, {
		"character_id": character_id,
		"name": name,
	})


func lobby_enter(lobby_token: String, character_id: int) -> Dictionary:
	var response := await _post("/api/v1/game/lobby/enter", lobby_token, {
		"character_id": character_id,
		"protocol": NetProtocol.PROTOCOL_VERSION,
		"server_id": server_id,
	})
	if not bool(response.get("ok", false)):
		return response
	var body: Dictionary = response["body"]
	var character: Variant = body.get("character")
	if typeof(character) != TYPE_DICTIONARY:
		return _failure("invalid_auth_response", "lobby entry response has no character")
	return {
		"ok": true,
		"token": str(body.get("token", "")),
		"account_id": int(body.get("account_id", 0)),
		"expires_at": str(body.get("expires_at", "")),
		"character": character,
	}


func switch_character(
	run_token: String, character_id: int, outgoing_state: Dictionary
) -> Dictionary:
	return await _state_call("/api/v1/game/switch", run_token, {
		"character_id": character_id,
		"state": outgoing_state,
	})


func leave(run_token: String, state: Dictionary) -> Dictionary:
	return await _state_call("/api/v1/game/leave", run_token, {"state": state})


func describe() -> Dictionary:
	return {
		"kind": "http",
		"requires_token": true,
		"url": base_url,
		"server_id": server_id,
	}


func _state_call(path: String, run_token: String, payload: Dictionary) -> Dictionary:
	var response := await _post(path, run_token, payload)
	if not bool(response.get("ok", false)):
		return response
	var body: Dictionary = response["body"]
	var character: Variant = body.get("character")
	if typeof(character) != TYPE_DICTIONARY:
		return _failure("invalid_auth_response", "game state response has no character")
	return {"ok": true, "character": character}


func _lobby_call(path: String, lobby_token: String, payload: Dictionary) -> Dictionary:
	var response := await _post(path, lobby_token, payload)
	if not bool(response.get("ok", false)):
		return response
	var body: Dictionary = response["body"]
	return {
		"ok": true,
		"characters": body.get("characters", []),
		"selected_id": int(body.get("selected_id", 0)),
		"limit": int(body.get("limit", 0)),
	}


func _post(path: String, run_token: String, payload: Dictionary) -> Dictionary:
	if base_url.is_empty():
		return _failure("auth_unavailable", "no auth service is configured")
	if not is_inside_tree():
		return _failure("auth_unavailable", "character store is not in the scene tree")

	var request := HTTPRequest.new()
	request.timeout = REQUEST_TIMEOUT
	add_child(request)

	var headers := PackedStringArray([
		"Content-Type: application/json",
		"Accept: application/json",
		"Cache-Control: no-store",
	])
	if not run_token.is_empty():
		headers.append("Authorization: Bearer " + run_token)

	var error := request.request(
		base_url + path,
		headers,
		HTTPClient.METHOD_POST,
		JSON.stringify(payload)
	)
	if error != OK:
		request.queue_free()
		return _failure("auth_unavailable", "could not start the auth request")

	var completed: Array = await request.request_completed
	request.queue_free()
	if completed.size() < 4:
		return _failure("auth_unavailable", "auth request did not complete")
	var transport := int(completed[0])
	var status := int(completed[1])
	var raw: PackedByteArray = completed[3]
	if transport != HTTPRequest.RESULT_SUCCESS:
		return _failure("auth_unavailable", "auth service is unreachable")

	var parsed: Variant = JSON.parse_string(raw.get_string_from_utf8())
	if typeof(parsed) != TYPE_DICTIONARY:
		return _failure("invalid_auth_response", "auth response is not JSON")
	var body: Dictionary = parsed
	if status < 200 or status >= 300:
		return _failure(
			str(body.get("status", "auth_rejected")),
			str(body.get("error", "auth service rejected the request"))
		)
	return {"ok": true, "body": body}
