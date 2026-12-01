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
var death_calls := 0

var characters: Dictionary = {}
var selected: Dictionary = {}
var game_tokens: Dictionary = {}
var run_tokens: Dictionary = {}
var online: Dictionary = {}
## Public dead archive, newest last. Deaths only: manual deletion never calls
## `death`, so it never appears here.
var dead_archive: Array = []
var dead_by_character: Dictionary = {}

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


func get_dead_archive() -> Array:
	return dead_archive.duplicate(true)


func has_dead_archive_record(character_id: int) -> bool:
	return dead_by_character.has(character_id)


func is_online(account_id: int) -> bool:
	return online.has(account_id)


func enter(request: Dictionary) -> Dictionary:
	enter_calls += 1
	if not reject_enter_code.is_empty():
		return _failure(reject_enter_code, "entry rejected by the test store")

	if int(request.get("protocol", 0)) != PROTOCOL:
		return _failure("incompatible_protocol", "game protocol is incompatible")

	var token := str(request.get("game_token", ""))
	var grant: Variant = game_tokens.get(token)
	if typeof(grant) != TYPE_DICTIONARY:
		return _failure("invalid_game_token", "game token is invalid or expired")
	if int(grant.get("expires_at_ms", 0)) <= _now_ms():
		game_tokens.erase(token)
		return _failure("invalid_game_token", "game token is invalid or expired")
	var account_id := int(grant.get("account_id", 0))
	game_tokens.erase(token)

	var character_id := int(request.get("character_id", 0))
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


## Permanently removes the attached living character and appends exactly one
## public archive record. Retried requests for the same character return the
## existing record instead of creating a duplicate.
func death(run_token: String, character_id: int) -> Dictionary:
	death_calls += 1
	var lease := _lease(run_token)
	if lease.is_empty():
		if dead_by_character.has(character_id):
			return {"ok": true, "character": dead_by_character[character_id].duplicate(true)}
		return _failure("invalid_game_token", "game session is invalid or expired")

	var dying_id := int(lease.get("character_id", 0))
	var record: Variant = characters.get(dying_id)
	if typeof(record) != TYPE_DICTIONARY:
		if dead_by_character.has(dying_id):
			return {"ok": true, "character": dead_by_character[dying_id].duplicate(true)}
		return _failure("character_not_found", "character not found")
	var archived := {
		"id": dying_id,
		"name": str(record.get("name", "")),
		"died_at": _timestamp_now(),
	}
	characters.erase(dying_id)
	if int(selected.get(int(lease.get("account_id", 0)), 0)) == dying_id:
		selected.erase(int(lease.get("account_id", 0)))
	var account_id := int(lease.get("account_id", 0))
	if online.get(account_id, "") == run_token:
		online.erase(account_id)
	run_tokens.erase(run_token)
	dead_by_character[dying_id] = archived
	dead_archive.append(archived.duplicate(true))
	_trim_dead_archive()
	return {"ok": true, "character": archived.duplicate(true)}


## Keeps the public archive bounded at fifty, matching the auth schema trigger.
func _trim_dead_archive() -> void:
	while dead_archive.size() > 50:
		var evicted: Dictionary = dead_archive.pop_front()
		var evicted_id := int(evicted.get("id", 0))
		if evicted_id > 0:
			dead_by_character.erase(evicted_id)


func _timestamp_now() -> String:
	return Time.get_datetime_string_from_unix_time(
		int(Time.get_unix_time_from_system()), false
	) + "Z"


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
		"death_calls": death_calls,
		"dead_archive": dead_archive.size(),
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
	return int(Time.get_unix_time_from_system() * 1000.0)
