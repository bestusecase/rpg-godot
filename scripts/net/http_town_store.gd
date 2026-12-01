class_name HTTPTownStore
extends TownStore

## Auth-service-backed town-timeline store for the dedicated game server.
##
## The game server never opens the auth database. It calls the loopback
## `/api/v1/game/town/load` and `/api/v1/game/town/save` endpoints, which write
## the whole versioned timeline in one `world_state` transaction. The auth
## listener is loopback-only, so these service-internal endpoints are available
## to the game server process but not to public traffic.

const REQUEST_TIMEOUT := 5.0

var base_url := ""
var server_id := ""


func _init(auth_base_url: String = "", game_server_id: String = "") -> void:
	base_url = auth_base_url.trim_suffix("/")
	server_id = game_server_id


func load_state() -> Dictionary:
	var response := await _post("/api/v1/game/town/load", {
		"server_id": server_id,
	})
	if not bool(response.get("ok", false)):
		return response
	var body: Dictionary = response["body"]
	var found := bool(body.get("found", false))
	var state: Variant = body.get("town", {})
	if found and typeof(state) != TYPE_DICTIONARY:
		return _failure("invalid_auth_response", "town load response has no state")
	return {
		"ok": true,
		"found": found,
		"state": (state as Dictionary).duplicate(true) if found else {},
	}


func save_state(state: Dictionary) -> Dictionary:
	var response := await _post("/api/v1/game/town/save", {
		"server_id": server_id,
		"town": state,
	})
	if not bool(response.get("ok", false)):
		return response
	var body: Dictionary = response["body"]
	if str(body.get("status", "")) != "saved":
		return _failure("invalid_auth_response", "town save was not acknowledged")
	return {"ok": true}


func describe() -> Dictionary:
	return {
		"kind": "http",
		"url": base_url,
		"server_id": server_id,
	}


func _failure(code: String, message: String) -> Dictionary:
	return {"ok": false, "code": code, "message": message}


func _post(path: String, payload: Dictionary) -> Dictionary:
	if base_url.is_empty():
		return _failure("town_store_unavailable", "no auth service is configured")
	if not is_inside_tree():
		return _failure("town_store_unavailable", "town store is not in the scene tree")

	var request := HTTPRequest.new()
	request.timeout = REQUEST_TIMEOUT
	add_child(request)

	var headers := PackedStringArray([
		"Content-Type: application/json",
		"Accept: application/json",
		"Cache-Control: no-store",
	])
	var error := request.request(
		base_url + path,
		headers,
		HTTPClient.METHOD_POST,
		JSON.stringify(payload)
	)
	if error != OK:
		request.queue_free()
		return _failure("town_store_unavailable", "could not start the auth request")

	var completed: Array = await request.request_completed
	request.queue_free()
	if completed.size() < 4:
		return _failure("town_store_unavailable", "auth request did not complete")
	var transport := int(completed[0])
	var status := int(completed[1])
	var raw: PackedByteArray = completed[3]
	if transport != HTTPRequest.RESULT_SUCCESS:
		return _failure("town_store_unavailable", "auth service is unreachable")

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
