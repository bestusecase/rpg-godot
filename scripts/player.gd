class_name PlayerCharacter
extends CharacterBody3D

## Over-the-shoulder classless prototype. The equipped weapon decides the
## move set:
## LMB: three-hit combo (greatsword arc or bow arrows)
## Shift: dodge with i-frames; hold through it to sprint
## 1-5: data-driven weapon skills from the equipped weapon
## `: swap between the greatsword and the bow

signal health_changed(current: float, maximum: float)
signal skill_state_changed(ratios: Array[float], remaining: Array[float])
signal skill_set_changed(new_set: WeaponSkillSet)
signal dodge_state_changed(charges: int, maximum: int, recharge_ratio: float)
signal storm_target_changed(valid: bool)
signal hit_landed(kind: String)
## Server-side swing confirmation. The dedicated server turns this into the
## reliable `combat_event` swing message; local play ignores it.
signal attack_started(attack_index: int, kind: String)
## Server-side skill start. Skills run through the same authoritative body.
signal skill_started(skill_id: String, behavior: int)
## Server-side projectile launch. The dedicated server assigns the arrow a
## stable actor identity and a reliable spawn event; local play ignores it.
signal projectile_spawned(projectile: Node)
signal hurt
signal died

enum State { NORMAL, DODGE, SKILL, DEAD }
enum AttackPhase { WINDUP, ACTIVE, RECOVERY }
enum SkillPhase { WINDUP, CHARGE, ACTIVE, RECOVERY, HOP_UP, DROP, DIVE, IMPACT, LAUNCH, BURST }

const ENEMY_LAYER := 4
const WORLD_LAYER := 1
const CARRY_GEOMETRY_LIFT := 0.02
## How far a carried enemy may be lifted onto geometry under the carry spot.
## Covers every stair ramp slope; taller walls, pillars, and cliff faces hold
## the enemy back instead of popping it on top of them.
const CARRY_RAISE_LIMIT := 1.25
const SWORD_REST := Vector3(-0.1, 0.0, -0.12)
const BOW_REST := Vector3(0.0, 0.0, 0.0)
const CHEST_HEIGHT := 1.0
const ARROW_START_HEIGHT := 1.1
const ARROW_AIM_DISTANCE := 300.0
const STORM_MARKER_RAY_STEPS := 12
## A wall jump starts from a wall slide, not from brushing a wall while still
## rising. This keeps the normal double jump usable next to tier walls.
const WALL_JUMP_MIN_FALL_SPEED := 2.0
## A no-input air dodge keeps its horizontal momentum above this speed; a
## near-vertical jump falls back to the ground dodge's backstep instead.
const AIR_DODGE_MOMENTUM_MIN_SPEED := 1.0

## Standard starting loadout, resolved through the validated ContentRegistry by
## LevelSimulation before each player's _ready. The order also defines the swap
## order, so it matches the original greatsword-then-bow prototype.
const DEFAULT_WEAPON_IDS: Array[StringName] = [&"greatsword", &"bow"]
const DEFAULT_ACTIVE_WEAPON_ID := &"greatsword"

## Compatibility fallback for standalone bodies that are not spawned through
## LevelSimulation (editor preview, isolated fixtures). The gameplay path
## applies validated registry weapons through apply_content_loadout. Issue #104
## retires these preloads.
const LEGACY_GREATSWORD_WEAPON = preload("res://resources/weapons/greatsword.tres")
const LEGACY_BOW_WEAPON = preload("res://resources/weapons/bow.tres")
const ArrowProjectileScript = preload("res://scripts/arrow.gd")
const ArrowStormScript = preload("res://scripts/arrow_storm.gd")

@export_group("Health")
@export var max_health: float = 100.0

@export_group("Regen")
## Seconds without dealing or taking damage before health regenerates.
@export var regen_delay: float = 10.0
## Health restored per second once regeneration begins.
@export var regen_per_second: float = 10.0

@export_group("Weapons")
## Ordered weapon loadout. The active weapon supplies the combo profile, the
## five weapon skills, the air-attack mode, and the placeholder visual.
@export var weapons: Array[WeaponDef] = []
@export var active_weapon_index: int = 0

## Stable IDs recorded for the equipped weapons, in swap order. The simulation
## fills these from the validated registry before _ready; standalone bodies fall
## back to the legacy resources until #104 removes that path.
var weapon_ids: Array[StringName] = []

## Retained for compatibility with existing tools and tests. Basic attacks
## never stun; the equipped weapon's profile is the actual source of truth.
var light_stun := 0.0
var finisher_stun := 0.0

@export_group("Movement")
@export var walk_speed: float = 5.5
@export var sprint_speed: float = 12.0
@export var acceleration: float = 35.0
@export var air_control: float = 0.4
@export var air_drag: float = 2.0
@export var gravity: float = 22.0
@export var mouse_sensitivity: float = 0.0028
@export var min_pitch_deg: float = -70.0
@export var max_pitch_deg: float = 75.0
@export var turn_speed: float = 16.0

@export_group("Jump")
## Apex of the first jump from the ground.
@export var jump_height: float = 1.6
## Extra apex added by the single midair jump.
@export var air_jump_height: float = 1.25
@export var coyote_time: float = 0.1
@export var jump_buffer_time: float = 0.1
@export_group("Wall Jump")
## Apex of a wall jump. A wall jump never refreshes the midair jump.
@export var wall_jump_height: float = 1.5
## Horizontal speed away from the wall when a wall jump starts.
@export var wall_jump_push: float = 5.0
## Minimum time between wall jumps, so one press cannot chain twice.
@export var wall_jump_cooldown_time: float = 0.12

@export_group("Camera")
## The yaw/pitch pivot sits on the character so it never drifts across the
## screen while turning. The shoulder offset is applied to the arm instead.
@export var camera_height: float = 1.65
@export var shoulder_offset: float = 0.75
## Field of view while the right mouse button is held.
@export var zoom_fov: float = 50.0
## Camera FOV change speed in degrees per second.
@export var zoom_speed: float = 120.0

@export_group("Dodge")
@export var dodge_distance: float = 4.0
@export var dodge_duration: float = 0.25
@export var dodge_iframes: float = 0.35
@export var dodge_cooldown_time: float = 0.5
## Number of stored dodges. One shared timer refills them one after another.
@export var dodge_max_charges: int = 2
## Seconds to refill one dodge charge.
@export var dodge_charge_time: float = 4.0
## Seconds spent easing the dodge's exit speed down into sprint speed when
## Shift is held. Zero keeps the instantaneous handoff.
@export var dodge_sprint_blend_time: float = 0.15

@export_group("Combo")
## How far from the centre reticle an enemy can be and still count as aimed at.
@export var aim_assist_radius: float = 0.9
@export var combo_window: float = 0.6
@export var input_buffer_time: float = 0.3
## Player melee attacks only reach targets within this vertical gap.
@export var vertical_hit_band: float = 1.2

## When false the body is a simulation-owned actor (a future server slot) and
## must not capture the mouse or consume local input.
var local_control := true
## False for a body that must never be selected by enemy targeting: an offline
## placeholder or a session that is already detaching. Authority still owns the
## body's movement and health.
var targetable := true
## True for a detached/reserved body that must not take damage even if a stale
## reference or a same-frame hit reaches it before it leaves the tree.
var invulnerable := false

## Replicated control intent for a server-owned slot. When attached, movement,
## look, jump, dodge, sprint, attack, and skill actions come from the sequenced
## command stream instead of this machine's input devices.
var input_state: PlayerInputState = null

## Operator-supplied display name replicated for teammate HUD presence. It is
## never a node name and never used as identity.
var display_name := ""

## Stable slot id assigned by the simulation; -1 for a standalone body.
var player_slot := -1

## Stable ID of the validated PlayerTunables resource applied at spawn.
var tunables_id: StringName = &""

## Last damage source category, read by the authoritative server when this body
## dies. `combat` covers every ordinary hit; the level marks an environmental
## kill such as the harbour kill plane as `harbour`. It is presentation and
## diagnostics only and never trusted from a client.
var death_cause := "combat"

## Compatibility accessor for the existing HUD/arena contract. Assigning a set
## overrides the active weapon for this player without mutating the shared
## WeaponDef resource.
var skill_set: WeaponSkillSet:
	get:
		if _active_weapon != null:
			if _skill_set_overrides.has(active_weapon_index):
				return _skill_set_overrides[active_weapon_index]
			return _active_weapon.skills
		return _standalone_skill_set
	set(value):
		if _active_weapon != null:
			_skill_set_overrides[active_weapon_index] = value
		else:
			_standalone_skill_set = value
		if is_node_ready():
			_init_skill_cooldowns()
			_emit_skill_state()
			skill_set_changed.emit(skill_set)

@onready var hit_zone: HitZone = $HitZone
@onready var visual: Node3D = $Visual
@onready var body_mesh: MeshInstance3D = $Visual/Body
@onready var facing_mesh: MeshInstance3D = $Visual/Facing
@onready var sword_pivot: Node3D = $Visual/SwordPivot
@onready var sword_mesh: MeshInstance3D = $Visual/SwordPivot/Sword
@onready var camera_yaw: Node3D = $CameraYaw
@onready var camera_pitch: Node3D = $CameraYaw/CameraPitch
@onready var spring_arm: SpringArm3D = $CameraYaw/CameraPitch/SpringArm3D
@onready var camera: Camera3D = $CameraYaw/CameraPitch/SpringArm3D/Camera3D

var health: float
var state := State.NORMAL
## Time since the last hit dealt or received. Health regenerates once this
## exceeds regen_delay.
var _combat_timer := 0.0

var _pitch := 0.0
## Starting FOV captured from the scene; zoom returns here when RMB is released.
var _base_fov := 75.0
var _dodge_dir := Vector3.ZERO
var _dodge_timer := 0.0
## Seconds left in the post-dodge speed blend into sprint.
var _dodge_sprint_blend := 0.0
var _dodge_cooldown := 0.0
var _dodge_charges := 0
var _dodge_recharge_timer := 0.0
var _invuln_timer := 0.0

var _attack_active := false
var _attack_index := 0
var _attack_phase := AttackPhase.WINDUP
var _attack_timer := 0.0
## Locked at the active frame so the drawn volume and the hit query share one
## direction even if the camera keeps turning.
var _attack_dir := Vector3.FORWARD
var _attack_buffer := 0.0
var _combo_grace := 0.0

var _air_jumps_left := 1
var _coyote_timer := 0.0
var _jump_buffer := 0.0
var _jump_launch_pending := false
var _wall_jump_cooldown := 0.0

var _air_slash_available := true
var _air_slash_active := false
var _air_slash_phase := AttackPhase.WINDUP
var _air_slash_timer := 0.0
var _air_slash_dir := Vector3.FORWARD

var _skill_cooldowns: Array = []
var _weapon_cooldowns: Array = []
var _active_weapon: WeaponDef
var _standalone_skill_set: WeaponSkillSet
var _skill_set_overrides := {}
var _active_skill_slot := -1
var _active_skill: SkillDef
var _skill_phase := SkillPhase.WINDUP
var _skill_timer := 0.0
var _skill_dir := Vector3.FORWARD
var _dash_distance_left := 0.0
var _skill_target: Node3D
var _skill_hit_ids := {}
var _skill_carried: Array = []
var _skill_shots_fired := 0
var _skill_shot_timer := 0.0
var _launch_dir := Vector3.ZERO

var _storm_aiming := false
var _storm_target_valid := false
var _storm_target := Vector3.ZERO
var _storm_skill_slot := -1
var _storm_skill: SkillDef
var _storm_marker: Node3D

var _combo_landing_reset := false
var _was_airborne := false

var _bow_pivot: Node3D
var _swing_tween: Tween
var _body_mat: StandardMaterial3D
var _base_body_color := Color(0.30, 0.45, 0.72)
var _flash_timer := 0.0
var _shake_time := 0.0
var _shake_duration := 0.18
var _shake_amplitude := 0.0


## Copies a validated content definition onto the body. The simulation calls
## this before add_child, so _ready observes the final values and health ratio.
func apply_tunables(tunables: PlayerTunables) -> void:
	if tunables == null:
		return
	tunables_id = tunables.id
	max_health = tunables.max_health
	regen_delay = tunables.regen_delay
	regen_per_second = tunables.regen_per_second
	walk_speed = tunables.walk_speed
	sprint_speed = tunables.sprint_speed
	acceleration = tunables.acceleration
	air_control = tunables.air_control
	air_drag = tunables.air_drag
	gravity = tunables.gravity
	mouse_sensitivity = tunables.mouse_sensitivity
	min_pitch_deg = tunables.min_pitch_deg
	max_pitch_deg = tunables.max_pitch_deg
	turn_speed = tunables.turn_speed
	jump_height = tunables.jump_height
	air_jump_height = tunables.air_jump_height
	coyote_time = tunables.coyote_time
	jump_buffer_time = tunables.jump_buffer_time
	wall_jump_height = tunables.wall_jump_height
	wall_jump_push = tunables.wall_jump_push
	wall_jump_cooldown_time = tunables.wall_jump_cooldown_time
	camera_height = tunables.camera_height
	shoulder_offset = tunables.shoulder_offset
	zoom_fov = tunables.zoom_fov
	zoom_speed = tunables.zoom_speed
	dodge_distance = tunables.dodge_distance
	dodge_duration = tunables.dodge_duration
	dodge_iframes = tunables.dodge_iframes
	dodge_cooldown_time = tunables.dodge_cooldown_time
	dodge_max_charges = tunables.dodge_max_charges
	dodge_charge_time = tunables.dodge_charge_time
	dodge_sprint_blend_time = tunables.dodge_sprint_blend_time
	aim_assist_radius = tunables.aim_assist_radius
	combo_window = tunables.combo_window
	input_buffer_time = tunables.input_buffer_time
	vertical_hit_band = tunables.vertical_hit_band


## Resolves the starting loadout through a validated ContentRegistry and applies
## it before the body enters the tree. LevelSimulation calls this for every
## player slot, so gameplay never relies on the legacy preloads below.
func apply_content_loadout(
	registry: ContentRegistry,
	requested_weapon_ids: Array = [],
	equipped_weapon_id: StringName = &""
) -> bool:
	if registry == null:
		push_error("PlayerCharacter: a content loadout needs a validated registry")
		return false

	var ids: Array = requested_weapon_ids
	if ids.is_empty():
		ids = DEFAULT_WEAPON_IDS
	var equipped := String(equipped_weapon_id)
	if equipped.is_empty():
		equipped = String(DEFAULT_ACTIVE_WEAPON_ID)

	var resolved := registry.resolve_weapon_loadout(ids, equipped)
	if not resolved.is_valid():
		push_error("PlayerCharacter: invalid content loadout:\n%s" % resolved.error_text())
		return false

	apply_weapons(resolved.weapons, resolved.active_index)
	return true


## Replaces the equipped weapons and the active selection. Applying before the
## body enters the tree lets _ready observe the final loadout; applying to a
## live body cancels transient combat state and rebuilds the hotbar and visuals.
func apply_weapons(new_weapons: Array[WeaponDef], equipped_index := 0) -> void:
	weapons = new_weapons.duplicate()
	active_weapon_index = clampi(equipped_index, 0, maxi(weapons.size() - 1, 0))
	# The new validated loadout owns every skill-set selection. Drop per-player
	# overrides so a stale test or presentation set cannot mask the saved weapon.
	_skill_set_overrides.clear()
	_standalone_skill_set = null
	_sync_weapon_ids()

	if not is_node_ready():
		return

	if state != State.DEAD:
		_cancel_storm_aim()
		_cancel_skill()
		_cancel_air_slash()
		_cancel_attack()
		state = State.NORMAL
	_setup_weapons()
	_init_skill_cooldowns()
	_update_weapon_visuals()
	_emit_skill_state()
	skill_set_changed.emit(skill_set)


func _ready() -> void:
	health = max_health
	_dodge_charges = dodge_max_charges
	_dodge_recharge_timer = 0.0
	_setup_weapons()
	_setup_visuals()
	_init_skill_cooldowns()
	_update_weapon_visuals()
	camera_yaw.position = Vector3(0.0, camera_height, 0.0)
	spring_arm.position = Vector3(shoulder_offset, 0.0, 0.0)
	camera_pitch.rotation.x = _pitch
	_base_fov = camera.fov
	camera.current = local_control
	if local_control and DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	health_changed.emit(health, max_health)
	_emit_skill_state()
	_emit_dodge_state()


func _setup_weapons() -> void:
	if weapons.is_empty():
		# Standalone bodies only. LevelSimulation always applies registry weapons
		# through apply_content_loadout before _ready. Issue #104 retires this.
		weapons = [LEGACY_GREATSWORD_WEAPON, LEGACY_BOW_WEAPON] as Array[WeaponDef]
	active_weapon_index = clampi(active_weapon_index, 0, maxi(weapons.size() - 1, 0))
	_active_weapon = weapons[active_weapon_index] if not weapons.is_empty() else null
	_sync_weapon_ids()
	if _standalone_skill_set != null:
		_skill_set_overrides[active_weapon_index] = _standalone_skill_set
		_standalone_skill_set = null

	_weapon_cooldowns.clear()
	for weapon in weapons:
		var count := weapon.skills.skills.size() if weapon != null and weapon.skills != null else 0
		var cooldowns: Array = []
		cooldowns.resize(count)
		cooldowns.fill(0.0)
		_weapon_cooldowns.append(cooldowns)
	_skill_cooldowns = _weapon_cooldowns[active_weapon_index] if not _weapon_cooldowns.is_empty() else []


func _sync_weapon_ids() -> void:
	weapon_ids.clear()
	for weapon in weapons:
		weapon_ids.append(weapon.id if weapon != null else &"")


func _init_skill_cooldowns() -> void:
	var count := skill_set.skills.size() if skill_set != null else 0
	var cooldowns: Array = []
	cooldowns.resize(count)
	cooldowns.fill(0.0)
	_skill_cooldowns = cooldowns
	if _weapon_cooldowns.size() == weapons.size() and active_weapon_index < _weapon_cooldowns.size():
		_weapon_cooldowns[active_weapon_index] = cooldowns


func _setup_visuals() -> void:
	_body_mat = StandardMaterial3D.new()
	_body_mat.albedo_color = _base_body_color
	_body_mat.metallic = 0.25
	_body_mat.roughness = 0.55
	body_mesh.material_override = _body_mat

	var facing_mat := StandardMaterial3D.new()
	facing_mat.albedo_color = Color(0.92, 0.75, 0.30)
	facing_mat.roughness = 0.4
	facing_mesh.material_override = facing_mat

	var sword_mat := StandardMaterial3D.new()
	sword_mat.albedo_color = Color(0.78, 0.82, 0.9)
	sword_mat.metallic = 0.85
	sword_mat.roughness = 0.25
	sword_mesh.material_override = sword_mat

	_build_bow_visual()


func _build_bow_visual() -> void:
	_bow_pivot = Node3D.new()
	_bow_pivot.name = "BowPivot"
	_bow_pivot.position = Vector3(-0.46, 1.02, 0.0)
	visual.add_child(_bow_pivot)

	var wood := StandardMaterial3D.new()
	wood.albedo_color = Color(0.38, 0.22, 0.12)
	wood.roughness = 0.65

	var upper := MeshInstance3D.new()
	var upper_mesh := BoxMesh.new()
	upper_mesh.size = Vector3(0.055, 0.72, 0.055)
	upper.mesh = upper_mesh
	upper.position = Vector3(0.0, 0.36, 0.0)
	upper.rotation.z = -0.26
	upper.material_override = wood
	_bow_pivot.add_child(upper)

	var lower := MeshInstance3D.new()
	var lower_mesh := BoxMesh.new()
	lower_mesh.size = Vector3(0.055, 0.72, 0.055)
	lower.mesh = lower_mesh
	lower.position = Vector3(0.0, -0.36, 0.0)
	lower.rotation.z = 0.26
	lower.material_override = wood
	_bow_pivot.add_child(lower)

	var grip := MeshInstance3D.new()
	var grip_mesh := BoxMesh.new()
	grip_mesh.size = Vector3(0.09, 0.24, 0.10)
	grip.mesh = grip_mesh
	var grip_mat := StandardMaterial3D.new()
	grip_mat.albedo_color = Color(0.20, 0.16, 0.14)
	grip_mat.roughness = 0.85
	grip.material_override = grip_mat
	_bow_pivot.add_child(grip)

	var string := MeshInstance3D.new()
	var string_mesh := BoxMesh.new()
	string_mesh.size = Vector3(0.012, 0.92, 0.012)
	string.mesh = string_mesh
	string.position = Vector3(0.0, 0.0, 0.12)
	var string_mat := StandardMaterial3D.new()
	string_mat.albedo_color = Color(0.88, 0.86, 0.78)
	string_mat.roughness = 0.5
	string.material_override = string_mat
	_bow_pivot.add_child(string)

	_bow_pivot.visible = false


func _update_weapon_visuals() -> void:
	var bow_equipped := _active_weapon != null \
		and _active_weapon.visual_style == WeaponDef.VisualStyle.BOW
	sword_pivot.visible = not bow_equipped
	if _bow_pivot != null:
		_bow_pivot.visible = bow_equipped
	_reset_weapon_visual()


func _reset_weapon_visual() -> void:
	if _swing_tween != null and _swing_tween.is_valid():
		_swing_tween.kill()
	sword_pivot.rotation = SWORD_REST
	if _bow_pivot != null:
		_bow_pivot.rotation = BOW_REST


func _try_swap_weapon() -> bool:
	if weapons.size() < 2 or state == State.DEAD or state == State.DODGE:
		return false

	if _storm_aiming:
		_cancel_storm_aim()

	if state == State.SKILL:
		if not _skill_cancelable():
			return false
		if _active_skill != null and _active_skill.behavior == SkillDef.Behavior.JUMP_SLAM \
			and _skill_phase != SkillPhase.RECOVERY:
			return false
		_cancel_skill()
		state = State.NORMAL
	elif _attack_active:
		if _attack_phase == AttackPhase.ACTIVE:
			return false
		_cancel_attack()
	elif _air_slash_active:
		if _air_slash_phase == AttackPhase.ACTIVE:
			return false
		_cancel_air_slash()

	_perform_swap()
	return true


func _perform_swap() -> void:
	_cancel_attack()
	_cancel_air_slash()
	_cancel_skill()
	state = State.NORMAL
	active_weapon_index = (active_weapon_index + 1) % weapons.size()
	_active_weapon = weapons[active_weapon_index]
	_skill_cooldowns = _weapon_cooldowns[active_weapon_index]
	_update_weapon_visuals()
	_emit_skill_state()
	skill_set_changed.emit(skill_set)


func _unhandled_input(event: InputEvent) -> void:
	if not local_control:
		return
	if event.is_action_pressed("ui_cancel") and state != State.DEAD:
		get_viewport().set_input_as_handled()
		if _storm_aiming:
			_cancel_storm_aim()
		if Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
			Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		else:
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
		return

	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED and state != State.DEAD:
		camera_yaw.rotate_y(-event.relative.x * mouse_sensitivity)
		_pitch = clampf(
			_pitch - event.relative.y * mouse_sensitivity,
			deg_to_rad(min_pitch_deg),
			deg_to_rad(max_pitch_deg)
		)
		camera_pitch.rotation.x = _pitch


func _process(delta: float) -> void:
	# Zoom is presentation-only, so it reads the local device directly and never
	# enters the replicated command stream. It is identical for every weapon.
	var zooming := local_control and state != State.DEAD \
		and Input.is_action_pressed("zoom")
	var target_fov := zoom_fov if zooming else _base_fov
	camera.fov = move_toward(camera.fov, target_fov, zoom_speed * delta)

	if _flash_timer > 0.0:
		_flash_timer -= delta
		if _flash_timer <= 0.0 and _body_mat != null:
			_body_mat.albedo_color = _base_body_color

	if _shake_time > 0.0:
		_shake_time = maxf(_shake_time - delta, 0.0)
		var falloff := _shake_time / maxf(_shake_duration, 0.001)
		var amount := _shake_amplitude * falloff
		camera.h_offset = randf_range(-amount, amount)
		camera.v_offset = randf_range(-amount, amount)
	else:
		camera.h_offset = 0.0
		camera.v_offset = 0.0


func _physics_process(delta: float) -> void:
	_sync_hit_zone()

	# The server applies the newest replicated command at 30 Hz while bodies
	# tick at 60 Hz. Latch button edges once per tick even while dead so a
	# press cannot carry over to a later life.
	if input_state != null and not local_control:
		input_state.begin_tick()
		if state == State.DEAD:
			return
		camera_yaw.rotation.y = input_state.look_yaw
		_pitch = clampf(
			input_state.look_pitch,
			deg_to_rad(min_pitch_deg),
			deg_to_rad(max_pitch_deg)
		)
		camera_pitch.rotation.x = _pitch

	if state == State.DEAD:
		return

	_dodge_cooldown = maxf(_dodge_cooldown - delta, 0.0)
	_dodge_sprint_blend = maxf(_dodge_sprint_blend - delta, 0.0)
	_tick_dodge_recharge(delta)
	_invuln_timer = maxf(_invuln_timer - delta, 0.0)
	_attack_buffer = maxf(_attack_buffer - delta, 0.0)
	var preserve_air_combo := not is_on_floor() and _continues_combo_in_air()
	if not preserve_air_combo:
		_combo_grace = maxf(_combo_grace - delta, 0.0)
	_jump_buffer = maxf(_jump_buffer - delta, 0.0)
	_wall_jump_cooldown = maxf(_wall_jump_cooldown - delta, 0.0)
	_tick_skill_cooldowns(delta)
	_emit_skill_state()
	_tick_regen(delta)

	if _action_just_pressed("swap_weapon"):
		_try_swap_weapon()

	if is_on_floor():
		if _was_airborne:
			_on_landed_after_airtime()
		_was_airborne = false
		_coyote_timer = coyote_time
		_air_jumps_left = 1
		_air_slash_available = true
	else:
		_was_airborne = true
		_coyote_timer = maxf(_coyote_timer - delta, 0.0)

	if _combo_grace <= 0.0 and not _attack_active and not _combo_landing_reset \
		and not preserve_air_combo:
		_attack_index = 0

	if state == State.SKILL:
		_process_skill(delta)
		return
	if state == State.DODGE:
		_process_dodge(delta)
		return

	if _storm_aiming:
		_process_storm_aim(delta)
		return

	_handle_actions()
	if state != State.NORMAL:
		return

	_update_attack(delta)
	_update_air_slash(delta)
	_move(delta)


## The host owns visibility. It asks for the live phase's domain verb every
## tick, so cancels, death, and overlapping attack windows cannot leave a stale
## volume. HitZone caches by the full shape, so repeated ticks are cheap.
## One volume per actor means an overlapping air slash and ground combo must
## agree on which active window owns the visual. The ground attack wins because
## it can only begin after the air slash has started. Projectile attacks and
## their skills are deliberately left to their own projectiles and storm zones.
func _sync_hit_zone() -> void:
	if state == State.DEAD:
		hit_zone.hide_zone()
		return
	if _attack_active and _attack_phase == AttackPhase.ACTIVE:
		if _active_weapon != null \
			and _active_weapon.attack_mode == WeaponDef.AttackMode.MELEE_ARC:
			var attack := HitZone.WeaponAttack.FINISHER if _attack_index == 2 \
				else HitZone.WeaponAttack.LIGHT
			hit_zone.show_weapon_attack(
				_active_weapon, attack, _attack_dir
			)
			return
	if _air_slash_active and _air_slash_phase == AttackPhase.ACTIVE:
		if _active_weapon != null:
			hit_zone.show_weapon_attack(
				_active_weapon,
				HitZone.WeaponAttack.AIR_SLASH,
				_air_slash_dir
			)
			return
	if state == State.SKILL and _active_skill != null:
		match _active_skill.behavior:
			SkillDef.Behavior.JUMP_SLAM:
				if _skill_phase == SkillPhase.IMPACT:
					hit_zone.show_skill(_active_skill, _skill_dir)
					return
			SkillDef.Behavior.DASH, SkillDef.Behavior.RADIAL, \
			SkillDef.Behavior.OVERHEAD, SkillDef.Behavior.CHARGED_ARC:
				if _skill_phase == SkillPhase.ACTIVE:
					hit_zone.show_skill(_active_skill, _skill_dir)
					return
	hit_zone.hide_zone()


func _on_landed_after_airtime() -> void:
	if not _continues_combo_in_air():
		return
	_combo_landing_reset = true
	_attack_buffer = 0.0
	_combo_grace = 0.0
	if not _attack_active:
		_attack_index = 0


func _tick_skill_cooldowns(delta: float) -> void:
	for cooldowns in _weapon_cooldowns:
		for i in range(cooldowns.size()):
			cooldowns[i] = maxf(cooldowns[i] - delta, 0.0)


func _emit_skill_state() -> void:
	skill_state_changed.emit(get_skill_ratios(), get_skill_remaining())


## After regen_delay seconds without a hit dealt or received, restores health
## at regen_per_second until full. Damage taken and hits landed reset the timer.
func _tick_regen(delta: float) -> void:
	if health >= max_health:
		return
	_combat_timer += delta
	if _combat_timer < regen_delay:
		return
	health = minf(health + regen_per_second * delta, max_health)
	health_changed.emit(health, max_health)


func get_skill_ratios() -> Array[float]:
	var ratios: Array[float] = []
	for i in range(_skill_cooldowns.size()):
		var remaining: float = _skill_cooldowns[i]
		var skill := _skill_at(i)
		if skill == null or skill.cooldown <= 0.0:
			ratios.append(1.0)
		else:
			ratios.append(clampf(1.0 - remaining / skill.cooldown, 0.0, 1.0))
	return ratios


func get_skill_remaining() -> Array[float]:
	var remaining: Array[float] = []
	for value in _skill_cooldowns:
		remaining.append(float(value))
	return remaining


func _skill_at(slot: int) -> SkillDef:
	if skill_set == null or slot < 0 or slot >= skill_set.skills.size():
		return null
	return skill_set.skills[slot]


func _handle_actions() -> void:
	var move_dir := _input_dir()

	if _action_just_pressed("jump") and _jump_input_allowed():
		_jump_buffer = jump_buffer_time
	if _try_jump():
		return

	if _action_just_pressed("dodge") and _can_dodge():
		_start_dodge(move_dir)
		return

	if _try_start_skill():
		return

	if _action_just_pressed("attack"):
		if _attack_active:
			_attack_buffer = input_buffer_time
		elif is_on_floor() or _continues_combo_in_air():
			var next_index := 0
			if _combo_grace > 0.0 and _attack_index < 2:
				next_index = _attack_index + 1
			_start_attack(next_index)
		elif _try_start_air_slash():
			return


func _continues_combo_in_air() -> bool:
	return _active_weapon != null \
		and _active_weapon.air_mode == WeaponDef.AirMode.CONTINUE_COMBO


func _try_jump() -> bool:
	if _jump_buffer <= 0.0 or state != State.NORMAL:
		return false
	if _is_attack_committed():
		return false

	if is_on_floor() or _coyote_timer > 0.0:
		_cancel_attack(_continues_combo_in_air())
		_cancel_air_slash()
		velocity.y = _jump_speed(jump_height)
		_jump_buffer = 0.0
		_coyote_timer = 0.0
		_jump_launch_pending = true
		# The ground jump does not consume the midair jump.
		_air_jumps_left = 1
		return true

	if _wall_jump_cooldown <= 0.0:
		var wall_normal := _wall_jump_contact()
		if wall_normal.length_squared() > 0.0001:
			_cancel_attack(_continues_combo_in_air())
			_cancel_air_slash()
			# The wall pushes the body up and away. This deliberately does not
			# touch _air_jumps_left: a wall jump never refreshes the double jump.
			velocity.x = wall_normal.x * wall_jump_push
			velocity.z = wall_normal.z * wall_jump_push
			velocity.y = _jump_speed(wall_jump_height)
			_jump_buffer = 0.0
			_jump_launch_pending = true
			_wall_jump_cooldown = wall_jump_cooldown_time
			return true

	if _air_jumps_left > 0:
		_cancel_attack(_continues_combo_in_air())
		_cancel_air_slash()
		_air_jumps_left -= 1
		velocity.y = _jump_speed(air_jump_height)
		_jump_buffer = 0.0
		return true

	return false


func _jump_speed(height: float) -> float:
	return sqrt(2.0 * gravity * height)


## Returns the outward normal of a wall the airborne body can jump from, or
## zero when it is not sliding down a wall. Requiring wall contact and a falling
## body keeps the ordinary double jump working next to tier walls.
func _wall_jump_contact() -> Vector3:
	if not is_on_wall() or velocity.y > -WALL_JUMP_MIN_FALL_SPEED:
		return Vector3.ZERO
	var contact := get_wall_normal()
	contact.y = 0.0
	if contact.length_squared() < 0.0001:
		return Vector3.ZERO
	return contact.normalized()


func _jump_input_allowed() -> bool:
	return not _is_attack_committed()


func _is_attack_committed() -> bool:
	return (_attack_active and _attack_phase == AttackPhase.ACTIVE) \
		or (_air_slash_active and _air_slash_phase == AttackPhase.ACTIVE)


func _try_start_air_slash() -> bool:
	if _active_weapon == null or _active_weapon.air_mode != WeaponDef.AirMode.AIR_SLASH:
		return false
	if not _air_slash_available or _air_slash_active or _attack_active:
		return false
	_air_slash_available = false
	_air_slash_active = true
	_air_slash_phase = AttackPhase.WINDUP
	_air_slash_timer = _active_weapon.air_slash_windup
	_air_slash_dir = _camera_forward_3d()
	visual.rotation.y = _yaw_for_dir(_air_slash_dir)
	_play_swing(0)
	attack_started.emit(0, "air_slash")
	return true


func _update_air_slash(delta: float) -> void:
	if not _air_slash_active:
		return
	_air_slash_timer -= delta
	if _air_slash_timer > 0.0:
		return

	match _air_slash_phase:
		AttackPhase.WINDUP:
			_air_slash_phase = AttackPhase.ACTIVE
			_air_slash_timer = _active_weapon.air_slash_active
			_sync_hit_zone()
			_perform_air_slash_hit()
		AttackPhase.ACTIVE:
			_air_slash_phase = AttackPhase.RECOVERY
			_air_slash_timer = _active_weapon.air_slash_recovery
			_sync_hit_zone()
		AttackPhase.RECOVERY:
			_air_slash_active = false


func _cancel_air_slash() -> void:
	if not _air_slash_active:
		return
	_air_slash_active = false
	_air_slash_timer = 0.0
	_sync_hit_zone()
	_reset_weapon_visual()


func _try_start_skill() -> bool:
	if state == State.DEAD or state == State.DODGE:
		return false
	if _is_attack_committed():
		return false

	for slot in range(mini(_skill_cooldowns.size(), 5)):
		if not _action_just_pressed("skill_%d" % (slot + 1)):
			continue
		if _skill_cooldowns[slot] > 0.0:
			continue
		var skill := _skill_at(slot)
		if skill == null:
			continue
		if skill.behavior == SkillDef.Behavior.STORM:
			_start_storm_aim(slot, skill)
		else:
			_start_skill(slot, skill)
		return true
	return false


func _start_storm_aim(slot: int, skill: SkillDef) -> void:
	_cancel_attack()
	_cancel_air_slash()
	_cancel_skill()
	state = State.NORMAL
	_storm_aiming = true
	_storm_skill_slot = slot
	_storm_skill = skill
	_ensure_storm_marker()
	_refresh_storm_target()
	skill_started.emit(String(skill.id), int(skill.behavior))


func _ensure_storm_marker() -> void:
	if _storm_marker != null and is_instance_valid(_storm_marker):
		return
	var marker_radius := _storm_skill.storm_radius if _storm_skill != null else 5.0
	_storm_marker = Node3D.new()
	_storm_marker.name = "StormMarker"
	var mesh_instance := MeshInstance3D.new()
	var torus := TorusMesh.new()
	torus.inner_radius = maxf(marker_radius - 0.14, 0.01)
	torus.outer_radius = marker_radius
	torus.rings = 64
	torus.ring_segments = 8
	mesh_instance.mesh = torus
	var material := StandardMaterial3D.new()
	material.albedo_color = Color(0.48, 0.82, 1.0, 0.48)
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.cull_mode = BaseMaterial3D.CULL_DISABLED
	mesh_instance.material_override = material
	mesh_instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_storm_marker.add_child(mesh_instance)
	_storm_marker.visible = false
	get_parent().add_child(_storm_marker)


func _refresh_storm_target() -> void:
	_storm_target_valid = false
	if _storm_skill == null or camera == null:
		if _storm_marker != null:
			_storm_marker.visible = false
		if _storm_aiming:
			storm_target_changed.emit(false)
		return

	var viewport_size := get_viewport().get_visible_rect().size
	var screen_center := viewport_size * 0.5
	var origin := camera.project_ray_origin(screen_center)
	var dir := camera.project_ray_normal(screen_center).normalized()
	var cursor := origin
	var space := get_world_3d().direct_space_state

	for _i in range(STORM_MARKER_RAY_STEPS):
		var query := PhysicsRayQueryParameters3D.create(cursor, cursor + dir * 80.0, WORLD_LAYER)
		query.collide_with_bodies = true
		query.collide_with_areas = false
		var hit := space.intersect_ray(query)
		if hit.is_empty():
			break

		var normal: Vector3 = hit.get("normal", Vector3.UP)
		var point: Vector3 = hit.position
		if normal.y >= 0.5:
			if global_position.distance_to(point) <= _storm_skill.storm_cast_range:
				_storm_target = point
				_storm_target_valid = true
			break

		# Walls and ceilings are ignored by the ground-targeting search.
		cursor = point + dir * 0.05

	if _storm_marker != null:
		_storm_marker.visible = _storm_target_valid
		if _storm_target_valid:
			_storm_marker.global_position = _storm_target
	if _storm_aiming:
		storm_target_changed.emit(_storm_target_valid)


func _process_storm_aim(delta: float) -> void:
	if _action_just_pressed("ui_cancel"):
		_cancel_storm_aim()
		return

	if _storm_skill_slot >= 0 and _storm_skill_slot < 5 \
		and _action_just_pressed("skill_%d" % (_storm_skill_slot + 1)):
		_cancel_storm_aim()
		return

	if _action_just_pressed("jump"):
		_cancel_storm_aim()
		_jump_buffer = jump_buffer_time
		_try_jump()
		return

	if _action_just_pressed("dodge") and _can_dodge():
		_cancel_storm_aim()
		_start_dodge(_input_dir())
		return

	if _try_start_skill():
		return

	if _action_just_pressed("attack"):
		if _storm_target_valid:
			_place_arrow_storm()
		return

	_refresh_storm_target()
	_move(delta)


func _place_arrow_storm() -> void:
	if not _storm_target_valid or _storm_skill == null:
		return
	var zone = ArrowStormScript.new()
	zone.configure(_storm_skill)
	zone.attacker = self
	get_parent().add_child(zone)
	zone.global_position = _storm_target
	if _storm_skill_slot >= 0 and _storm_skill_slot < _skill_cooldowns.size():
		_skill_cooldowns[_storm_skill_slot] = _storm_skill.cooldown
	_emit_skill_state()
	_cancel_storm_aim()


func _cancel_storm_aim() -> void:
	if not _storm_aiming:
		return
	_storm_aiming = false
	_storm_target_valid = false
	_storm_skill_slot = -1
	_storm_skill = null
	if _storm_marker != null and is_instance_valid(_storm_marker):
		_storm_marker.queue_free()
	_storm_marker = null
	storm_target_changed.emit(false)


func is_storm_aiming() -> bool:
	return _storm_aiming


func _start_skill(slot: int, skill: SkillDef) -> void:
	var vertical_velocity := velocity.y
	_cancel_storm_aim()
	_cancel_attack()
	_cancel_air_slash()
	_cancel_skill()
	state = State.SKILL
	_active_skill_slot = slot
	_active_skill = skill
	match skill.behavior:
		SkillDef.Behavior.DASH:
			_skill_dir = _dash_aim_direction()
		SkillDef.Behavior.JUMP_SLAM:
			# The slam corridor is a ground line; keep it horizontal.
			_skill_dir = _flat_camera_forward()
		_:
			_skill_dir = _camera_forward_3d()
	_skill_target = null
	_skill_hit_ids.clear()
	_skill_carried.clear()
	_skill_timer = 0.0
	_skill_shots_fired = 0
	_skill_shot_timer = 0.0
	_invuln_timer = 0.0
	_skill_cooldowns[slot] = skill.cooldown
	velocity = Vector3.ZERO
	visual.rotation.y = _yaw_for_dir(_skill_dir)

	match skill.behavior:
		SkillDef.Behavior.DASH:
			_skill_phase = SkillPhase.ACTIVE
			_skill_timer = skill.dash_duration
			_dash_distance_left = skill.dash_distance
		SkillDef.Behavior.JUMP_SLAM:
			if is_on_floor():
				_skill_phase = SkillPhase.HOP_UP
				_skill_timer = skill.hop_up_time
				velocity.y = skill.hop_height / maxf(skill.hop_up_time, 0.001)
			else:
				_skill_phase = SkillPhase.DIVE
				_skill_timer = 0.0
				velocity.y = -skill.dive_speed
		SkillDef.Behavior.CHARGED_ARC, SkillDef.Behavior.PIERCE_SHOT:
			_skill_phase = SkillPhase.CHARGE
			_skill_timer = skill.charge_time
		SkillDef.Behavior.SINGLE_SHOT:
			_skill_dir = _camera_forward_3d()
			_fire_skill_arrow(skill)
			if skill.launch_distance > 0.0:
				_skill_phase = SkillPhase.LAUNCH
				_skill_timer = skill.launch_duration
				_launch_dir = -_flat_camera_forward()
				var speed := skill.launch_distance / maxf(skill.launch_duration, 0.001)
				velocity.x = _launch_dir.x * speed
				velocity.z = _launch_dir.z * speed
				velocity.y = vertical_velocity
			else:
				_skill_phase = SkillPhase.ACTIVE
				_skill_timer = skill.active_time
		SkillDef.Behavior.BURST_SHOT:
			_skill_phase = SkillPhase.BURST
			_skill_timer = 0.0
			_skill_shots_fired = 1
			_skill_shot_timer = skill.shot_interval
			_fire_skill_arrow(skill)
		_:
			_skill_phase = SkillPhase.WINDUP
			_skill_timer = skill.windup_time

	if skill.behavior != SkillDef.Behavior.DASH:
		_play_skill_swing(skill)
	_sync_hit_zone()
	skill_started.emit(String(skill.id), int(skill.behavior))


func _process_skill(delta: float) -> void:
	if _action_just_pressed("jump") \
		and _skill_cancelable() \
		and _active_skill.behavior != SkillDef.Behavior.DASH:
		_cancel_skill()
		state = State.NORMAL
		_jump_buffer = jump_buffer_time
		_try_jump()
		return

	if _action_just_pressed("dodge") and _can_dodge():
		if _skill_cancelable():
			_start_dodge(_input_dir())
			return

	if _skill_cancelable() and _try_start_skill():
		return

	match _active_skill.behavior:
		SkillDef.Behavior.DASH:
			_process_dash_skill(delta)
		SkillDef.Behavior.JUMP_SLAM:
			_process_jump_slam(delta)
		SkillDef.Behavior.SINGLE_SHOT:
			_process_single_shot_skill(delta)
		SkillDef.Behavior.BURST_SHOT:
			_process_burst_skill(delta)
		_:
			_process_timed_skill(delta)


func _skill_cancelable() -> bool:
	if state != State.SKILL or _active_skill == null:
		return true
	match _active_skill.behavior:
		SkillDef.Behavior.DASH:
			return false
		SkillDef.Behavior.JUMP_SLAM:
			return _skill_phase == SkillPhase.HOP_UP or _skill_phase == SkillPhase.RECOVERY
		SkillDef.Behavior.SINGLE_SHOT:
			return _skill_phase == SkillPhase.RECOVERY
		SkillDef.Behavior.BURST_SHOT:
			return _skill_phase == SkillPhase.RECOVERY
		_:
			return _skill_phase == SkillPhase.WINDUP \
				or _skill_phase == SkillPhase.CHARGE \
				or _skill_phase == SkillPhase.RECOVERY


func _process_timed_skill(delta: float) -> void:
	if _skill_phase == SkillPhase.WINDUP or _skill_phase == SkillPhase.CHARGE:
		_rotate_visual_toward(_flat_camera_forward(), delta)

	_skill_timer -= delta
	if _skill_timer <= 0.0:
		match _skill_phase:
			SkillPhase.WINDUP, SkillPhase.CHARGE:
				# Lock the live 3D aim at the active frame for every aimed skill.
				_skill_dir = _camera_forward_3d()
				_skill_phase = SkillPhase.ACTIVE
				_skill_timer = _active_skill.active_time
				visual.rotation.y = _yaw_for_dir(_skill_dir)
				_sync_hit_zone()
				_perform_skill_hit()
			SkillPhase.ACTIVE:
				_skill_phase = SkillPhase.RECOVERY
				_skill_timer = _active_skill.recovery_time
				_sync_hit_zone()
			SkillPhase.RECOVERY:
				_finish_skill()
				return

	_plant_and_fall(delta)


func _process_single_shot_skill(delta: float) -> void:
	_skill_timer -= delta

	if _skill_phase == SkillPhase.LAUNCH:
		if is_on_floor():
			velocity.y = -0.5
		else:
			velocity.y = maxf(velocity.y - gravity * delta, -40.0)
		move_and_slide()
		if _skill_timer <= 0.0:
			velocity.x = 0.0
			velocity.z = 0.0
			if _active_skill.recovery_time > 0.0:
				_skill_phase = SkillPhase.RECOVERY
				_skill_timer = _active_skill.recovery_time
			else:
				_finish_skill()
		return

	_plant_and_fall(delta)
	if _skill_timer > 0.0:
		return
	if _skill_phase == SkillPhase.ACTIVE:
		_skill_phase = SkillPhase.RECOVERY
		_skill_timer = _active_skill.recovery_time
	elif _skill_phase == SkillPhase.RECOVERY:
		_finish_skill()


func _process_burst_skill(delta: float) -> void:
	if _skill_phase == SkillPhase.BURST:
		_skill_shot_timer -= delta
		while _skill_shot_timer <= 0.0 and _skill_shots_fired < _active_skill.projectile_count:
			_fire_skill_arrow(_active_skill)
			_skill_shots_fired += 1
			_skill_shot_timer += _active_skill.shot_interval
		if _skill_shots_fired >= _active_skill.projectile_count:
			_skill_phase = SkillPhase.RECOVERY
			_skill_timer = _active_skill.recovery_time
		_move_skill_strafe(delta)
		return

	_skill_timer -= delta
	_move_skill_strafe(delta)
	if _skill_timer <= 0.0:
		_finish_skill()


func _move_skill_strafe(delta: float) -> void:
	var input := _input_dir()
	var target_speed := walk_speed * _active_weapon.light_strafe_multiplier
	var desired := input * target_speed
	velocity.x = move_toward(velocity.x, desired.x, acceleration * delta)
	velocity.z = move_toward(velocity.z, desired.z, acceleration * delta)
	if is_on_floor():
		velocity.y = -0.5
	else:
		velocity.y = maxf(velocity.y - gravity * delta, -40.0)
	move_and_slide()


func _process_dash_skill(delta: float) -> void:
	var speed := _active_skill.dash_distance / maxf(_active_skill.dash_duration, 0.001)
	var step := minf(speed * delta, _dash_distance_left)
	var motion := _skill_dir * step
	_dash_distance_left = maxf(_dash_distance_left - step, 0.0)

	# Collide-and-slide: a glancing wall or platform lip redirects the dash
	# instead of cancelling it. A head-on wall still stops forward progress.
	for _i in range(4):
		var collision := move_and_collide(motion)
		if collision == null:
			break
		var remainder := collision.get_remainder()
		if remainder.length_squared() < 0.0001:
			break
		motion = remainder.slide(collision.get_normal())
		if motion.length_squared() < 0.0001:
			break

	_check_dash_hits()
	_update_carried()
	_skill_timer -= delta

	if _skill_timer <= 0.0 or _dash_distance_left <= 0.0001:
		_finish_skill()


func _check_dash_hits() -> void:
	var report := hit_zone.query_skill(
		_active_skill, _skill_dir, _enemy_targets()
	)
	var landed := false

	for enemy in _line_of_sight_targets(report):
		var id: int = enemy.get_instance_id()
		if _skill_hit_ids.has(id):
			continue
		_skill_hit_ids[id] = true

		_apply_skill_hit(enemy, _skill_dir)
		landed = true

		# The carry is independent of pitch: upward launches and downward
		# dives scoop light enemies just like flat dashes do.
		if enemy.is_alive() and not enemy.is_brute:
			if enemy.begin_carry(self):
				_skill_carried.append(enemy)

	if landed:
		_register_hit(_active_skill.hit_kind)


func _update_carried() -> void:
	var count := _skill_carried.size()
	for i in range(count):
		var enemy = _skill_carried[i]
		if not is_instance_valid(enemy):
			continue
		var side := camera_yaw.global_transform.basis.x
		var lateral := side * ((float(i) - (float(count) - 1.0) * 0.5) * 0.55)
		var desired := global_position + _skill_dir * (1.0 + float(i) * 0.25) + lateral
		# Carried enemies ride along the dash direction, so a launch, a dive,
		# a tier-edge drop, or a stair climb keeps the enemy with the player
		# instead of dropping it. The spot is only adjusted when it
		# would place the enemy inside arena geometry: a stair ramp lifts the
		# enemy onto the slope, and anything taller than the raise range
		# (walls, pillars, cliff faces) holds the enemy at its last valid
		# position until the dash moves clear. Releasing from a clear spot
		# then cannot eject the enemy through geometry.
		if _carry_spot_blocked(enemy, desired):
			var raised := _raise_carry_onto_floor(enemy, desired)
			if raised.y - desired.y > CARRY_RAISE_LIMIT or _carry_spot_blocked(enemy, raised):
				continue
			desired = raised
		enemy.global_position = desired


## When the carry spot would put the enemy inside geometry, lifts the spot
## onto the floor above it so the enemy rides a stair ramp instead of
## clipping into it. The floor is probed at the spot's centre and at the
## capsule's leading edge along the dash direction, and the higher surface
## wins: on a rising ramp the leading edge rests on the slope while the back
## floats slightly. Spots over a drop or in front of a tall wall find no
## floor within range and keep the spot where it is, so the caller's raise
## limit rejects them.
func _raise_carry_onto_floor(enemy: Node, spot: Vector3) -> Vector3:
	var forward := Vector3(_skill_dir.x, 0.0, _skill_dir.z)
	if forward.length_squared() < 0.0001:
		forward = Vector3.FORWARD
	else:
		forward = forward.normalized()
	var floor_y := -INF
	for probe_xz in [spot, spot + forward * enemy.body_radius]:
		var query := PhysicsRayQueryParameters3D.create(
			probe_xz + Vector3.UP * 2.0,
			probe_xz + Vector3.DOWN * 2.5,
			WORLD_LAYER
		)
		query.exclude = [get_rid(), enemy.get_rid()]
		var hit := get_world_3d().direct_space_state.intersect_ray(query)
		if not hit.is_empty():
			floor_y = maxf(floor_y, hit.position.y)
	if floor_y > spot.y:
		spot.y = floor_y
	return spot


## True when the enemy's capsule at the given spot overlaps world geometry.
## The test capsule is lifted a hair so resting exactly on the floor counts
## as clear, while any wall, pillar, or stair overlap still blocks the spot.
func _carry_spot_blocked(enemy: Node, spot: Vector3) -> bool:
	var params := PhysicsShapeQueryParameters3D.new()
	params.shape = enemy.collision_shape.shape
	params.transform = Transform3D(
		Basis.IDENTITY,
		spot + enemy.collision_shape.position + Vector3.UP * CARRY_GEOMETRY_LIFT
	)
	params.collision_mask = WORLD_LAYER
	params.exclude = [get_rid(), enemy.get_rid()]
	return not get_world_3d().direct_space_state.intersect_shape(params, 1).is_empty()


func _process_jump_slam(delta: float) -> void:
	var skill := _active_skill
	velocity.x = 0.0
	velocity.z = 0.0

	match _skill_phase:
		SkillPhase.HOP_UP:
			velocity.y = skill.hop_height / maxf(skill.hop_up_time, 0.001)
			move_and_slide()
			_skill_timer -= delta
			if _skill_timer <= 0.0:
				_skill_phase = SkillPhase.DROP
				_skill_timer = skill.hop_down_time
				velocity.y = -skill.hop_height / maxf(skill.hop_down_time, 0.001)
		SkillPhase.DROP:
			velocity.y = -skill.hop_height / maxf(skill.hop_down_time, 0.001)
			move_and_slide()
			_skill_timer -= delta
			if is_on_floor() or _skill_timer <= 0.0:
				_enter_slam_impact()
		SkillPhase.DIVE:
			velocity.y = -skill.dive_speed
			move_and_slide()
			if is_on_floor():
				_enter_slam_impact()
		SkillPhase.IMPACT:
			_skill_timer -= delta
			_plant_and_fall(delta)
			if _skill_timer <= 0.0:
				_skill_phase = SkillPhase.RECOVERY
				_skill_timer = skill.recovery_time
				_sync_hit_zone()
		SkillPhase.RECOVERY:
			_skill_timer -= delta
			_plant_and_fall(delta)
			if _skill_timer <= 0.0:
				_finish_skill()


func _enter_slam_impact() -> void:
	_skill_phase = SkillPhase.IMPACT
	_skill_timer = _active_skill.active_time
	velocity = Vector3.ZERO
	_sync_hit_zone()
	_perform_slam_hit()


func _perform_slam_hit() -> void:
	var skill := _active_skill
	var report := hit_zone.query_skill(
		skill, _skill_dir, _enemy_targets()
	)

	var hit_any := false
	for enemy in _line_of_sight_targets(report):
		_apply_skill_hit(enemy, _skill_dir)
		hit_any = true

	if hit_any:
		_register_hit(skill.hit_kind)


func _apply_skill_hit(enemy: Node, dir: Vector3) -> void:
	enemy.apply_hit(
		_active_skill.damage,
		_active_skill.stun_time,
		dir * _active_skill.knockback_speed,
		_active_skill.hit_kind,
		self
	)


func _perform_skill_hit() -> void:
	var skill := _active_skill
	match skill.behavior:
		SkillDef.Behavior.RADIAL:
			var hit_any := false
			var report := hit_zone.query_skill(
				skill, _skill_dir, _enemy_targets()
			)
			for enemy in _line_of_sight_targets(report):
				var dir := _flat_dir_to(enemy.global_position)
				_apply_skill_hit(enemy, dir)
				hit_any = true
			if hit_any:
				_register_hit(skill.hit_kind)
		SkillDef.Behavior.OVERHEAD:
			var report := hit_zone.query_skill(
				skill, _skill_dir, _enemy_targets()
			)
			var candidates := _line_of_sight_targets(report)
			_skill_target = _best_aim_target(candidates, skill.aim_assist_radius)
			if _skill_target != null:
				var dir := _flat_dir_to(_skill_target.global_position)
				_apply_skill_hit(_skill_target, dir)
				if skill.weakness_duration > 0.0 and _skill_target.has_method("apply_weakness"):
					_skill_target.apply_weakness(skill.weakness_duration)
				_register_hit(skill.hit_kind)
		SkillDef.Behavior.CHARGED_ARC:
			var hit_any := false
			var report := hit_zone.query_skill(
				skill, _skill_dir, _enemy_targets()
			)
			for enemy in _line_of_sight_targets(report):
				var dir := _flat_dir_to(enemy.global_position)
				_apply_skill_hit(enemy, dir)
				hit_any = true
			if hit_any:
				_register_hit(skill.hit_kind)
		SkillDef.Behavior.PIERCE_SHOT:
			_fire_skill_arrow(skill)
		SkillDef.Behavior.SINGLE_SHOT, SkillDef.Behavior.BURST_SHOT:
			pass


func _perform_air_slash_hit() -> void:
	var weapon := _active_weapon
	var report := hit_zone.query_weapon_attack(
		weapon,
		HitZone.WeaponAttack.AIR_SLASH,
		_air_slash_dir,
		_enemy_targets()
	)
	var hit_any := false

	for enemy in _line_of_sight_targets(report):
		var push := Vector3(_air_slash_dir.x, 0.0, _air_slash_dir.z)
		if push.length_squared() < 0.001:
			push = _flat_dir_to(enemy.global_position)
		enemy.apply_hit(
			weapon.air_slash_damage,
			weapon.air_slash_stun,
			push.normalized() * weapon.air_slash_knockback,
			"light",
			self
		)
		hit_any = true

	if hit_any:
		_register_hit("light")


func _plant_and_fall(delta: float) -> void:
	velocity.x = 0.0
	velocity.z = 0.0
	if is_on_floor():
		velocity.y = -0.5
	else:
		velocity.y = maxf(velocity.y - gravity * delta, -40.0)
	move_and_slide()


func _finish_skill() -> void:
	_release_carried()
	state = State.NORMAL
	velocity = Vector3.ZERO
	_clear_skill_state()
	_sync_hit_zone()


func _cancel_skill() -> void:
	_release_carried()
	_clear_skill_state()
	_sync_hit_zone()


func _clear_skill_state() -> void:
	_active_skill_slot = -1
	_active_skill = null
	_skill_target = null
	_skill_hit_ids.clear()
	_skill_phase = SkillPhase.WINDUP
	_skill_timer = 0.0
	_dash_distance_left = 0.0
	_skill_shots_fired = 0
	_skill_shot_timer = 0.0
	_launch_dir = Vector3.ZERO


func _release_carried() -> void:
	var release_stun := -1.0
	if _active_skill != null and _active_skill.behavior == SkillDef.Behavior.DASH:
		release_stun = _active_skill.dash_release_stun
	for enemy in _skill_carried:
		if is_instance_valid(enemy):
			enemy.release_from_carry(_skill_dir, release_stun)
	_skill_carried.clear()


func _start_attack(index: int) -> void:
	var weapon := _active_weapon
	_attack_active = true
	_attack_index = index
	_attack_phase = AttackPhase.WINDUP
	_attack_timer = weapon.finisher_windup if index == 2 else weapon.light_windup
	_attack_buffer = 0.0
	_combo_landing_reset = false
	visual.rotation.y = camera_yaw.rotation.y
	_play_swing(index)
	attack_started.emit(index, "finisher" if index == 2 else "light")


func _update_attack(delta: float) -> void:
	if not _attack_active:
		return

	_attack_timer -= delta
	if _attack_timer > 0.0:
		return

	var weapon := _active_weapon
	match _attack_phase:
		AttackPhase.WINDUP:
			_attack_phase = AttackPhase.ACTIVE
			_attack_timer = weapon.finisher_active if _attack_index == 2 else weapon.light_active
			# Lock the live 3D camera aim for the active frames. A level camera
			# keeps the original horizontal arc; a pitched camera lets the same
			# attack reach enemies above or below.
			_attack_dir = _camera_forward_3d()
			_sync_hit_zone()
			_perform_hit()
		AttackPhase.ACTIVE:
			_attack_phase = AttackPhase.RECOVERY
			_attack_timer = weapon.finisher_recovery if _attack_index == 2 else weapon.light_recovery
			_sync_hit_zone()
		AttackPhase.RECOVERY:
			_attack_active = false
			if _combo_landing_reset:
				_attack_index = 0
				_combo_grace = 0.0
				_combo_landing_reset = false
			else:
				_combo_grace = combo_window
			if _attack_buffer > 0.0 and _attack_index < 2 and not _combo_landing_reset:
				_start_attack(_attack_index + 1)
			else:
				_attack_buffer = 0.0


func _perform_hit() -> void:
	if _active_weapon.attack_mode == WeaponDef.AttackMode.PROJECTILE:
		_fire_basic_arrow()
		return

	var weapon := _active_weapon
	var attack := HitZone.WeaponAttack.FINISHER if _attack_index == 2 \
		else HitZone.WeaponAttack.LIGHT
	var report := hit_zone.query_weapon_attack(
		weapon, attack, _attack_dir, _enemy_targets()
	)
	var enemies := _line_of_sight_targets(report)

	if _attack_index < 2:
		var nearest := _best_aim_target(enemies)
		if nearest != null:
			var dir := _flat_dir_to(nearest.global_position)
			var damage := weapon.light1_damage if _attack_index == 0 else weapon.light2_damage
			nearest.apply_hit(
				damage,
				weapon.light_stun,
				dir * weapon.light_knockback,
				"light",
				self
			)
			_register_hit("light")
	else:
		var hit_any := false
		for enemy in enemies:
			var dir := _flat_dir_to(enemy.global_position)
			enemy.apply_hit(
				weapon.finisher_damage,
				weapon.finisher_stun,
				dir * weapon.finisher_knockback,
				"finisher",
				self
			)
			hit_any = true
		if hit_any:
			_register_hit("finisher")


func _fire_basic_arrow() -> void:
	var weapon := _active_weapon
	var heavy := _attack_index == 2
	var damage := weapon.finisher_damage if heavy else (
		weapon.light1_damage if _attack_index == 0 else weapon.light2_damage
	)
	var kind := "arrow"
	var knockback := weapon.finisher_knockback if heavy else weapon.light_knockback
	var stun := weapon.finisher_stun if heavy else weapon.light_stun
	_spawn_arrow(damage, stun, knockback, kind, false, weapon.id)
	_play_bow_shot(heavy)


func _fire_skill_arrow(skill: SkillDef) -> void:
	_spawn_arrow(
		skill.damage,
		skill.stun_time,
		skill.knockback_speed,
		skill.hit_kind,
		skill.pierce,
		skill.id
	)


func _spawn_arrow(
	damage: float,
	stun_time: float,
	knockback_speed: float,
	kind: String,
	pierce: bool,
	content_id: StringName = &""
) -> void:
	var arrow = ArrowProjectileScript.new()
	arrow.content_id = content_id
	arrow.direction = _arrow_aim_direction()
	arrow.speed = _active_weapon.projectile_speed
	arrow.damage = damage
	arrow.stun_time = stun_time
	arrow.knockback_speed = knockback_speed
	arrow.hit_kind = kind
	arrow.pierce = pierce
	arrow.attacker = self
	get_parent().add_child(arrow)
	arrow.global_position = global_position + Vector3.UP * ARROW_START_HEIGHT
	projectile_spawned.emit(arrow)


## Converts the centre reticle into a world point, then aims from the arrow's
## chest-height origin at that point. This keeps the visible projectile on the
## player's line without adding homing or aim assist.
func _arrow_aim_direction() -> Vector3:
	var viewport_size := get_viewport().get_visible_rect().size
	var screen_center := viewport_size * 0.5
	var origin := camera.project_ray_origin(screen_center)
	var dir := camera.project_ray_normal(screen_center).normalized()
	var query := PhysicsRayQueryParameters3D.create(
		origin,
		origin + dir * ARROW_AIM_DISTANCE,
		WORLD_LAYER | ENEMY_LAYER
	)
	query.collide_with_bodies = true
	query.collide_with_areas = false
	var hit := get_world_3d().direct_space_state.intersect_ray(query)
	var aim_point := origin + dir * ARROW_AIM_DISTANCE
	if not hit.is_empty():
		aim_point = hit.position
	var from := global_position + Vector3.UP * ARROW_START_HEIGHT
	var to_aim := aim_point - from
	if to_aim.length_squared() < 0.0001:
		return dir
	return to_aim.normalized()


## Called by arrows when a shot lands so hitstop and the combat-regen timer stay
## on the player that fired it.
func notify_projectile_hit(kind: String) -> void:
	_register_hit(kind)


func get_dodge_charges() -> int:
	return _dodge_charges


## Progress of the next charge, 0..1. Full charges report 1.0 because no
## recharge is pending.
func get_dodge_recharge_ratio() -> float:
	if dodge_charge_time <= 0.0 or _dodge_charges >= dodge_max_charges:
		return 1.0
	return clampf(_dodge_recharge_timer / dodge_charge_time, 0.0, 1.0)


## A dodge needs an unspent charge and the 0.5 s gate between dodge starts.
func _has_dodge_charge() -> bool:
	return _dodge_charges > 0 and _dodge_cooldown <= 0.0


## Every dodge entry point shares the charge, gate, and committed-frame rules.
func _can_dodge() -> bool:
	return _has_dodge_charge() and not _is_attack_committed()


## One shared timer refills charges one at a time. It keeps running while the
## player dodges, uses skills, or is airborne, and pauses once charges are full.
func _tick_dodge_recharge(delta: float) -> void:
	if _dodge_charges < dodge_max_charges and dodge_charge_time > 0.0:
		_dodge_recharge_timer += delta
		while _dodge_recharge_timer >= dodge_charge_time \
			and _dodge_charges < dodge_max_charges:
			_dodge_recharge_timer -= dodge_charge_time
			_dodge_charges += 1
	if _dodge_charges >= dodge_max_charges:
		_dodge_recharge_timer = 0.0
	_emit_dodge_state()


func _emit_dodge_state() -> void:
	dodge_state_changed.emit(_dodge_charges, dodge_max_charges, get_dodge_recharge_ratio())


func _start_dodge(move_dir: Vector3) -> void:
	state = State.DODGE
	_cancel_storm_aim()
	_cancel_attack()
	_cancel_air_slash()
	_cancel_skill()
	var horizontal := Vector3(velocity.x, 0.0, velocity.z)
	if move_dir.length_squared() > 0.001:
		_dodge_dir = move_dir
	elif not is_on_floor() and horizontal.length() > AIR_DODGE_MOMENTUM_MIN_SPEED:
		_dodge_dir = horizontal
	else:
		_dodge_dir = -_flat_camera_forward()
	_dodge_dir.y = 0.0
	_dodge_dir = _dodge_dir.normalized()
	_dodge_timer = dodge_duration
	_dodge_sprint_blend = 0.0
	_dodge_cooldown = dodge_cooldown_time
	_dodge_charges = maxi(_dodge_charges - 1, 0)
	_invuln_timer = dodge_iframes
	var speed := _dodge_peak_speed()
	velocity.x = _dodge_dir.x * speed
	velocity.z = _dodge_dir.z * speed
	visual.rotation.y = _yaw_for_dir(_dodge_dir)


## The dodge keeps its horizontal speed for the whole duration, including a
## touchdown mid-flight. Airborne, vertical velocity is preserved and gravity
## keeps acting, so the move follows the jump arc instead of hovering.
func _process_dodge(delta: float) -> void:
	_dodge_timer -= delta
	if is_on_floor():
		velocity.y = -0.5
	else:
		velocity.y = maxf(velocity.y - gravity * delta, -40.0)
	move_and_slide()

	if _dodge_timer <= 0.0:
		state = State.NORMAL
		if not is_on_floor():
			# Keep both components so air control, drag, and gravity take over.
			pass
		elif _sprinting(_input_dir()):
			# Keep the dodge's momentum and let _move ease it down to sprint
			# speed. Zeroing here is what produced the stop before sprinting.
			velocity = _dodge_dir * _dodge_peak_speed()
			_dodge_sprint_blend = dodge_sprint_blend_time
		else:
			velocity = Vector3.ZERO


## Speed the body carries out of a dodge before the sprint blend begins.
func _dodge_peak_speed() -> float:
	return dodge_distance / maxf(dodge_duration, 0.001)


## True while Shift and a movement direction are held, the same condition that
## turns a held dodge into a sprint.
func _sprinting(input: Vector3) -> bool:
	return not _storm_aiming and _action_pressed("dodge") \
		and input.length_squared() > 0.001


func _cancel_attack(preserve_combo: bool = false) -> void:
	_attack_active = false
	_attack_buffer = 0.0
	if preserve_combo:
		_combo_grace = combo_window
	else:
		_attack_index = 0
		_combo_grace = 0.0
		_combo_landing_reset = false
	_sync_hit_zone()
	_reset_weapon_visual()


func _move(delta: float) -> void:
	var input := _input_dir()
	var weapon := _active_weapon
	var target_speed := walk_speed
	var current_horizontal := Vector2(velocity.x, velocity.z).length()
	var sprinting := _sprinting(input)

	if not is_on_floor():
		target_speed = maxf(walk_speed * air_control, minf(current_horizontal, sprint_speed))
	elif sprinting:
		target_speed = sprint_speed

	if _storm_aiming:
		target_speed = walk_speed

	if _attack_active:
		target_speed = walk_speed * weapon.light_strafe_multiplier

	if _dodge_sprint_blend > 0.0:
		if not sprinting or _storm_aiming or _attack_active:
			_dodge_sprint_blend = 0.0
		else:
			var blend := 1.0 - _dodge_sprint_blend / maxf(dodge_sprint_blend_time, 0.0001)
			target_speed = lerpf(
				_dodge_peak_speed(),
				sprint_speed,
				smoothstep(0.0, 1.0, blend)
			)

	var desired := input * target_speed
	var accel := acceleration if is_on_floor() else acceleration * 0.5
	if not is_on_floor() and input.length_squared() < 0.001:
		# Preserve jump and sprint momentum instead of braking at the walking
		# air-control rate.
		accel = air_drag

	velocity.x = move_toward(velocity.x, desired.x, accel * delta)
	velocity.z = move_toward(velocity.z, desired.z, accel * delta)

	if is_on_floor():
		if _jump_launch_pending:
			velocity.y = maxf(velocity.y - gravity * delta, -40.0)
		else:
			velocity.y = -0.5
	else:
		velocity.y = maxf(velocity.y - gravity * delta, -40.0)
	_jump_launch_pending = false

	# Face the reticle rather than the movement stick, so strafing keeps the
	# character aligned with the camera. Tracking stays live during windup.
	if not _attack_active or _attack_phase == AttackPhase.WINDUP:
		_rotate_visual_toward(_flat_camera_forward(), delta)

	move_and_slide()


# Local input is a presentation capability. A server-owned slot still ticks
# movement, cooldowns, and collisions but never reads this machine's keyboard or
# mouse. A replicated command stream supplies the same verbs when attached.
func _command_controls() -> bool:
	return input_state != null and not local_control


func _action_just_pressed(action: StringName) -> bool:
	if _command_controls():
		return input_state.just_pressed(PlayerInputState.action_bit(action))
	return local_control and Input.is_action_just_pressed(action)


func _action_pressed(action: StringName) -> bool:
	if _command_controls():
		# Sprint shares the dodge key: either bit counts as holding it down.
		if action == &"dodge":
			return input_state.is_held(NetProtocol.INPUT_BUTTON_DODGE) \
				or input_state.is_held(NetProtocol.INPUT_BUTTON_SPRINT)
		return input_state.is_held(PlayerInputState.action_bit(action))
	return local_control and Input.is_action_pressed(action)


func _local_vector(
	negative_x: StringName, positive_x: StringName,
	negative_y: StringName, positive_y: StringName
) -> Vector2:
	if not local_control:
		return Vector2.ZERO
	return Input.get_vector(negative_x, positive_x, negative_y, positive_y)


func _input_dir() -> Vector3:
	var forward := -camera_yaw.global_transform.basis.z
	var right := camera_yaw.global_transform.basis.x
	forward.y = 0.0
	right.y = 0.0
	forward = forward.normalized()
	right = right.normalized()

	var raw: Vector2
	if _command_controls():
		# Commands carry the raw axes (x strafe, y forward). The existing local
		# path uses get_vector, where forward is negative on the y axis.
		raw = Vector2(input_state.move.x, -input_state.move.y)
	else:
		raw = _local_vector("move_left", "move_right", "move_forward", "move_back")
	var dir := right * raw.x + forward * -raw.y
	dir.y = 0.0
	if dir.length_squared() > 1.0:
		dir = dir.normalized()
	return dir


func _flat_camera_forward() -> Vector3:
	var forward := -camera_yaw.global_transform.basis.z
	forward.y = 0.0
	return forward.normalized()


func _camera_forward_3d() -> Vector3:
	var forward := -camera_pitch.global_transform.basis.z
	return forward.normalized()


## Grounded dashes clamp downward pitch to flat, so looking down or straight
## ahead never drives the dash into the floor. Looking up launches. Airborne
## dashes use the full camera direction, including dives.
func _dash_aim_direction() -> Vector3:
	var dir := _camera_forward_3d()
	if is_on_floor():
		dir.y = maxf(dir.y, 0.0)
		if dir.length_squared() < 0.0001:
			dir = _flat_camera_forward()
	return dir.normalized()


func _attack_forward() -> Vector3:
	# Attacks aim down the camera's flat forward, which is also the direction
	# the character faces. The old visual-basis version lagged behind the mouse.
	return _flat_camera_forward()


func _flat_dir_to(point: Vector3) -> Vector3:
	var dir := point - global_position
	dir.y = 0.0
	if dir.length_squared() < 0.0001:
		return _attack_forward()
	return dir.normalized()


## The player's target set. HitZone filters this set for alive bodies and
## excludes the zone's owner; the attack code still checks line of sight.
func _enemy_targets() -> Array:
	return get_tree().get_nodes_in_group("enemies")


## Applies the attack code's line-of-sight rule to an ordered HitZone report.
func _line_of_sight_targets(report: Array[Dictionary]) -> Array:
	var found: Array = []
	for entry in report:
		var enemy = entry.get("collider")
		if enemy == null or not enemy.has_method("apply_hit"):
			continue
		if _has_line_of_sight_to(enemy):
			found.append(enemy)
	return found


## Player attacks check world geometry at strike time so cover and floors
## block damage. Enemy and player bodies live on other layers.
func _has_line_of_sight_to(enemy: Node3D) -> bool:
	var from := get_aim_point()
	var to: Vector3 = enemy.get_aim_point()
	var query := PhysicsRayQueryParameters3D.create(from, to, WORLD_LAYER)
	query.collide_with_bodies = true
	query.collide_with_areas = false
	return get_world_3d().direct_space_state.intersect_ray(query).is_empty()


## Picks the in-range enemy closest to the centre reticle. Falls back to the
## nearest enemy so point-blank swings still connect when the crosshair is off.
func _best_aim_target(enemies: Array, assist_radius: float = -1.0) -> Node:
	if enemies.is_empty():
		return null

	var assist := aim_assist_radius if assist_radius < 0.0 else assist_radius
	var viewport_size := get_viewport().get_visible_rect().size
	var screen_center := viewport_size * 0.5
	var aim_origin := camera.project_ray_origin(screen_center)
	var aim_dir := camera.project_ray_normal(screen_center).normalized()

	var best: Node = null
	var best_perp := INF
	var best_distance := INF
	for enemy in enemies:
		var aim_point: Vector3 = enemy.get_aim_point()
		var perpendicular := _aim_perpendicular(aim_point, aim_origin, aim_dir)
		if perpendicular > assist + enemy.body_radius:
			continue
		var distance := global_position.distance_squared_to(enemy.global_position)
		if perpendicular < best_perp - 0.05 or (absf(perpendicular - best_perp) <= 0.05 and distance < best_distance):
			best = enemy
			best_perp = perpendicular
			best_distance = distance

	if best == null:
		for enemy in enemies:
			var distance := global_position.distance_squared_to(enemy.global_position)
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


func _rotate_visual_toward(dir: Vector3, delta: float) -> void:
	var target_yaw := _yaw_for_dir(dir)
	visual.rotation.y = lerp_angle(visual.rotation.y, target_yaw, clampf(turn_speed * delta, 0.0, 1.0))


func _yaw_for_dir(dir: Vector3) -> float:
	return atan2(-dir.x, -dir.z)


func _play_swing(index: int) -> void:
	if _active_weapon != null and _active_weapon.visual_style == WeaponDef.VisualStyle.BOW:
		_play_bow_shot(index == 2)
		return

	if _swing_tween != null and _swing_tween.is_valid():
		_swing_tween.kill()
	_swing_tween = create_tween()

	var weapon := _active_weapon
	var strike_time := (
		weapon.finisher_windup + weapon.finisher_active
		if index == 2
		else weapon.light_windup + weapon.light_active
	)
	var recovery := weapon.finisher_recovery if index == 2 else weapon.light_recovery

	if index == 0:
		sword_pivot.rotation = Vector3(-0.2, -1.1, -0.5)
		_swing_tween.tween_property(sword_pivot, "rotation", Vector3(0.35, 1.05, 0.4), strike_time)
	elif index == 1:
		sword_pivot.rotation = Vector3(-0.2, 1.1, 0.4)
		_swing_tween.tween_property(sword_pivot, "rotation", Vector3(0.35, -1.05, -0.4), strike_time)
	else:
		sword_pivot.rotation = Vector3(1.6, 0.0, -0.2)
		_swing_tween.tween_property(sword_pivot, "rotation", Vector3(-1.25, 0.0, 0.1), strike_time)

	_swing_tween.tween_property(sword_pivot, "rotation", SWORD_REST, recovery)


func _play_bow_shot(heavy: bool) -> void:
	if _bow_pivot == null:
		return
	if _swing_tween != null and _swing_tween.is_valid():
		_swing_tween.kill()
	_swing_tween = create_tween()
	var windup := 0.20 if heavy else 0.09
	var recovery := 0.24 if heavy else 0.14
	_bow_pivot.rotation = Vector3(0.0, 0.0, 0.55)
	_swing_tween.tween_property(_bow_pivot, "rotation", Vector3(0.0, 0.0, -0.22), windup)
	_swing_tween.tween_property(_bow_pivot, "rotation", BOW_REST, recovery)


func _play_skill_swing(skill: SkillDef) -> void:
	if _active_weapon != null and _active_weapon.visual_style == WeaponDef.VisualStyle.BOW:
		_play_bow_skill_swing(skill)
		return

	if _swing_tween != null and _swing_tween.is_valid():
		_swing_tween.kill()
	_swing_tween = create_tween()

	var strike_time := 0.2
	var recovery := 0.25
	match skill.behavior:
		SkillDef.Behavior.RADIAL:
			strike_time = skill.windup_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(0.1, -0.9, -0.6)
			_swing_tween.tween_property(sword_pivot, "rotation", Vector3(0.1, PI + 0.9, -0.6), strike_time)
		SkillDef.Behavior.OVERHEAD:
			strike_time = skill.windup_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(1.7, 0.0, -0.15)
			_swing_tween.tween_property(sword_pivot, "rotation", Vector3(-1.2, 0.0, 0.1), strike_time)
		SkillDef.Behavior.JUMP_SLAM:
			strike_time = skill.hop_up_time + skill.hop_down_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(1.9, 0.0, -0.1)
			_swing_tween.tween_property(sword_pivot, "rotation", Vector3(-1.35, 0.0, 0.05), strike_time)
		SkillDef.Behavior.CHARGED_ARC:
			strike_time = skill.charge_time + skill.active_time
			recovery = skill.recovery_time
			sword_pivot.rotation = Vector3(0.25, 1.15, 0.35)
			_swing_tween.tween_property(sword_pivot, "rotation", Vector3(0.1, -1.35, -0.35), strike_time)

	_swing_tween.tween_property(sword_pivot, "rotation", SWORD_REST, recovery)


func _play_bow_skill_swing(skill: SkillDef) -> void:
	if _bow_pivot == null:
		return
	if _swing_tween != null and _swing_tween.is_valid():
		_swing_tween.kill()
	_swing_tween = create_tween()

	var draw_time := 0.1
	var recovery := skill.recovery_time
	match skill.behavior:
		SkillDef.Behavior.PIERCE_SHOT:
			draw_time = skill.charge_time
		SkillDef.Behavior.BURST_SHOT:
			draw_time = maxf(skill.shot_interval * float(skill.projectile_count), 0.15)
		SkillDef.Behavior.SINGLE_SHOT:
			draw_time = 0.08
		_:
			draw_time = maxf(skill.windup_time + skill.active_time, 0.1)

	_bow_pivot.rotation = Vector3(0.0, 0.0, 0.58)
	_swing_tween.tween_property(_bow_pivot, "rotation", Vector3(0.0, 0.0, -0.24), draw_time)
	_swing_tween.tween_property(_bow_pivot, "rotation", BOW_REST, maxf(recovery, 0.08))


func _register_hit(kind: String) -> void:
	_combat_timer = 0.0
	hit_landed.emit(kind)
	match kind:
		"light":
			_shake(0.012)
		"finisher":
			_shake(0.05)
		"dash":
			_shake(0.03)
		"spin":
			_shake(0.035)
		"overhead":
			_shake(0.03)
		"slam":
			_shake(0.05)
		"charged":
			_shake(0.06)
		"arrow":
			_shake(0.018)
		"burst":
			_shake(0.012)
		"knockback":
			_shake(0.04)
		"storm":
			pass


func take_damage(
	amount: float, _from_position: Vector3 = Vector3.ZERO, cause: String = "combat"
) -> void:
	if state == State.DEAD or _invuln_timer > 0.0 or invulnerable:
		return

	death_cause = cause if not cause.is_empty() else "combat"
	health = maxf(health - amount, 0.0)
	_combat_timer = 0.0
	health_changed.emit(health, max_health)
	_flash_timer = 0.09
	if _body_mat != null:
		_body_mat.albedo_color = Color(1.0, 0.35, 0.3)
	_shake(0.035)
	hurt.emit()

	if health <= 0.0:
		_die()


func is_alive() -> bool:
	return state != State.DEAD


## A body can only be an enemy's target while it is a live participant in this
## world. Offline/detaching bodies stay in the tree briefly but are excluded.
func is_targetable() -> bool:
	return targetable and is_alive() and is_inside_tree()


func is_attacking() -> bool:
	return _attack_active


func get_active_weapon() -> WeaponDef:
	return _active_weapon


## Stable ID of the equipped weapon. Readable before _ready because the
## simulation's content loadout may be inspected before the body enters the tree.
func get_active_weapon_id() -> StringName:
	var weapon := _active_weapon
	if weapon == null and active_weapon_index >= 0 and active_weapon_index < weapons.size():
		weapon = weapons[active_weapon_index]
	return weapon.id if weapon != null else &""


## Stable IDs of every equipped weapon in swap order. This is a pure read; the
## recorded `weapon_ids` field is refreshed by apply_weapons/_setup_weapons.
func get_weapon_ids() -> Array[StringName]:
	var ids: Array[StringName] = []
	for weapon in weapons:
		ids.append(weapon.id if weapon != null else &"")
	return ids


## Stable ID of the active weapon skill set. A per-player override set keeps its
## own ID; an unregistered override returns an empty ID.
func get_active_skill_set_id() -> StringName:
	var active_set := skill_set
	if active_set == null \
		and active_weapon_index >= 0 and active_weapon_index < weapons.size():
		var weapon := weapons[active_weapon_index]
		if weapon != null:
			active_set = weapon.skills
	return active_set.id if active_set != null else &""


## Applies the account's body colour to the existing body material. A standalone
## editor body keeps its default; the game server sets this from the validated
## character identity before the client sees the world.
func set_body_color(color: Color) -> void:
	_base_body_color = color
	if _body_mat != null:
		_body_mat.albedo_color = color


## Captures only durable gameplay state for persistence. Combo counters,
## animation phases, input buffers, velocity, and other transient presentation
## state deliberately never appear here. Cooldown and dodge timers are converted
## to absolute Unix-millisecond deadlines so a restart does not restart them.
func capture_persistent_state(now_ms: int) -> Dictionary:
	var cooldowns := {}
	for weapon_index in range(weapons.size()):
		if weapon_index >= _weapon_cooldowns.size():
			continue
		var weapon: WeaponDef = weapons[weapon_index]
		if weapon == null or weapon.skills == null:
			continue
		var timers: Array = _weapon_cooldowns[weapon_index]
		for slot in range(mini(timers.size(), weapon.skills.skills.size())):
			var remaining := float(timers[slot])
			if remaining <= 0.001:
				continue
			var skill: SkillDef = weapon.skills.skills[slot]
			if skill == null or String(skill.id).is_empty():
				continue
			cooldowns[String(skill.id)] = now_ms + int(remaining * 1000.0)
	return {
		"health": snappedf(health, 0.1),
		"position": [
			snappedf(global_position.x, 0.01),
			snappedf(global_position.y, 0.01),
			snappedf(global_position.z, 0.01),
		],
		"equipped_weapon_id": String(get_active_weapon_id()),
		"skill_cooldowns": cooldowns,
		"dodge_charges": _dodge_charges,
		"dodge_recharge_at_ms": (
			now_ms + int(maxf(0.0, dodge_charge_time - _dodge_recharge_timer) * 1000.0)
			if _dodge_charges < dodge_max_charges
			else 0
		),
		"dodge_cooldown_at_ms": (
			now_ms + int(_dodge_cooldown * 1000.0) if _dodge_cooldown > 0.0 else 0
		),
		# Absolute time of the last hit dealt or taken. Offline restoration
		# replays the normal out-of-combat delay and regen rate from this
		# instant. `_combat_timer` counts seconds since that hit while alive.
		"last_combat_at_ms": (
			maxi(0, now_ms - int(maxf(0.0, _combat_timer) * 1000.0))
			if now_ms > 0
			else 0
		),
	}


## Restores durable state captured by `capture_persistent_state`. The equipped
## weapon is resolved through the validated registry; an unknown ID leaves the
## spawn loadout intact. Health is clamped to a live value because death and the
## dead archive are a separate ticket.
func apply_persistent_state(
	state: Dictionary, registry: ContentRegistry, now_ms: int
) -> void:
	var weapon_id := str(state.get("equipped_weapon_id", ""))
	if not weapon_id.is_empty() and registry != null:
		apply_content_loadout(registry, DEFAULT_WEAPON_IDS, StringName(weapon_id))

	var desired_health := float(state.get("health", max_health))
	if not is_finite(desired_health) or desired_health <= 0.0:
		desired_health = max_health
	# Offline out-of-combat regeneration. The last combat instant is absolute,
	# so the same delay and per-second rate used by `_tick_regen` apply to the
	# entire offline gap. A zero/unknown timestamp means the record predates
	# offline progression, and no time is invented. A dead value is never
	# regenerated here; temporary death already restores a living health value
	# before it is persisted.
	var last_combat_at := int(state.get("last_combat_at_ms", 0))
	var offline_seconds := 0.0
	if now_ms > 0 and last_combat_at > 0 and now_ms > last_combat_at:
		offline_seconds = float(now_ms - last_combat_at) / 1000.0
		if desired_health < max_health and offline_seconds > regen_delay:
			desired_health = minf(
				max_health,
				desired_health
					+ (offline_seconds - regen_delay) * regen_per_second
			)
	health = clampf(desired_health, 1.0, max_health)
	# Resume the out-of-combat timer where the offline gap left it instead of
	# restarting the full delay on every login. It never exceeds the delay, so
	# in-game regeneration continues the same rule from the spawn frame.
	_combat_timer = minf(offline_seconds, regen_delay)
	health_changed.emit(health, max_health)

	var position: Variant = state.get("position", [])
	if typeof(position) == TYPE_ARRAY and position.size() == 3:
		var restored := Vector3(
			float(position[0]), float(position[1]), float(position[2])
		)
		if restored.is_finite():
			global_position = restored
			velocity = Vector3.ZERO

	_dodge_charges = clampi(int(state.get("dodge_charges", dodge_max_charges)), 0, dodge_max_charges)
	var recharge_at := int(state.get("dodge_recharge_at_ms", 0))
	_dodge_recharge_timer = 0.0
	if _dodge_charges < dodge_max_charges and recharge_at > 0:
		# The stored value is the absolute completion time of the next charge.
		# No dodge can be spent while the character is offline, so every whole
		# charge interval that elapsed after that deadline also completed. This
		# lets a long offline gap, or a simulated time jump, refill more than
		# one charge without a burst beyond the maximum.
		var remaining := float(recharge_at - now_ms) / 1000.0
		if remaining > 0.0:
			_dodge_recharge_timer = clampf(
				dodge_charge_time - remaining, 0.0, maxf(dodge_charge_time, 0.0)
			)
		elif now_ms > 0 and dodge_charge_time > 0.0:
			var overdue_ms := float(now_ms - recharge_at)
			var interval_ms := dodge_charge_time * 1000.0
			var granted := 1 + int(overdue_ms / interval_ms)
			_dodge_charges = mini(
				dodge_max_charges, _dodge_charges + granted
			)
			if _dodge_charges < dodge_max_charges:
				_dodge_recharge_timer = fmod(overdue_ms, interval_ms) / 1000.0
	var cooldown_at := int(state.get("dodge_cooldown_at_ms", 0))
	_dodge_cooldown = maxf(0.0, float(cooldown_at - now_ms) / 1000.0)

	if is_node_ready() and not _weapon_cooldowns.is_empty():
		var deadlines: Variant = state.get("skill_cooldowns", {})
		if typeof(deadlines) == TYPE_DICTIONARY:
			for weapon_index in range(weapons.size()):
				if weapon_index >= _weapon_cooldowns.size():
					continue
				var weapon: WeaponDef = weapons[weapon_index]
				if weapon == null or weapon.skills == null:
					continue
				var timers: Array = _weapon_cooldowns[weapon_index]
				for slot in range(mini(timers.size(), weapon.skills.skills.size())):
					var skill: SkillDef = weapon.skills.skills[slot]
					if skill == null:
						continue
					var key := String(skill.id)
					if deadlines.has(key):
						timers[slot] = maxf(
							0.0, float(int(deadlines[key]) - now_ms) / 1000.0
						)
		_skill_cooldowns = _weapon_cooldowns[active_weapon_index]
		_emit_skill_state()

	_emit_dodge_state()


## Captures only the equipped weapon stable ID. The weapon list and its order
## stay content-defined and are not persisted.
func capture_loadout() -> PlayerLoadout:
	var loadout := PlayerLoadout.new()
	loadout.equipped_weapon_id = String(get_active_weapon_id())
	return loadout


## Restores a saved equipped weapon through one validated registry. A fresh body
## uses the content-defined default weapon list; a live body uses its existing
## list. Returns false and leaves every equipped weapon unchanged when the saved
## ID is unknown, padded, or the wrong type.
func restore_loadout(loadout: PlayerLoadout, registry: ContentRegistry) -> bool:
	if loadout == null or registry == null:
		return false
	var candidate_weapon_ids: Array = get_weapon_ids()
	if candidate_weapon_ids.is_empty():
		candidate_weapon_ids = DEFAULT_WEAPON_IDS
	var resolved := loadout.resolve(registry, candidate_weapon_ids)
	if resolved == null:
		return false
	apply_weapons(resolved.weapons, resolved.active_index)
	return true


func get_active_skill_slot() -> int:
	return _active_skill_slot


func is_carrying_enemies() -> bool:
	return not _skill_carried.is_empty()


func get_air_jumps_left() -> int:
	return _air_jumps_left


func is_air_slash_available() -> bool:
	return _air_slash_available


func is_airborne() -> bool:
	return not is_on_floor()


func get_aim_point() -> Vector3:
	return global_position + Vector3.UP * CHEST_HEIGHT


## The vertical slice an attack shape may reach, read by HitZone.
func get_vertical_hit_band() -> float:
	return vertical_hit_band


func _die() -> void:
	if state == State.DEAD:
		return
	state = State.DEAD
	_cancel_storm_aim()
	_cancel_skill()
	_cancel_air_slash()
	_cancel_attack()
	hit_zone.hide_zone()
	velocity = Vector3.ZERO
	collision_layer = 0
	collision_mask = 0
	visual.rotation.z = PI * 0.5
	if local_control:
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	died.emit()


func _shake(amount: float) -> void:
	_shake_amplitude = maxf(_shake_amplitude, amount)
	_shake_duration = 0.18
	_shake_time = _shake_duration
