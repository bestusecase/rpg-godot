class_name ClientActorRegistry
extends RefCounted

## Client-side mirror of the server actor registry, keyed by stable `actor_id`.
##
## Reliable world state replaces the set on join; reliable spawn/death/despawn
## events update individual actors; frequent-state snapshots refresh transforms
## and converge the set by removing actors they no longer contain. Every actor
## keeps the previous and current authoritative positions plus the server
## interpolation target so presentation code can smooth between snapshots.

const MAX_DESPAWNED_HISTORY := 256


class Actor:
	extends RefCounted

	var actor_id := 0
	var kind := ""
	var content_id := ""
	var position := Vector3.ZERO
	var previous_position := Vector3.ZERO
	var interpolation_target := Vector3.ZERO
	var velocity := Vector3.ZERO
	var health := -1.0
	var max_health := -1.0
	var has_health := false
	var alive := true
	var state := ""
	var player_slot := -1
	var weapon_id := ""
	var updated_ms := 0
	var last_seq := -1

	func sample_position(now_ms: int, delay_ms: int) -> Vector3:
		var delay := maxf(float(delay_ms) / 1000.0, 0.001)
		var elapsed := maxf(float(now_ms - updated_ms) / 1000.0, 0.0)
		return previous_position.lerp(position, clampf(elapsed / delay, 0.0, 1.0))


var interpolation_delay_ms := NetProtocol.INTERPOLATION_DELAY_MS

## Diagnostics. A healthy session keeps all of these at zero.
var records_applied := 0
var world_states_applied := 0
var duplicate_records := 0
var duplicate_spawn_events := 0
var unknown_actor_events := 0
var missing_removals := 0
var despawned_sightings := 0
var invalid_records := 0

var _actors: Dictionary = {}
var _despawned_ids: Dictionary = {}
var _despawned_order: Array[int] = []


func _init(delay_ms: int = NetProtocol.INTERPOLATION_DELAY_MS) -> void:
	interpolation_delay_ms = maxi(delay_ms, 0)


func set_interpolation_delay_ms(delay_ms: int) -> void:
	interpolation_delay_ms = maxi(delay_ms, 0)


func clear() -> void:
	_actors.clear()
	_despawned_ids.clear()
	_despawned_order.clear()


func get_actor(actor_id: int) -> Actor:
	return _actors.get(actor_id, null)


func has_actor(actor_id: int) -> bool:
	return _actors.has(actor_id)


func count() -> int:
	return _actors.size()


func ids() -> Array[int]:
	var values: Array[int] = []
	for actor_id in _actors:
		values.append(int(actor_id))
	values.sort()
	return values


func count_kind(kind: String) -> int:
	var total := 0
	for actor_id in _actors:
		if String(_actors[actor_id].kind) == kind:
			total += 1
	return total


func counts_by_kind() -> Dictionary:
	var counts := {}
	for kind in NetProtocol.ACTOR_KINDS:
		counts[kind] = 0
	for actor_id in _actors:
		var kind := String(_actors[actor_id].kind)
		counts[kind] = int(counts.get(kind, 0)) + 1
	return counts


func player_actor_ids() -> Array[int]:
	var values: Array[int] = []
	for actor_id in ids():
		if String(_actors[actor_id].kind) == NetProtocol.ACTOR_KIND_PLAYER:
			values.append(int(actor_id))
	return values


## Applies a reliable full-world message. The actor set is replaced, never
## merged, so a late join cannot retain actors from an older world.
func apply_world_state(message: Dictionary) -> void:
	var records: Variant = message.get("actors")
	if typeof(records) != TYPE_ARRAY:
		invalid_records += 1
		return
	_actors.clear()
	_apply_records(records, int(message.get("seq", -1)), Time.get_ticks_msec())
	world_states_applied += 1


## Applies a frequent-state snapshot. Actors missing from a valid snapshot are
## considered despawned and removed so the client converges even if a reliable
## despawn event was lost.
func apply_snapshot(snapshot: Dictionary) -> void:
	var records: Variant = snapshot.get("actors")
	if typeof(records) != TYPE_ARRAY:
		return
	var seen := _apply_records(
		records,
		int(snapshot.get("seq", -1)),
		Time.get_ticks_msec()
	)
	var missing: Array[int] = []
	for actor_id in _actors:
		if not seen.has(int(actor_id)):
			missing.append(int(actor_id))
	for actor_id in missing:
		_actors.erase(actor_id)
		_note_despawned(actor_id)
		missing_removals += 1


## Applies one reliable `actor_event` (`spawn`, `death`, or `despawn`).
func apply_event(message: Dictionary) -> void:
	var event := String(message.get("event", ""))
	var record_value: Variant = message.get("actor")
	if typeof(record_value) != TYPE_DICTIONARY:
		invalid_records += 1
		return
	var record: Dictionary = record_value
	var error := NetProtocol.validate_actor_record(record)
	if not error.is_empty():
		invalid_records += 1
		return
	var actor_id := int(record["actor_id"])
	var now := Time.get_ticks_msec()

	match event:
		"spawn":
			if _despawned_ids.has(actor_id):
				despawned_sightings += 1
			if _actors.has(actor_id):
				duplicate_spawn_events += 1
			_upsert(record, int(message.get("seq", -1)), now)
		"death":
			var actor := get_actor(actor_id)
			if actor == null:
				unknown_actor_events += 1
				return
			actor.alive = false
			actor.health = 0.0 if actor.has_health else actor.health
			actor.state = "dead"
			actor.updated_ms = now
		"despawn":
			if not _actors.has(actor_id):
				unknown_actor_events += 1
				return
			_actors.erase(actor_id)
			_note_despawned(actor_id)
		_:
			invalid_records += 1


## Previous/current positions, the server interpolation target, and the sampled
## position for this instant. `delay_ms` is configurable per client.
func get_interpolation(actor_id: int, now_ms: int = -1) -> Dictionary:
	var actor := get_actor(actor_id)
	if actor == null:
		return {}
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	var delay := maxf(float(interpolation_delay_ms) / 1000.0, 0.001)
	var elapsed := maxf(float(now - actor.updated_ms) / 1000.0, 0.0)
	var alpha := clampf(elapsed / delay, 0.0, 1.0)
	return {
		"actor_id": actor_id,
		"kind": actor.kind,
		"previous": actor.previous_position,
		"current": actor.position,
		"target": actor.interpolation_target,
		"position": actor.previous_position.lerp(actor.position, alpha),
		"alpha": alpha,
		"delay_ms": interpolation_delay_ms,
	}


func sample_position(actor_id: int, now_ms: int = -1) -> Vector3:
	var actor := get_actor(actor_id)
	if actor == null:
		return Vector3.ZERO
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	return actor.sample_position(now, interpolation_delay_ms)


func summary() -> Dictionary:
	return {
		"actors": count(),
		"kinds": counts_by_kind(),
		"world_states_applied": world_states_applied,
		"duplicate_records": duplicate_records,
		"duplicate_spawn_events": duplicate_spawn_events,
		"unknown_actor_events": unknown_actor_events,
		"missing_removals": missing_removals,
		"despawned_sightings": despawned_sightings,
		"invalid_records": invalid_records,
	}


func _apply_records(records: Array, sequence: int, now_ms: int) -> Dictionary:
	var seen := {}
	for value in records:
		if typeof(value) != TYPE_DICTIONARY:
			invalid_records += 1
			continue
		var record: Dictionary = value
		var error := NetProtocol.validate_actor_record(record)
		if not error.is_empty():
			invalid_records += 1
			continue
		var actor_id := int(record["actor_id"])
		if seen.has(actor_id):
			duplicate_records += 1
			continue
		seen[actor_id] = true
		if _despawned_ids.has(actor_id):
			despawned_sightings += 1
			continue
		_upsert(record, sequence, now_ms)
	return seen


func _upsert(record: Dictionary, sequence: int, now_ms: int) -> void:
	var actor_id := int(record["actor_id"])
	var position := NetProtocol.record_vector(record, "pos")
	var actor := get_actor(actor_id)
	if actor == null:
		actor = Actor.new()
		actor.actor_id = actor_id
		actor.previous_position = position
	else:
		actor.previous_position = actor.position

	actor.kind = String(record.get("kind", ""))
	actor.content_id = String(record.get("content_id", ""))
	actor.position = position
	actor.velocity = NetProtocol.record_vector(record, "vel")
	actor.interpolation_target = NetProtocol.record_vector(record, "target")
	actor.has_health = record.has("health")
	actor.health = float(record.get("health", -1.0))
	actor.max_health = float(record.get("max_health", -1.0))
	actor.alive = bool(record.get("alive", true))
	actor.state = String(record.get("state", ""))
	actor.player_slot = int(record.get("player_slot", -1))
	actor.weapon_id = String(record.get("weapon_id", ""))
	actor.updated_ms = now_ms
	actor.last_seq = sequence
	_actors[actor_id] = actor
	records_applied += 1


func _note_despawned(actor_id: int) -> void:
	_despawned_ids[actor_id] = true
	_despawned_order.append(actor_id)
	if _despawned_order.size() > MAX_DESPAWNED_HISTORY:
		var oldest: int = _despawned_order.pop_front()
		_despawned_ids.erase(oldest)
