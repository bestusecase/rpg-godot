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

const HEARTBEAT_SECONDS := 10.0

## How long the server keeps a closed connection alive to flush its rejection.
const CLOSE_FLUSH_MS := 150


static func rates() -> Dictionary:
	return {
		"simulation": SIMULATION_HZ,
		"input": INPUT_HZ,
		"snapshot": SNAPSHOT_HZ,
	}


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


## Returns "" when the hello is compatible. The server checks this before it
## allocates a character slot or applies any gameplay state.
static func verify_hello(
	message: Dictionary,
	expected_protocol: int = PROTOCOL_VERSION,
	expected_build: String = BUILD_VERSION
) -> String:
	if String(message.get("t", "")) != "hello":
		return "handshake_required"
	var protocol: Variant = message.get("protocol")
	if typeof(protocol) != TYPE_INT and typeof(protocol) != TYPE_FLOAT:
		return "bad_hello"
	if int(protocol) != expected_protocol:
		return "incompatible_protocol"
	var build: Variant = message.get("build")
	if typeof(build) != TYPE_STRING or String(build).is_empty():
		return "bad_hello"
	if String(build) != expected_build:
		return "incompatible_build"
	return ""


static func welcome(slot_id: int, connection_id: int, actor_id: int = -1) -> Dictionary:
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
	return message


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
	actors: Array = []
) -> Dictionary:
	return {
		"t": "snapshot",
		"ch": CHANNEL_STATE,
		"seq": sequence,
		"tick": tick,
		"players": players,
		"actors": actors,
		"enemies_alive": enemies_alive,
		"ended": ended,
	}


## Reliable full-world message sent to a joining client after `welcome` and
## before the next frequent-state snapshot. It seeds the snapshot tracker so
## the client never needs an older snapshot to build the actor set.
static func world_state(
	sequence: int,
	tick: int,
	players: Array,
	actors: Array,
	enemies_alive: int,
	ended: bool
) -> Dictionary:
	return {
		"t": "world_state",
		"ch": CHANNEL_RELIABLE,
		"seq": sequence,
		"tick": tick,
		"players": players,
		"actors": actors,
		"enemies_alive": enemies_alive,
		"ended": ended,
	}


## Reliable actor lifecycle event. `event` is `spawn`, `death`, or `despawn`.
## The record is included for every event so the receiver can update or remove
## the actor without consulting a snapshot.
static func actor_event(event: String, record: Dictionary) -> Dictionary:
	return {
		"t": "actor_event",
		"ch": CHANNEL_RELIABLE,
		"event": event,
		"actor": record,
	}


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
