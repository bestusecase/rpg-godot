class_name ClientProjectilePresentation
extends Node3D

## Presentation-only arrow tracers for the online client (#84).
##
## The server owns every arrow actor. This node draws one visual per replicated
## arrow and each frame samples the same smooth position the tracer model
## exposes: spawn/velocity before the first snapshot, then the normal
## previous/current/target interpolation. Local predicted launches are drawn as
## short-lived ghosts until the reliable server launch confirms or replaces
## them. It never runs collision, damage, or hit logic.

var client: NetworkClient

var _visuals: Dictionary = {}


func _process(_delta: float) -> void:
	refresh(Time.get_ticks_msec())


func refresh(now_ms: int = -1) -> void:
	if client == null:
		return
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	var keep := {}
	for actor_id in client.actor_registry.ids():
		var actor := client.actor_registry.get_actor(actor_id)
		if actor == null or actor.kind != NetProtocol.ACTOR_KIND_ARROW:
			continue
		keep[actor_id] = true
		var visual := _ensure_visual(actor_id, actor.content_id)
		visual.global_position = client.projectiles.sample_position(int(actor_id), now)
		_orient(visual, actor.velocity)

	# A local shot gets a ghost tracer for the frame or two before the reliable
	# launch event arrives. The negative predicted id keeps it distinct from any
	# server actor id.
	for predicted in client.get_predicted_tracers(now):
		var predicted_id := int(predicted.get("predicted_id", 0))
		if predicted_id >= 0:
			continue
		keep[predicted_id] = true
		var ghost := _ensure_visual(predicted_id, String(predicted.get("content_id", "")))
		var predicted_position: Vector3 = predicted.get("position", Vector3.ZERO)
		var predicted_velocity: Vector3 = predicted.get("velocity", Vector3.ZERO)
		ghost.global_position = predicted_position
		_orient(ghost, predicted_velocity)

	var stale: Array = []
	for key in _visuals:
		if not keep.has(key):
			stale.append(key)
	for key in stale:
		var node: Node3D = _visuals[key]
		_visuals.erase(key)
		if is_instance_valid(node):
			node.queue_free()


func visual_count() -> int:
	return _visuals.size()


func get_visual(actor_id: int) -> Node3D:
	return _visuals.get(actor_id, null)


func _ensure_visual(visual_id: int, content_id: String) -> Node3D:
	var existing: Node3D = _visuals.get(visual_id, null)
	if existing != null and is_instance_valid(existing):
		return existing
	var visual: Node3D
	if content_id.find("orb") >= 0:
		visual = ArrowProjectile.build_orb_visual()
	else:
		visual = ArrowProjectile.build_visual()
	visual.name = "Tracer%d" % visual_id
	add_child(visual)
	_visuals[visual_id] = visual
	return visual


func _orient(visual: Node3D, direction: Vector3) -> void:
	if direction.length_squared() < 0.0001:
		return
	var dir := direction.normalized()
	var up := Vector3.UP
	if absf(dir.dot(up)) > 0.99:
		up = Vector3.RIGHT
	visual.look_at(visual.global_position + dir, up)
