class_name ClientStormPresentation
extends Node3D

## Presentation-only Arrow Storm zones for the online client (#86).
##
## The server owns every storm actor: placement, ticks, damage, and lifetime.
## This node draws one translucent ground ring per replicated storm plus the
## local aiming marker and any still-unconfirmed predicted placement. Falling
## arrows are cosmetic client-side particles; they never enter the actor
## registry, collide, or deal damage.

var client: NetworkClient

var falling_arrows_spawned := 0
var aim_marker_visible := false

var _visuals: Dictionary = {}
var _predicted: Dictionary = {}
var _aim_marker: Node3D
var _rng := RandomNumberGenerator.new()


func _ready() -> void:
	_rng.randomize()


func _process(_delta: float) -> void:
	refresh(Time.get_ticks_msec())


func refresh(now_ms: int = -1) -> void:
	if client == null:
		return
	var now := now_ms if now_ms >= 0 else Time.get_ticks_msec()
	var keep := {}
	for actor_id in client.actor_registry.ids():
		var actor := client.actor_registry.get_actor(actor_id)
		if actor == null or actor.kind != NetProtocol.ACTOR_KIND_STORM:
			continue
		var key := int(actor_id)
		keep[key] = true
		var visual := _ensure_zone(key, actor.storm_radius)
		visual.global_position = client.actor_registry.sample_position(actor_id, now)
		_update_tick_arrows(visual, actor, now)

	for entry in client.storm_aim.predicted_zones(now):
		var predicted_key := -100000 - int(entry.get("started_ms", 0))
		keep[predicted_key] = true
		var ghost := _ensure_zone(predicted_key, float(entry.get("radius", 5.0)), true)
		ghost.global_position = entry.get("position", Vector3.ZERO)

	_refresh_aim_marker()
	_remove_stale(keep)


func visual_count() -> int:
	var total := 0
	for key in _visuals:
		if int(key) > 0:
			total += 1
	return total


func predicted_visual_count() -> int:
	return _predicted.size()


func get_visual(actor_id: int) -> Node3D:
	var entry: Dictionary = _visuals.get(int(actor_id), {})
	return entry.get("root")


func _refresh_aim_marker() -> void:
	var state := client.storm_aim.get_state()
	var visible := bool(state.get("aiming", false)) \
		and bool(state.get("valid", false))
	aim_marker_visible = visible
	if not visible:
		if _aim_marker != null and is_instance_valid(_aim_marker):
			_aim_marker.visible = false
		return
	if _aim_marker == null or not is_instance_valid(_aim_marker):
		_aim_marker = _build_zone(float(state.get("radius", 5.0)), Color(0.48, 0.82, 1.0, 0.30), "StormAimMarker")
		add_child(_aim_marker)
	_aim_marker.visible = true
	_aim_marker.global_position = state.get("target", Vector3.ZERO)


func _ensure_zone(zone_id: int, radius: float, predicted := false) -> Node3D:
	var existing: Dictionary = _visuals.get(zone_id, {})
	var root: Node3D = existing.get("root")
	if root == null or not is_instance_valid(root):
		var color := Color(0.48, 0.82, 1.0, 0.18) if predicted \
			else Color(0.42, 0.72, 1.0, 0.30)
		root = _build_zone(radius, color, "Storm%d" % zone_id)
		add_child(root)
		var entry := {
			"root": root,
			"radius": radius,
			"next_arrow_ms": 0,
			"predicted": predicted,
		}
		_visuals[zone_id] = entry
		if predicted:
			_predicted[zone_id] = entry
		return root
	# The radius is authoritative and may arrive with the first snapshot after
	# the relaunch event; rebuild only when it actually changes.
	if absf(float(existing.get("radius", radius)) - radius) > 0.01:
		root.queue_free()
		_visuals.erase(zone_id)
		_predicted.erase(zone_id)
		return _ensure_zone(zone_id, radius, predicted)
	return root


func _build_zone(radius: float, color: Color, node_name: String) -> Node3D:
	var root := Node3D.new()
	root.name = node_name
	var material := StandardMaterial3D.new()
	material.albedo_color = color
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.cull_mode = BaseMaterial3D.CULL_DISABLED

	var ring := MeshInstance3D.new()
	var torus := TorusMesh.new()
	torus.inner_radius = maxf(radius - 0.16, 0.01)
	torus.outer_radius = radius
	torus.rings = 64
	torus.ring_segments = 8
	ring.mesh = torus
	ring.material_override = material
	ring.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	root.add_child(ring)

	var disc := MeshInstance3D.new()
	var cylinder := CylinderMesh.new()
	cylinder.top_radius = radius
	cylinder.bottom_radius = radius
	cylinder.height = 0.02
	cylinder.radial_segments = 48
	disc.mesh = cylinder
	disc.position = Vector3(0.0, 0.02, 0.0)
	disc.material_override = material
	disc.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	root.add_child(disc)
	return root


## Cosmetic falling arrows. Their cadence follows the authoritative zone's
## tick_interval_ms, so every client's effect lines up with the shared ticks.
func _update_tick_arrows(visual: Node3D, actor: ClientActorRegistry.Actor, now_ms: int) -> void:
	var entry: Dictionary = {}
	for key in _visuals:
		var candidate: Dictionary = _visuals[key]
		if candidate.get("root") == visual:
			entry = candidate
			break
	if entry.is_empty():
		return
	if now_ms < int(entry.get("next_arrow_ms", 0)):
		return
	var interval := maxi(actor.storm_tick_interval_ms, 200)
	entry["next_arrow_ms"] = now_ms + interval
	_visuals[int(actor.actor_id)] = entry
	_spawn_falling_arrow(visual, float(actor.storm_radius))


func _spawn_falling_arrow(parent: Node3D, radius: float) -> void:
	var arrow := ArrowProjectile.build_visual()
	var angle := _rng.randf_range(0.0, TAU)
	var distance := sqrt(_rng.randf()) * radius * 0.92
	arrow.position = Vector3(cos(angle) * distance, 7.0, sin(angle) * distance)
	arrow.rotation.x = -PI * 0.5
	parent.add_child(arrow)
	falling_arrows_spawned += 1
	var tween := create_tween()
	tween.tween_property(arrow, "position:y", 0.15, _rng.randf_range(0.30, 0.45))
	tween.tween_callback(arrow.queue_free)


func _remove_stale(keep: Dictionary) -> void:
	var stale: Array = []
	for key in _visuals:
		if not keep.has(key):
			stale.append(key)
	for key in stale:
		var entry: Dictionary = _visuals[key]
		_visuals.erase(key)
		_predicted.erase(key)
		var node: Node3D = entry.get("root")
		if is_instance_valid(node):
			node.queue_free()
