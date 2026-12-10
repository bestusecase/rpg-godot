class_name CombatAuthority
extends RefCounted

## Server-only authority for melee swing, damage, and death events.
##
## The authoritative body already decides whether a swing connects and how much
## damage it deals. This object gives each swing/hit/kill a stable, monotonic
## identity and refuses to emit the same hit twice, so a replayed or duplicated
## command can never produce a second damage or death event. IDs are transport
## metadata only; the simulation never depends on them.

## A swing's hit set is bounded: hits arrive during its short active window, so
## only the recent swing window needs duplicate protection.
const SWING_HISTORY := 256

var swings := 0
var damage_events := 0
var death_events := 0
var duplicates_suppressed := 0

var _next_swing_id := 1
var _next_hit_id := 1
var _next_death_id := 1
var _swing_hits: Dictionary = {}
var _dead_actors: Dictionary = {}


## Starts one authoritative swing and returns its wire fields.
func begin_swing(
	attacker_actor_id: int,
	attack: String,
	weapon_id: String,
	tick: int
) -> Dictionary:
	_prune_swings(_next_swing_id - SWING_HISTORY)
	var swing_id := _next_swing_id
	_next_swing_id += 1
	swings += 1
	return {
		"swing_id": swing_id,
		"actor_id": int(attacker_actor_id),
		"attack": attack,
		"weapon_id": weapon_id,
		"tick": int(tick),
	}


## Allocates one stable, monotonic damage-source identity without counting it as
## a player swing. A storm tick uses this so its hits are de-duplicated
## independently from the caster's melee or arrow swings, and two overlapping
## storms can never suppress each other's damage.
func begin_effect(attacker_actor_id: int, source: String, tick: int) -> Dictionary:
	_prune_swings(_next_swing_id - SWING_HISTORY)
	var effect_id := _next_swing_id
	_next_swing_id += 1
	return {
		"swing_id": effect_id,
		"actor_id": int(attacker_actor_id),
		"attack": source,
		"tick": int(tick),
	}


## Records one applied hit. Returns the damage event fields, or an empty
## dictionary when this swing already damaged the same target.
func record_damage(
	swing_id: int,
	attacker_actor_id: int,
	target_actor_id: int,
	amount: float,
	health: float,
	max_health: float,
	tick: int
) -> Dictionary:
	if swing_id > 0:
		if not _swing_hits.has(swing_id):
			_swing_hits[swing_id] = {}
		var hit_set: Dictionary = _swing_hits[swing_id]
		# A replay reports the same target, amount, and remaining health. A
		# legitimate later hit has lower health, so it is not suppressed.
		var key := "%d:%.2f:%.1f" % [target_actor_id, amount, health]
		if hit_set.has(key):
			duplicates_suppressed += 1
			return {}
		hit_set[key] = true

	var hit_id := _next_hit_id
	_next_hit_id += 1
	damage_events += 1
	return {
		"hit_id": hit_id,
		"swing_id": int(swing_id),
		"attacker": int(attacker_actor_id),
		"target": int(target_actor_id),
		"amount": snappedf(maxf(amount, 0.0), 0.01),
		"health": snappedf(maxf(health, 0.0), 0.1),
		"max_health": snappedf(maxf(max_health, 0.0), 0.1),
		"tick": int(tick),
	}


## Records the one death event for a victim. A second lethal report is
## suppressed even if a duplicated command or replay reaches the server.
func record_death(
	hit_id: int,
	attacker_actor_id: int,
	target_actor_id: int,
	tick: int
) -> Dictionary:
	if _dead_actors.has(target_actor_id):
		duplicates_suppressed += 1
		return {}
	_dead_actors[target_actor_id] = true
	var death_id := _next_death_id
	_next_death_id += 1
	death_events += 1
	return {
		"death_id": death_id,
		"hit_id": int(hit_id),
		"attacker": int(attacker_actor_id),
		"target": int(target_actor_id),
		"tick": int(tick),
	}


func is_dead(actor_id: int) -> bool:
	return _dead_actors.has(actor_id)


func describe() -> Dictionary:
	return {
		"swings": swings,
		"damage_events": damage_events,
		"death_events": death_events,
		"duplicates_suppressed": duplicates_suppressed,
	}


func _prune_swings(oldest_kept: int) -> void:
	if _swing_hits.size() < SWING_HISTORY:
		return
	var stale: Array[int] = []
	for swing_id in _swing_hits:
		if int(swing_id) < oldest_kept:
			stale.append(int(swing_id))
	for swing_id in stale:
		_swing_hits.erase(swing_id)
