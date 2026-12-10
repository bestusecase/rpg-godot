class_name TargetPicker
extends RefCounted

## Target policy for the player move set: candidate filtering, alive checks,
## reticle aim assist, and line-of-sight gating. Shape resolution and hit
## reports stay in HitZone; this module never derives attack geometry.

const WORLD_LAYER := 1

var body: Object


func _init(actor_body: Object) -> void:
	body = actor_body


## Applies the attack code's line-of-sight rule to an ordered HitZone report.
func line_of_sight_targets(report: Array[Dictionary]) -> Array:
	var found: Array = []
	for entry in report:
		var enemy = entry.get("collider")
		if enemy == null or not enemy.has_method("apply_hit"):
			continue
		if has_line_of_sight_to(enemy):
			found.append(enemy)
	return found


## Player attacks check world geometry at strike time so cover and floors
## block damage. Enemy and player bodies live on other layers.
func has_line_of_sight_to(enemy: Node3D) -> bool:
	var from: Vector3 = body.get_aim_point()
	var to: Vector3 = enemy.get_aim_point()
	return body.world_ray(from, to, WORLD_LAYER).is_empty()


## Picks the in-range enemy closest to the centre reticle. Falls back to the
## nearest enemy so point-blank swings still connect when the crosshair is off.
func best_aim_target(enemies: Array, assist_radius: float) -> Node:
	if enemies.is_empty():
		return null

	var assist := assist_radius
	var aim_origin: Vector3 = body.aim_ray_origin()
	var aim_dir: Vector3 = body.aim_ray_dir()

	var best: Node = null
	var best_perp := INF
	var best_distance := INF
	for enemy in enemies:
		var aim_point: Vector3 = enemy.get_aim_point()
		var perpendicular := _aim_perpendicular(aim_point, aim_origin, aim_dir)
		if perpendicular > assist + enemy.body_radius:
			continue
		var distance: float = body.global_position.distance_squared_to(enemy.global_position)
		if perpendicular < best_perp - 0.05 \
			or (absf(perpendicular - best_perp) <= 0.05 and distance < best_distance):
			best = enemy
			best_perp = perpendicular
			best_distance = distance

	if best == null:
		for enemy in enemies:
			var distance: float = body.global_position.distance_squared_to(enemy.global_position)
			if distance < best_distance:
				best = enemy
				best_distance = distance
	return best


func _aim_perpendicular(point: Vector3, origin: Vector3, dir: Vector3) -> float:
	var to_point := point - origin
	var along := to_point.dot(dir)
	if along <= 0.0:
		return INF
	return (to_point - dir * along).length()
