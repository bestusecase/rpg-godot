class_name ClientProjectiles
extends RefCounted

## Client-side arrow tracer and predicted-feedback model for authoritative bow
## projectiles (#84).
##
## The dedicated server owns every arrow: it assigns the stable actor id,
## resolves the swept path, cover, the first hit, damage, and death. This object
## never decides a hit. It only:
##
## - tracks the reliable `projectile` launch event and the authoritative actor
##   record so presentation can sample a smooth tracer from spawn, velocity,
##   and the normal snapshot interpolation buffer,
## - predicts the local launch and a best-effort reticle hit the same frame the
##   attack button is sampled (presentation only), and
## - reconciles that prediction against the server: the launch event confirms or
##   corrects the tracer, a damage event confirms a predicted hit, and a
##   despawn without damage corrects a predicted hit such as one stopped by
##   cover.
##
## Reliable delivery means every client sees the same actor id. Duplicated or
## replayed launches/despawns are counted and ignored rather than double-applied.

## A predicted launch that never gets an authoritative projectile event is a
## rejected prediction. The window covers a normal round trip on a slow link.
const PREDICTED_SHOT_TIMEOUT_MS := 700
const PREDICTED_TRACER_LIFETIME_MS := 1500
const TRACER_STALE_MS := 1500
const MAX_PREDICTED := 16

const DEFAULT_ARROW_SPEED := 45.0
const MAX_PREDICT_RANGE := 135.0
## Replicated enemy records carry the body root; aim feedback uses the same
## chest-height point the server's hit query aims at.
const ENEMY_AIM_HEIGHT := 0.8
## Agent body radius plus reticle tolerance. Cover is intentionally not part of
## the prediction; the server's authoritative result corrects it.
const PREDICT_RADIUS := 0.9

## Damage kinds produced by bow/skill projectiles. Melee kinds are excluded so a
## predicted arrow hit only reconciles against an actual projectile hit.
const PROJECTILE_HIT_KINDS := ["arrow", "burst", "charged", "knockback"]

var local_actor_id := -1
var registry: ClientActorRegistry = null

var predicted_shots := 0
var confirmed_shots := 0
var rejected_shots := 0
var predicted_hits := 0
var confirmed_hits := 0
var rejected_hits := 0
var projectile_events_applied := 0
var despawn_events_applied := 0
var duplicate_events := 0
var invalid_events := 0
var tracer_samples := 0
var last_correction := 0.0
var max_correction := 0.0
var max_tracer_step := 0.0

var last_predicted_shot: Dictionary = {}
var last_projectile: Dictionary = {}
var last_hit_feedback: Dictionary = {}
var last_damage: Dictionary = {}
var last_death: Dictionary = {}
var last_despawn: Dictionary = {}

## Authoritative launch tracers keyed by stable actor id.
var tracers: Dictionary = {}
## Outstanding local predictions, oldest first.
var _predicted: Array[Dictionary] = []
var _next_predicted_id := -1


func reset(actor_id: int = -1) -> void:
	local_actor_id = actor_id
	predicted_shots = 0
	confirmed_shots = 0
	rejected_shots = 0
	predicted_hits = 0
	confirmed_hits = 0
	rejected_hits = 0
	projectile_events_applied = 0
	despawn_events_applied = 0
	duplicate_events = 0
	invalid_events = 0
	tracer_samples = 0
	last_correction = 0.0
	max_correction = 0.0
	max_tracer_step = 0.0
	last_predicted_shot = {}
	last_projectile = {}
	last_hit_feedback = {}
	last_damage = {}
	last_death = {}
	last_despawn = {}
	tracers.clear()
	_predicted.clear()
	_next_predicted_id = -1


func set_local_actor(actor_id: int) -> void:
	local_actor_id = int(actor_id)


func set_registry(value: ClientActorRegistry) -> void:
	registry = value


## Records a presentation-only local launch. `predicted_target` is the stable
## enemy actor the client's reticle ray would hit, or -1. The server still
## decides whether the shot exists, what it hits, and how much damage it deals.
func begin_local_shot(
	origin: Vector3,
	direction: Vector3,
	content_id: String = "bow",
	speed: float = DEFAULT_ARROW_SPEED,
	now_ms: int = -1,
	predicted_target: int = -1
) -> Dictionary:
	if local_actor_id <= 0:
		return {}
	var now := _now(now_ms)
	var dir := direction.normalized() if direction.length_squared() > 0.0001 else Vector3.FORWARD
	predicted_shots += 1
	_next_predicted_id -= 1
	var entry := {
		"predicted_id": _next_predicted_id,
		"actor_id": -1,
		"attacker": local_actor_id,
		"content_id": content_id,
		"spawn_ms": now,
		"origin": origin,
		"velocity": dir * maxf(speed, 0.1),
		"predicted_target": int(predicted_target),
		"resolved": false,
		"hit_confirmed": false,
	}
	_predicted.append(entry)
	while _predicted.size() > MAX_PREDICTED:
		_predicted.pop_front()
	last_predicted_shot = entry.duplicate(true)
	if int(predicted_target) > 0:
		predicted_hits += 1
		last_hit_feedback = {
			"state": "predicted",
			"target": int(predicted_target),
			"actor_id": -1,
			"at_ms": now,
		}
	return last_predicted_shot


## Best-effort reticle ray against the replicated enemy records. It deliberately
## ignores walls: a predicted hit behind cover is exactly the feedback the
## authoritative despawn corrects.
func predict_local_target(
	origin: Vector3,
	direction: Vector3,
	shooter_actor_id: int,
	max_distance: float = -1.0
) -> int:
	if registry == null:
		return -1
	var dir := direction.normalized() if direction.length_squared() > 0.0001 else Vector3.FORWARD
	var limit := MAX_PREDICT_RANGE if max_distance < 0.0 else max_distance
	var best := -1
	var best_along := INF
	for actor_id in registry.ids():
		if int(actor_id) == shooter_actor_id:
			continue
		var actor := registry.get_actor(int(actor_id))
		if actor == null or actor.kind != NetProtocol.ACTOR_KIND_ENEMY:
			continue
		if not actor.alive:
			continue
		var to_target := actor.position + Vector3.UP * ENEMY_AIM_HEIGHT - origin
		var along := to_target.dot(dir)
		if along <= 0.0 or along > limit:
			continue
		var perpendicular := (to_target - dir * along).length()
		if perpendicular > PREDICT_RADIUS:
			continue
		if along < best_along:
			best_along = along
			best = int(actor_id)
	return best


## Applies one reliable `combat_event` of type `projectile`. Returns true when
## the launch was new. A duplicate launch for a known actor is counted and
## ignored. When the launch belongs to the local shooter, the oldest outstanding
## prediction is confirmed and its positional correction recorded.
func apply_projectile_event(message: Dictionary, now_ms: int = -1) -> bool:
	var actor_id := _int_field(message, "actor_id")
	if actor_id <= 0:
		invalid_events += 1
		return false
	if tracers.has(actor_id):
		duplicate_events += 1
		return false
	var now := _now(now_ms)
	var position := _vector_field(message, "pos")
	var velocity := _vector_field(message, "vel")
	var attacker := _int_field(message, "attacker")
	var content_id := String(message.get("content_id", ""))
	var tracer := {
		"actor_id": actor_id,
		"attacker": attacker,
		"content_id": content_id,
		"spawn_ms": now,
		"spawn_position": position,
		"velocity": velocity,
		"predicted_target": -1,
		"predicted": false,
		"hit_confirmed": false,
		"killed": false,
		"correction": 0.0,
		"sample_ms": -1,
		"sample_position": position,
	}
	projectile_events_applied += 1
	if attacker == local_actor_id:
		_confirm_predicted_launch(tracer, now)
	tracers[actor_id] = tracer
	last_projectile = tracer.duplicate(true)
	return true


## Observes authoritative damage/death events. A matching projectile damage
## turns the predicted hit into a confirmed one; a different target corrects the
## prediction instead of silently keeping the wrong feedback.
func observe_combat_event(message: Dictionary, now_ms: int = -1) -> void:
	var event := String(message.get("event", ""))
	var attacker := _int_field(message, "attacker")
	if attacker != local_actor_id:
		return
	if event == "damage":
		var kind := String(message.get("kind", ""))
		if kind not in PROJECTILE_HIT_KINDS:
			return
		var target := _int_field(message, "target")
		last_damage = {
			"target": target,
			"kind": kind,
			"amount": _float_field(message, "amount"),
			"health": _float_field(message, "health"),
			"at_ms": _now(now_ms),
		}
		var tracer := _tracer_for_target(target)
		if not tracer.is_empty():
			tracer["hit_confirmed"] = true
			confirmed_hits += 1
			last_hit_feedback = {
				"state": "confirmed",
				"target": target,
				"actor_id": int(tracer.get("actor_id", -1)),
				"at_ms": _now(now_ms),
			}
			return
		_correct_wrong_hit(target, now_ms)
	elif event == "death":
		last_death = {
			"target": _int_field(message, "target"),
			"at_ms": _now(now_ms),
		}


## Removes a tracer on the reliable despawn that follows a hit, expiry, or a
## disconnect cleanup. A predicted hit that never produced damage is corrected.
func apply_actor_event(message: Dictionary, now_ms: int = -1) -> void:
	if String(message.get("event", "")) != "despawn":
		return
	var record_value: Variant = message.get("actor")
	if typeof(record_value) != TYPE_DICTIONARY:
		invalid_events += 1
		return
	var record: Dictionary = record_value
	if String(record.get("kind", "")) != NetProtocol.ACTOR_KIND_ARROW:
		return
	var actor_id := int(record.get("actor_id", -1))
	var tracer: Dictionary = tracers.get(actor_id, {})
	if tracer.is_empty():
		return
	despawn_events_applied += 1
	if int(tracer.get("predicted_target", -1)) > 0 \
		and not bool(tracer.get("hit_confirmed", false)):
		rejected_hits += 1
		last_hit_feedback = {
			"state": "corrected",
			"reason": "despawn_without_damage",
			"target": int(tracer.get("predicted_target", -1)),
			"actor_id": actor_id,
			"at_ms": _now(now_ms),
		}
	last_despawn = {
		"actor_id": actor_id,
		"content_id": String(tracer.get("content_id", "")),
		"predicted_target": int(tracer.get("predicted_target", -1)),
		"confirmed": bool(tracer.get("hit_confirmed", false)),
		"at_ms": _now(now_ms),
	}
	tracers.erase(actor_id)


## Drops predictions that never received an authoritative launch. Called every
## client tick so a rejected attack does not leave feedback on screen forever.
func prune(now_ms: int = -1) -> void:
	var now := _now(now_ms)
	var kept: Array[Dictionary] = []
	for entry in _predicted:
		if bool(entry.get("resolved", false)):
			if now - int(entry.get("spawn_ms", now)) < PREDICTED_TRACER_LIFETIME_MS:
				kept.append(entry)
			continue
		if now - int(entry.get("spawn_ms", now)) < PREDICTED_SHOT_TIMEOUT_MS:
			kept.append(entry)
			continue
		rejected_shots += 1
		if int(entry.get("predicted_target", -1)) > 0:
			rejected_hits += 1
			last_hit_feedback = {
				"state": "corrected",
				"reason": "launch_not_confirmed",
				"target": int(entry.get("predicted_target", -1)),
				"actor_id": -1,
				"at_ms": now,
			}
	_predicted = kept

	var stale: Array[int] = []
	for actor_id in tracers:
		var tracer: Dictionary = tracers[actor_id]
		if now - int(tracer.get("spawn_ms", now)) > TRACER_STALE_MS:
			stale.append(int(actor_id))
	for actor_id in stale:
		tracers.erase(actor_id)


## Smooth tracer position for one authoritative arrow. It uses the same
## previous/current/target interpolation as every replicated actor; before the
## first snapshot arrives it falls back to spawn + velocity * elapsed.
func sample_position(actor_id: int, now_ms: int = -1) -> Vector3:
	var now := _now(now_ms)
	if registry != null:
		var actor := registry.get_actor(actor_id)
		if actor != null and actor.kind == NetProtocol.ACTOR_KIND_ARROW:
			return registry.sample_position(actor_id, now)
	var tracer: Dictionary = tracers.get(actor_id, {})
	if tracer.is_empty():
		return Vector3.ZERO
	return _kinematic_position(tracer, now)


## Full tracer state for presentation and diagnostics. Sampling updates the
## largest observed step so a test can assert the rendered path never snaps.
func get_tracer_state(actor_id: int, now_ms: int = -1) -> Dictionary:
	var now := _now(now_ms)
	var actor: ClientActorRegistry.Actor = null
	if registry != null:
		actor = registry.get_actor(actor_id)
	var tracer: Dictionary = tracers.get(actor_id, {})
	if actor == null and tracer.is_empty():
		return {}
	var position := sample_position(actor_id, now)
	var velocity := actor.velocity if actor != null else _vector_from(tracer.get("velocity", Vector3.ZERO))
	tracer_samples += 1
	if not tracer.is_empty():
		var previous_ms := int(tracer.get("sample_ms", -1))
		if previous_ms >= 0 and now > previous_ms:
			var step := position.distance_to(
				_vector_from(tracer.get("sample_position", position))
			)
			max_tracer_step = maxf(max_tracer_step, step)
		tracer["sample_ms"] = now
		tracer["sample_position"] = position
	return {
		"actor_id": actor_id,
		"kind": NetProtocol.ACTOR_KIND_ARROW,
		"content_id": actor.content_id if actor != null else String(tracer.get("content_id", "")),
		"position": position,
		"velocity": velocity,
		"predicted": bool(tracer.get("predicted", false)),
		"predicted_target": int(tracer.get("predicted_target", -1)),
		"hit_confirmed": bool(tracer.get("hit_confirmed", false)),
		"authoritative": actor != null,
		"alpha": actor.interpolation_alpha(now, registry.interpolation_delay_ms) if actor != null else 0.0,
	}


func active_tracer_ids() -> Array[int]:
	var values: Array[int] = []
	for actor_id in tracers:
		values.append(int(actor_id))
	values.sort()
	return values


## Unresolved local launches, sampled from origin + velocity for the frame or
## two before the server's reliable launch arrives.
func predicted_tracer_states(now_ms: int = -1) -> Array[Dictionary]:
	var now := _now(now_ms)
	var states: Array[Dictionary] = []
	for entry in _predicted:
		if bool(entry.get("resolved", false)):
			continue
		if now - int(entry.get("spawn_ms", now)) > PREDICTED_TRACER_LIFETIME_MS:
			continue
		states.append({
			"actor_id": int(entry.get("actor_id", -1)),
			"predicted_id": int(entry.get("predicted_id", -1)),
			"content_id": String(entry.get("content_id", "")),
			"position": _kinematic_position(entry, now),
			"velocity": _vector_from(entry.get("velocity", Vector3.ZERO)),
			"predicted": true,
			"predicted_target": int(entry.get("predicted_target", -1)),
			"authoritative": false,
		})
	return states


func describe() -> Dictionary:
	return {
		"local_actor_id": local_actor_id,
		"predicted_shots": predicted_shots,
		"confirmed_shots": confirmed_shots,
		"rejected_shots": rejected_shots,
		"predicted_hits": predicted_hits,
		"confirmed_hits": confirmed_hits,
		"rejected_hits": rejected_hits,
		"projectile_events_applied": projectile_events_applied,
		"despawn_events_applied": despawn_events_applied,
		"duplicate_events": duplicate_events,
		"invalid_events": invalid_events,
		"tracer_samples": tracer_samples,
		"active_tracers": tracers.size(),
		"last_correction": last_correction,
		"max_correction": max_correction,
		"max_tracer_step": max_tracer_step,
		"last_hit_feedback": last_hit_feedback.duplicate(true),
	}


func _confirm_predicted_launch(tracer: Dictionary, now_ms: int) -> void:
	var entry := _take_predicted()
	if entry.is_empty():
		return
	confirmed_shots += 1
	# Compare launch origins: the authoritative event is the spawn moment, while
	# the prediction may have been extrapolated forward for a frame or two.
	var predicted_origin := _kinematic_position(entry, int(entry.get("spawn_ms", now_ms)))
	var authoritative_position := _vector_from(tracer.get("spawn_position", Vector3.ZERO))
	var correction := predicted_origin.distance_to(authoritative_position)
	last_correction = correction
	max_correction = maxf(max_correction, correction)
	tracer["predicted"] = true
	tracer["correction"] = correction
	tracer["predicted_target"] = int(entry.get("predicted_target", -1))
	last_predicted_shot = entry.duplicate(true)
	if int(entry.get("predicted_target", -1)) > 0 and not bool(entry.get("hit_confirmed", false)):
		last_hit_feedback = {
			"state": "predicted",
			"reason": "launch_confirmed",
			"target": int(entry.get("predicted_target", -1)),
			"actor_id": int(tracer.get("actor_id", -1)),
			"at_ms": now_ms,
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


func _tracer_for_target(target_actor_id: int) -> Dictionary:
	for actor_id in tracers:
		var tracer: Dictionary = tracers[actor_id]
		if int(tracer.get("predicted_target", -1)) == target_actor_id \
			and not bool(tracer.get("hit_confirmed", false)):
			return tracer
	return {}


func _correct_wrong_hit(server_target: int, now_ms: int) -> void:
	for actor_id in tracers:
		var tracer: Dictionary = tracers[actor_id]
		var predicted_target := int(tracer.get("predicted_target", -1))
		if predicted_target <= 0 or predicted_target == server_target:
			continue
		if bool(tracer.get("hit_confirmed", false)):
			continue
		tracer["hit_confirmed"] = true
		rejected_hits += 1
		last_hit_feedback = {
			"state": "corrected",
			"reason": "different_target",
			"predicted_target": predicted_target,
			"target": server_target,
			"actor_id": int(actor_id),
			"at_ms": _now(now_ms),
		}
		return


func _kinematic_position(entry: Dictionary, now_ms: int) -> Vector3:
	var spawn_position := _vector_from(entry.get("origin", entry.get("spawn_position", Vector3.ZERO)))
	var velocity := _vector_from(entry.get("velocity", Vector3.ZERO))
	var elapsed := clampf(
		float(now_ms - int(entry.get("spawn_ms", now_ms))) / 1000.0,
		0.0,
		3.0
	)
	return spawn_position + velocity * elapsed


func _vector_field(message: Dictionary, key: String) -> Vector3:
	return _vector_from(message.get(key, []))


func _vector_from(value: Variant) -> Vector3:
	if typeof(value) == TYPE_VECTOR3:
		return value
	if typeof(value) != TYPE_ARRAY or (value as Array).size() != 3:
		return Vector3.ZERO
	var values: Array = value
	return Vector3(float(values[0]), float(values[1]), float(values[2]))


func _now(now_ms: int) -> int:
	return now_ms if now_ms >= 0 else Time.get_ticks_msec()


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
