class_name ClientCombat
extends RefCounted

## Client-side combat presentation and authoritative-event mirror.
##
## A local attack animates immediately from the command edge: the prediction is
## presentation only and never decides damage. The server's reliable
## `combat_event` swing confirms or replaces it, and damage/death events carry
## the authoritative health and unique IDs so a client can apply each outcome
## exactly once. Replayed or duplicated events are counted and ignored.

const LOCAL_SWING_MS := 500
const EVENT_HISTORY := 64

var local_actor_id := -1

var predicted_swings := 0
var confirmed_swings := 0
var damage_events_applied := 0
var death_events_applied := 0
var duplicate_events := 0
var invalid_events := 0

## Last local predicted/confirmed swing presentation.
var local_swing: Dictionary = {}
var last_swing: Dictionary = {}
var last_damage: Dictionary = {}
var last_death: Dictionary = {}

## Mirror of enemy health from authoritative damage events. Snapshots remain
## the long-term source; these values make a hit visible before the next one.
var health_by_actor: Dictionary = {}
var damage_events: Array[Dictionary] = []
var death_events: Array[Dictionary] = []

var _seen_swings: Dictionary = {}
var _seen_hits: Dictionary = {}
var _seen_deaths: Dictionary = {}
var _predicted_attack_index := 0
var _last_predicted_ms := -100000


func reset(actor_id: int = -1) -> void:
	local_actor_id = actor_id
	predicted_swings = 0
	confirmed_swings = 0
	damage_events_applied = 0
	death_events_applied = 0
	duplicate_events = 0
	invalid_events = 0
	local_swing = {}
	last_swing = {}
	last_damage = {}
	last_death = {}
	health_by_actor.clear()
	damage_events.clear()
	death_events.clear()
	_seen_swings.clear()
	_seen_hits.clear()
	_seen_deaths.clear()
	_predicted_attack_index = 0
	_last_predicted_ms = -100000


func set_local_actor(actor_id: int) -> void:
	local_actor_id = int(actor_id)


## Called from the input path on the frame the attack button first goes down.
## This is what makes the swing feel immediate; the server still owns the hit.
func begin_local_swing(
	kind: String = "light", attack_index: int = -1, now_ms: int = -1
) -> bool:
	if local_actor_id <= 0:
		return false
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	if local_swing_active(now) and not bool(local_swing.get("confirmed", false)):
		return false
	if attack_index < 0:
		attack_index = _next_attack_index(now)
	_predicted_attack_index = attack_index
	_last_predicted_ms = now
	predicted_swings += 1
	local_swing = {
		"actor_id": local_actor_id,
		"kind": kind,
		"attack_index": attack_index,
		"started_ms": now,
		"confirmed": false,
		"swing_id": -1,
		"predicted": true,
	}
	return true


## Applies one reliable combat event. Returns true when it changed state, and
## false for a duplicate or malformed event. Duplicates never double-apply.
func apply_event(message: Dictionary, now_ms: int = -1) -> bool:
	var event := String(message.get("event", ""))
	match event:
		"swing":
			return _apply_swing(message, now_ms)
		"damage":
			return _apply_damage(message, now_ms)
		"death":
			return _apply_death(message, now_ms)
	invalid_events += 1
	return false


func is_duplicate_swing(swing_id: int) -> bool:
	return _seen_swings.has(swing_id)


func is_duplicate_hit(hit_id: int) -> bool:
	return _seen_hits.has(hit_id)


func is_duplicate_death(death_id: int) -> bool:
	return _seen_deaths.has(death_id)


func local_swing_active(now_ms: int = -1) -> bool:
	if local_swing.is_empty():
		return false
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	var elapsed := now - int(local_swing.get("started_ms", now))
	return elapsed >= 0 and elapsed < LOCAL_SWING_MS


## Presentation snapshot: local animation runs from the input edge, while
## `confirmed` becomes true when the authoritative swing arrives.
func get_local_swing_state(now_ms: int = -1) -> Dictionary:
	if local_swing.is_empty():
		return {"active": false}
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	var elapsed := maxi(0, now - int(local_swing.get("started_ms", now)))
	var state := local_swing.duplicate(true)
	state["active"] = elapsed < LOCAL_SWING_MS
	state["elapsed_ms"] = elapsed
	state["progress"] = clampf(float(elapsed) / float(LOCAL_SWING_MS), 0.0, 1.0)
	return state


func health_for(actor_id: int) -> float:
	return float(health_by_actor.get(actor_id, -1.0))


func describe() -> Dictionary:
	return {
		"local_actor_id": local_actor_id,
		"predicted_swings": predicted_swings,
		"confirmed_swings": confirmed_swings,
		"damage_events_applied": damage_events_applied,
		"death_events_applied": death_events_applied,
		"duplicate_events": duplicate_events,
		"invalid_events": invalid_events,
		"local_swing": get_local_swing_state(),
	}


func _apply_swing(message: Dictionary, now_ms: int) -> bool:
	var swing_id := _int_field(message, "swing_id")
	var actor_id := _int_field(message, "actor_id")
	if swing_id <= 0 or actor_id <= 0:
		invalid_events += 1
		return false
	if _seen_swings.has(swing_id):
		duplicate_events += 1
		return false
	_seen_swings[swing_id] = true
	confirmed_swings += 1
	last_swing = {
		"swing_id": swing_id,
		"actor_id": actor_id,
		"attack": String(message.get("attack", "")),
		"attack_index": int(message.get("attack_index", -1)),
		"weapon_id": String(message.get("weapon_id", "")),
		"skill_id": String(message.get("skill_id", "")),
		"tick": int(message.get("tick", -1)),
	}
	if actor_id == local_actor_id:
		var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
		if local_swing.is_empty() or not bool(local_swing.get("confirmed", false)):
			# The server confirmed the swing even if the local edge sampler was
			# between ticks. Start the presentation now so it still animates.
			if local_swing.is_empty():
				local_swing = {
					"actor_id": actor_id,
					"kind": last_swing["attack"],
					"attack_index": last_swing["attack_index"],
					"started_ms": now,
					"confirmed": false,
					"swing_id": -1,
					"predicted": false,
				}
		local_swing["confirmed"] = true
		local_swing["swing_id"] = swing_id
		local_swing["verified_kind"] = last_swing["attack"]
	return true


func _apply_damage(message: Dictionary, now_ms: int) -> bool:
	var hit_id := _int_field(message, "hit_id")
	var target := _int_field(message, "target")
	var attacker := _int_field(message, "attacker")
	var health := _float_field(message, "health")
	if hit_id <= 0 or target <= 0 or health < 0.0:
		invalid_events += 1
		return false
	if _seen_hits.has(hit_id):
		duplicate_events += 1
		return false
	_seen_hits[hit_id] = true
	damage_events_applied += 1
	health_by_actor[target] = health
	last_damage = {
		"hit_id": hit_id,
		"swing_id": _int_field(message, "swing_id"),
		"attacker": attacker,
		"target": target,
		"amount": snappedf(_float_field(message, "amount"), 0.01),
		"health": health,
		"max_health": snappedf(_float_field(message, "max_health"), 0.1),
		"kind": String(message.get("kind", "")),
		"killed": bool(message.get("killed", false)),
		"tick": int(message.get("tick", -1)),
	}
	_append_history(damage_events, last_damage)
	return true


func _apply_death(message: Dictionary, now_ms: int) -> bool:
	var death_id := _int_field(message, "death_id")
	var target := _int_field(message, "target")
	if death_id <= 0 or target <= 0:
		invalid_events += 1
		return false
	if _seen_deaths.has(death_id):
		duplicate_events += 1
		return false
	_seen_deaths[death_id] = true
	death_events_applied += 1
	health_by_actor[target] = 0.0
	last_death = {
		"death_id": death_id,
		"hit_id": _int_field(message, "hit_id"),
		"attacker": _int_field(message, "attacker"),
		"target": target,
		"kind": String(message.get("kind", "")),
		"tick": int(message.get("tick", -1)),
	}
	_append_history(death_events, last_death)
	return true


func _next_attack_index(now_ms: int) -> int:
	if now_ms - _last_predicted_ms > 900:
		return 0
	return (_predicted_attack_index + 1) % 3


func _append_history(history: Array[Dictionary], entry: Dictionary) -> void:
	history.append(entry.duplicate(true))
	while history.size() > EVENT_HISTORY:
		history.pop_front()


func _int_field(message: Dictionary, key: String) -> int:
	var value: Variant = message.get(key, -1)
	if typeof(value) != TYPE_INT and typeof(value) != TYPE_FLOAT:
		return -1
	return int(value)


func _float_field(message: Dictionary, key: String) -> float:
	var value: Variant = message.get(key, -1.0)
	if typeof(value) != TYPE_INT and typeof(value) != TYPE_FLOAT:
		return -1.0
	return float(value)
