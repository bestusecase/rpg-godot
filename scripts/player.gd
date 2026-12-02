class_name PlayerCharacter
extends CharacterBody3D

## Over-the-shoulder classless prototype actor body.
##
## This node owns the body: collision, health and regeneration, aim point,
## camera rig, the HitZone host, visual-node hosting, actor-level signals, and
## input sampling. It applies locomotion and physics, but the private
## `PlayerMoveSet` runtime owns the combat state machines.
##
## LMB: three-hit combo (greatsword arc, bow arrows, or unarmed)
## Shift: dodge with i-frames; hold through it to sprint
## 1-5: data-driven weapon skills from the equipped weapon
## I: local equipment screen (owned by LocalPresentation)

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
## Server-side storm placement. The dedicated server assigns the zone a stable
## actor identity, owns its ticks/lifetime, and announces it reliably.
signal storm_spawned(storm: Node)
signal hurt
signal died
## One equipment slot changed. The stable item ID is empty when the slot was
## emptied. The body refreshes its world appearance and presentation refreshes
## the sheet and hotbar from this signal.
signal equipment_changed(slot: int, item_id: StringName)
## The world appearance now matches the equipped loadout. Emitted after an
## in-flight action settles so the preview never gets ahead of the world model.
signal appearance_changed

## Canonical values live in CombatEnums; these mirror them for existing call
## sites. `tests/moveset_smoke` asserts the orders stay identical.
enum State { NORMAL, DODGE, SKILL, DEAD }
enum AttackPhase { WINDUP, ACTIVE, RECOVERY }
enum SkillPhase { WINDUP, CHARGE, ACTIVE, RECOVERY, HOP_UP, DROP, DIVE, IMPACT, LAUNCH, BURST }

const ENEMY_LAYER := 4
const WORLD_LAYER := 1
const CHEST_HEIGHT := 1.0
const ARROW_START_HEIGHT := 1.1

## Every character owns both content weapons from the start. They are resolved
## through the validated ContentRegistry by LevelSimulation before each player's
## _ready. The order is the content order used by the inventory.
const DEFAULT_WEAPON_IDS: Array[StringName] = [&"greatsword", &"bow"]
const DEFAULT_ACTIVE_WEAPON_ID := &"greatsword"
const UNARMED_PROFILE_ID := &"unarmed"

## The code-built starting wardrobe. Cosmetic IDs resolve through the validated
## content registry; the weapon slot is resolved through the owned weapon list.
const DEFAULT_EQUIPPED_ITEM_IDS := {
	EquipmentSlots.Slot.WEAPON: &"greatsword",
	EquipmentSlots.Slot.HELMET: &"travellers_hood",
	EquipmentSlots.Slot.CHEST: &"leather_jerkin",
	EquipmentSlots.Slot.LEGGINGS: &"cloth_leggings",
	EquipmentSlots.Slot.BOOTS: &"worn_boots",
	EquipmentSlots.Slot.OFF_HAND: &"wooden_buckler",
	EquipmentSlots.Slot.ACCESSORY_1: &"copper_ring",
	EquipmentSlots.Slot.ACCESSORY_2: &"wolf_fang_charm",
}

const ArrowProjectileScript = preload("res://scripts/arrow.gd")
const ArrowStormScript = preload("res://scripts/arrow_storm.gd")

## Runtime tuning copied from the validated PlayerTunables resource by
## apply_tunables before _ready. The content registry is the only source: the
## body deliberately has no exported or literal gameplay defaults, so an
## actor cannot enter the world with values a content pack never supplied.
var max_health: float

## Seconds without dealing or taking damage before health regenerates.
var regen_delay: float
## Health restored per second once regeneration begins.
var regen_per_second: float

## Every owned weapon. The active weapon supplies the combo profile, the five
## weapon skills, the air-attack mode, and the placeholder visual.
## apply_content_loadout fills it from stable IDs through the registry.
var weapons: Array[WeaponDef] = []
## Index into `weapons`, or -1 while the weapon slot is empty (unarmed).
var active_weapon_index := 0

## Stable IDs recorded for every owned weapon in content order. The simulation
## fills these from the validated registry before _ready.
var weapon_ids: Array[StringName] = []

## One stable item ID per character-sheet slot. Empty slots are legal. The
## unarmed state is an empty weapon slot, never an inventory item.
var equipped_item_ids: Dictionary = {}

## True while a local equipment screen owns modal input. Movement and sprint
## stay live; look, jump, dodge, attack, and skill inputs are suppressed.
var modal_input := false

## Retained for compatibility with existing tools and tests. Basic attacks
## never stun; the equipped weapon's profile is the actual source of truth.
var light_stun := 0.0
var finisher_stun := 0.0

var walk_speed: float
var sprint_speed: float
var acceleration: float
var air_control: float
var air_drag: float
var gravity: float
var mouse_sensitivity: float
var min_pitch_deg: float
var max_pitch_deg: float
var turn_speed: float

## Apex of the first jump from the ground.
var jump_height: float
## Extra apex added by the single midair jump.
var air_jump_height: float
var coyote_time: float
var jump_buffer_time: float
## Apex of a wall jump. A wall jump never refreshes the midair jump.
var wall_jump_height: float
## Horizontal speed away from the wall when a wall jump starts.
var wall_jump_push: float
## Minimum time between wall jumps, so one press cannot chain twice.
var wall_jump_cooldown_time: float

## The yaw/pitch pivot sits on the character so it never drifts across the
## screen while turning. The shoulder offset is applied to the arm instead.
var camera_height: float
var shoulder_offset: float
## Field of view while the right mouse button is held.
var zoom_fov: float
## Camera FOV change speed in degrees per second.
var zoom_speed: float

var dodge_distance: float
var dodge_duration: float
var dodge_iframes: float
var dodge_cooldown_time: float
## Number of stored dodges. One shared timer refills them one after another.
var dodge_max_charges: int
## Seconds to refill one dodge charge.
var dodge_charge_time: float
## Seconds spent easing the dodge's exit speed down into sprint speed when
## Shift is held. Zero keeps the instantaneous handoff.
var dodge_sprint_blend_time: float

## How far from the centre reticle an enemy can be and still count as aimed at.
var aim_assist_radius: float
var combo_window: float
var input_buffer_time: float
## Player melee attacks only reach targets within this vertical gap.
var vertical_hit_band: float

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

## Stable runtime binding key owned by RuntimeContentApplier. It is a content
## identity (`player_slot:0`), never a node path or engine instance ID.
var content_binding_key := ""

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
		if _moveset != null:
			return _moveset.get_skill_set()
		if _pending_skill_set != null:
			return _pending_skill_set
		if active_weapon_index >= 0 and active_weapon_index < weapons.size():
			var weapon := weapons[active_weapon_index]
			if weapon != null:
				return weapon.skills
		return null
	set(value):
		if _moveset != null:
			_moveset.set_skill_set(value)
		else:
			_pending_skill_set = value

## Read-only actor state. Combat state is owned by the move-set runtime.
var state: int:
	get:
		return _moveset.state if _moveset != null else State.NORMAL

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
## Time since the last hit dealt or received. Health regenerates once this
## exceeds regen_delay.
var _combat_timer := 0.0

var _pitch := 0.0
## Starting FOV captured from the scene; zoom returns here when RMB is released.
var _base_fov := 75.0

var _moveset: PlayerMoveSet
var _feedback: PlayerFeedback
var _appearance: CharacterAppearance
var _content: ContentRegistry
var _unarmed_profile: WeaponDef
var _equipment_initialized := false
var _pending_appearance := false
var _pending_skill_set: WeaponSkillSet
var _queued_intent: ActorIntent
var _bow_pivot: Node3D
var _body_material: StandardMaterial3D
var _base_body_color := Color(0.30, 0.45, 0.72)
var _storm_marker: Node3D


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
## player slot; there is no preload or code fallback.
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

	_content = registry
	_unarmed_profile = _build_unarmed_profile(registry.get_weapon("greatsword"))
	apply_weapons(resolved.weapons, resolved.active_index)
	if not _equipment_initialized:
		_initialize_starting_equipment(StringName(equipped))
	elif not equipped.is_empty():
		equipped_item_ids[EquipmentSlots.Slot.WEAPON] = StringName(equipped)
		_select_weapon_by_id(StringName(equipped))
	return true


## Replaces the equipped weapons and the active selection. Applying before the
## body enters the tree lets _ready observe the final loadout; applying to a
## live body cancels transient combat state and rebuilds the hotbar and visuals.
func apply_weapons(new_weapons: Array[WeaponDef], equipped_index := 0) -> void:
	weapons = new_weapons.duplicate()
	active_weapon_index = (
		-1 if equipped_index < 0 or weapons.is_empty()
		else clampi(equipped_index, 0, weapons.size() - 1)
	)
	# The new validated loadout owns every skill-set selection.
	_pending_skill_set = null
	_sync_weapon_ids()

	if not is_node_ready() or _moveset == null:
		return

	_ensure_unarmed_profile()
	_moveset.set_unarmed_weapon(_unarmed_profile)
	_moveset.apply_loadout(weapons, active_weapon_index)
	active_weapon_index = _moveset.get_active_weapon_index()
	_feedback.set_weapon(_moveset.get_active_weapon())
	_feedback.update_weapon_visuals()
	_refresh_appearance()


## Rebinds a live body to the same stable IDs in a newer validated registry.
## Health ratio, skill-cooldown progress, dodge recharge/gate progress, and the
## current state machine are preserved. The applier only calls this at a tick
## boundary after confirming the body has no in-flight attack, cast, or carry.
func rebind_content(registry: ContentRegistry) -> bool:
	if registry == null or not is_node_ready() or _moveset == null:
		return false
	var tunables: PlayerTunables = registry.get_player_tunables(String(tunables_id))
	if tunables == null:
		return false
	var was_unarmed := is_unarmed()
	var active_weapon_id := String(get_active_weapon_id())
	var resolution_weapon_id := (
		active_weapon_id if not active_weapon_id.is_empty()
		else String(DEFAULT_ACTIVE_WEAPON_ID)
	)
	var ids: Array = []
	for id in get_weapon_ids():
		ids.append(id)
	var resolved := registry.resolve_weapon_loadout(ids, resolution_weapon_id)
	if not resolved.is_valid():
		return false

	var health_ratio := health / max_health if max_health > 0.0 else 1.0
	var old_charge_time := dodge_charge_time
	var old_dodge_cooldown_time := dodge_cooldown_time
	apply_tunables(tunables)
	health = clampf(health_ratio * max_health, 0.0, max_health)

	_content = registry
	_unarmed_profile = _build_unarmed_profile(registry.get_weapon("greatsword"))
	weapons = resolved.weapons.duplicate()
	active_weapon_index = -1 if was_unarmed else resolved.active_index
	_sync_weapon_ids()
	_moveset.set_unarmed_weapon(_unarmed_profile)
	_moveset.rebind_weapons(
		weapons, active_weapon_index, old_charge_time, old_dodge_cooldown_time
	)
	if was_unarmed:
		equipped_item_ids.erase(EquipmentSlots.Slot.WEAPON)
	else:
		equipped_item_ids[EquipmentSlots.Slot.WEAPON] = StringName(
			get_active_weapon_id()
		)
	if _feedback != null:
		_feedback.set_weapon(_moveset.get_active_weapon())
		_feedback.update_weapon_visuals()
	_refresh_appearance()
	health_changed.emit(health, max_health)
	skill_set_changed.emit(skill_set)
	_moveset.emit_skill_state()
	_moveset.emit_dodge_state()
	return true


func _ready() -> void:
	health = max_health
	_sync_weapon_selection()
	_ensure_unarmed_profile()
	_setup_visuals()
	_feedback = PlayerFeedback.new(
		self, visual, sword_pivot, _bow_pivot, camera, _body_material
	)
	_feedback.set_body_color(_base_body_color)
	_moveset = PlayerMoveSet.new(self)
	_moveset.health_tick = _tick_regen
	_moveset.set_unarmed_weapon(_unarmed_profile)
	_connect_move_set()
	_feedback.bind(_moveset)
	_moveset.setup(weapons, active_weapon_index)
	if _pending_skill_set != null:
		_moveset.set_skill_set(_pending_skill_set)
		_pending_skill_set = null
	_feedback.set_weapon(_moveset.get_active_weapon())
	_feedback.update_weapon_visuals()
	_refresh_appearance()

	camera_yaw.position = Vector3(0.0, camera_height, 0.0)
	spring_arm.position = Vector3(shoulder_offset, 0.0, 0.0)
	camera_pitch.rotation.x = _pitch
	_base_fov = camera.fov
	camera.current = local_control
	if local_control and DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	health_changed.emit(health, max_health)
	_moveset.emit_skill_state()
	_moveset.emit_dodge_state()


func _connect_move_set() -> void:
	_moveset.attack_event.connect(_on_attack_event)
	_moveset.skill_event.connect(_on_skill_event)
	_moveset.hit_event.connect(_on_hit_event)
	_moveset.skill_state_changed.connect(_on_skill_state_changed)
	_moveset.dodge_state_changed.connect(_on_dodge_state_changed)
	_moveset.storm_target_changed.connect(_on_storm_target_changed)
	_moveset.weapon_changed.connect(_on_weapon_changed)
	_moveset.skill_set_changed.connect(_on_skill_set_changed)


func _on_attack_event(index: int, kind: String) -> void:
	attack_started.emit(index, kind)


func _on_skill_event(skill_id: String, behavior: int) -> void:
	skill_started.emit(skill_id, behavior)


func _on_hit_event(kind: String) -> void:
	_combat_timer = 0.0
	hit_landed.emit(kind)


func _on_skill_state_changed(ratios: Array[float], remaining: Array[float]) -> void:
	skill_state_changed.emit(ratios, remaining)


func _on_dodge_state_changed(charges: int, maximum: int, ratio: float) -> void:
	dodge_state_changed.emit(charges, maximum, ratio)


func _on_storm_target_changed(valid: bool) -> void:
	storm_target_changed.emit(valid)


func _on_weapon_changed(_weapon: WeaponDef) -> void:
	active_weapon_index = _moveset.get_active_weapon_index()


func _on_skill_set_changed(new_set: WeaponSkillSet) -> void:
	skill_set_changed.emit(new_set)


func _sync_weapon_selection() -> void:
	if equipped_item_ids.has(EquipmentSlots.Slot.WEAPON):
		active_weapon_index = _weapon_index_for_id(
			StringName(equipped_item_ids[EquipmentSlots.Slot.WEAPON])
		)
	elif _equipment_initialized:
		active_weapon_index = -1
	elif not weapons.is_empty():
		active_weapon_index = clampi(active_weapon_index, 0, weapons.size() - 1)
	else:
		active_weapon_index = -1
	_sync_weapon_ids()


func _weapon_index_for_id(weapon_id: StringName) -> int:
	for index in weapons.size():
		if weapons[index] != null and weapons[index].id == weapon_id:
			return index
	return -1


func _sync_weapon_ids() -> void:
	weapon_ids.clear()
	for weapon in weapons:
		weapon_ids.append(weapon.id if weapon != null else &"")


func _setup_visuals() -> void:
	_appearance = CharacterAppearance.new(visual)
	_appearance.set_body_color(_base_body_color)
	_body_material = _appearance.body_material
	sword_pivot = _appearance.sword_pivot
	_bow_pivot = _appearance.bow_pivot


func _unhandled_input(event: InputEvent) -> void:
	if not local_control:
		return
	# The equipment screen owns Esc and the cursor while it is open, and the
	# mouse must never rotate the frozen camera behind it.
	if modal_input:
		return
	if event.is_action_pressed("ui_cancel") and state != State.DEAD:
		get_viewport().set_input_as_handled()
		if _moveset != null and _moveset.is_storm_aiming():
			_moveset.cancel_storm_aim()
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
	var zooming := local_control and not modal_input and state != State.DEAD \
		and Input.is_action_pressed("zoom")
	var target_fov := zoom_fov if zooming else _base_fov
	camera.fov = move_toward(camera.fov, target_fov, zoom_speed * delta)

	if _feedback != null:
		_feedback.tick(delta)


func _physics_process(delta: float) -> void:
	# The server applies the newest replicated command at 30 Hz while bodies
	# tick at 60 Hz. Latch button edges once per tick even while dead so a
	# press cannot carry over to a later life.
	if input_state != null and not local_control:
		input_state.begin_tick()

	if _moveset == null:
		return
	if _moveset.state == State.DEAD:
		return

	_moveset.tick(_build_intent(), delta)
	_settle_pending_appearance()
	# The host owns visibility. It asks the live phase's domain verb every tick,
	# so cancels, death, and overlapping attack windows cannot leave a stale
	# volume. HitZone caches by the full shape, so repeated ticks are cheap.
	_sync_hit_zone()


## Builds one tick of input for the move set. Local play samples the keyboard and
## mouse; a command-owned body samples the sequenced stream. Tests may queue the
## same plain value through `submit_intent`.
func _build_intent() -> ActorIntent:
	if _queued_intent != null:
		var queued := _queued_intent
		_queued_intent = null
		if not queued.has_aim:
			queued.aim_yaw = camera_yaw.rotation.y
			queued.aim_pitch = camera_pitch.rotation.x
			queued.has_aim = true
		return queued

	var intent := ActorIntent.new()
	intent.move = _input_dir()
	if modal_input:
		# Movement and sprint stay live while the sheet is open. Camera look and
		# every combat verb are suppressed before they reach the move set.
		intent.aim_yaw = camera_yaw.rotation.y
		intent.aim_pitch = camera_pitch.rotation.x
		intent.has_aim = true
		if _action_pressed(&"dodge"):
			intent.hold_action(&"dodge")
		return intent
	if input_state != null and not local_control:
		intent.aim_yaw = input_state.look_yaw
		intent.aim_pitch = input_state.look_pitch
	else:
		intent.aim_yaw = camera_yaw.rotation.y
		intent.aim_pitch = camera_pitch.rotation.x
	intent.has_aim = true
	for action in ActorIntent.ACTIONS:
		if _action_just_pressed(action):
			intent.press_action(action)
		if _action_pressed(action):
			intent.hold_action(action)
	return intent


## Scenario seam: scripts can submit the same ActorIntent a player generates.
## The intent is consumed by the next physics tick.
func submit_intent(intent: ActorIntent) -> void:
	_queued_intent = intent


## The host owns visibility. It asks for the live phase's domain verb every
## tick, so cancels, death, and overlapping attack windows cannot leave a stale
## volume. One volume per actor means an overlapping air slash and ground combo
## must agree on which active window owns the visual. The ground attack wins
## because it can only begin after the air slash has started. Projectile attacks
## and their skills are deliberately left to their own projectiles and storm
## zones.
func _sync_hit_zone() -> void:
	var snap := _moveset.get_combat_snapshot()
	if snap.state == State.DEAD:
		hit_zone.hide_zone()
		return
	if snap.attack_active and snap.attack_phase == AttackPhase.ACTIVE:
		var weapon := _moveset.get_attack_weapon()
		if weapon != null and weapon.attack_mode == WeaponDef.AttackMode.MELEE_ARC:
			var attack := HitZone.WeaponAttack.FINISHER if snap.attack_index == 2 \
				else HitZone.WeaponAttack.LIGHT
			hit_zone.show_weapon_attack(weapon, attack, snap.attack_dir)
			return
	if snap.air_slash_active and snap.air_slash_phase == AttackPhase.ACTIVE:
		var weapon := _moveset.get_air_slash_weapon()
		if weapon != null:
			hit_zone.show_weapon_attack(
				weapon,
				HitZone.WeaponAttack.AIR_SLASH,
				snap.air_slash_dir
			)
			return
	if snap.state == State.SKILL:
		var skill := _skill_at(snap.skill_slot)
		if skill != null:
			match skill.behavior:
				SkillDef.Behavior.JUMP_SLAM:
					if snap.skill_phase == SkillPhase.IMPACT:
						hit_zone.show_skill(skill, snap.skill_dir)
						return
				SkillDef.Behavior.DASH, SkillDef.Behavior.RADIAL, \
				SkillDef.Behavior.OVERHEAD, SkillDef.Behavior.CHARGED_ARC:
					if snap.skill_phase == SkillPhase.ACTIVE:
						hit_zone.show_skill(skill, snap.skill_dir)
						return
	hit_zone.hide_zone()


func _skill_at(slot: int) -> SkillDef:
	var set := skill_set
	if set == null or slot < 0 or slot >= set.skills.size():
		return null
	return set.skills[slot]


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


func take_damage(
	amount: float, _from_position: Vector3 = Vector3.ZERO, cause: String = "combat"
) -> void:
	if state == State.DEAD or _moveset.invuln_timer > 0.0 or invulnerable:
		return

	death_cause = cause if not cause.is_empty() else "combat"
	health = maxf(health - amount, 0.0)
	_combat_timer = 0.0
	health_changed.emit(health, max_health)
	_moveset.notify_actor_damaged()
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
	return _moveset != null and _moveset.is_attacking()


func get_active_weapon() -> WeaponDef:
	if _moveset != null:
		return _moveset.get_active_weapon()
	if is_unarmed():
		return _unarmed_profile
	return _fallback_weapon()


func _fallback_weapon() -> WeaponDef:
	if active_weapon_index >= 0 and active_weapon_index < weapons.size():
		return weapons[active_weapon_index]
	return null


## Stable ID of the equipped weapon. Empty while unarmed. Readable before
## _ready because the simulation's content loadout may be inspected before the
## body enters the tree.
func get_active_weapon_id() -> StringName:
	if is_unarmed():
		return &""
	if _moveset != null:
		return _moveset.get_active_weapon_id()
	var weapon := _fallback_weapon()
	return weapon.id if weapon != null else &""


## Stable IDs of every owned weapon in content order. This is a pure read; the
## recorded `weapon_ids` field is refreshed by apply_weapons/_sync_weapon_selection.
func get_weapon_ids() -> Array[StringName]:
	var ids: Array[StringName] = []
	for weapon in weapons:
		ids.append(weapon.id if weapon != null else &"")
	return ids


## Stable ID of the active weapon skill set. A per-player override set keeps its
## own ID; an unregistered override returns an empty ID.
func get_active_skill_set_id() -> StringName:
	if is_unarmed():
		return &""
	var active_set := skill_set
	if active_set == null \
		and active_weapon_index >= 0 and active_weapon_index < weapons.size():
		var weapon := weapons[active_weapon_index]
		if weapon != null:
			active_set = weapon.skills
	return active_set.id if active_set != null else &""


# --- Equipment -------------------------------------------------------------

## True while the weapon slot is empty. The move set then runs the code-built
## unarmed profile, which is never an owned inventory item.
func is_unarmed() -> bool:
	if _moveset != null:
		return _moveset.get_active_weapon_index() < 0
	return active_weapon_index < 0


## Stable item ID in one character-sheet slot, or an empty ID when it is empty.
func get_equipped_item_id(slot: int) -> StringName:
	if not equipped_item_ids.has(slot):
		return &""
	return StringName(equipped_item_ids[slot])


## Resolved WeaponDef or EquipmentDef in one slot, or null when empty.
func get_equipped_item(slot: int) -> Resource:
	var item_id := get_equipped_item_id(slot)
	if item_id.is_empty():
		return null
	if slot == EquipmentSlots.Slot.WEAPON:
		var index := _weapon_index_for_id(item_id)
		return weapons[index] if index >= 0 else null
	return _equipment_for_id(item_id)


## Cosmetic definitions keyed by character slot, for the appearance builder.
func get_equipped_cosmetics_by_slot() -> Dictionary:
	var result := {}
	for slot in EquipmentSlots.ALL:
		if slot == EquipmentSlots.Slot.WEAPON:
			continue
		var item := get_equipped_item(slot)
		if item is EquipmentDef:
			result[slot] = item
	return result


## Owned items not currently equipped. Sorted by the fixed character-sheet slot
## order, then by content order inside that slot.
func get_inventory_items() -> Array:
	var entries: Array[Dictionary] = []
	for index in weapons.size():
		var weapon := weapons[index]
		if weapon == null or _find_equipped_slot(weapon.id) >= 0:
			continue
		entries.append({
			"item": weapon,
			"slot": EquipmentSlots.Slot.WEAPON,
			"content_order": index,
		})
	if _content != null:
		var catalogue := _content.get_equipment_catalogue()
		for index in catalogue.size():
			var equipment: EquipmentDef = catalogue[index]
			if equipment == null or _find_equipped_slot(equipment.id) >= 0:
				continue
			entries.append({
				"item": equipment,
				"slot": (
					EquipmentSlots.Slot.ACCESSORY_1
					if EquipmentSlots.is_accessory(equipment.slot)
					else equipment.slot
				),
				"content_order": index,
			})

	entries.sort_custom(
		func(left: Dictionary, right: Dictionary) -> bool:
			var left_order := EquipmentSlots.sort_order(int(left["slot"]))
			var right_order := EquipmentSlots.sort_order(int(right["slot"]))
			if left_order == right_order:
				return int(left["content_order"]) < int(right["content_order"])
			return left_order < right_order
	)
	var items: Array = []
	for entry in entries:
		items.append(entry["item"])
	return items


## Off-hand items are inactive while a two-handed weapon is equipped. The rule
## is derived, so unequipping the weapon reactivates the same item in place.
func is_off_hand_active() -> bool:
	var weapon := get_active_weapon()
	return weapon == null or not weapon.two_handed


## Equips an owned item. Accessories fill the first empty accessory slot; any
## other item fills its own character slot, returning the previous item to the
## derived inventory. Failure leaves the equipped state untouched.
func equip_item(item_id: StringName) -> EquipmentResult:
	var id := StringName(item_id)
	var item_slot := _item_slot_for(id)
	if item_slot < 0:
		return EquipmentResult.failure(
			EquipmentResult.Code.UNKNOWN_ITEM,
			"Unknown equipment item '%s'." % String(id)
		)
	if not _owns_item(id):
		return EquipmentResult.failure(
			EquipmentResult.Code.NOT_OWNED,
			"You do not own '%s'." % String(id)
		)

	var already_equipped := _find_equipped_slot(id)
	if already_equipped >= 0:
		return EquipmentResult.success(already_equipped, id)

	var target_slot := item_slot
	if EquipmentSlots.is_accessory(item_slot):
		target_slot = _first_empty_accessory_slot()
		if target_slot < 0:
			return EquipmentResult.failure(
				EquipmentResult.Code.ACCESSORIES_FULL,
				"Both accessory slots are full — unequip one first."
			)
	if not EquipmentSlots.accepts(item_slot, target_slot):
		return EquipmentResult.failure(
			EquipmentResult.Code.WRONG_SLOT,
			"'%s' cannot go in the %s slot."
				% [String(id), EquipmentSlots.slot_name(target_slot)]
		)

	equipped_item_ids[target_slot] = id
	if target_slot == EquipmentSlots.Slot.WEAPON:
		_select_weapon_by_id(id)
	var message := ""
	if target_slot == EquipmentSlots.Slot.OFF_HAND and not is_off_hand_active():
		message = "Off-hand item is inactive while a two-handed weapon is equipped."
	_emit_equipment_change(target_slot, id)
	return EquipmentResult.success(target_slot, id, message)


## Empties one slot. An empty weapon slot enters unarmed; every other slot
## simply removes its cosmetic appearance.
func unequip_slot(slot: int) -> EquipmentResult:
	if not EquipmentSlots.ALL.has(slot):
		return EquipmentResult.failure(
			EquipmentResult.Code.WRONG_SLOT, "Unknown equipment slot %d." % slot
		)
	var id := get_equipped_item_id(slot)
	if id.is_empty():
		return EquipmentResult.failure(
			EquipmentResult.Code.EMPTY_SLOT,
			"The %s slot is already empty." % EquipmentSlots.slot_name(slot)
		)

	equipped_item_ids.erase(slot)
	if slot == EquipmentSlots.Slot.WEAPON:
		_select_unarmed()
	_emit_equipment_change(slot, &"")
	return EquipmentResult.success(slot, &"")


func set_modal_input(enabled: bool) -> void:
	modal_input = enabled


## True while the current attack or skill still owns the old weapon profile.
## The presentation layer defers the visible weapon swap until it settles.
func should_defer_weapon_visuals() -> bool:
	return _moveset != null and _moveset.has_in_flight_action()


func _initialize_starting_equipment(equipped_weapon_id: StringName) -> void:
	equipped_item_ids.clear()
	for slot in EquipmentSlots.ALL:
		var default_id: StringName = DEFAULT_EQUIPPED_ITEM_IDS.get(slot, &"")
		if slot == EquipmentSlots.Slot.WEAPON:
			if not equipped_weapon_id.is_empty():
				default_id = equipped_weapon_id
			if _weapon_index_for_id(default_id) >= 0:
				equipped_item_ids[slot] = default_id
		elif not default_id.is_empty() and _equipment_for_id(default_id) != null:
			equipped_item_ids[slot] = default_id
	_equipment_initialized = true
	_sync_weapon_selection()


func _ensure_unarmed_profile() -> void:
	if _unarmed_profile != null or _content == null:
		return
	_unarmed_profile = _build_unarmed_profile(_content.get_weapon("greatsword"))


## The unarmed profile is code-built from the validated greatsword template. A
## body without validated content gets no unarmed profile and no guessed values.
func _build_unarmed_profile(template: WeaponDef) -> WeaponDef:
	if template == null:
		return null
	var profile := WeaponDef.new()
	profile.id = UNARMED_PROFILE_ID
	profile.display_name = "Unarmed"
	profile.visual_style = WeaponDef.VisualStyle.NONE
	profile.attack_mode = WeaponDef.AttackMode.MELEE_ARC
	profile.air_mode = WeaponDef.AirMode.AIR_SLASH
	profile.two_handed = false
	profile.light_range = template.light_range
	profile.finisher_range = template.finisher_range
	profile.light_windup = template.light_windup
	profile.light_active = template.light_active
	profile.light_recovery = template.light_recovery
	profile.finisher_windup = template.finisher_windup
	profile.finisher_active = template.finisher_active
	profile.finisher_recovery = template.finisher_recovery
	profile.light_strafe_multiplier = template.light_strafe_multiplier
	profile.light_stun = template.light_stun
	profile.finisher_stun = template.finisher_stun
	profile.finisher_knockback = template.finisher_knockback
	profile.light_knockback = template.light_knockback
	profile.air_slash_stun = template.air_slash_stun
	profile.air_slash_knockback = template.air_slash_knockback
	profile.air_slash_range = template.air_slash_range
	profile.air_slash_arc_degrees = template.air_slash_arc_degrees
	profile.air_slash_windup = template.air_slash_windup
	profile.air_slash_active = template.air_slash_active
	profile.air_slash_recovery = template.air_slash_recovery

	profile.light1_damage = 6.0
	profile.light2_damage = 7.0
	profile.finisher_damage = 17.5
	profile.air_slash_damage = 6.0

	var empty_skills := WeaponSkillSet.new()
	empty_skills.id = &""
	empty_skills.display_name = "Unarmed"
	empty_skills.skills = []
	profile.skills = empty_skills
	return profile


## Public slot-compatibility probe: weapons only fit the weapon slot, off-hand
## cosmetics only fit the off-hand slot, and accessories fit either accessory.
func can_equip_item_in_slot(item_id: StringName, slot: int) -> bool:
	var item_slot := _item_slot_for(item_id)
	return item_slot >= 0 and _owns_item(item_id) \
		and EquipmentSlots.accepts(item_slot, slot)


func _item_slot_for(item_id: StringName) -> int:
	if _weapon_index_for_id(item_id) >= 0:
		return EquipmentSlots.Slot.WEAPON
	var equipment := _equipment_for_id(item_id)
	return equipment.slot if equipment != null else -1


func _equipment_for_id(item_id: StringName) -> EquipmentDef:
	if _content == null:
		return null
	return _content.get_equipment(String(item_id))


func _owns_item(item_id: StringName) -> bool:
	return _weapon_index_for_id(item_id) >= 0 or _equipment_for_id(item_id) != null


func _find_equipped_slot(item_id: StringName) -> int:
	for slot in EquipmentSlots.ALL:
		if get_equipped_item_id(slot) == item_id:
			return slot
	return -1


func _first_empty_accessory_slot() -> int:
	for slot in EquipmentSlots.ACCESSORY_SLOTS:
		if get_equipped_item_id(slot).is_empty():
			return slot
	return -1


func _select_weapon_by_id(weapon_id: StringName) -> void:
	var index := _weapon_index_for_id(weapon_id)
	if index < 0:
		return
	active_weapon_index = index
	if _moveset != null:
		_moveset.select_weapon(index)


func _select_unarmed() -> void:
	active_weapon_index = -1
	if _moveset != null:
		_moveset.select_unarmed()


func _emit_equipment_change(slot: int, item_id: StringName) -> void:
	equipment_changed.emit(slot, item_id)
	if should_defer_weapon_visuals():
		_pending_appearance = true
		return
	if slot == EquipmentSlots.Slot.WEAPON and _feedback != null:
		_feedback.set_weapon(get_active_weapon())
		_feedback.update_weapon_visuals()
	_refresh_appearance()


func _refresh_appearance() -> void:
	if _appearance == null:
		return
	_appearance.rebuild(
		get_active_weapon(), get_equipped_cosmetics_by_slot(), is_off_hand_active()
	)
	appearance_changed.emit()


## Applies a weapon appearance that was deferred until the in-flight attack or
## skill settled. The move set already used the new profile for new actions.
func _settle_pending_appearance() -> void:
	if not _pending_appearance:
		return
	if should_defer_weapon_visuals():
		return
	_pending_appearance = false
	if _feedback != null:
		_feedback.set_weapon(get_active_weapon())
		_feedback.update_weapon_visuals()
	_refresh_appearance()


## Applies the account's body colour to the existing body material. A standalone
## editor body keeps its default; the game server sets this from the validated
## character identity before the client sees the world.
func get_body_color() -> Color:
	return _base_body_color


func set_body_color(color: Color) -> void:
	_base_body_color = color
	if _appearance != null:
		_appearance.set_body_color(color)
	if _feedback != null:
		_feedback.set_body_color(color)
	elif _body_material != null:
		_body_material.albedo_color = color


func get_skill_ratios() -> Array[float]:
	return _moveset.get_skill_ratios() if _moveset != null else []


func get_skill_remaining() -> Array[float]:
	return _moveset.get_skill_remaining() if _moveset != null else []


func get_dodge_charges() -> int:
	return _moveset.get_dodge_charges() if _moveset != null else 0


## Progress of the next charge, 0..1. Full charges report 1.0 because no
## recharge is pending.
func get_dodge_recharge_ratio() -> float:
	return _moveset.get_dodge_recharge_ratio() if _moveset != null else 1.0


func get_active_skill_slot() -> int:
	return _moveset.get_active_skill_slot() if _moveset != null else -1


func is_carrying_enemies() -> bool:
	return _moveset != null and _moveset.is_carrying_enemies()


## The player body is the only carry authority. It lifts live enemy bodies and
## rejects every other actor kind, including another player. The dedicated
## server never accepts a carry target from a client command, so this guard is
## the last line of defense for a future caller that bypasses the intent stream.
func try_carry_target(target: Node) -> bool:
	if target == null or target == self or not is_instance_valid(target):
		return false
	if not target is EnemyCharacter:
		return false
	var enemy := target as EnemyCharacter
	if not enemy.is_alive():
		return false
	return enemy.begin_carry(self)


func is_air_slash_available() -> bool:
	return _moveset.is_air_slash_available() if _moveset != null else false


func is_storm_aiming() -> bool:
	return _moveset != null and _moveset.is_storm_aiming()


## Authoritative skill cooldowns/charges for the replicated actor record. Pure
## read; the move-set runtime owns every value.
func get_network_skill_state() -> Array:
	return _moveset.get_network_skill_state() if _moveset != null else []


func get_network_dodge_state() -> Dictionary:
	return _moveset.get_network_dodge_state() if _moveset != null else {}


func get_network_cast_state() -> Dictionary:
	return _moveset.get_network_cast_state() if _moveset != null else {}


func get_air_jumps_left() -> int:
	return _moveset.get_air_jumps_left() if _moveset != null else 0


func get_aim_point() -> Vector3:
	return global_position + Vector3.UP * CHEST_HEIGHT


## The vertical slice an attack shape may reach, read by HitZone.
func get_vertical_hit_band() -> float:
	return vertical_hit_band


func get_base_fov() -> float:
	return _base_fov


# --- Combat snapshot and scenario verbs ------------------------------------

## One read-only view of actor and combat state. Returns a fresh copy, so
## mutating it can never change live combat state.
func get_combat_snapshot() -> CombatSnapshot:
	if _moveset == null:
		var empty := CombatSnapshot.new()
		empty.health = health
		empty.max_health = max_health
		empty.combat_timer = _combat_timer
		empty.pitch = _pitch
		return empty
	return _moveset.get_combat_snapshot()


## One scenario reset for tests and reset flows. Returns the actor to a live,
## normal, fully charged dodge state, clears action phases, buffers, storm
## aiming, invulnerability, and cooldowns. It does not teleport, swap weapons,
## or change the active skill set.
func reset_scenario(health_value := -1.0) -> void:
	if health_value >= 0.0:
		health = health_value
	_combat_timer = 0.0
	_moveset.reset_scenario()


## Cancels transient action state without touching dodge charges or cooldowns.
func cancel_actions() -> void:
	if _moveset != null:
		_moveset.cancel_actions()


func clear_invulnerability() -> void:
	if _moveset != null:
		_moveset.clear_invulnerability()


## Absolute aim in world yaw/pitch. Tests use this instead of mouse deltas.
func set_aim(yaw: float, pitch: float) -> void:
	camera_yaw.rotation.y = yaw
	_pitch = clampf(
		pitch, deg_to_rad(min_pitch_deg), deg_to_rad(max_pitch_deg)
	)
	camera_pitch.rotation.x = _pitch


## Scenario staging: starts the real attack machine at a specific combo step.
func begin_attack(index: int) -> void:
	if _moveset != null:
		_moveset.begin_attack(index)


## Scenario staging for cooldown assertions that need a fast reset of one slot.
func set_skill_cooldown(slot: int, seconds: float) -> void:
	if _moveset != null:
		_moveset.set_skill_cooldown(slot, seconds)


func set_dodge_cooldown(seconds: float) -> void:
	if _moveset != null:
		_moveset.set_dodge_cooldown(seconds)


## Scenario/content seam: restores the shared dodge charge and timer state
## without touching cooldowns or any other action phase.
func stage_dodge_state(charges: int, recharge_timer: float, cooldown: float) -> void:
	if _moveset != null:
		_moveset.restore_dodge_state(charges, recharge_timer, cooldown)


## Fraction of the post-dodge gate still remaining. Content updates preserve
## this fraction when the gate duration changes.
func get_dodge_gate_progress() -> float:
	if _moveset == null or dodge_cooldown_time <= 0.0:
		return 0.0
	return clampf(_moveset.dodge_cooldown / dodge_cooldown_time, 0.0, 1.0)


func stage_air_state(
	jumps_left: int,
	coyote: float = 0.0,
	buffer: float = 0.0,
	wall_cooldown: float = 0.0
) -> void:
	if _moveset != null:
		_moveset.stage_air_state(jumps_left, coyote, buffer, wall_cooldown)


## Scenario staging for regeneration tests.
func set_out_of_combat_time(seconds: float) -> void:
	_combat_timer = seconds


func get_out_of_combat_time() -> float:
	return _combat_timer


# --- Body protocol for the move-set runtime -------------------------------

func apply_aim(yaw: float, pitch: float) -> void:
	set_aim(yaw, pitch)


func get_aim_yaw() -> float:
	return camera_yaw.rotation.y


func get_pitch() -> float:
	return _pitch


func get_combat_timer() -> float:
	return _combat_timer


func is_sword_visible() -> bool:
	return sword_pivot.visible


func is_bow_visible() -> bool:
	return _bow_pivot != null and _bow_pivot.visible


func flat_aim_forward() -> Vector3:
	var forward := -camera_yaw.global_transform.basis.z
	forward.y = 0.0
	return forward.normalized()


func aim_forward_3d() -> Vector3:
	return (-camera_pitch.global_transform.basis.z).normalized()


func flat_right() -> Vector3:
	var right := camera_yaw.global_transform.basis.x
	right.y = 0.0
	return right.normalized()


func aim_ray_origin() -> Vector3:
	var viewport_size := get_viewport().get_visible_rect().size
	return camera.project_ray_origin(viewport_size * 0.5)


func aim_ray_dir() -> Vector3:
	var viewport_size := get_viewport().get_visible_rect().size
	return camera.project_ray_normal(viewport_size * 0.5).normalized()


func get_enemy_targets() -> Array:
	return get_tree().get_nodes_in_group("enemies")


func query_weapon_attack(
	weapon: WeaponDef, attack: int, dir: Vector3, targets: Array
) -> Array[Dictionary]:
	return hit_zone.query_weapon_attack(weapon, attack, dir, targets)


func query_skill(
	skill: SkillDef, dir: Vector3, targets: Array
) -> Array[Dictionary]:
	return hit_zone.query_skill(skill, dir, targets)


func world_ray(
	from: Vector3, to: Vector3, mask: int, exclude: Array = []
) -> Dictionary:
	var query := PhysicsRayQueryParameters3D.create(from, to, mask)
	query.collide_with_bodies = true
	query.collide_with_areas = false
	if not exclude.is_empty():
		query.exclude = exclude
	return get_world_3d().direct_space_state.intersect_ray(query)


func shape_blocked(
	shape: Shape3D, xform: Transform3D, mask: int, exclude: Array = []
) -> bool:
	var params := PhysicsShapeQueryParameters3D.new()
	params.shape = shape
	params.transform = xform
	params.collision_mask = mask
	if not exclude.is_empty():
		params.exclude = exclude
	return not get_world_3d().direct_space_state.intersect_shape(params, 1).is_empty()


func get_collision_rid() -> RID:
	return get_rid()


## Applies one locomotion request. This is the actor's single owner of gravity
## and CharacterBody motion; the move set only describes the request.
func apply_locomotion(request: ActorLocomotion, delta: float) -> void:
	if not request.preserve_planar:
		velocity.x = request.planar_velocity.x
		velocity.z = request.planar_velocity.z
	match request.vertical:
		ActorLocomotion.Vertical.SET:
			velocity.y = request.vertical_velocity
		ActorLocomotion.Vertical.GRAVITY:
			velocity.y = maxf(velocity.y - gravity * delta, -40.0)

	match request.mode:
		ActorLocomotion.Mode.SLIDE:
			move_and_slide()
		ActorLocomotion.Mode.DASH:
			_dash_motion(request.dash_dir, request.dash_step)
		_:
			pass


## Collide-and-slide dash step: a glancing wall or platform lip redirects the
## dash instead of cancelling it. A head-on wall still stops forward progress.
func _dash_motion(dir: Vector3, step: float) -> void:
	var motion := dir * step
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


func spawn_arrow(config: Dictionary) -> Node:
	var arrow = ArrowProjectileScript.new()
	arrow.content_id = config.get("content_id", &"")
	arrow.direction = config.get("direction", Vector3.FORWARD)
	arrow.speed = config.get("speed", 0.0)
	arrow.lifetime = config.get("lifetime", 0.0)
	arrow.damage = config.get("damage", 0.0)
	arrow.stun_time = config.get("stun_time", 0.0)
	arrow.knockback_speed = config.get("knockback_speed", 0.0)
	arrow.hit_kind = config.get("hit_kind", "light")
	arrow.pierce = config.get("pierce", false)
	arrow.attacker = self
	get_parent().add_child(arrow)
	arrow.global_position = global_position + Vector3.UP * ARROW_START_HEIGHT
	projectile_spawned.emit(arrow)
	return arrow


func spawn_arrow_storm(skill: SkillDef, position: Vector3) -> Node:
	var zone = ArrowStormScript.new()
	zone.configure(skill)
	zone.attacker = self
	get_parent().add_child(zone)
	zone.global_position = position
	storm_spawned.emit(zone)
	return zone


func show_storm_marker(radius: float, visible: bool, position: Vector3) -> void:
	if _storm_marker != null and is_instance_valid(_storm_marker):
		_storm_marker.visible = visible
		if visible:
			_storm_marker.global_position = position
		return
	if not visible:
		return

	_storm_marker = Node3D.new()
	_storm_marker.name = "StormMarker"
	var mesh_instance := MeshInstance3D.new()
	var torus := TorusMesh.new()
	torus.inner_radius = maxf(radius - 0.14, 0.01)
	torus.outer_radius = radius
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
	_storm_marker.visible = visible
	get_parent().add_child(_storm_marker)
	if visible:
		_storm_marker.global_position = position


func free_storm_marker() -> void:
	if _storm_marker != null and is_instance_valid(_storm_marker):
		_storm_marker.queue_free()
	_storm_marker = null


## Called by arrows when a shot lands so hitstop and the combat-regen timer stay
## on the player that fired it.
func notify_projectile_hit(kind: String) -> void:
	if _moveset != null:
		_moveset.register_hit(kind)


# --- Persistence -----------------------------------------------------------

## Captures only durable gameplay state for persistence. Combo counters,
## animation phases, input buffers, velocity, and other transient presentation
## state deliberately never appear here. Cooldown and dodge timers are converted
## to absolute Unix-millisecond deadlines so a restart does not restart them.
func capture_persistent_state(now_ms: int) -> Dictionary:
	var cooldowns := {}
	var runtime_cooldowns := _moveset.get_weapon_cooldowns() if _moveset != null else []
	for weapon_index in range(weapons.size()):
		if weapon_index >= runtime_cooldowns.size():
			continue
		var weapon: WeaponDef = weapons[weapon_index]
		if weapon == null or weapon.skills == null:
			continue
		var timers: Array = runtime_cooldowns[weapon_index]
		for slot in range(mini(timers.size(), weapon.skills.skills.size())):
			var remaining := float(timers[slot])
			if remaining <= 0.001:
				continue
			var skill: SkillDef = weapon.skills.skills[slot]
			if skill == null or String(skill.id).is_empty():
				continue
			cooldowns[String(skill.id)] = now_ms + int(remaining * 1000.0)
	var dodge := _moveset.get_dodge_state() if _moveset != null else [0, 0.0, 0.0]
	return {
		"health": snappedf(health, 0.1),
		"position": [
			snappedf(global_position.x, 0.01),
			snappedf(global_position.y, 0.01),
			snappedf(global_position.z, 0.01),
		],
		"equipped_weapon_id": String(get_active_weapon_id()),
		"skill_cooldowns": cooldowns,
		"dodge_charges": int(dodge[0]),
		"dodge_recharge_at_ms": (
			now_ms + int(maxf(0.0, dodge_charge_time - float(dodge[1])) * 1000.0)
			if int(dodge[0]) < dodge_max_charges
			else 0
		),
		"dodge_cooldown_at_ms": (
			now_ms + int(float(dodge[2]) * 1000.0) if float(dodge[2]) > 0.0 else 0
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

	if _moveset != null:
		var charges := clampi(
			int(state.get("dodge_charges", dodge_max_charges)), 0, dodge_max_charges
		)
		var recharge_at := int(state.get("dodge_recharge_at_ms", 0))
		var recharge_timer := 0.0
		if charges < dodge_max_charges and recharge_at > 0:
			# The stored value is the absolute completion time of the next
			# charge. No dodge can be spent while the character is offline, so
			# every whole charge interval that elapsed after that deadline also
			# completed. This lets a long offline gap, or a simulated time jump,
			# refill more than one charge without a burst beyond the maximum.
			var remaining := float(recharge_at - now_ms) / 1000.0
			if remaining > 0.0:
				recharge_timer = clampf(
					dodge_charge_time - remaining,
					0.0,
					maxf(dodge_charge_time, 0.0)
				)
			elif now_ms > 0 and dodge_charge_time > 0.0:
				var overdue_ms := float(now_ms - recharge_at)
				var interval_ms := dodge_charge_time * 1000.0
				var granted := 1 + int(overdue_ms / interval_ms)
				charges = mini(dodge_max_charges, charges + granted)
				if charges < dodge_max_charges:
					recharge_timer = fmod(overdue_ms, interval_ms) / 1000.0
		var cooldown_at := int(state.get("dodge_cooldown_at_ms", 0))
		_moveset.restore_dodge_state(
			charges,
			recharge_timer,
			maxf(0.0, float(cooldown_at - now_ms) / 1000.0)
		)

		if is_node_ready():
			var deadlines: Variant = state.get("skill_cooldowns", {})
			if typeof(deadlines) == TYPE_DICTIONARY:
				_moveset.apply_skill_deadlines(deadlines, now_ms)
		_moveset.emit_dodge_state()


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
	_content = registry
	_unarmed_profile = _build_unarmed_profile(registry.get_weapon("greatsword"))
	apply_weapons(resolved.weapons, resolved.active_index)
	var equipped_id := StringName(
		resolved.weapon_ids[resolved.active_index]
	)
	if not _equipment_initialized:
		_initialize_starting_equipment(equipped_id)
	else:
		equipped_item_ids[EquipmentSlots.Slot.WEAPON] = equipped_id
	if is_node_ready() and _moveset != null:
		_moveset.select_weapon(resolved.active_index)
		_refresh_appearance()
	return true


func _die() -> void:
	if state == State.DEAD:
		return
	_moveset.kill()
	hit_zone.hide_zone()
	velocity = Vector3.ZERO
	collision_layer = 0
	collision_mask = 0
	if _feedback == null:
		visual.rotation.z = PI * 0.5
	if local_control:
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	died.emit()


# --- Input sampling --------------------------------------------------------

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
