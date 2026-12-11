class_name NetProtocol
extends RefCounted

## Shared WSS protocol vocabulary for the authoritative server and its clients.
##
## Transport: one Godot `WebSocketPeer` per connection. WebSocket runs on TCP,
## so every frame is ordered and delivered or the connection dies. Channels are
## therefore an application-level contract, not separate datagram transports:
##
## - `reliable`: handshake, welcome, rejection, and lifecycle events. The
##   receiver processes every message in order and never drops one.
## - `state`: frequent snapshots. Each snapshot carries a monotonic `seq`; the
##   client applies only a newer sequence and drops stale or duplicate state.
##   The server also skips snapshot generation while that peer's outbound
##   buffer is backed up. A client therefore converges on the newest state
##   without replaying older snapshots. This is the "unreliable frequent-state"
##   substitute until an unreliable datagram transport is available.
##
## All messages are JSON objects with a string `t` type. The byte cap applies to
## the full encoded payload and is enforced by the WebSocket inbound buffer as
## well as by `decode`.

const BuildInfoSource = preload("res://scripts/build_info.gd")

const PROTOCOL_VERSION := BuildInfoSource.PROTOCOL_VERSION
const BUILD_VERSION := BuildInfoSource.BUILD_VERSION

const SIMULATION_HZ := 60
const INPUT_HZ := 30
const SNAPSHOT_HZ := 20

## Handshake/version failures close with the WebSocket policy code.
const CLOSE_NORMAL := 1000
const CLOSE_POLICY := 1008
const CLOSE_TOO_BIG := 1009

const CHANNEL_RELIABLE := "reliable"
const CHANNEL_STATE := "state"

## Replicated actor kinds and the delay used to build the interpolation target
## that travels with every actor record.
const ACTOR_KIND_PLAYER := "player"
const ACTOR_KIND_ENEMY := "enemy"
const ACTOR_KIND_ARROW := "arrow"
const ACTOR_KIND_STORM := "storm"
const ACTOR_KINDS := [
	ACTOR_KIND_PLAYER,
	ACTOR_KIND_ENEMY,
	ACTOR_KIND_ARROW,
	ACTOR_KIND_STORM,
]
const INTERPOLATION_DELAY_MS := 100

## The complete actor-record vocabulary. Tests assert that serialized records
## use only these keys so node identity cannot sneak onto the wire.
## `player_name` is an operator-supplied display name, never a node name.
const ACTOR_RECORD_KEYS := [
	"actor_id",
	"kind",
	"content_id",
	"pos",
	"vel",
	"target",
	"alive",
	"state",
	"health",
	"max_health",
	"player_slot",
	"weapon_id",
	"player_name",
	# Authoritative skill/charge mirror (#86). Optional on protocol 1.
	"skills",
	"dodge",
	"cast",
	# Authoritative weakness/stun/knockback/carry status (#85).
	"status",
	# Arrow Storm geometry and cadence (#86). Present only for `kind == storm`.
	"radius",
	"caster",
	"duration_ms",
	"remaining_ms",
	"tick_interval_ms",
	"tick_damage",
	"ticks_total",
	"ticks_done",
]

## Hard wire limit. A snapshot with four players is far below this.
const MAX_MESSAGE_BYTES := 16 * 1024
const MAX_NAME_LENGTH := 32

const DEFAULT_PORT := 9443
const DEFAULT_HANDSHAKE_TIMEOUT := 5.0

## Hard product cap: four active characters, no queue or spectator slot.
const MAX_PLAYERS := 4

## One and a half seconds of allowance absorbs a slow frame without letting a
## client exceed the sustained 30 Hz input target.
const INPUT_BURST := int(INPUT_HZ * 1.5)

## Input commands are intent, never position. Every input message repeats the
## newest few commands so one lost message does not lose a jump, dodge, attack,
## or sprint transition. The server applies each sequence at most once.
const INPUT_REDUNDANCY := 3
const INPUT_MAX_REDUNDANCY := 6
const INPUT_MAX_MOVE_LENGTH := 1.0
const INPUT_MOVE_TOLERANCE := 0.01
## A command tick this far ahead of the server is a desync or a forged command.
const INPUT_MAX_TICK_AHEAD := 240
## A sequence jump this large cannot be covered by redundancy; reject it.
const INPUT_MAX_SEQ_AHEAD := 600
const INPUT_MAX_BUTTONS := 1023
const INPUT_LOOK_LIMIT := TAU * 4.0
## Outcome fields that never belong in an intent command. A client may press
## attack, but the server alone resolves the arrow, its first hit, and damage.
const UNTRUSTED_INPUT_KEYS := [
	"hit",
	"hit_id",
	"hit_ids",
	"damage",
	"damages",
	"target",
	"targets",
	"killed",
	"authoritative",
	# Greatsword status and carry outcomes are resolved by the server (#85).
	"carry",
	"carried",
	"carrier",
	"stun",
	"stun_time",
	"knockback",
	"weakness",
	"weakness_time",
]

## Button bits shared by the client command builder and the server-side
## PlayerInputState. Sprint is a held modifier; dodge is the same physical
## Shift key pressed, so a client sets both while it is held.
const INPUT_BUTTON_ATTACK := 1
const INPUT_BUTTON_JUMP := 2
const INPUT_BUTTON_DODGE := 4
const INPUT_BUTTON_SPRINT := 8
const INPUT_BUTTON_SWAP := 16
const INPUT_BUTTON_SKILL_1 := 32
const INPUT_BUTTON_SKILL_2 := 64
const INPUT_BUTTON_SKILL_3 := 128
const INPUT_BUTTON_SKILL_4 := 256
const INPUT_BUTTON_SKILL_5 := 512
const INPUT_BUTTON_ACTIONS := {
	&"attack": INPUT_BUTTON_ATTACK,
	&"jump": INPUT_BUTTON_JUMP,
	&"dodge": INPUT_BUTTON_DODGE,
	&"sprint": INPUT_BUTTON_SPRINT,
	&"swap_weapon": INPUT_BUTTON_SWAP,
	&"skill_1": INPUT_BUTTON_SKILL_1,
	&"skill_2": INPUT_BUTTON_SKILL_2,
	&"skill_3": INPUT_BUTTON_SKILL_3,
	&"skill_4": INPUT_BUTTON_SKILL_4,
	&"skill_5": INPUT_BUTTON_SKILL_5,
}

const HEARTBEAT_SECONDS := 10.0

## Shared town timeline. The server keeps the town cleared for sixty seconds
## after the last living enemy dies, then respawns the authored roster. The
## deadline is an absolute Unix-millisecond timestamp so it survives a client
## reconnect; only the in-memory countdown is in scope for #90.
const TOWN_STATE_VERSION := 1
const TOWN_PHASE_ACTIVE := "active"
const TOWN_PHASE_COUNTDOWN := "countdown"
const TOWN_PHASES := [TOWN_PHASE_ACTIVE, TOWN_PHASE_COUNTDOWN]

## How long the server keeps a closed connection alive to flush its rejection.
const CLOSE_FLUSH_MS := 150

## Disconnect grace. A dropped character's admission slot and stable actor ID
## stay reserved for this long so a single-use reconnect token can reattach the
## same actor before the character is removed and its slot is released.
const RECONNECT_GRACE_MS := 10_000
## Entropy for the opaque reconnect token. Only the SHA-256 hash is retained by
## the server; the plaintext token is sent once in `welcome` and never logged or
## persisted.
const RECONNECT_TOKEN_BYTES := 32


## Creates a fresh opaque reconnect token. Callers must send it only to the
## owning connection and keep only its hash.
static func generate_reconnect_token() -> String:
	return Crypto.new().generate_random_bytes(RECONNECT_TOKEN_BYTES).hex_encode()


## Stable hash used to store and validate a reconnect token without keeping the
## plaintext capability in server memory.
static func hash_reconnect_token(token: String) -> String:
	var context := HashingContext.new()
	context.start(HashingContext.HASH_SHA256)
	context.update(token.to_utf8_buffer())
	return context.finish().hex_encode()


static func rates() -> Dictionary:
	return {
		"simulation": SIMULATION_HZ,
		"input": INPUT_HZ,
		"snapshot": SNAPSHOT_HZ,
	}


static func button_bit(action: StringName) -> int:
	return int(INPUT_BUTTON_ACTIONS.get(action, 0))


## One addressed input command. `move` is the raw movement axes
## (`x` strafe right, `y` forward) and `look` is the absolute camera yaw and
## pitch in radians. There is no position field: the server derives movement
## from its own simulation.
static func input_command(
	sequence: int,
	tick: int,
	move: Vector2,
	look: Vector2,
	buttons: int
) -> Dictionary:
	return {
		"seq": int(sequence),
		"tick": int(tick),
		"move": [snappedf(move.x, 0.001), snappedf(move.y, 0.001)],
		"look": [snappedf(look.x, 0.0001), snappedf(look.y, 0.0001)],
		"buttons": int(buttons) & INPUT_MAX_BUTTONS,
	}


## Wraps the newest command plus its redundant predecessors (newest first).
## `commands` must already be ordered newest first; older entries are trimmed to
## INPUT_MAX_REDUNDANCY so a message never grows without bound.
static func input_message(commands: Array) -> Dictionary:
	var valid: Array = []
	for command in commands:
		if typeof(command) == TYPE_DICTIONARY:
			valid.append(command)
		if valid.size() >= INPUT_MAX_REDUNDANCY:
			break
	if valid.is_empty():
		return {"t": "input", "ch": CHANNEL_RELIABLE}
	var newest: Dictionary = valid[0]
	return {
		"t": "input",
		"ch": CHANNEL_RELIABLE,
		"seq": int(newest.get("seq", 0)),
		"tick": int(newest.get("tick", 0)),
		"cmd": newest,
		"cmds": valid,
	}


## Extracts commands from either the redundant `cmds`/`cmd` form or the legacy
## single-command input message. Commands are returned oldest first so the
## caller can apply state transitions in causal order. Malformed containers fail
## closed; individual command validation is `validate_input_command`.
static func extract_input_commands(message: Dictionary) -> Dictionary:
	var raw: Array = []
	if message.has("cmds"):
		var value: Variant = message["cmds"]
		if typeof(value) != TYPE_ARRAY:
			return {"ok": false, "error": "bad_cmds", "commands": []}
		if value.size() > INPUT_MAX_REDUNDANCY:
			return {"ok": false, "error": "too_many_cmds", "commands": []}
		for entry in value:
			if typeof(entry) != TYPE_DICTIONARY:
				return {"ok": false, "error": "bad_cmd", "commands": []}
			raw.append(entry)
	elif message.has("cmd"):
		if typeof(message["cmd"]) != TYPE_DICTIONARY:
			return {"ok": false, "error": "bad_cmd", "commands": []}
		raw.append(message["cmd"])
	else:
		# Legacy input message: top-level seq/move/look/buttons.
		if not message.has("seq"):
			return {"ok": false, "error": "missing_seq", "commands": []}
		raw.append(message)

	if raw.is_empty():
		return {"ok": false, "error": "missing_cmd", "commands": []}

	# Sort ascending by sequence and drop duplicate sequences within the
	# message. Duplicate sequences across messages are dropped by the server.
	raw.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return int(a.get("seq", -1)) < int(b.get("seq", -1))
	)
	var commands: Array = []
	var seen := {}
	for command in raw:
		var sequence := int(command.get("seq", -1))
		if seen.has(sequence):
			continue
		seen[sequence] = true
		commands.append(command)
	return {"ok": true, "error": "", "commands": commands}


## Returns "" for a command the server can apply, or a rejection code. `stale`
## is deliberately separate from hard errors: duplicates and out-of-order
## commands are ignored rather than disconnecting a lossy client.
static func validate_input_command(
	command: Dictionary,
	last_sequence: int,
	server_tick: int
) -> String:
	var sequence_value: Variant = command.get("seq")
	if typeof(sequence_value) != TYPE_INT and typeof(sequence_value) != TYPE_FLOAT:
		return "missing_seq"
	var sequence := int(sequence_value)
	if sequence <= 0:
		return "bad_seq"
	if sequence <= last_sequence:
		return "stale"
	if sequence > last_sequence + INPUT_MAX_SEQ_AHEAD:
		return "input_sequence_gap"

	# A client may not send a position, even an unused one: authority stays
	# server-side and a position field is a protocol violation.
	for key in ["pos", "position", "server_pos", "client_pos"]:
		if command.has(key):
			return "untrusted_position"
	# The same applies to a pre-resolved projectile outcome. The dedicated
	# server owns travel, cover, the first hit, and damage; an intent command
	# carrying a hit id, target, or damage value is rejected outright.
	for key in UNTRUSTED_INPUT_KEYS:
		if command.has(key):
			return "untrusted_outcome"

	var tick_value: Variant = command.get("tick", -1)
	if typeof(tick_value) != TYPE_INT and typeof(tick_value) != TYPE_FLOAT:
		return "bad_tick"
	var tick := int(tick_value)
	if tick > server_tick + INPUT_MAX_TICK_AHEAD:
		return "input_tick_ahead"

	var move_value: Variant = command.get("move", [0.0, 0.0])
	if typeof(move_value) != TYPE_ARRAY or move_value.size() != 2:
		return "bad_move"
	for value in move_value:
		if typeof(value) != TYPE_INT and typeof(value) != TYPE_FLOAT:
			return "bad_move"
		if is_nan(float(value)) or is_inf(float(value)):
			return "bad_move"
	var move_length := Vector2(float(move_value[0]), float(move_value[1])).length()
	if move_length > INPUT_MAX_MOVE_LENGTH + INPUT_MOVE_TOLERANCE:
		return "impossible_movement"

	var look_value: Variant = command.get("look", [0.0, 0.0])
	if typeof(look_value) != TYPE_ARRAY or look_value.size() != 2:
		return "bad_look"
	for value in look_value:
		if typeof(value) != TYPE_INT and typeof(value) != TYPE_FLOAT:
			return "bad_look"
		var looked := float(value)
		if is_nan(looked) or is_inf(looked) or absf(looked) > INPUT_LOOK_LIMIT:
			return "invalid_look"

	var buttons_value: Variant = command.get("buttons", 0)
	if typeof(buttons_value) != TYPE_INT and typeof(buttons_value) != TYPE_FLOAT:
		return "bad_buttons"
	var buttons := int(buttons_value)
	if buttons < 0 or buttons > INPUT_MAX_BUTTONS:
		return "bad_buttons"
	return ""


static func encode(message: Dictionary) -> String:
	return JSON.stringify(message)


## Decodes one text message. The returned dictionary always has `ok`; a failure
## adds `error` and never partially exposes a malformed message.
static func decode(text: String) -> Dictionary:
	if text.to_utf8_buffer().size() > MAX_MESSAGE_BYTES:
		return {"ok": false, "error": "message_too_large"}
	var parsed: Variant = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return {"ok": false, "error": "invalid_json"}
	var message: Dictionary = parsed
	var message_type: Variant = message.get("t")
	if typeof(message_type) != TYPE_STRING or String(message_type).is_empty():
		return {"ok": false, "error": "missing_type"}
	return {"ok": true, "message": message}


## Stable reason code a launcher can use to enter its update-required flow.
## It is carried beside the specific legacy `code` so protocol-1 clients and
## old tests keep their existing rejection vocabulary.
const REASON_CODE_UPDATE_REQUIRED := "update_required"
const UPDATE_REQUIRED_CODES := [
	"incompatible_protocol",
	"incompatible_build",
	"incompatible_content",
]


## Returns true when a rejection code means the client must update rather than
## retry or fix local state.
static func is_update_required(code: String) -> bool:
	return code in UPDATE_REQUIRED_CODES


## Evaluates the complete pre-entry compatibility contract. The returned
## dictionary always has `ok`; a rejection also carries the stable `code`, a
## specific `reason`, and the version matrix in `extra`. The server calls this
## before it allocates a slot, consumes a game token, contacts the character
## store, or issues any state.
##
## `expected_content_schema` is the active pack schema this server speaks. Zero
## disables the content gate for a server without a validated pack.
## `server_content_version` is the active pack's opaque version. A client that
## declares `content_sync` may catch up through the #107 transfer, so only its
## supported schema is a hard gate. A client that declines sync must already
## report the active version.
static func evaluate_hello(
	message: Dictionary,
	expected_protocol: int = PROTOCOL_VERSION,
	expected_build: String = BUILD_VERSION,
	expected_content_schema: int = 0,
	server_content_version: String = ""
) -> Dictionary:
	if String(message.get("t", "")) != "hello":
		return _hello_failure("handshake_required", "")
	var protocol: Variant = message.get("protocol")
	if typeof(protocol) != TYPE_INT and typeof(protocol) != TYPE_FLOAT:
		return _hello_failure("bad_hello", "")
	var client_protocol := int(protocol)
	if client_protocol != expected_protocol:
		var protocol_reason := (
			"client_too_old" if client_protocol < expected_protocol else "client_too_new"
		)
		return _hello_failure("incompatible_protocol", protocol_reason, {
			"update_required": true,
			"reason_code": REASON_CODE_UPDATE_REQUIRED,
			"required_protocol": expected_protocol,
			"allowed_protocol": {"min": expected_protocol, "max": expected_protocol},
			"server_protocol": expected_protocol,
			"client_protocol": client_protocol,
			"required_build": expected_build,
			"server_build": expected_build,
			"client_build": str(message.get("build", "")),
			"required_content_schema": expected_content_schema,
			"server_content_version": server_content_version,
		})

	var build: Variant = message.get("build")
	if typeof(build) != TYPE_STRING or String(build).is_empty():
		return _hello_failure("bad_hello", "")
	var client_build := String(build)
	if client_build != expected_build:
		return _hello_failure("incompatible_build", "client_build_mismatch", {
			"update_required": true,
			"reason_code": REASON_CODE_UPDATE_REQUIRED,
			"required_protocol": expected_protocol,
			"allowed_protocol": {"min": expected_protocol, "max": expected_protocol},
			"server_protocol": expected_protocol,
			"client_protocol": client_protocol,
			"required_build": expected_build,
			"server_build": expected_build,
			"client_build": client_build,
			"required_content_schema": expected_content_schema,
			"server_content_version": server_content_version,
		})

	if expected_content_schema > 0:
		var sync_content := bool(message.get("content_sync", false))
		var schema_value: Variant = message.get("content_schema", null)
		var client_schema := expected_content_schema
		var declared_schema := false
		if typeof(schema_value) == TYPE_INT or typeof(schema_value) == TYPE_FLOAT:
			client_schema = int(schema_value)
			declared_schema = true
		if declared_schema and client_schema != expected_content_schema:
			return _hello_failure("incompatible_content", "content_schema_mismatch", {
				"update_required": true,
				"reason_code": REASON_CODE_UPDATE_REQUIRED,
				"required_protocol": expected_protocol,
				"allowed_protocol": {"min": expected_protocol, "max": expected_protocol},
				"server_protocol": expected_protocol,
				"client_protocol": client_protocol,
				"required_build": expected_build,
				"server_build": expected_build,
				"client_build": client_build,
				"required_content_schema": expected_content_schema,
				"allowed_content_schema": {
					"min": expected_content_schema,
					"max": expected_content_schema,
				},
				"server_content_schema": expected_content_schema,
				"client_content_schema": client_schema,
				"server_content_version": server_content_version,
				"client_content_version": str(message.get("content_version", "")),
			})
		var client_version := str(message.get("content_version", ""))
		if not sync_content and message.has("content_version") \
				and not server_content_version.is_empty() \
				and client_version != server_content_version:
			return _hello_failure("incompatible_content", "content_version_mismatch", {
				"update_required": true,
				"reason_code": REASON_CODE_UPDATE_REQUIRED,
				"required_protocol": expected_protocol,
				"allowed_protocol": {"min": expected_protocol, "max": expected_protocol},
				"server_protocol": expected_protocol,
				"client_protocol": client_protocol,
				"required_build": expected_build,
				"server_build": expected_build,
				"client_build": client_build,
				"required_content_schema": expected_content_schema,
				"allowed_content_schema": {
					"min": expected_content_schema,
					"max": expected_content_schema,
				},
				"server_content_schema": expected_content_schema,
				"client_content_schema": client_schema,
				"server_content_version": server_content_version,
				"client_content_version": client_version,
			})
	return {"ok": true, "code": "", "reason": "", "extra": {}}


static func _hello_failure(code: String, reason: String, extra: Dictionary = {}) -> Dictionary:
	var details := extra.duplicate(true)
	if not reason.is_empty():
		details["reason"] = reason
	return {"ok": false, "code": code, "reason": reason, "extra": details}


## Returns "" when the hello is compatible. The server checks this before it
## allocates a character slot or applies any gameplay state.
static func verify_hello(
	message: Dictionary,
	expected_protocol: int = PROTOCOL_VERSION,
	expected_build: String = BUILD_VERSION
) -> String:
	var result := evaluate_hello(message, expected_protocol, expected_build)
	if bool(result.get("ok", false)):
		return ""
	return String(result.get("code", "bad_hello"))


static func welcome(
	slot_id: int,
	connection_id: int,
	actor_id: int = -1,
	character: Dictionary = {},
	reconnect_token: String = "",
	grace_ms: int = RECONNECT_GRACE_MS,
	content: Dictionary = {}
) -> Dictionary:
	var message := {
		"t": "welcome",
		"ch": CHANNEL_RELIABLE,
		"protocol": PROTOCOL_VERSION,
		"build": BUILD_VERSION,
		"slot": slot_id,
		"connection": connection_id,
		"rates": rates(),
	}
	if actor_id >= 0:
		message["actor_id"] = actor_id
	if not reconnect_token.is_empty():
		# Ephemeral, single-use capability for a dropped connection. It is sent
		# only to its owner, only inside the encrypted reliable channel, and the
		# server keeps only its hash. Additive within protocol 1.
		message["reconnect_token"] = reconnect_token
		message["reconnect_grace_ms"] = maxi(0, grace_ms)
	if not character.is_empty():
		# Additive identity metadata for the authenticated character. Gameplay
		# state travels separately from the store and is never trusted from a
		# client. Existing protocol-1 clients ignore unknown welcome fields.
		message["character"] = {
			"id": int(character.get("id", 0)),
			"name": str(character.get("name", "")),
			"body_color": str(character.get("body_color", "")),
		}
	if not content.is_empty():
		# Authoritative active content advertisement (#107). Additive within
		# protocol 1: a client that does not know content ignores this object.
		message["content"] = content.duplicate(true)
	return message


## Reliable acknowledgement for an explicit character save.
static func character_saved(
	ok: bool, character: Dictionary = {}, code: String = "", message: String = ""
) -> Dictionary:
	var reply := {"t": "character_saved", "ch": CHANNEL_RELIABLE, "ok": ok}
	if ok:
		reply["character"] = character
	else:
		reply["code"] = code
		reply["message"] = message
	return reply


## Reliable lobby roster snapshot. The client renders cards from this and only
## echoes stable character IDs; the lobby token never appears on the wire.
static func lobby_state(
	ok: bool,
	characters: Array = [],
	limit: int = 0,
	selected_id: int = 0,
	code: String = "",
	message: String = ""
) -> Dictionary:
	var reply := {
		"t": "lobby_state",
		"ch": CHANNEL_RELIABLE,
		"ok": ok,
		"characters": characters.duplicate(true),
		"limit": int(limit),
		"selected_id": int(selected_id),
	}
	if not ok:
		reply["code"] = code
		reply["message"] = message
	return reply


## Reliable result of a character switch. On success the message carries the new
## stable actor and the durable identity; the server follows it with a full
## world state so the client rebuilds its actor set without guessing.
static func character_switched(
	ok: bool,
	character: Dictionary = {},
	actor_id: int = -1,
	slot: int = -1,
	code: String = "",
	message: String = ""
) -> Dictionary:
	var reply := {"t": "character_switch_result", "ch": CHANNEL_RELIABLE, "ok": ok}
	if ok:
		reply["character"] = character
		reply["actor_id"] = actor_id
		reply["slot"] = slot
	else:
		reply["code"] = code
		reply["message"] = message
	return reply


## Reliable per-player temporary-death event. Sent only to the dying player's
## connection; every other client learns the actor left the world from the
## reliable `actor_event` despawn. `can_respawn` is true because death is a
## temporary state; `waypoints` is the server-owned list the death map renders.
## This is additive within protocol 1.
const PLAYER_DEATH_CAUSES := ["combat", "harbour"]


static func player_death(
	death_id: int,
	actor_id: int,
	slot_id: int,
	cause: String,
	character: Dictionary = {},
	can_respawn: bool = true,
	can_switch: bool = false,
	waypoints: Array = []
) -> Dictionary:
	var message := {
		"t": "player_death",
		"ch": CHANNEL_RELIABLE,
		"death_id": int(death_id),
		"actor_id": int(actor_id),
		"slot": int(slot_id),
		"cause": cause if cause in PLAYER_DEATH_CAUSES else "combat",
		"can_respawn": can_respawn,
		"can_switch": can_switch,
	}
	if not waypoints.is_empty():
		message["waypoints"] = waypoints.duplicate(true)
	if not character.is_empty():
		message["character"] = {
			"id": int(character.get("id", 0)),
			"name": str(character.get("name", "")),
			"body_color": str(character.get("body_color", "")),
		}
	return message


## Reliable result of a temporary respawn request. The successful reply carries
## the fresh stable actor and server-chosen placement; the server follows it with
## a full world state so the client rebuilds its actor set.
static func player_respawned(
	ok: bool,
	actor_id: int = -1,
	slot_id: int = -1,
	position: Vector3 = Vector3.ZERO,
	character: Dictionary = {},
	code: String = "",
	message: String = ""
) -> Dictionary:
	var reply := {"t": "player_respawned", "ch": CHANNEL_RELIABLE, "ok": ok}
	if ok:
		reply["actor_id"] = int(actor_id)
		reply["slot"] = int(slot_id)
		reply["position"] = _vector3_array(position)
		if not character.is_empty():
			reply["character"] = {
				"id": int(character.get("id", 0)),
				"name": str(character.get("name", "")),
				"body_color": str(character.get("body_color", "")),
			}
	else:
		reply["code"] = code
		reply["message"] = message
	return reply


static func reject(code: String, message: String, extra: Dictionary = {}) -> Dictionary:
	var rejection := {
		"t": "reject",
		"ch": CHANNEL_RELIABLE,
		"code": code,
		"message": message,
		"protocol": PROTOCOL_VERSION,
		"build": BUILD_VERSION,
	}
	for key in extra:
		rejection[key] = extra[key]
	return rejection


## One replicated actor in the stable actor-registry vocabulary. Node names,
## node paths, and instance IDs never appear in the record: `actor_id` is the
## only identity the client uses, and `content_id` names validated content.
static func actor(
	actor_id: int,
	kind: String,
	content_id: String,
	position: Vector3,
	velocity: Vector3,
	alive: bool,
	state: String,
	health: float = -1.0,
	max_health: float = -1.0,
	extra: Dictionary = {}
) -> Dictionary:
	var record := {
		"actor_id": actor_id,
		"kind": kind,
		"content_id": content_id,
		"pos": _vector3_array(position),
		"vel": _vector3_array(velocity),
		"target": _vector3_array(
			position + velocity * (float(INTERPOLATION_DELAY_MS) / 1000.0)
		),
		"alive": alive,
		"state": state,
	}
	if health >= 0.0:
		record["health"] = snappedf(health, 0.1)
	if max_health >= 0.0:
		record["max_health"] = snappedf(max_health, 0.1)
	for key in extra:
		if not record.has(key):
			record[key] = extra[key]
	return record


static func snapshot(
	sequence: int,
	tick: int,
	players: Array,
	enemies_alive: int,
	ended: bool,
	actors: Array = [],
	input_acks: Dictionary = {},
	town: Dictionary = {}
) -> Dictionary:
	var message := {
		"t": "snapshot",
		"ch": CHANNEL_STATE,
		"seq": sequence,
		"tick": tick,
		"players": players,
		"actors": actors,
		"enemies_alive": enemies_alive,
		"ended": ended,
	}
	if not input_acks.is_empty():
		message["input_acks"] = input_acks
	if not town.is_empty():
		message["town"] = town
	return message


## Reliable full-world message sent to a joining client after `welcome` and
## before the next frequent-state snapshot. It seeds the snapshot tracker so
## the client never needs an older snapshot to build the actor set.
static func world_state(
	sequence: int,
	tick: int,
	players: Array,
	actors: Array,
	enemies_alive: int,
	ended: bool,
	town: Dictionary = {}
) -> Dictionary:
	var message := {
		"t": "world_state",
		"ch": CHANNEL_RELIABLE,
		"seq": sequence,
		"tick": tick,
		"players": players,
		"actors": actors,
		"enemies_alive": enemies_alive,
		"ended": ended,
	}
	if not town.is_empty():
		message["town"] = town
	return message


## One enemy slot in the versioned town snapshot. `slot` is the authored roster
## index, not a node identity. The authored `post` is always present so a late
## join can rebuild the respawn plan; `pos` and `actor_id` are present while the
## slot is occupied by a live replicated actor.
static func town_enemy_slot(
	slot_index: int,
	content_id: String,
	post: Vector3,
	alive: bool,
	actor_id: int = -1,
	position: Vector3 = Vector3.INF,
	health: float = -1.0
) -> Dictionary:
	var slot := {
		"slot": int(slot_index),
		"content_id": content_id,
		"post": _vector3_array(post),
		"alive": alive,
	}
	if actor_id > 0:
		slot["actor_id"] = int(actor_id)
	if position.is_finite():
		slot["pos"] = _vector3_array(position)
	if health >= 0.0:
		slot["health"] = snappedf(health, 0.1)
	return slot


## Versioned shared town state. This is embedded in `world_state` and every
## `snapshot`, and is also sent reliably as its own transition message when the
## clear countdown starts or the roster respawns. All timestamps are absolute
## Unix milliseconds from the server clock.
static func town_snapshot(
	phase: String,
	respawn_at_ms: int,
	server_now_ms: int,
	enemies: Array
) -> Dictionary:
	return {
		"version": TOWN_STATE_VERSION,
		"phase": phase if phase in TOWN_PHASES else TOWN_PHASE_ACTIVE,
		"respawn_at_ms": int(respawn_at_ms),
		"server_now_ms": int(server_now_ms),
		"enemies": enemies,
	}


## Reliable transition message carrying one versioned town snapshot.
static func town_state(snapshot: Dictionary) -> Dictionary:
	var message := snapshot.duplicate(true)
	message["t"] = "town_state"
	message["ch"] = CHANNEL_RELIABLE
	return message


## Reliable actor lifecycle event. `event` is `spawn`, `death`, or `despawn`.
## The record is included for every event so the receiver can update or remove
## the actor without consulting a snapshot. A `spawn` with `rejoin: true` is a
## reserved actor identity resuming after a reconnect: the id was previously
## despawned but is not a reuse, because it belongs to the same character.
static func actor_event(event: String, record: Dictionary, rejoin := false) -> Dictionary:
	var message := {
		"t": "actor_event",
		"ch": CHANNEL_RELIABLE,
		"event": event,
		"actor": record,
	}
	if rejoin:
		message["rejoin"] = true
	return message


## Reliable authoritative combat event. `event` is `swing`, `damage`, `death`,
## `projectile`, `storm`, or `storm_tick`. A `projectile` event is the
## server-owned launch of a bow arrow: it carries the stable actor id, the
## shooter, the content id, and the spawn position/velocity so clients can start
## a smooth tracer immediately. A `storm` event is the server-owned placement of
## an Arrow Storm zone (radius, cadence, tick count), and `storm_tick` labels one
## applied tick. These are additive within protocol 1: a client that does not
## know the type ignores it, and every field is plain identity/damage data.
const COMBAT_EVENTS := ["swing", "damage", "death", "projectile", "storm", "storm_tick"]


static func combat_event(event: String, fields: Dictionary = {}) -> Dictionary:
	var message := {
		"t": "combat_event",
		"ch": CHANNEL_RELIABLE,
		"event": event,
	}
	for key in fields:
		if not message.has(key):
			message[key] = fields[key]
	return message


static func lifecycle(
	event: String,
	connection_id: int,
	slot_id: int,
	player_count: int,
	actor_id: int = -1
) -> Dictionary:
	var message := {
		"t": "lifecycle",
		"ch": CHANNEL_RELIABLE,
		"event": event,
		"connection": connection_id,
		"slot": slot_id,
		"players": player_count,
	}
	if actor_id >= 0:
		message["actor_id"] = actor_id
	return message


## Authoritative content advertisement (#107). The server sends this in
## `welcome` and in `content_state` transitions. `version` is the opaque
## manifest version and `fingerprint` is the SHA-256 of the exact manifest and
## resource bytes a client needs for that version.
static func content_advertisement(
	version: String,
	fingerprint: String,
	source_commit: String = "",
	schema_version: int = 0
) -> Dictionary:
	var advertisement := {
		"version": version,
		"fingerprint": fingerprint,
		"protocol": PROTOCOL_VERSION,
	}
	if not source_commit.is_empty():
		advertisement["source_commit"] = source_commit
	if schema_version > 0:
		advertisement["schema_version"] = schema_version
	return advertisement


## Reliable content lifecycle notice. `state` is "active", "negotiating",
## "staged", or "rejected". A staged/rejected notice never changes the active
## version in the receiver.
static func content_state(
	version: String,
	fingerprint: String,
	state: String,
	code: String = "",
	message: String = ""
) -> Dictionary:
	var notice := {
		"t": "content_state",
		"ch": CHANNEL_RELIABLE,
		"version": version,
		"fingerprint": fingerprint,
		"state": state,
	}
	if not code.is_empty():
		notice["code"] = code
	if not message.is_empty():
		notice["message"] = message
	return notice


## Header for one chunked pack transfer. `chunks` is the number of following
## `content_chunk` messages; `total_bytes` is the encoded payload size.
static func content_offer(
	version: String,
	fingerprint: String,
	chunks: int,
	total_bytes: int,
	reason: String = ""
) -> Dictionary:
	var offer := {
		"t": "content_offer",
		"ch": CHANNEL_RELIABLE,
		"version": version,
		"fingerprint": fingerprint,
		"chunks": maxi(0, chunks),
		"total_bytes": maxi(0, total_bytes),
	}
	if not reason.is_empty():
		offer["reason"] = reason
	return offer


static func content_chunk(version: String, index: int, data: String) -> Dictionary:
	return {
		"t": "content_chunk",
		"ch": CHANNEL_RELIABLE,
		"version": version,
		"index": maxi(0, index),
		"data": data,
	}


## Client acknowledgement that it validated and staged a candidate pack. A
## false `ok` keeps the server on the previous compatible version.
static func content_ready(
	version: String,
	fingerprint: String,
	ok: bool,
	code: String = "",
	message: String = ""
) -> Dictionary:
	var ready := {
		"t": "content_ready",
		"ch": CHANNEL_RELIABLE,
		"version": version,
		"fingerprint": fingerprint,
		"ok": ok,
	}
	if not code.is_empty():
		ready["code"] = code
	if not message.is_empty():
		ready["message"] = message
	return ready


## Server instruction to publish the staged pack. The server has already
## applied the same version at its own tick boundary, so every receiver moves
## to the new pack before the next snapshot.
static func content_activate(version: String, fingerprint: String, tick: int) -> Dictionary:
	return {
		"t": "content_activate",
		"ch": CHANNEL_RELIABLE,
		"version": version,
		"fingerprint": fingerprint,
		"tick": int(tick),
	}


## Client confirmation that it activated the advertised version.
static func content_ack(version: String, fingerprint: String) -> Dictionary:
	return {
		"t": "content_ack",
		"ch": CHANNEL_RELIABLE,
		"version": version,
		"fingerprint": fingerprint,
	}


## Late-join or recovery request for the active pack.
static func content_request() -> Dictionary:
	return {"t": "content_request", "ch": CHANNEL_RELIABLE}


## Returns "" for a well-formed actor record. The client registry uses this
## before trusting any state so malformed or identity-free records are ignored.
static func validate_actor_record(record: Dictionary) -> String:
	var actor_id: Variant = record.get("actor_id")
	if typeof(actor_id) != TYPE_INT and typeof(actor_id) != TYPE_FLOAT:
		return "missing_actor_id"
	if int(actor_id) <= 0:
		return "bad_actor_id"
	var kind := String(record.get("kind", ""))
	if kind not in ACTOR_KINDS:
		return "bad_actor_kind"
	if typeof(record.get("content_id")) != TYPE_STRING:
		return "bad_content_id"
	for key in ["pos", "vel", "target"]:
		var vector: Variant = record.get(key)
		if typeof(vector) != TYPE_ARRAY or vector.size() != 3:
			return "bad_%s" % key
		for value in vector:
			if typeof(value) != TYPE_INT and typeof(value) != TYPE_FLOAT:
				return "bad_%s" % key
	if typeof(record.get("alive")) != TYPE_BOOL:
		return "bad_alive"
	if typeof(record.get("state")) != TYPE_STRING:
		return "bad_state"
	return ""


static func record_vector(record: Dictionary, key: String) -> Vector3:
	var value: Variant = record.get(key, [])
	if typeof(value) != TYPE_ARRAY or value.size() != 3:
		return Vector3.ZERO
	return Vector3(float(value[0]), float(value[1]), float(value[2]))


static func _vector3_array(value: Vector3) -> Array:
	return [
		snappedf(value.x, 0.01),
		snappedf(value.y, 0.01),
		snappedf(value.z, 0.01),
	]


## Token bucket for client input. `allow` consumes one token and is cheap enough
## to call per message; a client that exceeds the burst is disconnected.
class RateLimiter:
	extends RefCounted

	var capacity: float
	var refill_per_second: float

	var _tokens: float
	var _last_ms: int
	var _initialized := false


	func _init(rate_per_second: float, burst: float) -> void:
		refill_per_second = maxf(rate_per_second, 0.0)
		capacity = maxf(burst, 1.0)
		_tokens = capacity


	func allow(now_ms: int) -> bool:
		if not _initialized:
			_last_ms = now_ms
			_initialized = true
		var elapsed := maxf(0.0, float(now_ms - _last_ms) / 1000.0)
		_last_ms = now_ms
		_tokens = minf(capacity, _tokens + elapsed * refill_per_second)
		if _tokens < 1.0:
			return false
		_tokens -= 1.0
		return true


## Drops duplicate and out-of-order state. This is the client half of the
## frequent-state channel: only a strictly newer sequence replaces state.
class SnapshotTracker:
	extends RefCounted

	var latest_seq := -1
	var applied := 0
	var stale := 0


	func accept(sequence: int) -> bool:
		if sequence <= latest_seq:
			stale += 1
			return false
		latest_seq = sequence
		applied += 1
		return true

	## Seeds the tracker from a reliable world state. The next snapshot must be
	## strictly newer, but the world state itself is not counted as a snapshot.
	func seed(sequence: int) -> void:
		latest_seq = maxi(latest_seq, sequence)
