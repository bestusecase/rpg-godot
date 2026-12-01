class_name ClientSkills
extends RefCounted

## Client-side skill cooldown/charge mirror for the online client (#86).
##
## The dedicated server owns cooldowns, dodge charges, charged-shot phases, and
## every skill cast decision. This model gives presentation an immediately
## responsive local prediction (so a hotbar or storm marker reacts on the input
## edge) and then corrects that prediction from the authoritative actor record.
## It never authorizes a cast: a second press is still resolved by the server.

## How long a local prediction may disagree with the newest actor record before
## it is treated as a server correction. It covers one input/snapshot round trip.
const CONFIRM_DELAY_MS := 180
const CORRECTION_EPSILON := 0.15

const BEHAVIOR_STORM := 8

var local_actor_id := -1

var predictions := 0
var rejected_predictions := 0
var confirmed_predictions := 0
var corrections := 0
var last_correction := 0.0
var last_correction_slot := -1
var last_authoritative_actor_id := -1
var last_skills: Array = []
var last_dodge: Dictionary = {}

var _authoritative: Dictionary = {}
var _predicted: Dictionary = {}
var _last_applied_seq := {}


func reset(actor_id: int = -1) -> void:
	local_actor_id = int(actor_id)
	predictions = 0
	rejected_predictions = 0
	confirmed_predictions = 0
	corrections = 0
	last_correction = 0.0
	last_correction_slot = -1
	last_authoritative_actor_id = -1
	last_skills = []
	last_dodge = {}
	_authoritative.clear()
	_predicted.clear()
	_last_applied_seq.clear()


func set_local_actor(actor_id: int) -> void:
	local_actor_id = int(actor_id)


## Applies the authoritative player record. Missing skill data (an older server)
## leaves any existing prediction untouched but still reports no cooldowns.
func apply_actor(actor: ClientActorRegistry.Actor, now_ms: int = -1) -> void:
	if actor == null:
		return
	if actor.actor_id != local_actor_id:
		return
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	last_authoritative_actor_id = actor.actor_id
	last_skills = actor.skills.duplicate(true)
	last_dodge = actor.dodge.duplicate(true)
	_authoritative.clear()
	for value in actor.skills:
		if typeof(value) != TYPE_DICTIONARY:
			continue
		var entry: Dictionary = value
		var slot := int(entry.get("slot", -1))
		if slot < 0:
			continue
		_authoritative[slot] = {
			"id": String(entry.get("id", "")),
			"behavior": int(entry.get("behavior", -1)),
			"cooldown_ms": maxi(0, int(entry.get("cooldown_ms", 0))),
			"remaining_ms": maxi(0, int(entry.get("remaining_ms", 0))),
			"radius": float(entry.get("radius", 0.0)),
			"storm_radius": float(entry.get("storm_radius", 0.0)),
			"cast_range": float(entry.get("cast_range", 0.0)),
			"sampled_ms": now,
		}
	for slot in _predicted.keys():
		_reconcile_slot(int(slot), now)


## Records a presentation-only cooldown spend on the input edge. Returns false
## when the local mirror already knows the slot is cooling down; the real cast
## is always validated by the server.
func predict_skill(slot: int, now_ms: int = -1) -> bool:
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	if remaining(slot, now) > 0.05:
		rejected_predictions += 1
		return false
	var entry: Dictionary = _authoritative.get(slot, {})
	var cooldown_ms := maxi(int(entry.get("cooldown_ms", 0)), 0)
	predictions += 1
	if cooldown_ms <= 0:
		return true
	_predicted[slot] = {
		"ready_at_ms": now + cooldown_ms,
		"cooldown_ms": cooldown_ms,
		"confirm_after_ms": now + CONFIRM_DELAY_MS,
		"started_ms": now,
	}
	return true


func cancel_prediction(slot: int) -> void:
	_predicted.erase(slot)


## Confirms a server-owned skill start for the local player. The authoritative
## cooldown remains the source of truth; this only prevents a false "rejected"
## correction for a prediction that the server accepted.
func confirm_skill(slot: int, now_ms: int = -1) -> void:
	if not _predicted.has(slot):
		return
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	var entry: Dictionary = _predicted[slot]
	entry["confirmed"] = true
	entry["confirm_after_ms"] = maxi(int(entry["confirm_after_ms"]), now)
	_predicted[slot] = entry
	confirmed_predictions += 1


## Remaining cooldown in seconds. During the short confirmation window the local
## prediction keeps the HUD responsive; afterwards the server value always wins.
func remaining(slot: int, now_ms: int = -1) -> float:
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	var auth: Dictionary = _authoritative.get(slot, {})
	var auth_remaining := 0.0
	if not auth.is_empty():
		auth_remaining = maxf(
			float(int(auth.get("remaining_ms", 0))) / 1000.0
				- float(now - int(auth.get("sampled_ms", now))) / 1000.0,
			0.0
		)
	var predicted: Dictionary = _predicted.get(slot, {})
	if predicted.is_empty():
		return auth_remaining
	var predicted_remaining := maxf(
		float(int(predicted.get("ready_at_ms", now)) - now) / 1000.0, 0.0
	)
	if now < int(predicted.get("confirm_after_ms", 0)):
		return maxf(predicted_remaining, auth_remaining)
	return auth_remaining


func is_ready(slot: int, now_ms: int = -1) -> bool:
	return remaining(slot, now_ms) <= 0.05


func behavior(slot: int) -> int:
	return int(_authoritative.get(slot, {}).get("behavior", -1))


func skill(slot: int) -> Dictionary:
	return _authoritative.get(slot, {}).duplicate(true)


func storm_slot() -> int:
	for slot in _authoritative:
		if behavior(int(slot)) == BEHAVIOR_STORM:
			return int(slot)
	return -1


func dodge_charges() -> int:
	return int(last_dodge.get("charges", -1))


func dodge_max() -> int:
	return int(last_dodge.get("max", -1))


## Drops predictions that have completed their cooldown or were never confirmed.
func prune(now_ms: int = -1) -> void:
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	var stale: Array[int] = []
	for slot in _predicted:
		var entry: Dictionary = _predicted[slot]
		if now >= int(entry.get("ready_at_ms", now)):
			stale.append(int(slot))
			continue
		if now > int(entry.get("confirm_after_ms", now)) + 1500:
			stale.append(int(slot))
	for slot in stale:
		_predicted.erase(slot)


func describe() -> Dictionary:
	return {
		"local_actor_id": local_actor_id,
		"predictions": predictions,
		"rejected_predictions": rejected_predictions,
		"confirmed_predictions": confirmed_predictions,
		"corrections": corrections,
		"last_correction": last_correction,
		"last_correction_slot": last_correction_slot,
		"authoritative_actor_id": last_authoritative_actor_id,
		"skills": last_skills.size(),
		"dodge_charges": dodge_charges(),
		"dodge_max": dodge_max(),
	}


func _reconcile_slot(slot: int, now_ms: int) -> void:
	var entry: Dictionary = _predicted.get(slot, {})
	if entry.is_empty():
		return
	if now_ms < int(entry.get("confirm_after_ms", 0)):
		return
	var auth: Dictionary = _authoritative.get(slot, {})
	if auth.is_empty():
		return
	var auth_remaining := maxf(
		float(int(auth.get("remaining_ms", 0))) / 1000.0
			- float(now_ms - int(auth.get("sampled_ms", now_ms))) / 1000.0,
		0.0
	)
	var predicted_remaining := maxf(
		float(int(entry.get("ready_at_ms", now_ms)) - now_ms) / 1000.0, 0.0
	)
	var confirmed := bool(entry.get("confirmed", false))
	if auth_remaining <= 0.0 and predicted_remaining > 0.25 and not confirmed:
		# The server never started the predicted skill: a cooldown gate, an
		# invalid storm target, or a rejected aim. Correct the local mirror.
		rejected_predictions += 1
		last_correction_slot = slot
		_predicted.erase(slot)
		return
	if absf(auth_remaining - predicted_remaining) > CORRECTION_EPSILON:
		if auth_remaining > predicted_remaining + CORRECTION_EPSILON \
			or auth_remaining < predicted_remaining - 0.5:
			corrections += 1
			last_correction = absf(auth_remaining - predicted_remaining)
			last_correction_slot = slot
	# The server is authoritative: rebase the presentation timer onto its value.
	entry["ready_at_ms"] = now_ms + int(round(auth_remaining * 1000.0))
	entry["cooldown_ms"] = maxi(int(auth.get("cooldown_ms", 0)), 0)
	if auth_remaining <= 0.0:
		_predicted.erase(slot)
	else:
		_predicted[slot] = entry
