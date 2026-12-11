class_name MemoryCharacterStore
extends CharacterStore

## In-process character store for tests and offline development.
##
## It implements the same seam as the auth-backed store: single-use game tokens,
## one live character per account, a renewable online lease, durable state, and
## atomic switch. State survives new GameServer instances that share the store,
## which is how the Godot smoke test models a server restart.

const PROTOCOL := 1

var lease_ms := 120_000
## Tests can make every entry fail with this code.
var reject_enter_code := ""
var enter_calls := 0
var save_calls := 0
var switch_calls := 0
var leave_calls := 0

var characters: Dictionary = {}
var selected: Dictionary = {}
var game_tokens: Dictionary = {}
var run_tokens: Dictionary = {}
var online: Dictionary = {}

var _next_token := 1


func requires_token() -> bool:
	return true


## Creates one character owned by `account_id`. `state` is whitelisted.
func seed_character(
	account_id: int,
	character_id: int,
	name: String,
	body_color: String,
	state: Dictionary = {}
) -> void:
	characters[character_id] = {
		"id": character_id,
		"account_id": account_id,
		"name": name,
		"body_color": body_color,
		"created_at": "2026-03-01T10:00:00Z",
		"state": CharacterStore.whitelist_state(state),
	}
	if not selected.has(account_id):
		selected[account_id] = character_id


func select_character(account_id: int, character_id: int) -> void:
	selected[account_id] = character_id


## Issues a single-use game handoff token. An expiry in the past models an
## expired launcher token.
func issue_game_token(account_id: int, expires_at_ms: int = -1) -> String:
	var token := "game-token-%d" % _next_token
	_next_token += 1
	if expires_at_ms < 0:
		expires_at_ms = _now_ms() + 60_000
	game_tokens[token] = {"account_id": account_id, "expires_at_ms": expires_at_ms}
	return token


func get_character(character_id: int) -> Dictionary:
	var record: Variant = characters.get(character_id, {})
	if typeof(record) != TYPE_DICTIONARY:
		return {}
	return (record as Dictionary).duplicate(true)


func is_online(account_id: int) -> bool:
	return online.has(account_id)


func enter(request: Dictionary) -> Dictionary:
	enter_calls += 1
	if not reject_enter_code.is_empty():
		return _failure(reject_enter_code, "entry rejected by the test store")
	if int(request.get("protocol", 0)) != PROTOCOL:
		return _failure("incompatible_protocol", "game protocol is incompatible")
	var grant := _consume_game_token(str(request.get("game_token", "")))
	if not bool(grant.get("ok", false)):
		return grant
	return _attach_character(
		int(grant.get("account_id", 0)), int(request.get("character_id", 0))
	)


## Injected time source (Callable returning Unix milliseconds). Unset reads the
## system clock; tests install a fake and advance it instead of sleeping.
var clock_ms := Callable()
var lobby_tokens: Dictionary = {}
var lobby_calls := 0


## Exchanges a game token for a short-lived lobby token and returns the roster.
func begin_lobby(request: Dictionary) -> Dictionary:
	lobby_calls += 1
	if not reject_enter_code.is_empty():
		return _failure(reject_enter_code, "entry rejected by the test store")
	if int(request.get("protocol", 0)) != PROTOCOL:
		return _failure("incompatible_protocol", "game protocol is incompatible")
	var grant := _consume_game_token(str(request.get("game_token", "")))
	if not bool(grant.get("ok", false)):
		return grant
	var account_id := int(grant.get("account_id", 0))
	var token := "lobby-token-%d" % _next_token
	_next_token += 1
	lobby_tokens[token] = {
		"account_id": account_id,
		"expires_at_ms": _now_ms() + lobby_ttl_ms(),
	}
	var state := _lobby_state(account_id)
	state["ok"] = true
	state["lobby_token"] = token
	state["account_id"] = account_id
	state["expires_in_ms"] = lobby_ttl_ms()
	return state


## Models logout (one account) or password reset (`account_id` 0 revokes every
## lobby). A revoked token keeps its reason until it would have been pruned.
func revoke_lobbies(account_id: int, reason: String) -> void:
	for token in lobby_tokens.keys():
		var entry: Dictionary = lobby_tokens[token]
		if (account_id == 0 or int(entry.get("account_id", 0)) == account_id) \
			and str(entry.get("revoked", "")).is_empty():
			entry["revoked"] = reason


func lobby_list(lobby_token: String) -> Dictionary:
	lobby_calls += 1
	var lobby := _lobby(lobby_token)
	if lobby.has("code"):
		return lobby
	return _lobby_state(int(lobby.get("account_id", 0)))


func lobby_create(lobby_token: String, name: String, body_color: String) -> Dictionary:
	lobby_calls += 1
	var lobby := _lobby(lobby_token)
	if lobby.has("code"):
		return lobby
	var account_id := int(lobby.get("account_id", 0))
	var clean_name := name.strip_edges()
	if not CharacterStore.is_valid_character_name(clean_name):
		return _failure("invalid_character_name", "character names are 3-16 characters")
	if not CharacterStore.is_valid_body_color(body_color):
		return _failure("invalid_body_color", "body colour is invalid")
	var owned := _owned_characters(account_id)
	for record in owned:
		if String(record.get("name", "")).to_lower() == clean_name.to_lower():
			return _failure("duplicate_character_name", "another character already uses that name")
	if owned.size() >= MAX_CHARACTERS:
		return _failure("character_limit_reached", "account already has three living characters")
	var character_id := _next_character_id()
	characters[character_id] = {
		"id": character_id,
		"account_id": account_id,
		"name": clean_name,
		"body_color": body_color,
		"created_at": "2026-03-01T10:00:00Z",
		"state": CharacterStore.whitelist_state({}),
	}
	selected[account_id] = character_id
	return _lobby_state(account_id)


func lobby_select(lobby_token: String, character_id: int) -> Dictionary:
	lobby_calls += 1
	var lobby := _lobby(lobby_token)
	if lobby.has("code"):
		return lobby
	var account_id := int(lobby.get("account_id", 0))
	var record: Variant = characters.get(character_id)
	if typeof(record) != TYPE_DICTIONARY or int(record.get("account_id", 0)) != account_id:
		return _failure("character_not_found", "character not found")
	selected[account_id] = character_id
	return _lobby_state(account_id)


func lobby_delete(lobby_token: String, character_id: int, typed_name: String) -> Dictionary:
	lobby_calls += 1
	var lobby := _lobby(lobby_token)
	if lobby.has("code"):
		return lobby
	var account_id := int(lobby.get("account_id", 0))
	var record: Variant = characters.get(character_id)
	if typeof(record) != TYPE_DICTIONARY or int(record.get("account_id", 0)) != account_id:
		return _failure("character_not_found", "character not found")
	if String(record.get("name", "")) != typed_name:
		return _failure("character_name_mismatch", "typed character name does not match")
	characters.erase(character_id)
	if int(selected.get(account_id, 0)) == character_id:
		selected.erase(account_id)
	return _lobby_state(account_id)


func lobby_enter(lobby_token: String, character_id: int) -> Dictionary:
	lobby_calls += 1
	var lobby := _lobby(lobby_token)
	if lobby.has("code"):
		return lobby
	lobby_tokens.erase(lobby_token)
	return _attach_character(int(lobby.get("account_id", 0)), character_id)


func _consume_game_token(game_token: String) -> Dictionary:
	var grant: Variant = game_tokens.get(game_token)
	if typeof(grant) != TYPE_DICTIONARY:
		return _failure("invalid_game_token", "game token is invalid or expired")
	if int(grant.get("expires_at_ms", 0)) <= _now_ms():
		game_tokens.erase(game_token)
		return _failure("invalid_game_token", "game token is invalid or expired")
	game_tokens.erase(game_token)
	return {"ok": true, "account_id": int(grant.get("account_id", 0))}


func _attach_character(account_id: int, requested_character_id: int) -> Dictionary:
	var character_id := requested_character_id
	if character_id <= 0:
		character_id = int(selected.get(account_id, 0))
	if character_id <= 0:
		return _failure("character_not_found", "account has no selected character")
	var record: Variant = characters.get(character_id)
	if typeof(record) != TYPE_DICTIONARY or int(record.get("account_id", 0)) != account_id:
		return _failure("character_not_found", "character not found")

	if online.has(account_id):
		var existing_token := str(online[account_id])
		if _lease_is_live(existing_token):
			return _failure("character_online", "another character is already online")
		online.erase(account_id)

	var run_token := "run-token-%d" % _next_token
	_next_token += 1
	run_tokens[run_token] = {
		"account_id": account_id,
		"character_id": character_id,
		"expires_at_ms": _now_ms() + lease_ms,
	}
	online[account_id] = run_token
	return {
		"ok": true,
		"token": run_token,
		"account_id": account_id,
		"expires_at": int(run_tokens[run_token]["expires_at_ms"]),
		"character": _public_character(record),
	}


## Returns the live lobby entry, or a failure dictionary (has `code`) with the
## stable refusal reason. Expired and revoked entries are kept for one more TTL
## so a stale token keeps its precise reason, then pruned.
func _lobby(lobby_token: String) -> Dictionary:
	var now := _now_ms()
	for token in lobby_tokens.keys():
		if now >= int(lobby_tokens[token].get("expires_at_ms", 0)) + lobby_ttl_ms():
			lobby_tokens.erase(token)
	var entry: Variant = lobby_tokens.get(lobby_token)
	if typeof(entry) != TYPE_DICTIONARY:
		return _lobby_failure(LOBBY_UNKNOWN)
	var revoked := str(entry.get("revoked", ""))
	if not revoked.is_empty():
		return _lobby_failure(revoked)
	if now >= int(entry.get("expires_at_ms", 0)):
		return _lobby_failure(LOBBY_EXPIRED)
	return entry


func _lobby_failure(code: String) -> Dictionary:
	var messages := {
		LOBBY_UNKNOWN: "lobby token is invalid or already used",
		LOBBY_EXPIRED: "lobby token has expired",
		LOBBY_LOGGED_OUT: "lobby token was revoked by logout",
		LOBBY_RESET: "lobby token was revoked by a password reset",
	}
	return _failure(code, str(messages.get(code, "lobby token is invalid")))


func _lobby_state(account_id: int) -> Dictionary:
	var owned := _owned_characters(account_id)
	var entries: Array = []
	for record in owned:
		entries.append(_public_character(record))
	return {
		"ok": true,
		"characters": entries,
		"selected_id": int(selected.get(account_id, 0)),
		"limit": MAX_CHARACTERS,
	}


func _owned_characters(account_id: int) -> Array:
	var owned: Array = []
	for character_id in characters.keys():
		var record: Dictionary = characters[character_id]
		if int(record.get("account_id", 0)) == account_id:
			owned.append(record)
	owned.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return int(a.get("id", 0)) < int(b.get("id", 0))
	)
	return owned


func _next_character_id() -> int:
	var highest := 0
	for character_id in characters.keys():
		highest = maxi(highest, int(character_id))
	# Keep IDs disjoint from seeded account-scoped ranges (101, 201, ...).
	return maxi(highest + 1, 1000)


func save(run_token: String, state: Dictionary) -> Dictionary:
	save_calls += 1
	var lease := _lease(run_token)
	if lease.is_empty():
		return _failure("invalid_game_token", "game session is invalid or expired")
	var character_id := int(lease.get("character_id", 0))
	var record: Variant = characters.get(character_id)
	if typeof(record) != TYPE_DICTIONARY:
		return _failure("character_not_found", "character not found")
	record["state"] = CharacterStore.whitelist_state(state)
	lease["expires_at_ms"] = _now_ms() + lease_ms
	return {"ok": true, "character": _public_character(record)}


func switch_character(
	run_token: String, character_id: int, outgoing_state: Dictionary
) -> Dictionary:
	switch_calls += 1
	var lease := _lease(run_token)
	if lease.is_empty():
		return _failure("invalid_game_token", "game session is invalid or expired")

	# Save the outgoing character before the lease points at the incoming one.
	var outgoing := int(lease.get("character_id", 0))
	var outgoing_record: Variant = characters.get(outgoing)
	if typeof(outgoing_record) != TYPE_DICTIONARY:
		return _failure("character_not_found", "outgoing character not found")
	outgoing_record["state"] = CharacterStore.whitelist_state(outgoing_state)

	if character_id <= 0 or character_id == outgoing:
		lease["expires_at_ms"] = _now_ms() + lease_ms
		return {"ok": true, "character": _public_character(outgoing_record)}

	var record: Variant = characters.get(character_id)
	if typeof(record) != TYPE_DICTIONARY or int(record.get("account_id", 0)) != int(lease.get("account_id", 0)):
		return _failure("character_not_found", "character not found")

	lease["character_id"] = character_id
	lease["expires_at_ms"] = _now_ms() + lease_ms
	return {"ok": true, "character": _public_character(record)}


func leave(run_token: String, state: Dictionary) -> Dictionary:
	leave_calls += 1
	var lease := _lease(run_token)
	if lease.is_empty():
		return _failure("invalid_game_token", "game session is invalid or expired")
	var character_id := int(lease.get("character_id", 0))
	var record: Variant = characters.get(character_id)
	if typeof(record) == TYPE_DICTIONARY:
		record["state"] = CharacterStore.whitelist_state(state)
	var account_id := int(lease.get("account_id", 0))
	if online.get(account_id, "") == run_token:
		online.erase(account_id)
	run_tokens.erase(run_token)
	return {
		"ok": true,
		"character": _public_character(record) if typeof(record) == TYPE_DICTIONARY else {},
	}


func describe() -> Dictionary:
	return {
		"kind": "memory",
		"requires_token": true,
		"characters": characters.size(),
		"online": online.size(),
		"enter_calls": enter_calls,
		"save_calls": save_calls,
		"switch_calls": switch_calls,
		"leave_calls": leave_calls,
	}


## Test hook: forget every lease without saving. Models a crashed server whose
## lease has not yet expired.
func expire_all_leases() -> void:
	run_tokens.clear()
	online.clear()


func _lease(run_token: String) -> Dictionary:
	var lease: Variant = run_tokens.get(run_token)
	if typeof(lease) != TYPE_DICTIONARY:
		return {}
	if int(lease.get("expires_at_ms", 0)) <= _now_ms():
		var account_id := int(lease.get("account_id", 0))
		run_tokens.erase(run_token)
		if online.get(account_id, "") == run_token:
			online.erase(account_id)
		return {}
	return lease


func _lease_is_live(_run_token: String) -> bool:
	return not _lease(_run_token).is_empty()


func _public_character(record: Dictionary) -> Dictionary:
	return {
		"id": int(record.get("id", 0)),
		"name": str(record.get("name", "")),
		"body_color": str(record.get("body_color", "")),
		"created_at": str(record.get("created_at", "")),
		"state": (record.get("state", {}) as Dictionary).duplicate(true),
	}


func _now_ms() -> int:
	if clock_ms.is_valid():
		return int(clock_ms.call())
	return int(Time.get_unix_time_from_system() * 1000.0)
