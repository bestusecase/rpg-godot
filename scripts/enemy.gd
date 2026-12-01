class_name EnemyCharacter
extends CharacterBody3D

## Shared enemy body for the combat prototype. Stats, awareness timings,
## behaviour selection, ranged-attack numbers, and archetype presentation come
## from the validated EnemyTunables resource resolved by the simulation
## (grunt, brute, dagger, archer, or summoner).

signal died
signal aggro_changed(active: bool)
signal summoned_minion(minion: Node3D)
## One authoritative damage application. The dedicated server relays this as a
## reliable combat event; local play ignores it. `attacker` may be null for
## environmental damage.
signal damaged(amount: float, attacker: Node, kind: String)

## CHASE is kept at index 0 so existing scene-level tests can select it
## directly. IDLE and RETURN are appended after the established states.
enum State { CHASE, WINDUP, ACTIVE, RECOVER, STUN, CARRIED, DEAD, IDLE, RETURN }

const WEAPON_REST := Vector3(0.35, 0.0, -0.45)
const ArrowProjectileScript = preload("res://scripts/arrow.gd")
const ARCHER_HOLD_MARGIN := 2.0
const SUMMON_CONTENT_ID := &"summoner_orb"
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

@export_group("Archetype")
## Stable behaviour name: melee, archer, or summoner.
@export_enum("melee", "archer", "summoner") var behavior: String = "melee"
## Archer/summoner hold distance.
@export var preferred_range: float = 10.0
@export var summon_interval: float = 5.0
@export var max_summons: int = 4
@export_enum("sword", "club", "dagger", "bow", "staff") var weapon_kind: String = "sword"
@export var wear_hat: bool = false
@export var is_brute: bool = false
@export var light_stun_immune: bool = false
@export var body_height: float = 1.5
@export var body_radius: float = 0.35
@export var body_color: Color = Color(0.62, 0.24, 0.19)
@export var weapon_length: float = 0.7
@export var carried_release_stun: float = 0.8

@export_group("Ranged")
@export var projectile_speed: float = 45.0
@export var orb_speed: float = 20.0
@export var orb_interval: float = 1.5
@export var orb_range: float = 18.0
@export var projectile_lifetime: float = 3.0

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
## The simulation owns spawn naming and the per-summoner cap. Summoned bodies
## point back at it so they use the exact placed-enemy spawn path.
var simulation: Node = null
## Living minions this body has summoned. Entries may become freed instances;
## the count filters on is_instance_valid.
var summoned_minions: Array[Node3D] = []
## Set on summoned bodies so a reset and the clear counter can tell them apart.
var summon_owner: Node3D = null
## Presentation/test observability for the ranged archetypes.
var projectiles_fired := 0
var last_projectile_content_id: StringName = &""
var last_projectile_speed := 0.0

var _dead := false
var _lost_sight_time := 0.0
var _provoked := false
## True once a player has damaged this enemy. The first attacker owns the
## target until it dies or detaches; ordinary sight only acquires while
## unclaimed.
var _claimed_target := false
var _summon_timer := 0.0
var _orb_timer := 0.0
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
	weapon_kind = tunables.weapon_kind
	wear_hat = tunables.wear_hat
	is_brute = tunables.is_brute
	light_stun_immune = tunables.light_stun_immune
	body_height = tunables.body_height
	body_radius = tunables.body_radius
	body_color = tunables.body_color
	weapon_length = tunables.weapon_length
	carried_release_stun = tunables.carried_release_stun
	projectile_speed = tunables.projectile_speed
	orb_speed = tunables.orb_speed
	orb_interval = tunables.orb_interval
	orb_range = tunables.orb_range
	projectile_lifetime = tunables.projectile_lifetime


func _ready() -> void:
	health = max_health
	attack_cd = randf_range(0.2, 0.7)
	target = get_tree().get_first_node_in_group("player")
	home_position = global_position
	_summon_timer = summon_interval
	_orb_timer = orb_interval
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

	var weapon_box := BoxMesh.new()
	weapon_box.size = Vector3(0.12, weapon_length, 0.12)
	weapon_mesh.mesh = weapon_box
	weapon_mesh.position = Vector3(0.0, weapon_length * 0.5, 0.0)

	_weapon_mat = StandardMaterial3D.new()
	_weapon_mat.albedo_color = Color(0.45, 0.46, 0.5)
	_weapon_mat.metallic = 0.7
	_weapon_mat.roughness = 0.35
	weapon_mesh.material_override = _weapon_mat

	_build_weapon_prop()
	if wear_hat:
		_build_hat()

	weapon_pivot.position = Vector3(body_radius * 0.95, body_height * 0.58, 0.0)
	weapon_pivot.rotation = WEAPON_REST


## Procedural silhouettes keep every archetype readable without authored art.
## The shared pivot and material also let the existing raise/swing tweens and
## windup glow work for bows, daggers, clubs, and staffs.
func _build_weapon_prop() -> void:
	match weapon_kind:
		"club":
			var handle := BoxMesh.new()
			handle.size = Vector3(0.11, weapon_length * 0.8, 0.11)
			weapon_mesh.mesh = handle
			weapon_mesh.position = Vector3(0.0, weapon_length * 0.4, 0.0)
			var head := BoxMesh.new()
			head.size = Vector3(0.36, 0.36, 0.36)
			_add_prop_mesh("ClubHead", head, Vector3(0.0, weapon_length * 0.84, 0.0), Vector3.ZERO)
		"dagger":
			var blade := BoxMesh.new()
			blade.size = Vector3(0.08, maxf(weapon_length, 0.32), 0.08)
			weapon_mesh.mesh = blade
			weapon_mesh.position = Vector3(0.0, blade.size.y * 0.5, 0.0)
			var guard := BoxMesh.new()
			guard.size = Vector3(0.24, 0.06, 0.08)
			_add_prop_mesh("DaggerGuard", guard, Vector3(0.0, 0.05, 0.0), Vector3.ZERO)
		"bow":
			var grip := BoxMesh.new()
			grip.size = Vector3(0.06, 0.3, 0.06)
			weapon_mesh.mesh = grip
			weapon_mesh.position = Vector3(0.0, 0.15, 0.0)
			var upper := BoxMesh.new()
			upper.size = Vector3(0.06, 0.72, 0.06)
			_add_prop_mesh(
				"BowUpper",
				upper,
				Vector3(0.0, 0.62, 0.0),
				Vector3(0.0, 0.0, -0.34)
			)
			var lower := BoxMesh.new()
			lower.size = Vector3(0.06, 0.72, 0.06)
			_add_prop_mesh(
				"BowLower",
				lower,
				Vector3(0.0, -0.32, 0.0),
				Vector3(0.0, 0.0, 0.34)
			)
		"staff":
			var shaft := BoxMesh.new()
			shaft.size = Vector3(0.08, weapon_length, 0.08)
			weapon_mesh.mesh = shaft
			weapon_mesh.position = Vector3(0.0, weapon_length * 0.5, 0.0)
			var orb_mesh := SphereMesh.new()
			orb_mesh.radius = 0.16
			orb_mesh.height = 0.32
			var orb_mat := StandardMaterial3D.new()
			orb_mat.albedo_color = Color(0.68, 0.42, 1.0)
			orb_mat.emission_enabled = true
			orb_mat.emission = Color(0.58, 0.24, 1.0)
			orb_mat.emission_energy_multiplier = 1.6
			var orb := MeshInstance3D.new()
			orb.name = "StaffOrb"
			orb.mesh = orb_mesh
			orb.material_override = orb_mat
			orb.position = Vector3(0.0, weapon_length + 0.08, 0.0)
			weapon_pivot.add_child(orb)
		_:
			pass


func _add_prop_mesh(
	node_name: String, mesh: Mesh, pos: Vector3, rot: Vector3
) -> MeshInstance3D:
	var instance := MeshInstance3D.new()
	instance.name = node_name
	instance.mesh = mesh
	instance.position = pos
	instance.rotation = rot
	instance.material_override = _weapon_mat
	weapon_pivot.add_child(instance)
	return instance


func _build_hat() -> void:
	var hat := MeshInstance3D.new()
	hat.name = "Hat"
	var cone := CylinderMesh.new()
	cone.top_radius = 0.02
	cone.bottom_radius = body_radius * 1.25
	cone.height = 0.55
	hat.mesh = cone
	var hat_mat := StandardMaterial3D.new()
	hat_mat.albedo_color = body_color.darkened(0.22)
	hat_mat.roughness = 0.75
	hat.material_override = hat_mat
	hat.position = Vector3(0.0, body_height + 0.18, 0.0)
	visual.add_child(hat)

	var brim := MeshInstance3D.new()
	brim.name = "HatBrim"
	var brim_mesh := CylinderMesh.new()
	brim_mesh.top_radius = body_radius * 1.45
	brim_mesh.bottom_radius = body_radius * 1.45
	brim_mesh.height = 0.05
	brim.mesh = brim_mesh
	brim.material_override = hat_mat
	brim.position = Vector3(0.0, body_height - 0.08, 0.0)
	visual.add_child(brim)


func _setup_health_bar() -> void:
	var texture := _white_texture()
	_bar_width = 140.0 if is_brute else 90.0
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
		target = _first_targetable_player()

	attack_cd = maxf(attack_cd - delta, 0.0)

	if is_on_floor():
		velocity.y = -0.5
	else:
		velocity.y = maxf(velocity.y - gravity * delta, -40.0)

	_update_awareness(delta)

	if behavior == "summoner" and is_aggroed() and state != State.STUN:
		_summon_timer -= delta
		_orb_timer -= delta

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
		var replacement := _acquire_visible_target(INF)
		if replacement != null:
			_set_target(replacement)
			_lost_sight_time = 0.0
			if state == State.IDLE or state == State.RETURN:
				_begin_chase()
		elif state != State.IDLE and state != State.RETURN:
			_begin_return()
		return

	var visible := _has_line_of_sight()

	if state == State.IDLE or state == State.RETURN:
		if state == State.RETURN and global_position.distance_to(home_position) <= return_tolerance:
			_enter_idle()
			return
		# Unclaimed acquisition is deterministic: the first targetable player
		# in slot order that is both inside aggro range and visible.
		var acquired := _acquire_visible_target()
		if acquired != null:
			_set_target(acquired)
			_begin_chase()
		return

	# There is no hard post leash: an engaged enemy keeps chasing while it can
	# see the player, no matter how far it has been pulled from its post. A
	# brief sight break is held. Only after more than give_up_time seconds does
	# it look for another visible player and otherwise return to its post.
	if visible:
		_lost_sight_time = 0.0
		return

	_lost_sight_time += delta
	if _lost_sight_time < give_up_time:
		return
	# Any visible player can take over after the grace, not only one already
	# inside the original aggro radius.
	var retarget := _acquire_visible_target(INF)
	if retarget != null:
		_set_target(retarget)
		_lost_sight_time = 0.0
		_begin_chase()
		return
	_begin_return()


## Locks this enemy onto the first player that damages it. A later attacker
## cannot steal a live claim; it only takes over when the current target has
## died or left the world.
func claim_target(attacker: Node) -> bool:
	if _dead or not _is_targetable_player(attacker):
		return false
	if _claimed_target and _target_is_alive() and target != attacker:
		return false
	target = attacker
	_claimed_target = true
	return true


func is_claimed() -> bool:
	return _claimed_target


## The player this enemy is currently tracking, for tests and diagnostics.
func get_target() -> Node3D:
	return target


## Deterministic acquisition order for co-op: stable player slot, then instance
## id as a final tie-break for bodies outside the normal slot layout.
func _targetable_players() -> Array:
	var candidates: Array = []
	for node in get_tree().get_nodes_in_group("player"):
		if _is_targetable_player(node):
			candidates.append(node)
	candidates.sort_custom(func(a: Node, b: Node) -> bool:
		var a_slot := int(a.get("player_slot"))
		var b_slot := int(b.get("player_slot"))
		if a_slot != b_slot:
			return a_slot < b_slot
		return a.get_instance_id() < b.get_instance_id()
	)
	return candidates


func _first_targetable_player() -> Node3D:
	var candidates := _targetable_players()
	return candidates[0] if not candidates.is_empty() else null


func _is_targetable_player(node: Variant) -> bool:
	if not (node is Node) or not is_instance_valid(node):
		return false
	if not (node as Node).is_inside_tree():
		return false
	if node.has_method("is_targetable"):
		return bool(node.is_targetable())
	if node.has_method("is_alive"):
		return bool(node.is_alive())
	return true


## First targetable player inside `max_distance` with a clear eye-to-chest ray.
func _acquire_visible_target(max_distance: float = -1.0) -> Node3D:
	var limit := aggro_radius if max_distance < 0.0 else max_distance
	for candidate in _targetable_players():
		if global_position.distance_to(candidate.global_position) > limit:
			continue
		if _has_line_of_sight_to(candidate):
			return candidate
	return null


func _set_target(new_target: Node3D) -> void:
	if new_target == null:
		return
	target = new_target


func _begin_chase() -> void:
	if state == State.CHASE:
		return
	state = State.CHASE
	attack_cd = maxf(attack_cd, 0.2)
	_lost_sight_time = 0.0
	aggro_changed.emit(true)


## Any hit makes the damaged enemy retaliate, even from beyond its normal
## aggro radius. Only the enemy that took the hit is provoked. The first
## attacker claims the target; later attackers cannot steal it while it lives.
func _provoke(attacker: Node = null) -> void:
	if _dead:
		return
	var claimant := attacker
	if not _is_targetable_player(claimant):
		claimant = _first_targetable_player()
	if claimant != null:
		var keep_claim := _claimed_target and _target_is_alive()
		if not keep_claim:
			target = claimant
		_claimed_target = true
	_provoked = true
	_lost_sight_time = 0.0
	if state == State.IDLE or state == State.RETURN:
		_begin_chase()


func _begin_return() -> void:
	if state == State.RETURN or state == State.DEAD:
		return
	state = State.RETURN
	state_timer = 0.0
	_lost_sight_time = 0.0
	_provoked = false
	_claimed_target = false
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
	_provoked = false
	_claimed_target = false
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
		velocity.x = move_toward(velocity.x, 0.0, 20.0 * delta)
		velocity.z = move_toward(velocity.z, 0.0, 20.0 * delta)
		return

	match behavior:
		"archer":
			_tick_archer_chase(delta)
		"summoner":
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
		velocity.x = move_toward(velocity.x, 0.0, 20.0 * delta)
		velocity.z = move_toward(velocity.z, 0.0, 20.0 * delta)


## The archer holds the 8-12 m band: retreats inside 8 m, closes beyond its
## 14 m range, and strafes between the two. It only looses with line of sight.
func _tick_archer_chase(delta: float) -> void:
	var flat_distance := _flat_distance_to_target()
	var vertical_gap := absf(target.global_position.y - global_position.y)
	var move_dir := _path_dir_to(target.global_position)
	var visible := _has_line_of_sight()
	var hold_inner := maxf(preferred_range - ARCHER_HOLD_MARGIN, 0.5)
	var hold_outer := attack_range
	_face_dir(move_dir)

	if visible and attack_cd <= 0.0 \
		and flat_distance >= hold_inner \
		and flat_distance <= hold_outer and vertical_gap <= vertical_hit_band:
		_start_windup()
		return

	var desired := Vector3.ZERO
	if not visible:
		# Move toward the last sightline to reacquire the player.
		desired = move_dir * move_speed
	elif flat_distance < hold_inner:
		desired = -move_dir * move_speed
	elif flat_distance > hold_outer:
		desired = move_dir * move_speed
	else:
		desired = _lateral(move_dir) * move_speed * 0.55

	desired += _separation() * 2.0
	desired.y = 0.0
	desired = desired.limit_length(move_speed)
	velocity.x = move_toward(velocity.x, desired.x, 18.0 * delta)
	velocity.z = move_toward(velocity.z, desired.z, 18.0 * delta)


## The summoner never melees. It flees, summons on its interval while engaged,
## and lobs a slow orb whenever it is waiting out the cooldown or at the cap.
func _tick_summoner_chase(delta: float) -> void:
	var flat_distance := _flat_distance_to_target()
	var vertical_gap := absf(target.global_position.y - global_position.y)
	var move_dir := _path_dir_to(target.global_position)
	var visible := _has_line_of_sight()
	_face_dir(move_dir)

	if _summon_timer <= 0.0:
		_summon_timer = summon_interval
		if _can_summon():
			_perform_summon()
			return

	if visible and attack_cd <= 0.0 and _orb_timer <= 0.0 \
		and flat_distance <= orb_range and vertical_gap <= vertical_hit_band:
		_orb_timer = orb_interval
		_start_windup()
		return

	var desired := Vector3.ZERO
	if not visible:
		desired = move_dir * move_speed
	elif flat_distance < preferred_range:
		desired = -move_dir * move_speed
	else:
		desired = _lateral(move_dir) * move_speed * 0.35

	desired += _separation() * 2.0
	desired.y = 0.0
	desired = desired.limit_length(move_speed)
	velocity.x = move_toward(velocity.x, desired.x, 18.0 * delta)
	velocity.z = move_toward(velocity.z, desired.z, 18.0 * delta)


func _lateral(dir: Vector3) -> Vector3:
	var flat := Vector3(dir.x, 0.0, dir.z)
	if flat.length_squared() < 0.0001:
		return Vector3.RIGHT
	return Vector3(-flat.z, 0.0, flat.x).normalized()


func _tick_windup(delta: float) -> void:
	if behavior == "archer" and _target_is_alive():
		# The archer side-steps while drawing but never advances or retreats.
		var dir := _flat_dir_to_target()
		_face_dir(dir)
		var lateral := _lateral(dir) * move_speed * 0.35
		velocity.x = move_toward(velocity.x, lateral.x, 12.0 * delta)
		velocity.z = move_toward(velocity.z, lateral.z, 12.0 * delta)
	elif behavior == "summoner" and _target_is_alive():
		_face_dir(_flat_dir_to_target())
		velocity.x = 0.0
		velocity.z = 0.0
	else:
		velocity.x = 0.0
		velocity.z = 0.0
		if _target_is_alive():
			_face_dir(_flat_dir_to_target())
	state_timer -= delta
	if state_timer <= 0.0:
		state = State.ACTIVE
		state_timer = active_time
		_sync_hit_zone()
		_strike()
		_swing_weapon()
		_set_telegraph(false)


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
	match behavior:
		"archer":
			_fire_arrow()
		"summoner":
			_fire_orb()
		_:
			_strike_melee()


func _strike_melee() -> void:
	var report := hit_zone.query_enemy_swing(_facing_dir(), [target])
	if report.is_empty():
		return
	if not _has_line_of_sight():
		return
	target.take_damage(damage, global_position)


## Fires at the player's chest at release with no predictive lead. The arrow
## targets only the player group, so it can never damage another enemy.
func _fire_arrow() -> void:
	var from := global_position + Vector3.UP * (body_height * 0.7)
	_fire_projectile(from, projectile_speed, ARCHER_ARROW_CONTENT_ID, "enemy_arrow", false)


## A slow straight-line orb. It reuses the arrow's swept-path query under the
## existing arrow actor kind, so it cannot tunnel through the player.
func _fire_orb() -> void:
	var from := global_position + Vector3.UP * (body_height * 0.75)
	_fire_projectile(from, orb_speed, SUMMON_CONTENT_ID, "orb", true)


func _fire_projectile(
	from: Vector3, speed: float, content_id: StringName, kind: String, is_orb: bool
) -> void:
	var to: Vector3 = target.get_aim_point() \
		if target.has_method("get_aim_point") \
		else target.global_position + Vector3.UP * 1.0
	var direction := to - from
	if direction.length_squared() < 0.0001:
		direction = _facing_dir()
	var shot = ArrowProjectileScript.new()
	shot.content_id = content_id
	shot.target_group = &"player"
	shot.direction = direction.normalized()
	shot.speed = speed
	shot.damage = damage
	shot.stun_time = 0.0
	shot.knockback_speed = 0.0
	shot.hit_kind = kind
	shot.pierce = false
	shot.attacker = self
	shot.orb = is_orb
	shot.lifetime = projectile_lifetime
	get_parent().add_child(shot)
	shot.global_position = from
	projectiles_fired += 1
	last_projectile_content_id = content_id
	last_projectile_speed = speed


func _can_summon() -> bool:
	return _living_minion_count() < max_summons


func _living_minion_count() -> int:
	var count := 0
	for minion in summoned_minions:
		if is_instance_valid(minion) and minion.is_alive():
			count += 1
	return count


func register_minion(minion: Node3D) -> void:
	if minion == null:
		return
	var living: Array[Node3D] = []
	for entry in summoned_minions:
		if is_instance_valid(entry):
			living.append(entry)
	living.append(minion)
	summoned_minions = living


func _perform_summon() -> void:
	if simulation == null or not simulation.has_method("request_summon"):
		return
	var minion: Node3D = simulation.request_summon(self)
	if minion == null:
		return
	register_minion(minion)
	summoned_minion.emit(minion)
	_play_summon_flash()


## A distinct violet pulse and staff raise make the summon readable in a crowd.
func _play_summon_flash() -> void:
	if _body_mat == null or _weapon_mat == null:
		return
	_body_mat.emission_enabled = true
	_body_mat.emission = Color(0.6, 0.25, 1.0)
	_body_mat.emission_energy_multiplier = 2.2
	_weapon_mat.emission_enabled = true
	_weapon_mat.emission = Color(0.6, 0.25, 1.0)
	_weapon_mat.emission_energy_multiplier = 2.2
	_reset_weapon()
	_weapon_tween = create_tween()
	_weapon_tween.tween_property(weapon_pivot, "rotation", Vector3(-1.4, 0.0, 0.0), 0.16)
	await get_tree().create_timer(0.28, true, false, true).timeout
	if not is_inside_tree() or _dead:
		return
	_set_telegraph(false)
	_apply_body_color()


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
	if not target.is_inside_tree():
		return false
	if target.has_method("is_targetable"):
		return bool(target.is_targetable())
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
	if _dead or state != State.ACTIVE or behavior != "melee":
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
	return _has_line_of_sight_to(target)


func _has_line_of_sight_to(candidate: Node3D) -> bool:
	if candidate == null or not is_instance_valid(candidate):
		return false
	var from := global_position + Vector3.UP * (body_height * 0.85)
	var to: Vector3 = candidate.get_aim_point() \
		if candidate.has_method("get_aim_point") \
		else candidate.global_position + Vector3.UP * 1.0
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


func get_behavior() -> String:
	return behavior


## Read-only enemy view for tests, diagnostics, and a future debug overlay.
func get_enemy_snapshot() -> EnemySnapshot:
	var snap := EnemySnapshot.new()
	snap.state = state
	snap.state_timer = state_timer
	snap.attack_cd = attack_cd
	snap.health = health
	snap.max_health = max_health
	snap.dead = _dead
	snap.aggroed = is_aggroed()
	snap.behavior = behavior
	snap.target_id = target.get_instance_id() if target != null and is_instance_valid(target) else 0
	snap.provoked = _provoked
	snap.claimed = _claimed_target
	snap.lost_sight_time = _lost_sight_time
	snap.has_line_of_sight = has_line_of_sight()
	snap.post_position = home_position
	snap.weakness_time = weakness_time
	snap.weakness_visible = _weak_label != null and _weak_label.visible
	snap.weakness_label = _weak_label.text if _weak_label != null else ""
	snap.carried = state == State.CARRIED
	return snap.copy()


## Clears awareness bookkeeping without touching the action state. Used by
## scenario staging so a test does not hand-assemble private fields.
func reset_awareness() -> void:
	_provoked = false
	_lost_sight_time = 0.0


## Clears weakness and hides its label in one scenario step.
func clear_weakness() -> void:
	weakness_time = 0.0
	if _weak_label != null:
		_weak_label.visible = false


## Public line-of-sight query used by tests and diagnostics.
func has_line_of_sight() -> bool:
	return _has_line_of_sight()



func is_summoner() -> bool:
	return behavior == "summoner"


## Forces an aggroed state at spawn. Summoned minions use this so they attack
## immediately instead of waiting to notice the player.
func aggro_now() -> void:
	target = _first_targetable_player()
	if target == null:
		return
	_claimed_target = false
	_provoked = true
	_lost_sight_time = 0.0
	_summon_timer = summon_interval
	_orb_timer = orb_interval
	_begin_chase()


func _face_dir(dir: Vector3) -> void:
	if dir.length_squared() < 0.0001:
		return
	var target_yaw := atan2(-dir.x, -dir.z)
	visual.rotation.y = lerp_angle(visual.rotation.y, target_yaw, 0.2)


func apply_hit(
	amount: float,
	stun_time: float,
	knockback_velocity: Vector3,
	kind: String,
	attacker: Node = null
) -> void:
	if _dead or state == State.CARRIED:
		return

	var before := health
	if weakness_time > 0.0:
		amount *= 2.0
	health = maxf(health - amount, 0.0)
	var applied := before - health
	_update_health_bar()
	_flash()
	if applied > 0.0:
		damaged.emit(applied, attacker, kind)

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

	_provoke(attacker)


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


## Restores authoritative health from a persisted town timeline. Used only for a
## surviving placed enemy across a server restart; it never applies damage,
## stun, knockback, death, aggro, or hit feedback.
func restore_health(value: float) -> void:
	if _dead or max_health <= 0.0:
		return
	health = clampf(value, 0.001, max_health)
	_update_health_bar()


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
