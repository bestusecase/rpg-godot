class_name CharacterStore
extends Node

## Character-entry and durable-state seam for the authoritative game server.
##
## The game server validates the network protocol, then asks a store to attach a
## character. A store validates the single-use game handoff token, enforces one
## online character per account, and returns the durable state to restore.
##
## Production uses `HTTPCharacterStore`, which talks to the auth service. Tests
## and offline development can inject `MemoryCharacterStore`; the server treats
## both through the same methods. A store that returns `requires_token() == true`
## makes the game token mandatory in `hello`.
##
## Only durable gameplay state crosses this seam. `whitelist_state` is the
## single definition of that state: combo counters, animation phases, input
## buffers, velocity, and other presentation state are dropped before any store
## or the database can see them.

const STABLE_ID_PATTERN := "^[a-z][a-z0-9_]{0,63}$"

## Roster rules shared by the in-memory store and the character screen. The auth
## character service (`services/auth/internal/character`) stays the authoritative
## validator for real accounts; these mirror its limits so tests and screen
## hints cannot drift from it.
const MAX_CHARACTERS := 3

## The one lobby-token lifetime on the Godot side, in milliseconds. It mirrors
## `gamesession.LobbyTTL` in the auth service (a Go test pins the two together);
## the auth-backed store adopts the service's reported value instead, and the
## game server takes its lobby timeout from `lobby_ttl_ms()`.
const LOBBY_TTL_MS := 300_000

## Stable reasons a lobby token is refused. An unknown, already-used, or
## foreign-instance token all report `LOBBY_UNKNOWN`.
const LOBBY_UNKNOWN := "invalid_lobby_token"
const LOBBY_EXPIRED := "lobby_expired"
const LOBBY_LOGGED_OUT := "lobby_logged_out"
const LOBBY_RESET := "lobby_reset"
const LOBBY_REFUSALS: Array[String] = [LOBBY_UNKNOWN, LOBBY_EXPIRED, LOBBY_LOGGED_OUT, LOBBY_RESET]
const NAME_MIN_LENGTH := 3
const NAME_MAX_LENGTH := 16
const NAME_PATTERN := "^[\\p{L}\\p{N} '\\-\u2019]+$"
const BODY_COLOR_PATTERN := "^(#([0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})|[a-zA-Z]{4,24})$"

const STATE_KEYS := [
	"health",
	"position",
	"equipped_weapon_id",
	"skill_cooldowns",
	"dodge_charges",
	"dodge_recharge_at_ms",
	"dodge_cooldown_at_ms",
	"last_combat_at_ms",
	"deaths",
	"played_seconds",
]


## Lifetime of a lobby token in milliseconds; also the game server's lobby
## timeout.
func lobby_ttl_ms() -> int:
	return LOBBY_TTL_MS


## True when the game server must require a game handoff token in `hello`.
func requires_token() -> bool:
	return true


## Attaches one character for an authenticated account.
## Request: `{game_token, character_id, protocol, server_id}`.
## Success: `{ok:true, token, expires_at, character:{...}}`.
func enter(_request: Dictionary) -> Dictionary:
	return _unimplemented()


## Exchanges a single-use game token for a short-lived lobby token and the
## account's roster. Request: `{game_token, protocol, server_id}`.
func begin_lobby(_request: Dictionary) -> Dictionary:
	return _unimplemented()


## Returns the roster for an authenticated lobby token.
func lobby_list(_lobby_token: String) -> Dictionary:
	return _unimplemented()


## Creates and selects one character through the lobby.
func lobby_create(_lobby_token: String, _name: String, _body_color: String) -> Dictionary:
	return _unimplemented()


## Saves a selection through the lobby.
func lobby_select(_lobby_token: String, _character_id: int) -> Dictionary:
	return _unimplemented()


## Deletes one character after the typed-name confirmation.
func lobby_delete(_lobby_token: String, _character_id: int, _name: String) -> Dictionary:
	return _unimplemented()


## Consumes the lobby token and attaches the chosen character.
func lobby_enter(_lobby_token: String, _character_id: int) -> Dictionary:
	return _unimplemented()


## Saves durable state and renews the online lease.
func save(_run_token: String, _state: Dictionary) -> Dictionary:
	return _unimplemented()


## Saves the outgoing character and attaches the selected one atomically.
func switch_character(
	_run_token: String, _character_id: int, _outgoing_state: Dictionary
) -> Dictionary:
	return _unimplemented()


## Saves final state and releases the online lease.
func leave(_run_token: String, _state: Dictionary) -> Dictionary:
	return _unimplemented()


## Stable diagnostics for tests and the ready line.
func describe() -> Dictionary:
	return {"kind": "unsupported", "requires_token": requires_token()}


## Returns only the durable subset of `state` with normalized scalar types.
## Unknown keys are dropped instead of being forwarded to persistence.
static func whitelist_state(state: Dictionary) -> Dictionary:
	var cleaned := {}
	var health_value: Variant = state.get("health", 100.0)
	if (typeof(health_value) == TYPE_INT or typeof(health_value) == TYPE_FLOAT) \
		and is_finite(float(health_value)):
		cleaned["health"] = float(health_value)
	else:
		cleaned["health"] = 100.0

	var position: Variant = state.get("position", [0.0, 0.0, 0.0])
	var clamped := [0.0, 0.0, 0.0]
	if typeof(position) == TYPE_ARRAY and position.size() == 3:
		for index in 3:
			var value: Variant = position[index]
			if typeof(value) == TYPE_INT or typeof(value) == TYPE_FLOAT:
				var component := float(value)
				if is_finite(component):
					clamped[index] = component
	cleaned["position"] = clamped

	var weapon := str(state.get("equipped_weapon_id", ""))
	cleaned["equipped_weapon_id"] = weapon if is_stable_id(weapon) else ""

	var cooldowns := {}
	var raw_cooldowns: Variant = state.get("skill_cooldowns", {})
	if typeof(raw_cooldowns) == TYPE_DICTIONARY:
		for key in raw_cooldowns:
			var skill_id := str(key)
			var deadline: Variant = raw_cooldowns[key]
			if typeof(deadline) != TYPE_INT and typeof(deadline) != TYPE_FLOAT:
				continue
			if not is_stable_id(skill_id):
				continue
			cooldowns[skill_id] = maxi(0, int(deadline))
			if cooldowns.size() >= 64:
				break
	cleaned["skill_cooldowns"] = cooldowns

	cleaned["dodge_charges"] = clampi(int(state.get("dodge_charges", 0)), 0, 64)
	cleaned["dodge_recharge_at_ms"] = maxi(0, int(state.get("dodge_recharge_at_ms", 0)))
	cleaned["dodge_cooldown_at_ms"] = maxi(0, int(state.get("dodge_cooldown_at_ms", 0)))
	cleaned["last_combat_at_ms"] = maxi(0, int(state.get("last_combat_at_ms", 0)))
	cleaned["deaths"] = maxi(0, int(state.get("deaths", 0)))
	cleaned["played_seconds"] = maxf(0.0, float(state.get("played_seconds", 0.0)))
	return cleaned


## True when `code` is one of the stable lobby-token refusal reasons.
static func is_lobby_refusal(code: String) -> bool:
	return LOBBY_REFUSALS.has(code)


## True when `value` passes the roster name rules after trimming.
static func is_valid_character_name(value: String) -> bool:
	for index in value.length():
		if value.unicode_at(index) < 32 or value.unicode_at(index) == 127:
			return false
	var trimmed := value.strip_edges()
	if trimmed.length() < NAME_MIN_LENGTH or trimmed.length() > NAME_MAX_LENGTH:
		return false
	var regex := RegEx.new()
	regex.compile(NAME_PATTERN)
	return regex.search(trimmed) != null


## True for a hex colour (#rgb, #rrggbb, #rrggbbaa) or a 4-24 letter name.
static func is_valid_body_color(value: String) -> bool:
	var regex := RegEx.new()
	regex.compile(BODY_COLOR_PATTERN)
	return regex.search(value.strip_edges()) != null


## Returns true for the shared stable content-ID grammar.
static func is_stable_id(value: String) -> bool:
	if value.is_empty() or value.length() > 64:
		return false
	var regex := RegEx.new()
	regex.compile(STABLE_ID_PATTERN)
	return regex.search(value) != null


func _failure(code: String, message: String) -> Dictionary:
	return {"ok": false, "code": code, "message": message}


func _unimplemented() -> Dictionary:
	return _failure("character_store_unimplemented", "character store is not configured")
