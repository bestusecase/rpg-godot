class_name TrainingDummy
extends EnemyCharacter

## A static, non-hostile practice target. It keeps the enemy body and health-bar
## presentation but never moves, attacks, dies, or joins the occupying force.
## Damage drains the bar; at zero the dummy waits, then refills to full.

const Blockout = preload("res://scripts/blockout_kit.gd")

const REFILL_DELAY := 1.0
const DUMMY_MAX_HEALTH := 120.0
const DUMMY_BODY_COLOR := Color(0.78, 0.68, 0.40)
const TARGET_COLOR := Color(0.78, 0.18, 0.14)

var _refill_timer := 0.0
var _refilling := false


func _ready() -> void:
	max_health = DUMMY_MAX_HEALTH
	body_height = 1.35
	body_radius = 0.42
	body_color = DUMMY_BODY_COLOR
	remove_from_group("enemies")
	add_to_group("training_dummies")
	super()


func _setup_visuals() -> void:
	super()
	weapon_mesh.visible = false

	var ring := MeshInstance3D.new()
	var torus := TorusMesh.new()
	torus.inner_radius = 0.10
	torus.outer_radius = 0.22
	ring.mesh = torus
	ring.material_override = Blockout.solid_material(TARGET_COLOR, 0.7)
	ring.position = Vector3(0.0, body_height * 0.62, -(body_radius + 0.03))
	ring.rotation.x = PI * 0.5
	visual.add_child(ring)

	var bullseye := MeshInstance3D.new()
	var dot := SphereMesh.new()
	dot.radius = 0.055
	dot.height = 0.11
	bullseye.mesh = dot
	bullseye.material_override = Blockout.solid_material(Color(0.95, 0.92, 0.82), 0.6)
	bullseye.position = Vector3(0.0, body_height * 0.62, -(body_radius + 0.035))
	visual.add_child(bullseye)


func _physics_process(delta: float) -> void:
	if not _refilling:
		return
	_refill_timer -= delta
	if _refill_timer <= 0.0:
		_refilling = false
		health = max_health
		_update_health_bar()
		_flash()


func apply_hit(
	amount: float,
	_stun_time: float,
	_knockback_velocity: Vector3,
	_kind: String,
	_attacker: Node = null
) -> void:
	if _refilling:
		return
	health = maxf(health - amount, 0.0)
	_update_health_bar()
	_flash()
	if health <= 0.0:
		_refilling = true
		_refill_timer = REFILL_DELAY


## Practice targets are never carried or thrown by the dash.
func begin_carry(_carrier: Node3D) -> bool:
	return false


## Debuffs belong to real enemies, not the straw target.
func apply_weakness(_duration: float) -> void:
	pass
