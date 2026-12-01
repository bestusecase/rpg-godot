class_name ArrowProjectile
extends Node3D

## A straight-flying arrow shared by every bow attack. It moves in fixed
## physics-step ray segments so it cannot tunnel through enemies or geometry.
## The world owns the node, so an arrow keeps flying if the player dies or
## swaps weapons.

const SPEED := 45.0
const LIFETIME := 3.0
const SHAFT_LENGTH := 0.58

var direction := Vector3.FORWARD
var speed := SPEED
var damage := 0.0
var stun_time := 0.0
var knockback_speed := 0.0
var hit_kind := "arrow"
var pierce := false
var attacker: Node
## Stable content ID of the weapon, skill, or enemy attack that fired this
## projectile.
var content_id: StringName = &""
## Group whose members this projectile may damage. Player shots target
## "enemies"; archer arrows and summoner orbs target "player".
var target_group: StringName = &"enemies"
## Summoner orbs reuse the arrow's fixed-step collision with a sphere visual.
var is_orb := false
var lifetime := LIFETIME

var _life := 0.0
var _hit_zone: HitZone


static func build_orb_visual() -> Node3D:
	var root := Node3D.new()
	var sphere := SphereMesh.new()
	sphere.radius = 0.20
	sphere.height = 0.40
	var mesh := MeshInstance3D.new()
	mesh.mesh = sphere
	var material := StandardMaterial3D.new()
	material.albedo_color = Color(0.64, 0.34, 0.92)
	material.emission_enabled = true
	material.emission = Color(0.52, 0.20, 0.90)
	material.emission_energy_multiplier = 1.6
	material.roughness = 0.3
	mesh.material_override = material
	root.add_child(mesh)
	return root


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
	_life = lifetime
	add_child(build_orb_visual() if is_orb else build_visual())
	_hit_zone = HitZone.new()
	_hit_zone.name = "HitZone"
	_hit_zone.query_only = true
	add_child(_hit_zone)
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

	var travel := direction.normalized()
	var from := global_position
	var to := from + travel * speed * delta
	var report := _hit_zone.query_path(
		from, to, get_tree().get_nodes_in_group(target_group), attacker
	)

	# The path report is in travel order: a wall before a target ends the list,
	# while a pierce arrow receives every target hit before the wall.
	for entry in report:
		if entry.get("is_world_stop", false):
			global_position = entry.get("position", to)
			queue_free()
			return

		var collider = entry.get("collider")
		if collider == null:
			continue
		var push := travel * knockback_speed
		if collider.has_method("apply_hit"):
			collider.apply_hit(damage, stun_time, push, hit_kind)
		elif collider.has_method("take_damage"):
			collider.take_damage(damage, global_position)
		else:
			continue
		_notify_hit()
		if not pierce:
			global_position = entry.get("position", to)
			queue_free()
			return

	global_position = to


func _notify_hit() -> void:
	if attacker != null and is_instance_valid(attacker) \
		and attacker.has_method("notify_projectile_hit"):
		attacker.notify_projectile_hit(hit_kind)
