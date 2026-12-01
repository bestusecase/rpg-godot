class_name ArrowProjectile
extends Node3D

## A straight-flying arrow shared by every bow attack. It moves in fixed
## physics-step ray segments so it cannot tunnel through enemies or geometry.
## The world owns the node, so an arrow keeps flying if the player dies or
## swaps weapons.

const SPEED := 45.0
const LIFETIME := 3.0
const SHAFT_LENGTH := 0.58
const HIT_MARGIN := 0.05
const WORLD_LAYER := 1
const ENEMY_LAYER := 4

var direction := Vector3.FORWARD
var speed := SPEED
var damage := 0.0
var stun_time := 0.0
var knockback_speed := 0.0
var hit_kind := "arrow"
var pierce := false
var attacker: Node
## Stable content ID of the weapon or skill that fired this arrow.
var content_id: StringName = &""

var _life := LIFETIME
var _hit_ids := {}


static func build_visual() -> Node3D:
	var root := Node3D.new()
	var material := StandardMaterial3D.new()
	material.albedo_color = Color(0.78, 0.70, 0.52)
	material.metallic = 0.15
	material.roughness = 0.6

	var shaft := MeshInstance3D.new()
	var shaft_mesh := BoxMesh.new()
	shaft_mesh.size = Vector3(0.025, 0.025, SHAFT_LENGTH)
	shaft.mesh = shaft_mesh
	shaft.material_override = material
	root.add_child(shaft)

	var head := MeshInstance3D.new()
	var head_mesh := BoxMesh.new()
	head_mesh.size = Vector3(0.065, 0.065, 0.14)
	head.mesh = head_mesh
	head.position = Vector3(0.0, 0.0, -SHAFT_LENGTH * 0.5 - 0.05)
	var head_mat := StandardMaterial3D.new()
	head_mat.albedo_color = Color(0.55, 0.58, 0.64)
	head_mat.metallic = 0.8
	head_mat.roughness = 0.25
	head.material_override = head_mat
	root.add_child(head)

	var fletch := MeshInstance3D.new()
	var fletch_mesh := BoxMesh.new()
	fletch_mesh.size = Vector3(0.10, 0.10, 0.12)
	fletch.mesh = fletch_mesh
	fletch.position = Vector3(0.0, 0.0, SHAFT_LENGTH * 0.5 - 0.04)
	var fletch_mat := StandardMaterial3D.new()
	fletch_mat.albedo_color = Color(0.72, 0.28, 0.22)
	fletch_mat.roughness = 0.8
	fletch.material_override = fletch_mat
	root.add_child(fletch)

	return root


func _ready() -> void:
	add_to_group("arrows")
	add_child(build_visual())
	if direction.length_squared() > 0.0001:
		_orient(direction)


func _orient(dir: Vector3) -> void:
	if dir.length_squared() < 0.0001:
		return
	var up := Vector3.UP
	if absf(dir.normalized().dot(up)) > 0.99:
		up = Vector3.RIGHT
	look_at(global_position + dir, up)


func _physics_process(delta: float) -> void:
	_life -= delta
	if _life <= 0.0:
		queue_free()
		return

	var step := direction * speed * delta
	var target := global_position + step
	var cursor := global_position
	var space := get_world_3d().direct_space_state

	# Walk the movement segment one hit at a time. A pierce arrow skips past
	# each enemy it has already damaged and keeps checking the rest of the
	# step, so a target behind the first cannot hide in the same frame.
	for _i in range(12):
		var query := PhysicsRayQueryParameters3D.create(cursor, target, WORLD_LAYER | ENEMY_LAYER)
		query.collide_with_bodies = true
		query.collide_with_areas = false
		if attacker != null and is_instance_valid(attacker) and attacker.has_method("get_rid"):
			query.exclude = [attacker.get_rid()]
		var hit := space.intersect_ray(query)
		if hit.is_empty():
			global_position = target
			return

		var collider = hit.get("collider")
		if collider != null and collider.has_method("apply_hit"):
			var id: int = collider.get_instance_id()
			var already_hit := _hit_ids.has(id)
			if not already_hit:
				_hit_ids[id] = true
				var push := direction.normalized() * knockback_speed
				collider.apply_hit(damage, stun_time, push, hit_kind)
				_notify_hit()
				if not pierce:
					global_position = hit.position
					queue_free()
					return
			cursor = hit.position + direction.normalized() * HIT_MARGIN
			continue

		global_position = hit.position
		queue_free()
		return

	global_position = target


func _notify_hit() -> void:
	if attacker != null and is_instance_valid(attacker) \
		and attacker.has_method("notify_projectile_hit"):
		attacker.notify_projectile_hit(hit_kind)
