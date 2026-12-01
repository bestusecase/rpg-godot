class_name ClientActorRegistry
extends RefCounted

## Client-side mirror of the server actor registry, keyed by stable `actor_id`.
##
## Reliable world state replaces the set on join; reliable spawn/death/despawn
## events update individual actors; frequent-state snapshots refresh transforms
## and converge the set by removing actors they no longer contain. Every actor
## keeps the previous and current authoritative positions plus the server
## interpolation target. `sample_position()` advances from the current sampled
## point toward the newest target over the configured delay window, so the
## target is consumed instead of being ignored.

## Diagnostics. A healthy session keeps all of these at zero.
var interpolation_delay_ms := NetProtocol.INTERPOLATION_DELAY_MS

var records_applied := 0
var world_states_applied := 0
var duplicate_records := 0
var duplicate_spawn_events := 0
var unknown_actor_events := 0
var missing_removals := 0
var stale_snapshots := 0
var reuse_violations := 0
var invalid_records := 0
## Legitimate same-identity resumes: a reserved actor ID returns after the
## disconnect grace window instead of being counted as a reuse violation.
var rejoin_spawns := 0

## Monotonic never-reuse invariant. Any actor ID at or below this value must
## already be active; otherwise the server reused a retired ID.
var highest_actor_id_seen := 0

var _actors: Dictionary = {}
var _latest_snapshot_seq := -1


class Actor:
	extends RefCounted

	var actor_id := 0
	var kind := ""
	var content_id := ""
	var position := Vector3.ZERO
	var previous_position := Vector3.ZERO
	var interpolation_target := Vector3.ZERO
	var interpolation_from := Vector3.ZERO
	var interpolation_to := Vector3.ZERO
	var interpolation_started_ms := -1
	var velocity := Vector3.ZERO
	var health := -1.0
	var max_health := -1.0
	var has_health := false
	var alive := true
	var state := ""
	var player_slot := -1
	var weapon_id := ""
	var player_name := ""
	## Authoritative skill cooldowns/charge data for the active weapon. Each
	## entry carries slot, id, behavior, cooldown_ms, remaining_ms, radius,
	## storm_radius, and cast_range. Client prediction is corrected from here.
	var skills: Array = []
	## Authoritative dodge charges, max, recharge ratio, and gate timer.
	var dodge: Dictionary = {}
	## In-progress server skill or storm-aim phase, or empty.
	var cast: Dictionary = {}
	## Authoritative weakness, stun, knockback, carry, and carrier state for an
	## enemy. Empty for other actor kinds. Client code mirrors it and never
	## derives or submits these values (#85).
	var status: Dictionary = {}
	## Storm zone geometry and cadence, present only for `kind == storm`.
	var storm_radius := 0.0
	var storm_caster := -1
	var storm_duration_ms := 0
	var storm_remaining_ms := 0
	var storm_tick_interval_ms := 0
	var storm_tick_damage := 0.0
	var storm_ticks_total := 0
	var storm_ticks_done := 0
	var updated_ms := 0
	var last_seq := -1

	func interpolation_alpha(now_ms: int, delay_ms: int) -> float:
		if interpolation_started_ms < 0:
			return 0.0
		var delay := maxf(float(delay_ms) / 1000.0, 0.001)
		var elapsed := maxf(float(now_ms - interpolation_started_ms) / 1000.0, 0.0)
		return clampf(elapsed / delay, 0.0, 1.0)

	func sample_position(now_ms: int, delay_ms: int) -> Vector3:
		if interpolation_started_ms < 0:
			return position
		return interpolation_from.lerp(
			interpolation_to,
			interpolation_alpha(now_ms, delay_ms)
		)


func _init(delay_ms: int = NetProtocol.INTERPOLATION_DELAY_MS) -> void:
	interpolation_delay_ms = maxi(delay_ms, 0)


func set_interpolation_delay_ms(delay_ms: int) -> void:
	var now := Time.get_ticks_msec()
	var old_delay := interpolation_delay_ms
	for actor_id in _actors:
		var actor: Actor = _actors[actor_id]
		var sampled := actor.sample_position(now, old_delay)
		actor.interpolation_from = sampled
		actor.interpolation_to = actor.interpolation_target
		actor.interpolation_started_ms = now
	interpolation_delay_ms = maxi(delay_ms, 0)


func clear() -> void:
	_actors.clear()
	_latest_snapshot_seq = -1
	highest_actor_id_seen = 0
	records_applied = 0
	world_states_applied = 0
	duplicate_records = 0
	duplicate_spawn_events = 0
	unknown_actor_events = 0
	missing_removals = 0
	stale_snapshots = 0
	reuse_violations = 0
	invalid_records = 0
	rejoin_spawns = 0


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
func apply_world_state(message: Dictionary, now_ms: int = -1) -> void:
	var records: Variant = message.get("actors")
	if typeof(records) != TYPE_ARRAY:
		invalid_records += 1
		return
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	var sequence := int(message.get("seq", -1))
	_actors.clear()
	_latest_snapshot_seq = maxi(_latest_snapshot_seq, sequence)
	_apply_records(records, sequence, now, false)
	world_states_applied += 1


## Applies a frequent-state snapshot. Actors missing from a valid snapshot are
## considered despawned and removed so the client converges even if a reliable
## despawn event was lost. Returns false for stale or duplicate sequences.
func apply_snapshot(snapshot: Dictionary, now_ms: int = -1) -> bool:
	var records: Variant = snapshot.get("actors")
	if typeof(records) != TYPE_ARRAY:
		invalid_records += 1
		return false
	var sequence_value: Variant = snapshot.get("seq")
	if typeof(sequence_value) != TYPE_INT and typeof(sequence_value) != TYPE_FLOAT:
		invalid_records += 1
		return false
	var sequence := int(sequence_value)
	if sequence <= _latest_snapshot_seq:
		stale_snapshots += 1
		return false
	_latest_snapshot_seq = sequence
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	var seen := _apply_records(records, sequence, now, true)
	var missing: Array[int] = []
	for actor_id in _actors:
		if not seen.has(int(actor_id)):
			missing.append(int(actor_id))
	for actor_id in missing:
		_actors.erase(actor_id)
		missing_removals += 1
	return true


## Applies one reliable `actor_event` (`spawn`, `death`, or `despawn`).
func apply_event(message: Dictionary, now_ms: int = -1) -> void:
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
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()

	match event:
		"spawn":
			var rejoin := bool(message.get("rejoin", false))
			if _actors.has(actor_id):
				duplicate_spawn_events += 1
			elif actor_id <= highest_actor_id_seen:
				# A reserved identity may resume after its reliable despawn even
				# though the monotonic high-water mark has passed it. Every other
				# old-ID spawn stays a reuse violation.
				if not rejoin:
					reuse_violations += 1
					return
				rejoin_spawns += 1
			_remember_actor_id(actor_id)
			_upsert(record, int(message.get("seq", -1)), now)
		"death":
			var actor := get_actor(actor_id)
			if actor == null:
				unknown_actor_events += 1
				_remember_actor_id(actor_id)
				return
			actor.alive = false
			actor.health = 0.0 if actor.has_health else actor.health
			actor.state = "dead"
			actor.updated_ms = now
		"despawn":
			if not _actors.has(actor_id):
				unknown_actor_events += 1
				_remember_actor_id(actor_id)
				return
			_actors.erase(actor_id)
		_:
			invalid_records += 1


## Previous/current positions, the server interpolation target, and the sampled
## position for this instant. The sampled position advances from the current
## rendered point toward the newest target over `interpolation_delay_ms`.
func get_interpolation(actor_id: int, now_ms: int = -1) -> Dictionary:
	var actor := get_actor(actor_id)
	if actor == null:
		return {}
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	return {
		"actor_id": actor_id,
		"kind": actor.kind,
		"previous": actor.previous_position,
		"current": actor.position,
		"target": actor.interpolation_target,
		"from": actor.interpolation_from,
		"to": actor.interpolation_to,
		"position": actor.sample_position(now, interpolation_delay_ms),
		"alpha": actor.interpolation_alpha(now, interpolation_delay_ms),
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
		"stale_snapshots": stale_snapshots,
		"reuse_violations": reuse_violations,
		"rejoin_spawns": rejoin_spawns,
		"highest_actor_id_seen": highest_actor_id_seen,
		"invalid_records": invalid_records,
	}


func _apply_records(
	records: Array, sequence: int, now_ms: int, detect_reuse: bool
) -> Dictionary:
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
		var existing: Actor = _actors.get(actor_id, null)
		if detect_reuse:
			if existing == null and actor_id <= highest_actor_id_seen:
				reuse_violations += 1
				continue
			if existing != null and existing.kind != String(record.get("kind", "")):
				reuse_violations += 1
				continue
		_remember_actor_id(actor_id)
		_upsert(record, sequence, now_ms)
	return seen


func _upsert(record: Dictionary, sequence: int, now_ms: int) -> void:
	var actor_id := int(record["actor_id"])
	var position := NetProtocol.record_vector(record, "pos")
	var target := NetProtocol.record_vector(record, "target")
	var actor := get_actor(actor_id)
	var delay_ms := maxi(interpolation_delay_ms, 1)
	var sampled_from := position
	if actor == null:
		actor = Actor.new()
		actor.actor_id = actor_id
		actor.previous_position = position
	else:
		sampled_from = actor.sample_position(now_ms, delay_ms)
		actor.previous_position = actor.position

	var refresh_segment := actor.interpolation_started_ms < 0 \
		or now_ms - actor.interpolation_started_ms >= delay_ms
	actor.kind = String(record.get("kind", ""))
	actor.content_id = String(record.get("content_id", ""))
	actor.position = position
	actor.velocity = NetProtocol.record_vector(record, "vel")
	actor.interpolation_target = target
	actor.has_health = record.has("health")
	actor.health = float(record.get("health", -1.0))
	actor.max_health = float(record.get("max_health", -1.0))
	actor.alive = bool(record.get("alive", true))
	actor.state = String(record.get("state", ""))
	actor.player_slot = int(record.get("player_slot", -1))
	actor.weapon_id = String(record.get("weapon_id", ""))
	actor.player_name = String(record.get("player_name", ""))
	var skills_value: Variant = record.get("skills", [])
	actor.skills = (skills_value as Array).duplicate(true) \
		if typeof(skills_value) == TYPE_ARRAY else []
	var dodge_value: Variant = record.get("dodge", {})
	actor.dodge = (dodge_value as Dictionary).duplicate(true) \
		if typeof(dodge_value) == TYPE_DICTIONARY else {}
	var cast_value: Variant = record.get("cast", {})
	actor.cast = (cast_value as Dictionary).duplicate(true) \
		if typeof(cast_value) == TYPE_DICTIONARY else {}
	var status_value: Variant = record.get("status", {})
	actor.status = (status_value as Dictionary).duplicate(true) \
		if typeof(status_value) == TYPE_DICTIONARY else {}
	actor.storm_radius = float(record.get("radius", 0.0))
	actor.storm_caster = int(record.get("caster", -1))
	actor.storm_duration_ms = int(record.get("duration_ms", 0))
	actor.storm_remaining_ms = int(record.get("remaining_ms", 0))
	actor.storm_tick_interval_ms = int(record.get("tick_interval_ms", 0))
	actor.storm_tick_damage = float(record.get("tick_damage", 0.0))
	actor.storm_ticks_total = int(record.get("ticks_total", 0))
	actor.storm_ticks_done = int(record.get("ticks_done", 0))
	actor.updated_ms = now_ms
	actor.last_seq = sequence
	if refresh_segment:
		actor.interpolation_from = sampled_from
		actor.interpolation_to = actor.interpolation_target
		actor.interpolation_started_ms = now_ms
	_actors[actor_id] = actor
	records_applied += 1


func _remember_actor_id(actor_id: int) -> void:
	highest_actor_id_seen = maxi(highest_actor_id_seen, actor_id)
