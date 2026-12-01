class_name ClientStormAim
extends RefCounted

## Client-local Arrow Storm aiming and placement prediction (#86).
##
## Aiming must never wait for a round trip, so the local client computes the
## ground marker from its own look angles and shows it immediately. The server
## still validates the cast: it owns the storm's actor identity, position,
## ticks, damage, lifetime, and cleanup. When the reliable `storm` event
## arrives, the predicted placement is confirmed and its positional error is
## recorded; a prediction that never receives one is counted and dropped.

## How long a local placement may wait for the authoritative storm event.
const PREDICTED_STORM_TIMEOUT_MS := 900
const MAX_PREDICTED := 4
const DEFAULT_CAST_RANGE := 30.0
const AIM_ORIGIN_HEIGHT := 1.65

var local_actor_id := -1
var aiming := false
var slot := -1
var target := Vector3.ZERO
var target_valid := false
var radius := 5.0
var cast_range := DEFAULT_CAST_RANGE

var predicted_storms := 0
var confirmed_storms := 0
var rejected_storms := 0
var corrections := 0
var started_ms := 0
var last_correction := 0.0
var last_storm_event: Dictionary = {}

var _predicted: Array[Dictionary] = []


func reset(actor_id: int = -1) -> void:
	local_actor_id = int(actor_id)
	aiming = false
	slot = -1
	target = Vector3.ZERO
	target_valid = false
	radius = 5.0
	cast_range = DEFAULT_CAST_RANGE
	predicted_storms = 0
	confirmed_storms = 0
	rejected_storms = 0
	corrections = 0
	started_ms = 0
	last_correction = 0.0
	last_storm_event = {}
	_predicted.clear()


func set_local_actor(actor_id: int) -> void:
	local_actor_id = int(actor_id)


func is_aiming() -> bool:
	return aiming


## Starts local aiming for a storm skill. `skill` is the authoritative skill
## entry from the actor record; the server only spends the cooldown on place.
func start(new_slot: int, skill: Dictionary) -> void:
	aiming = true
	slot = int(new_slot)
	radius = float(skill.get("storm_radius", 5.0))
	cast_range = float(skill.get("cast_range", DEFAULT_CAST_RANGE))
	if cast_range <= 0.0:
		cast_range = DEFAULT_CAST_RANGE
	target_valid = false
	target = Vector3.ZERO
	started_ms = Time.get_ticks_msec()


func cancel() -> void:
	aiming = false
	slot = -1
	target_valid = false
	target = Vector3.ZERO


## Refreshes the local ground marker from the local actor position and the
## current look angles. This is presentation only; the server recomputes the
## real target from the same look intent.
func update(actor: ClientActorRegistry.Actor, look: Vector2, now_ms: int = -1) -> void:
	if not aiming:
		return
	if actor == null:
		target_valid = false
		return
	var yaw := float(look.x)
	var pitch := float(look.y)
	var direction := Vector3(
		-sin(yaw) * cos(pitch),
		sin(pitch),
		-cos(yaw) * cos(pitch)
	).normalized()
	var origin := actor.position + Vector3.UP * AIM_ORIGIN_HEIGHT
	if direction.y >= -0.02:
		# Aiming at or above the horizon has no ground target.
		target_valid = false
		return
	var ground_y := 0.0
	var distance := (ground_y - origin.y) / direction.y
	if distance <= 0.0:
		target_valid = false
		return
	var point := origin + direction * distance
	var flat_distance := Vector2(point.x - actor.position.x, point.z - actor.position.z).length()
	if flat_distance > cast_range:
		target_valid = false
		target = point
		return
	target = point
	target_valid = true


## Records a presentation-only local placement. The server still decides whether
## the storm exists and where it lands.
func predict_place(now_ms: int = -1) -> Dictionary:
	if not aiming or not target_valid:
		return {}
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	var entry := {
		"slot": slot,
		"position": target,
		"radius": radius,
		"started_ms": now,
		"resolved": false,
		"correction": 0.0,
	}
	_predicted.append(entry)
	while _predicted.size() > MAX_PREDICTED:
		_predicted.pop_front()
	predicted_storms += 1
	return entry.duplicate(true)


## Confirms the oldest local placement with the reliable authoritative storm.
func apply_storm_event(message: Dictionary, now_ms: int = -1) -> bool:
	var attacker := int(message.get("attacker", -1))
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	last_storm_event = {
		"actor_id": int(message.get("actor_id", -1)),
		"attacker": attacker,
		"content_id": String(message.get("content_id", "")),
		"pos": _vector(message.get("pos", [])),
		"radius": float(message.get("radius", 0.0)),
		"ticks_total": int(message.get("ticks_total", 0)),
		"at_ms": now,
	}
	if attacker != local_actor_id:
		return true
	var entry := _take_predicted()
	if entry.is_empty():
		return true
	confirmed_storms += 1
	var predicted_position: Vector3 = entry.get("position", Vector3.ZERO)
	var authoritative_position: Vector3 = last_storm_event.get("pos", Vector3.ZERO)
	var correction := predicted_position.distance_to(authoritative_position)
	last_correction = correction
	if correction > 0.01:
		corrections += 1
	last_storm_event["predicted"] = true
	last_storm_event["correction"] = correction
	last_storm_event["predicted_position"] = entry.get("position", Vector3.ZERO)
	return true


## Drops placements that never received an authoritative storm.
func prune(now_ms: int = -1) -> void:
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	var kept: Array[Dictionary] = []
	for entry in _predicted:
		if bool(entry.get("resolved", false)):
			continue
		if now - int(entry.get("started_ms", now)) < PREDICTED_STORM_TIMEOUT_MS:
			kept.append(entry)
			continue
		rejected_storms += 1
	_predicted = kept


func get_state() -> Dictionary:
	return {
		"aiming": aiming,
		"slot": slot,
		"target": target,
		"valid": target_valid,
		"radius": radius,
		"cast_range": cast_range,
	}


## Unresolved local placements for presentation, sampled at their predicted
## position until the reliable storm event confirms or corrects them.
func predicted_zones(now_ms: int = -1) -> Array[Dictionary]:
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	var zones: Array[Dictionary] = []
	for entry in _predicted:
		if bool(entry.get("resolved", false)):
			continue
		if now - int(entry.get("started_ms", now)) > PREDICTED_STORM_TIMEOUT_MS:
			continue
		zones.append(entry.duplicate(true))
	return zones


func describe() -> Dictionary:
	return {
		"aiming": aiming,
		"slot": slot,
		"target_valid": target_valid,
		"predicted_storms": predicted_storms,
		"confirmed_storms": confirmed_storms,
		"rejected_storms": rejected_storms,
		"corrections": corrections,
		"last_correction": last_correction,
		"pending": _predicted.size(),
	}


func _take_predicted() -> Dictionary:
	for index in range(_predicted.size()):
		var entry: Dictionary = _predicted[index]
		if bool(entry.get("resolved", false)):
			continue
		entry["resolved"] = true
		_predicted[index] = entry
		return entry
	return {}


func _vector(value: Variant) -> Vector3:
	if typeof(value) == TYPE_VECTOR3:
		return value
	if typeof(value) != TYPE_ARRAY or (value as Array).size() != 3:
		return Vector3.ZERO
	var values: Array = value
	return Vector3(float(values[0]), float(values[1]), float(values[2]))
