class_name EnemyCharacter
extends CharacterBody3D

## Shared enemy body for every archetype. Stats, awareness timings, behaviour,
## and archetype presentation come from the validated EnemyTunables resource
## resolved by the simulation.

signal died
signal aggro_changed(active: bool)
## Raised when a summoner's interval elapses and it has room for another
## minion. The simulation owns the spawn, naming, and registration.
signal summon_requested(summoner: EnemyCharacter)

## CHASE is kept at index 0 so existing scene-level tests can select it
## directly. IDLE and RETURN are appended after the established states.
enum State { CHASE, WINDUP, ACTIVE, RECOVER, STUN, CARRIED, DEAD, IDLE, RETURN }

const ArrowProjectileScript = preload("res://scripts/arrow.gd")

const WEAPON_REST := Vector3(0.35, 0.0, -0.45)
const ARCHER_HOLD_MARGIN := 2.0
const SUMMONER_ORB_SPEED := 20.0
const SUMMONER_ORB_LIFETIME := 6.0
const SUMMONER_ORB_CONTENT_ID := &"summoner_orb"
const ARCHER_ARROW_CONTENT_ID := &"archer_arrow"

@export_group("Stats")
@export var max_health: float = 80.0
@export var move_speed: float = 3.6
@export var damage: float = 16.0
@export var attack_range: float = 1.8
@export var windup_time: float = 0.45
@export var active_time: float = 0.12
@export var recovery_time: float = 0.6
@export var attack_interval: float = 1.0
@export var gravity: float = 22.0

@export_group("Awareness")
## The player must be within this true 3D distance and visible to aggro.
@export var aggro_radius: float = 10.0
## Seconds without line of sight before an aggroed enemy gives up.
@export var give_up_time: float = 3.0
@export var vertical_hit_band: float = 1.2
@export var return_tolerance: float = 0.6

@export_group("Behaviour")
@export var behavior: EnemyTunables.Behavior = EnemyTunables.Behavior.MELEE
@export var preferred_range: float = 10.0
@export var summon_interval: float = 5.0
@export var max_summons: int = 4

@export_group("Archetype")
@export var is_brute: bool = false
@export var light_stun_immune: bool = false
@export var body_height: float = 1.5
@export var body_radius: float = 0.35
@export var body_color: Color = Color(0.62, 0.24, 0.19)
@export var weapon_kind: EnemyTunables.WeaponKind = EnemyTunables.WeaponKind.SWORD
@export var weapon_length: float = 0.7
@export var wear_hat: bool = false
@export var carried_release_stun: float = 0.8

@onready var hit_zone: HitZone = $HitZone
@onready var collision_shape: CollisionShape3D = $CollisionShape3D
@onready var visual: Node3D = $Visual
@onready var body_mesh: MeshInstance3D = $Visual/Body
@onready var facing_mesh: MeshInstance3D = $Visual/Facing
@onready var weapon_pivot: Node3D = $Visual/WeaponPivot
@onready var weapon_mesh: MeshInstance3D = $Visual/WeaponPivot/Weapon
@onready var nav_agent: NavigationAgent3D = $NavigationAgent3D

var health: float
var state := State.IDLE
var state_timer := 0.0
var attack_cd := 0.0
var target: Node3D
var knockback := Vector3.ZERO
var weakness_time := 0.0
var home_position := Vector3.ZERO

## Stable ID of the validated EnemyTunables resource applied at spawn.
var tunables_id: StringName = &""

## Summoner-only: living minions this body is responsible for. The simulation
## registers each spawned minion here so the cap is per summoner.
var summoned_minions: Array[EnemyCharacter] = []
var summon_timer := 0.0

var _dead := false
var _lost_sight_time := 0.0
var _strafe_sign := 1.0
var _summon_glow_token := 0
var _body_mat: StandardMaterial3D
var _weapon_mat: StandardMaterial3D
var _health_bar: Sprite3D
var _health_fill: Sprite3D
var _weak_label: Label3D
var _bar_width := 90.0
var _flash_token := 0
var _weapon_tween: Tween


## Copies a validated archetype definition onto the body. The simulation calls
## this before add_child, so _ready builds the collider, mesh, and health bar
## from the final content values.
func apply_tunables(tunables: EnemyTunables) -> void:
	if tunables == null:
		return
	tunables_id = tunables.id
	max_health = tunables.max_health
	move_speed = tunables.move_speed
	damage = tunables.damage
	attack_range = tunables.attack_range
	windup_time = tunables.windup_time
	active_time = tunables.active_time
	recovery_time = tunables.recovery_time
	attack_interval = tunables.attack_interval
	gravity = tunables.gravity
	aggro_radius = tunables.aggro_radius
	give_up_time = tunables.give_up_time
	vertical_hit_band = tunables.vertical_hit_band
	return_tolerance = tunables.return_tolerance
	behavior = tunables.behavior
	preferred_range = tunables.preferred_range
	summon_interval = tunables.summon_interval
	max_summons = tunables.max_summons
	is_brute = tunables.is_brute
	light_stun_immune = tunables.light_stun_immune
	body_height = tunables.body_height
	body_radius = tunables.body_radius
	body_color = tunables.body_color
	weapon_kind = tunables.weapon_kind
	weapon_length = tunables.weapon_length
	wear_hat = tunables.wear_hat
	carried_release_stun = tunables.carried_release_stun


func _ready() -> void:
	health = max_health
	attack_cd = randf_range(0.2, 0.7)
	summon_timer = summon_interval
	_strafe_sign = -1.0 if (get_instance_id() % 2 == 0) else 1.0
	target = get_tree().get_first_node_in_group("player")
	home_position = global_position
	_setup_visuals()
	_setup_health_bar()
	_setup_weakness_label()


func _setup_visuals() -> void:
	var shape := CapsuleShape3D.new()
	shape.radius = body_radius
	shape.height = body_height
	collision_shape.shape = shape
	collision_shape.position = Vector3(0.0, body_height * 0.5, 0.0)

	var capsule := CapsuleMesh.new()
	capsule.radius = body_radius
	capsule.height = body_height
	body_mesh.mesh = capsule
	body_mesh.position = Vector3(0.0, body_height * 0.5, 0.0)

	_body_mat = StandardMaterial3D.new()
	_body_mat.albedo_color = body_color
	_body_mat.roughness = 0.8
	body_mesh.material_override = _body_mat

	var face_box := BoxMesh.new()
	face_box.size = Vector3(body_radius * 0.8, 0.12, body_radius * 0.55)
	facing_mesh.mesh = face_box
	facing_mesh.position = Vector3(0.0, body_height * 0.72, -(body_radius + 0.02))
	var face_mat := StandardMaterial3D.new()
	face_mat.albedo_color = body_color.lightened(0.4)
	facing_mesh.material_override = face_mat

	_setup_weapon_prop()
	_setup_hat()

	weapon_pivot.position = Vector3(body_radius * 0.95, body_height * 0.58, 0.0)
	weapon_pivot.rotation = WEAPON_REST


## Builds a readable silhouette from tunables only. Every archetype shares the
## scene's single Weapon mesh plus optional procedural child boxes.
func _setup_weapon_prop() -> void:
	for child in weapon_pivot.get_children():
		if child != weapon_mesh:
			child.queue_free()

	_weapon_mat = StandardMaterial3D.new()
	_weapon_mat.albedo_color = Color(0.45, 0.46, 0.5)
	_weapon_mat.metallic = 0.7
	_weapon_mat.roughness = 0.35

	var wood := StandardMaterial3D.new()
	wood.albedo_color = Color(0.34, 0.22, 0.12)
	wood.roughness = 0.85

	match weapon_kind:
		EnemyTunables.WeaponKind.CLUB:
			var shaft_length := maxf(weapon_length * 0.55, 0.35)
			var head_length := maxf(weapon_length * 0.45, 0.25)
			weapon_mesh.visible = true
			weapon_mesh.mesh = _box_mesh(Vector3(0.09, shaft_length, 0.09))
			weapon_mesh.position = Vector3(0.0, shaft_length * 0.5, 0.0)
			weapon_mesh.material_override = wood
			_add_prop_box(
				Vector3(0.30, head_length, 0.30),
				Vector3(0.0, shaft_length + head_length * 0.5, 0.0),
				Vector3.ZERO,
				wood
			)
		EnemyTunables.WeaponKind.DAGGER:
			weapon_mesh.visible = true
			weapon_mesh.mesh = _box_mesh(Vector3(0.09, maxf(weapon_length, 0.28), 0.09))
			weapon_mesh.position = Vector3(0.0, maxf(weapon_length, 0.28) * 0.5, 0.0)
			weapon_mesh.material_override = _weapon_mat
		EnemyTunables.WeaponKind.BOW:
			weapon_mesh.visible = false
			var bow_length := maxf(weapon_length, 0.8)
			var limb := Vector3(0.06, bow_length * 0.55, 0.06)
			_add_prop_box(
				limb,
				Vector3(0.0, bow_length * 0.28, 0.0),
				Vector3(0.0, 0.0, 0.30),
				wood
			)
			_add_prop_box(
				limb,
				Vector3(0.0, bow_length * 0.72, 0.0),
				Vector3(0.0, 0.0, -0.30),
				wood
			)
			_add_prop_box(
				Vector3(0.10, 0.20, 0.10),
				Vector3(0.0, bow_length * 0.5, 0.0),
				Vector3.ZERO,
				wood
			)
		EnemyTunables.WeaponKind.STAFF:
			weapon_mesh.visible = true
			weapon_mesh.mesh = _box_mesh(Vector3(0.07, weapon_length, 0.07))
			weapon_mesh.position = Vector3(0.0, weapon_length * 0.5, 0.0)
			weapon_mesh.material_override = wood
			var orb := SphereMesh.new()
			orb.radius = 0.11
			orb.height = 0.22
			var orb_mesh := MeshInstance3D.new()
			orb_mesh.mesh = orb
			orb_mesh.position = Vector3(0.0, weapon_length + 0.08, 0.0)
			var orb_mat := StandardMaterial3D.new()
			orb_mat.albedo_color = Color(0.68, 0.38, 0.92)
			orb_mat.emission_enabled = true
			orb_mat.emission = Color(0.55, 0.24, 0.90)
			orb_mat.emission_energy_multiplier = 1.2
			orb_mesh.material_override = orb_mat
			weapon_pivot.add_child(orb_mesh)
		_:
			weapon_mesh.visible = true
			weapon_mesh.mesh = _box_mesh(Vector3(0.12, weapon_length, 0.12))
			weapon_mesh.position = Vector3(0.0, weapon_length * 0.5, 0.0)
			weapon_mesh.material_override = _weapon_mat


func _setup_hat() -> void:
	if not wear_hat:
		return
	var brim := CylinderMesh.new()
	brim.top_radius = body_radius * 1.75
	brim.bottom_radius = body_radius * 1.75
	brim.height = 0.06
	var brim_mesh := MeshInstance3D.new()
	brim_mesh.mesh = brim
	brim_mesh.position = Vector3(0.0, body_height, 0.0)
	var hat_mat := StandardMaterial3D.new()
	hat_mat.albedo_color = Color(0.30, 0.16, 0.48)
	hat_mat.roughness = 0.8
	brim_mesh.material_override = hat_mat
	visual.add_child(brim_mesh)

	var cone := CylinderMesh.new()
	cone.top_radius = 0.0
	cone.bottom_radius = body_radius * 1.05
	cone.height = 0.46
	var cone_mesh := MeshInstance3D.new()
	cone_mesh.mesh = cone
	cone_mesh.position = Vector3(0.0, body_height + 0.26, 0.0)
	cone_mesh.material_override = hat_mat
	visual.add_child(cone_mesh)


func _box_mesh(size: Vector3) -> BoxMesh:
	var box := BoxMesh.new()
	box.size = size
	return box


func _add_prop_box(
	size: Vector3, position: Vector3, rotation: Vector3, material: Material
) -> MeshInstance3D:
	var mesh := MeshInstance3D.new()
	mesh.mesh = _box_mesh(size)
	mesh.position = position
	mesh.rotation = rotation
	mesh.material_override = material
	weapon_pivot.add_child(mesh)
	return mesh


func _setup_health_bar() -> void:
	var texture := _white_texture()
	_bar_width = 140.0 if is_brute else (110.0 if body_height >= 1.65 else 90.0)
	var bar_height := 12.0 if is_brute else 9.0

	_health_bar = Sprite3D.new()
	_health_bar.texture = texture
	_health_bar.pixel_size = 0.01
	_health_bar.scale = Vector3(_bar_width, bar_height, 1.0)
	_health_bar.position = Vector3(0.0, body_height + 0.38, 0.0)
	_health_bar.modulate = Color(0.03, 0.03, 0.04, 0.9)
	_health_bar.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_health_bar.shaded = false
	_health_bar.no_depth_test = true
	_health_bar.render_priority = 2
	add_child(_health_bar)

	_health_fill = Sprite3D.new()
	_health_fill.texture = texture
	_health_fill.pixel_size = 0.01
	_health_fill.scale = Vector3(_bar_width, bar_height - 3.0, 1.0)
	_health_fill.position = Vector3(0.0, body_height + 0.38, 0.0)
	_health_fill.modulate = Color(0.36, 0.86, 0.36)
	_health_fill.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_health_fill.shaded = false
	_health_fill.no_depth_test = true
	_health_fill.render_priority = 3
	add_child(_health_fill)
	_update_health_bar()


func _white_texture() -> ImageTexture:
	var image := Image.create_empty(1, 1, false, Image.FORMAT_RGBA8)
	image.set_pixel(0, 0, Color.WHITE)
	return ImageTexture.create_from_image(image)


func _setup_weakness_label() -> void:
	_weak_label = Label3D.new()
	_weak_label.text = ""
	_weak_label.font_size = 32
	_weak_label.pixel_size = 0.01
	_weak_label.modulate = Color(0.78, 0.58, 1.0, 1.0)
	_weak_label.outline_modulate = Color(0.05, 0.02, 0.09, 0.9)
	_weak_label.outline_size = 6
	_weak_label.position = Vector3(0.0, body_height + 0.62, 0.0)
	_weak_label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_weak_label.no_depth_test = true
	_weak_label.render_priority = 4
	_weak_label.visible = false
	add_child(_weak_label)


func _tick_weakness(delta: float) -> void:
	if weakness_time <= 0.0:
		return
	weakness_time = maxf(weakness_time - delta, 0.0)
	_update_weakness_label()


func _update_weakness_label() -> void:
	if _weak_label == null:
		return
	var active := weakness_time > 0.0 and not _dead
	_weak_label.visible = active
	if active:
		_weak_label.text = "WEAK %.1fs" % weakness_time


func apply_weakness(duration: float) -> void:
	if _dead or duration <= 0.0:
		return
	weakness_time += duration
	_update_weakness_label()


func _physics_process(delta: float) -> void:
	_sync_hit_zone()
	_tick_weakness(delta)
	if state == State.DEAD or state == State.CARRIED:
		return

	if target == null or not is_instance_valid(target):
		target = get_tree().get_first_node_in_group("player")

	attack_cd = maxf(attack_cd - delta, 0.0)

	if is_on_floor():
		velocity.y = -0.5
	else:
		velocity.y = maxf(velocity.y - gravity * delta, -40.0)

	_update_awareness(delta)
	if behavior == EnemyTunables.Behavior.SUMMONER:
		_tick_summon_timer(delta)

	match state:
		State.IDLE:
			_tick_idle(delta)
		State.RETURN:
			_tick_return(delta)
		State.STUN:
			_tick_stun(delta)
		State.WINDUP:
			_tick_windup(delta)
		State.ACTIVE:
			_tick_active(delta)
		State.RECOVER:
			_tick_recover(delta)
		State.CHASE:
			_tick_chase(delta)

	move_and_slide()


func _update_awareness(delta: float) -> void:
	if not _target_is_alive():
		if state != State.IDLE and state != State.RETURN:
			_begin_return()
		return

	var distance := global_position.distance_to(target.global_position)
	var visible := _has_line_of_sight()

	if state == State.IDLE or state == State.RETURN:
		if state == State.RETURN and global_position.distance_to(home_position) <= return_tolerance:
			_enter_idle()
			return
		if distance <= aggro_radius and visible:
			_begin_chase()
		return

	# Distance from the enemy's post never disengages it: an engaged enemy gives
	# up only after give_up_time without line of sight.
	if visible:
		_lost_sight_time = 0.0
	else:
		_lost_sight_time += delta
		if _lost_sight_time >= give_up_time:
			_begin_return()


func _begin_chase() -> void:
	if state == State.CHASE:
		return
	state = State.CHASE
	attack_cd = maxf(attack_cd, 0.2)
	_lost_sight_time = 0.0
	aggro_changed.emit(true)


## Any hit makes the damaged enemy retaliate, even from beyond its normal
## aggro radius or without line of sight. Only the enemy that took the hit is
## provoked.
func _provoke() -> void:
	if _dead:
		return
	var player_node := get_tree().get_first_node_in_group("player")
	if player_node != null:
		target = player_node
	_lost_sight_time = 0.0
	if state == State.IDLE or state == State.RETURN:
		_begin_chase()


## Makes a freshly spawned or externally controlled enemy chase a specific
## enemy. Used by the simulation for summoned minions, which attack immediately.
func force_aggro_on(node: Node3D) -> void:
	if _dead or node == null or not is_instance_valid(node):
		return
	target = node
	_lost_sight_time = 0.0
	if state == State.IDLE or state == State.RETURN:
		_begin_chase()
	else:
		state = State.CHASE
		attack_cd = minf(attack_cd, 0.2)
		aggro_changed.emit(true)


func _begin_return() -> void:
	if state == State.RETURN or state == State.DEAD:
		return
	state = State.RETURN
	state_timer = 0.0
	_lost_sight_time = 0.0
	velocity.x = 0.0
	velocity.z = 0.0
	hit_zone.hide_zone()
	_set_telegraph(false)
	_reset_weapon()
	_apply_body_color()
	aggro_changed.emit(false)


func _enter_idle() -> void:
	state = State.IDLE
	state_timer = 0.0
	_lost_sight_time = 0.0
	velocity.x = 0.0
	velocity.z = 0.0
	hit_zone.hide_zone()
	_set_telegraph(false)
	_reset_weapon()


func _tick_idle(delta: float) -> void:
	velocity.x = move_toward(velocity.x, 0.0, 20.0 * delta)
	velocity.z = move_toward(velocity.z, 0.0, 20.0 * delta)


func _tick_return(delta: float) -> void:
	if global_position.distance_to(home_position) <= return_tolerance:
		_enter_idle()
		return

	var dir := _path_dir_to(home_position)
	_face_dir(dir)
	velocity.x = move_toward(velocity.x, dir.x * move_speed, 18.0 * delta)
	velocity.z = move_toward(velocity.z, dir.z * move_speed, 18.0 * delta)


func _tick_chase(delta: float) -> void:
	if not _target_is_alive():
		_brake(delta)
		return

	match behavior:
		EnemyTunables.Behavior.ARCHER:
			_tick_archer_chase(delta)
		EnemyTunables.Behavior.SUMMONER:
			_tick_summoner_chase(delta)
		_:
			_tick_melee_chase(delta)


func _tick_melee_chase(delta: float) -> void:
	var flat_distance := _flat_distance_to_target()
	var vertical_gap := absf(target.global_position.y - global_position.y)
	var move_dir := _path_dir_to(target.global_position)
	var can_reach := flat_distance <= attack_range + HitZone.ENEMY_REACH_PADDING \
		and vertical_gap <= vertical_hit_band \
		and _has_line_of_sight()

	_face_dir(move_dir)

	if can_reach and attack_cd <= 0.0:
		_start_windup()
		return

	if flat_distance > attack_range * 0.92 or not can_reach:
		var push := _separation()
		var desired := move_dir * move_speed + push * 2.5
		desired.y = 0.0
		desired = desired.limit_length(move_speed)
		velocity.x = move_toward(velocity.x, desired.x, 18.0 * delta)
		velocity.z = move_toward(velocity.z, desired.z, 18.0 * delta)
	else:
		_brake(delta)


## Archers hold a mid-range band: retreat inside the hold distance, close when
## the player escapes attack range, and otherwise only drift laterally.
func _tick_archer_chase(delta: float) -> void:
	var flat_distance := _flat_distance_to_target()
	var vertical_gap := absf(target.global_position.y - global_position.y)
	var to_target := _flat_dir_to_target()
	var can_reach := flat_distance <= attack_range \
		and vertical_gap <= vertical_hit_band \
		and _has_line_of_sight()

	_face_dir(to_target)

	if can_reach and attack_cd <= 0.0:
		_start_windup()
		return

	var hold_distance := maxf(preferred_range - ARCHER_HOLD_MARGIN, 0.5)
	var desired := Vector3.ZERO
	if flat_distance < hold_distance:
		desired = -to_target * move_speed
	elif flat_distance > attack_range:
		desired = _path_dir_to(target.global_position) * move_speed
	else:
		var side := Vector3(-to_target.z, 0.0, to_target.x)
		desired = side * move_speed * 0.35 * _strafe_sign

	desired += _separation() * 2.5
	desired.y = 0.0
	desired = desired.limit_length(move_speed)
	velocity.x = move_toward(velocity.x, desired.x, 18.0 * delta)
	velocity.z = move_toward(velocity.z, desired.z, 18.0 * delta)


## Summoners never melee. They flee while the orb timer runs, and stop to cast
## when the player is in range.
func _tick_summoner_chase(delta: float) -> void:
	var flat_distance := _flat_distance_to_target()
	var to_target := _flat_dir_to_target()
	_face_dir(to_target)

	if attack_cd <= 0.0 and flat_distance <= attack_range:
		_start_windup()
		return

	var desired := -to_target * move_speed + _separation() * 2.5
	desired.y = 0.0
	desired = desired.limit_length(move_speed)
	velocity.x = move_toward(velocity.x, desired.x, 18.0 * delta)
	velocity.z = move_toward(velocity.z, desired.z, 18.0 * delta)


func _brake(delta: float) -> void:
	velocity.x = move_toward(velocity.x, 0.0, 20.0 * delta)
	velocity.z = move_toward(velocity.z, 0.0, 20.0 * delta)


func _tick_windup(delta: float) -> void:
	velocity.x = 0.0
	velocity.z = 0.0
	if _target_is_alive():
		_face_dir(_flat_dir_to_target())
	state_timer -= delta
	if state_timer <= 0.0:
		state = State.ACTIVE
		state_timer = active_time
		_sync_hit_zone()
		_release_attack()
		_swing_weapon()
		_set_telegraph(false)


## Fires the archetype's attack at the end of windup.
func _release_attack() -> void:
	match behavior:
		EnemyTunables.Behavior.ARCHER:
			_loose_arrow()
		EnemyTunables.Behavior.SUMMONER:
			_cast_orb()
		_:
			_strike()


func _loose_arrow() -> void:
	if not _target_is_alive() or not _has_line_of_sight():
		return
	var from := _ranged_origin()
	var to: Vector3 = target.get_aim_point() \
		if target.has_method("get_aim_point") \
		else target.global_position + Vector3.UP
	_spawn_projectile(
		from,
		(to - from).normalized(),
		damage,
		ARCHER_ARROW_CONTENT_ID,
		"arrow",
		ArrowProjectile.SPEED,
		ArrowProjectile.LIFETIME,
		false
	)


func _cast_orb() -> void:
	if not _target_is_alive():
		return
	var from := _ranged_origin()
	var to: Vector3 = target.get_aim_point() \
		if target.has_method("get_aim_point") \
		else target.global_position + Vector3.UP
	_spawn_projectile(
		from,
		(to - from).normalized(),
		damage,
		SUMMONER_ORB_CONTENT_ID,
		"orb",
		SUMMONER_ORB_SPEED,
		SUMMONER_ORB_LIFETIME,
		true
	)


func _ranged_origin() -> Vector3:
	return global_position + Vector3.UP * clampf(body_height * 0.65, 0.6, 1.35)


## Ranged archetypes use the existing arrow projectile with the player as its
## only target set, so their shots can never damage another enemy.
func _spawn_projectile(
	from: Vector3,
	direction: Vector3,
	amount: float,
	content_id: StringName,
	kind: String,
	speed: float,
	lifetime: float,
	orb: bool
) -> void:
	var projectile = ArrowProjectileScript.new()
	projectile.content_id = content_id
	projectile.direction = direction
	projectile.speed = speed
	projectile.damage = amount
	projectile.stun_time = 0.0
	projectile.knockback_speed = 0.0
	projectile.hit_kind = kind
	projectile.target_group = &"player"
	projectile.is_orb = orb
	projectile.lifetime = lifetime
	projectile.attacker = self
	get_parent().add_child(projectile)
	projectile.global_position = from


## The summon clock only advances while the summoner is engaged. At the cap it
## keeps ticking but emits nothing, so a later interval uses a freed slot.
func _tick_summon_timer(delta: float) -> void:
	if _dead or state == State.CARRIED or not is_aggroed():
		return
	summon_timer = maxf(summon_timer - delta, 0.0)
	if summon_timer > 0.0:
		return
	# Defer an expiry that lands mid-cast or mid-stun until the body is free to
	# perform the summon, so summoning and orb casting never overlap.
	if state != State.CHASE:
		return
	summon_timer = maxf(summon_interval, 0.01)
	if not can_summon_more():
		return
	_play_summon_glow()
	summon_requested.emit(self)
	attack_cd = maxf(attack_cd, 0.5)


## Registers a minion spawned for this summoner. The simulation calls this
## immediately after the shared spawn path returns the new body.
func register_summoned_minion(minion: EnemyCharacter) -> void:
	if minion == null or not is_instance_valid(minion):
		return
	if not summoned_minions.has(minion):
		summoned_minions.append(minion)


## The final cap gate is also enforced by the simulation, which owns the spawn
## path. This public read lets the simulation make the same decision.
func can_summon_more() -> bool:
	return _living_summon_count() < max_summons


func _living_summon_count() -> int:
	var living: Array[EnemyCharacter] = []
	for minion in summoned_minions:
		if is_instance_valid(minion) and minion.is_alive():
			living.append(minion)
	summoned_minions = living
	return living.size()


## A brief cast flash so a summon reads as a distinct action.
func _play_summon_glow() -> void:
	_summon_glow_token += 1
	var token := _summon_glow_token
	_set_telegraph(true)
	_raise_weapon()
	await get_tree().create_timer(0.3, true, false, true).timeout
	if token != _summon_glow_token or _dead:
		return
	if state != State.WINDUP:
		_set_telegraph(false)
		_reset_weapon()


func _tick_active(delta: float) -> void:
	velocity.x = 0.0
	velocity.z = 0.0
	state_timer -= delta
	if state_timer <= 0.0:
		state = State.RECOVER
		state_timer = recovery_time
		_sync_hit_zone()


func _tick_recover(delta: float) -> void:
	velocity.x = 0.0
	velocity.z = 0.0
	state_timer -= delta
	if state_timer <= 0.0:
		state = State.CHASE
		attack_cd = attack_interval


func _tick_stun(delta: float) -> void:
	velocity.x = knockback.x
	velocity.z = knockback.z
	knockback = knockback.move_toward(Vector3.ZERO, 30.0 * delta)
	state_timer -= delta
	if state_timer <= 0.0:
		state = State.CHASE
		attack_cd = minf(attack_cd, 0.25)
		_apply_body_color()
		weapon_pivot.rotation = WEAPON_REST


func _start_windup() -> void:
	state = State.WINDUP
	state_timer = windup_time
	velocity.x = 0.0
	velocity.z = 0.0
	_set_telegraph(true)
	_raise_weapon()


func _strike() -> void:
	if not _target_is_alive():
		return
	var report := hit_zone.query_enemy_swing(_facing_dir(), [target])
	if report.is_empty():
		return
	if not _has_line_of_sight():
		return
	target.take_damage(damage, global_position)


func _separation() -> Vector3:
	var push := Vector3.ZERO
	for other in get_tree().get_nodes_in_group("enemies"):
		if other == self or not is_instance_valid(other):
			continue
		if other.state == State.DEAD or other.state == State.CARRIED:
			continue
		var away: Vector3 = global_position - other.global_position
		away.y = 0.0
		var length: float = away.length()
		if length > 0.001 and length < 1.15:
			push += away.normalized() * (1.15 - length)
	return push


func _target_is_alive() -> bool:
	if target == null or not is_instance_valid(target):
		return false
	if target.has_method("is_alive"):
		return target.is_alive()
	return true


## The flat facing used by both the swing hit test and its visual zone.
func _facing_dir() -> Vector3:
	var facing := -visual.global_transform.basis.z
	facing.y = 0.0
	if facing.length_squared() < 0.0001:
		return Vector3.FORWARD
	return facing.normalized()


func _sync_hit_zone() -> void:
	if _dead or state != State.ACTIVE or behavior != EnemyTunables.Behavior.MELEE:
		hit_zone.hide_zone()
		return
	hit_zone.show_enemy_swing(_facing_dir())


func _flat_dir_to_target() -> Vector3:
	var dir := target.global_position - global_position
	dir.y = 0.0
	if dir.length_squared() < 0.0001:
		return Vector3.FORWARD
	return dir.normalized()


func _flat_distance_to_target() -> float:
	var offset := target.global_position - global_position
	offset.y = 0.0
	return offset.length()


## Follows the runtime navmesh so the enemy can take stairs between tiers.
## Falls back to a direct line while the navigation map is still syncing.
func _path_dir_to(point: Vector3) -> Vector3:
	var next := point
	if nav_agent != null:
		nav_agent.target_position = point
		var candidate := nav_agent.get_next_path_position()
		if candidate.distance_squared_to(global_position) > 0.01:
			next = candidate

	var dir := next - global_position
	dir.y = 0.0
	if dir.length_squared() < 0.0001:
		return Vector3.FORWARD
	return dir.normalized()


## Eye-to-chest ray. World geometry (layer 1) blocks sight; other enemies and
## the player's own body are on different layers, so they do not.
func _has_line_of_sight() -> bool:
	if target == null or not is_instance_valid(target):
		return false
	var from := global_position + Vector3.UP * (body_height * 0.85)
	var to: Vector3 = target.get_aim_point() \
		if target.has_method("get_aim_point") \
		else target.global_position + Vector3.UP * 1.0
	var query := PhysicsRayQueryParameters3D.create(from, to, 1)
	query.collide_with_bodies = true
	query.collide_with_areas = false
	return get_world_3d().direct_space_state.intersect_ray(query).is_empty()


func set_post(post: Vector3) -> void:
	home_position = post


func get_post_position() -> Vector3:
	return home_position


## Chest-height point used by aim assist and line-of-sight rays.
func get_aim_point() -> Vector3:
	var center_height: float = clampf(body_height * 0.5, 0.5, 1.2)
	return global_position + Vector3.UP * center_height


## The vertical slice an attack shape may reach, read by HitZone.
func get_vertical_hit_band() -> float:
	return vertical_hit_band


## The enemy's listed melee reach, read by HitZone before adding its padding.
func get_attack_range() -> float:
	return attack_range


func is_aggroed() -> bool:
	return state == State.CHASE \
		or state == State.WINDUP \
		or state == State.ACTIVE \
		or state == State.RECOVER \
		or state == State.STUN


func is_idle() -> bool:
	return state == State.IDLE


func is_returning() -> bool:
	return state == State.RETURN


func _face_dir(dir: Vector3) -> void:
	if dir.length_squared() < 0.0001:
		return
	var target_yaw := atan2(-dir.x, -dir.z)
	visual.rotation.y = lerp_angle(visual.rotation.y, target_yaw, 0.2)


func apply_hit(amount: float, stun_time: float, knockback_velocity: Vector3, kind: String) -> void:
	if _dead or state == State.CARRIED:
		return

	if weakness_time > 0.0:
		amount *= 2.0
	health = maxf(health - amount, 0.0)
	_update_health_bar()
	_flash()

	var can_stun := stun_time > 0.0
	if kind == "light" and light_stun_immune:
		can_stun = false

	if is_brute:
		knockback_velocity = Vector3.ZERO
		if kind == "dash":
			stun_time = minf(stun_time, 0.5)

	if can_stun:
		_enter_stun(stun_time, knockback_velocity)
	else:
		# Basic attacks can shove without interrupting the enemy's state.
		velocity.x += knockback_velocity.x
		velocity.z += knockback_velocity.z

	if health <= 0.0:
		_die()
		return

	_provoke()


func _enter_stun(duration: float, impulse: Vector3) -> void:
	var previous := state_timer if state == State.STUN else 0.0
	state = State.STUN
	state_timer = maxf(previous, duration)
	knockback = Vector3(impulse.x, 0.0, impulse.z)
	hit_zone.hide_zone()
	_set_telegraph(false)
	_reset_weapon()
	_apply_body_color()


func begin_carry(_carrier: Node3D) -> bool:
	if _dead or is_brute:
		return false
	if state == State.CARRIED:
		return true
	state = State.CARRIED
	collision_layer = 0
	collision_mask = 0
	velocity = Vector3.ZERO
	knockback = Vector3.ZERO
	hit_zone.hide_zone()
	_set_telegraph(false)
	_reset_weapon()
	_apply_body_color()
	return true


func release_from_carry(direction: Vector3, stun_time: float = -1.0) -> void:
	if _dead:
		return
	var flat := Vector3(direction.x, 0.0, direction.z)
	if flat.length_squared() > 0.001:
		flat = flat.normalized()
	knockback = flat * 7.0
	collision_layer = 4
	collision_mask = 1
	state = State.STUN
	state_timer = carried_release_stun if stun_time < 0.0 else stun_time
	hit_zone.hide_zone()
	_apply_body_color()


func is_alive() -> bool:
	return not _dead


func is_stunned() -> bool:
	return state == State.STUN


func _update_health_bar() -> void:
	if _health_fill == null:
		return
	var ratio := clampf(health / max_health, 0.0, 1.0)
	_health_fill.scale.x = maxf(_bar_width * ratio, 0.01)


func _flash() -> void:
	_flash_token += 1
	var token := _flash_token
	_body_mat.albedo_color = Color.WHITE
	await get_tree().create_timer(0.08, true, false, true).timeout
	if token == _flash_token and not _dead:
		_apply_body_color()


func _apply_body_color() -> void:
	if _body_mat == null:
		return
	var color := body_color
	if state == State.STUN:
		color = color.lerp(Color(0.45, 0.8, 1.0), 0.5)
	_body_mat.albedo_color = color


func _set_telegraph(on: bool) -> void:
	if _body_mat == null or _weapon_mat == null:
		return
	_body_mat.emission_enabled = on
	_body_mat.emission = Color(1.0, 0.72, 0.15)
	_body_mat.emission_energy_multiplier = 1.4 if on else 0.0
	_weapon_mat.emission_enabled = on
	_weapon_mat.emission = Color(1.0, 0.72, 0.15)
	_weapon_mat.emission_energy_multiplier = 1.4 if on else 0.0


func _raise_weapon() -> void:
	_reset_weapon()
	_weapon_tween = create_tween()
	_weapon_tween.tween_property(weapon_pivot, "rotation", Vector3(-1.9, 0.0, -0.55), windup_time)


func _swing_weapon() -> void:
	_reset_weapon()
	_weapon_tween = create_tween()
	_weapon_tween.tween_property(weapon_pivot, "rotation", Vector3(0.9, 0.0, -0.55), 0.11)
	_weapon_tween.tween_property(weapon_pivot, "rotation", WEAPON_REST, 0.35)


func _reset_weapon() -> void:
	if _weapon_tween != null and _weapon_tween.is_valid():
		_weapon_tween.kill()
	weapon_pivot.rotation = WEAPON_REST


func _die() -> void:
	if _dead:
		return
	_dead = true
	state = State.DEAD
	health = 0.0
	collision_layer = 0
	collision_mask = 0
	hit_zone.hide_zone()
	_set_telegraph(false)
	_reset_weapon()
	if _health_bar != null:
		_health_bar.visible = false
	if _health_fill != null:
		_health_fill.visible = false
	if _weak_label != null:
		_weak_label.visible = false
	died.emit()

	var tween := create_tween()
	tween.tween_property(visual, "scale", Vector3(0.02, 0.02, 0.02), 0.25)
	tween.parallel().tween_property(visual, "rotation:z", 0.7, 0.25)
	await tween.finished
	queue_free()
