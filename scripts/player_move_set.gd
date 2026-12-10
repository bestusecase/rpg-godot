class_name PlayerMoveSet
extends RefCounted

## Private combat runtime for the player actor. Owns the combo, air slash,
## jump/coyote/buffer, dodge, equipped-weapon selection, skill casting, storm
## aiming, combat cooldowns, and the cancel/priority matrix.
##
## It consumes one `ActorIntent` per physics tick, never reads `Input` or camera
## nodes, and emits domain events instead of playing effects. The actor body is
## the only owner of gravity and `move_and_slide`; the runtime only describes a
## locomotion request.

signal attack_event(index: int, kind: String)
signal skill_event(skill_id: String, behavior: int)
signal skill_swing_requested(skill: SkillDef)
signal hit_event(kind: String)
signal facing_requested(dir: Vector3, delta: float, snap: bool)
signal weapon_changed(weapon: WeaponDef)
signal skill_set_changed(new_set: WeaponSkillSet)
signal skill_state_changed(ratios: Array[float], remaining: Array[float])
signal dodge_state_changed(charges: int, maximum: int, recharge_ratio: float)
signal storm_target_changed(valid: bool)
signal damaged_event()
signal died_event()

const WORLD_LAYER := 1
const ENEMY_LAYER := 4
const CARRY_GEOMETRY_LIFT := 0.02
## How far a carried enemy may be lifted onto geometry under the carry spot.
const CARRY_RAISE_LIMIT := 1.25
const ARROW_START_HEIGHT := 1.1
const ARROW_AIM_DISTANCE := 300.0
## A wall jump starts from a wall slide, not from brushing a wall while still
## rising. This keeps the normal double jump usable next to tier walls.
const WALL_JUMP_MIN_FALL_SPEED := 2.0
## A no-input air dodge keeps its horizontal momentum above this speed; a
## near-vertical jump falls back to the ground dodge's backstep instead.
const AIR_DODGE_MOMENTUM_MIN_SPEED := 1.0

var body: Object
var intent := ActorIntent.new()
var delta := 0.0

## Called after combat timers and skill-state emission but before actions, so
## the actor's health regeneration keeps its exact position in the tick order.
var health_tick: Callable

var state := CombatEnums.State.NORMAL

var attack_active := false
var attack_index := 0
var attack_phase := CombatEnums.AttackPhase.WINDUP
var attack_timer := 0.0
var attack_dir := Vector3.FORWARD
var attack_buffer := 0.0
var combo_grace := 0.0

var air_jumps_left := 1
var coyote_timer := 0.0
var jump_buffer := 0.0
var jump_launch_pending := false
var wall_jump_cooldown := 0.0

var air_slash_available := true
var air_slash_active := false
var air_slash_phase := CombatEnums.AttackPhase.WINDUP
var air_slash_timer := 0.0
var air_slash_dir := Vector3.FORWARD

var weapon_cooldowns: Array = []
var skill_cooldowns: Array = []
var active_weapon: WeaponDef
## -1 is the unarmed state: the weapon slot is empty. The code-built unarmed
## profile supplies the weak basic attacks but no weapon skills.
var active_index := -1
var unarmed_weapon: WeaponDef
var standalone_skill_set: WeaponSkillSet
var skill_set_overrides := {}

## Snapshot of the weapon an in-flight action started with. Equipping another
## item cannot change its damage, shape, timing, or visible weapon mid-action.
var attack_weapon: WeaponDef
var air_slash_weapon: WeaponDef
## Weapon/skill-set announcements are deferred until the in-flight action ends,
## so the new equipment appears once that action settles.
var selection_announce_pending := false

var dodge_dir := Vector3.ZERO
var dodge_timer := 0.0
var dodge_sprint_blend := 0.0
var dodge_cooldown := 0.0
var dodge_charges := 0
var dodge_recharge_timer := 0.0
var invuln_timer := 0.0

var combo_landing_reset := false
var was_airborne := false

var cast: SkillCast
var storm: StormAim
var targets: TargetPicker
var ready := false

var _weapons: Array = []


func _init(actor_body: Object) -> void:
	body = actor_body
	# Dodge charges are runtime state; they start full once per body, not on
	# every loadout reload.
	dodge_charges = body.dodge_max_charges
	dodge_recharge_timer = 0.0
	unarmed_weapon = _build_unarmed_weapon()
	cast = SkillCast.new(self)
	storm = StormAim.new(self)
	targets = TargetPicker.new(actor_body)


## The unarmed profile is built in code, is not an inventory item, and is not a
## manifest entry. It reuses the greatsword's basic-attack profile with half
## damage and no weapon skills.
func _build_unarmed_weapon() -> WeaponDef:
	var weapon := WeaponDef.new()
	weapon.id = &""
	weapon.display_name = "Unarmed"
	weapon.visual_style = WeaponDef.VisualStyle.GREATSWORD
	weapon.attack_mode = WeaponDef.AttackMode.MELEE_ARC
	weapon.air_mode = WeaponDef.AirMode.AIR_SLASH
	weapon.two_handed = false
	weapon.skills = null
	weapon.light1_damage = 6.0
	weapon.light2_damage = 7.0
	weapon.finisher_damage = 17.5
	weapon.light_range = 2.4
	weapon.finisher_range = 3.2
	weapon.light_windup = 0.12
	weapon.light_active = 0.10
	weapon.light_recovery = 0.25
	weapon.finisher_windup = 0.35
	weapon.finisher_active = 0.12
	weapon.finisher_recovery = 0.45
	weapon.light_strafe_multiplier = 0.6
	weapon.light_stun = 0.0
	weapon.finisher_stun = 0.0
	weapon.finisher_knockback = 10.0
	weapon.light_knockback = 2.5
	weapon.air_slash_damage = 6.0
	weapon.air_slash_stun = 0.0
	weapon.air_slash_knockback = 2.5
	weapon.air_slash_range = 2.8
	weapon.air_slash_arc_degrees = 130.0
	weapon.air_slash_windup = 0.12
	weapon.air_slash_active = 0.10
	weapon.air_slash_recovery = 0.25
	return weapon


## Resolves the starting loadout. The actor applies validated content weapons
## before _ready, so this observes the final list.
func setup(weapons: Array, equipped_index: int) -> void:
	_weapons = weapons
	active_index = clampi(equipped_index, -1, maxi(_weapons.size() - 1, -1))
	active_weapon = _weapon_for_index(active_index)
	if standalone_skill_set != null and active_index >= 0:
		skill_set_overrides[active_index] = standalone_skill_set
		standalone_skill_set = null

	weapon_cooldowns.clear()
	for weapon in _weapons:
		var count: int = weapon.skills.skills.size() if weapon != null and weapon.skills != null else 0
		var cooldowns: Array = []
		cooldowns.resize(count)
		cooldowns.fill(0.0)
		weapon_cooldowns.append(cooldowns)
	skill_cooldowns = (
		weapon_cooldowns[active_index]
		if active_index >= 0 and active_index < weapon_cooldowns.size()
		else []
	)
	ready = true
	weapon_changed.emit(active_weapon)
	skill_state_changed.emit(get_skill_ratios(), get_skill_remaining())


## Replaces the equipped weapons on a live body. Cancels transient combat state
## and rebuilds cooldowns and the hotbar, exactly like the old actor method.
func apply_loadout(weapons: Array, equipped_index: int) -> void:
	skill_set_overrides.clear()
	standalone_skill_set = null
	if state != CombatEnums.State.DEAD:
		cancel_storm_aim()
		cancel_skill()
		cancel_air_slash()
		cancel_attack()
		state = CombatEnums.State.NORMAL
	setup(weapons, equipped_index)
	_init_skill_cooldowns()
	skill_state_changed.emit(get_skill_ratios(), get_skill_remaining())
	skill_set_changed.emit(get_skill_set())


## Rebinds the equipped weapon resources on a live body without cancelling the
## current state or resetting cooldowns. Each skill keeps the same progress
## fraction, so changing a skill's cooldown from 3 s to 6 s turns 1.5 s
## remaining into 3 s remaining instead of restarting or expiring it.
func rebind_weapons(
	new_weapons: Array,
	equipped_index: int,
	old_dodge_charge_time: float,
	old_dodge_cooldown_time: float
) -> void:
	var previous: Dictionary = {}
	for weapon_index in range(_weapons.size()):
		if weapon_index >= weapon_cooldowns.size():
			continue
		var previous_weapon: WeaponDef = _weapons[weapon_index]
		if previous_weapon == null or previous_weapon.skills == null:
			continue
		var previous_timers: Array = weapon_cooldowns[weapon_index]
		var previous_skills: Array = previous_weapon.skills.skills
		for slot in range(mini(previous_timers.size(), previous_skills.size())):
			var previous_skill: SkillDef = previous_skills[slot]
			if previous_skill == null or previous_skill.cooldown <= 0.0:
				continue
			previous[String(previous_skill.id)] = clampf(
				float(previous_timers[slot]) / previous_skill.cooldown, 0.0, 1.0
			)

	var charge_ratio := 0.0
	if old_dodge_charge_time > 0.0:
		charge_ratio = clampf(dodge_recharge_timer / old_dodge_charge_time, 0.0, 1.0)
	var gate_ratio := 0.0
	if old_dodge_cooldown_time > 0.0:
		gate_ratio = clampf(dodge_cooldown / old_dodge_cooldown_time, 0.0, 1.0)

	_weapons = new_weapons
	active_index = clampi(equipped_index, -1, maxi(_weapons.size() - 1, -1))
	active_weapon = _weapon_for_index(active_index)
	skill_set_overrides.clear()
	standalone_skill_set = null

	weapon_cooldowns.clear()
	for weapon in _weapons:
		var count: int = (
			weapon.skills.skills.size()
			if weapon != null and weapon.skills != null else 0
		)
		var cooldowns: Array = []
		cooldowns.resize(count)
		cooldowns.fill(0.0)
		weapon_cooldowns.append(cooldowns)
	skill_cooldowns = (
		weapon_cooldowns[active_index]
		if active_index >= 0 and active_index < weapon_cooldowns.size()
		else []
	)

	for weapon_index in range(_weapons.size()):
		var weapon: WeaponDef = _weapons[weapon_index]
		if weapon == null or weapon.skills == null:
			continue
		var timers: Array = weapon_cooldowns[weapon_index]
		var skills: Array = weapon.skills.skills
		for slot in range(mini(timers.size(), skills.size())):
			var skill: SkillDef = skills[slot]
			if skill == null or skill.cooldown <= 0.0:
				continue
			var skill_id := String(skill.id)
			if previous.has(skill_id):
				timers[slot] = float(previous[skill_id]) * skill.cooldown

	dodge_charges = clampi(dodge_charges, 0, body.dodge_max_charges)
	dodge_recharge_timer = clampf(
		charge_ratio * body.dodge_charge_time, 0.0, body.dodge_charge_time
	)
	dodge_cooldown = clampf(
		gate_ratio * body.dodge_cooldown_time, 0.0, body.dodge_cooldown_time
	)

	weapon_changed.emit(active_weapon)
	skill_set_changed.emit(get_skill_set())
	emit_skill_state()
	emit_dodge_state()


func _init_skill_cooldowns() -> void:
	var set := get_skill_set()
	var count := set.skills.size() if set != null else 0
	var cooldowns: Array = []
	cooldowns.resize(count)
	cooldowns.fill(0.0)
	skill_cooldowns = cooldowns
	if active_index >= 0 and weapon_cooldowns.size() == _weapons.size() \
		and active_index < weapon_cooldowns.size():
		weapon_cooldowns[active_index] = cooldowns


func get_skill_set() -> WeaponSkillSet:
	if active_weapon != null and active_index >= 0:
		if skill_set_overrides.has(active_index):
			return skill_set_overrides[active_index]
		return active_weapon.skills
	return standalone_skill_set


func set_skill_set(value: WeaponSkillSet) -> void:
	if active_weapon != null and active_index >= 0:
		skill_set_overrides[active_index] = value
	else:
		standalone_skill_set = value
	if ready:
		_init_skill_cooldowns()
		emit_skill_state()
		skill_set_changed.emit(get_skill_set())


func get_active_weapon() -> WeaponDef:
	return active_weapon


func get_active_weapon_index() -> int:
	return active_index


func get_active_weapon_id() -> StringName:
	if active_index < 0:
		return &""
	var weapon := active_weapon
	if weapon == null and active_index < _weapons.size():
		weapon = _weapons[active_index]
	return weapon.id if weapon != null else &""


func get_active_skill_set_id() -> StringName:
	var set := get_skill_set()
	return set.id if set != null else &""


func _skill_at(slot: int) -> SkillDef:
	var set := get_skill_set()
	if set == null or slot < 0 or slot >= set.skills.size():
		return null
	return set.skills[slot]


func emit_skill_state() -> void:
	skill_state_changed.emit(get_skill_ratios(), get_skill_remaining())


func emit_skill_started(skill: SkillDef) -> void:
	skill_event.emit(String(skill.id), int(skill.behavior))


func emit_storm_target_changed(valid: bool) -> void:
	storm_target_changed.emit(valid)


func request_facing(dir: Vector3, facing_delta: float, snap: bool) -> void:
	facing_requested.emit(dir, facing_delta, snap)


func request_skill_swing(skill: SkillDef) -> void:
	skill_swing_requested.emit(skill)


func register_hit(kind: String) -> void:
	hit_event.emit(kind)


func notify_actor_damaged() -> void:
	damaged_event.emit()


func get_skill_ratios() -> Array[float]:
	var ratios: Array[float] = []
	for i in range(skill_cooldowns.size()):
		var remaining: float = skill_cooldowns[i]
		var skill := _skill_at(i)
		if skill == null or skill.cooldown <= 0.0:
			ratios.append(1.0)
		else:
			ratios.append(clampf(1.0 - remaining / skill.cooldown, 0.0, 1.0))
	return ratios


func get_skill_remaining() -> Array[float]:
	var remaining: Array[float] = []
	for value in skill_cooldowns:
		remaining.append(float(value))
	return remaining


func get_weapon_cooldowns() -> Array:
	return weapon_cooldowns.duplicate(true)


## Authoritative cooldown/charge view for the active weapon skill set. Every
## client receives the same remaining times; a client prediction may animate a
## spend immediately, but this is the value that corrects it. The storm radius
## and cast range are included so a client can draw a local aiming marker
## without owning a copy of the skill resource.
func get_network_skill_state() -> Array:
	var result: Array = []
	for slot in range(skill_cooldowns.size()):
		var skill := _skill_at(slot)
		if skill == null:
			continue
		result.append({
			"slot": slot,
			"id": String(skill.id),
			"behavior": int(skill.behavior),
			"cooldown_ms": int(round(maxf(skill.cooldown, 0.0) * 1000.0)),
			"remaining_ms": int(ceil(maxf(float(skill_cooldowns[slot]), 0.0) * 1000.0)),
			"radius": snappedf(skill.radius, 0.01),
			"storm_radius": snappedf(skill.storm_radius, 0.01),
			"cast_range": snappedf(skill.storm_cast_range, 0.01),
		})
	return result


## Authoritative dodge charges and recharge progress. The server owns the count,
## the shared recharge timer, and the post-dodge gate; clients mirror them for
## the HUD and correct any local prediction.
func get_network_dodge_state() -> Dictionary:
	return {
		"charges": dodge_charges,
		"max": int(body.dodge_max_charges),
		"recharge_ratio": snappedf(get_dodge_recharge_ratio(), 0.001),
		"recharge_ms": int(ceil(maxf(dodge_recharge_timer, 0.0) * 1000.0)),
		"gate_ms": int(ceil(maxf(dodge_cooldown, 0.0) * 1000.0)),
	}


## Authoritative in-progress skill/charge/storm-aim state. It lets a client
## animate the server's charged shot or storm aiming without owning the phase
## machine, and it is optional/additive on the wire.
func get_network_cast_state() -> Dictionary:
	if storm.is_aiming():
		return {
			"kind": "storm_aim",
			"slot": storm.slot,
			"id": String(storm.skill.id) if storm.skill != null else "",
			"target_valid": storm.target_valid,
		}
	if state != CombatEnums.State.SKILL or cast.skill == null:
		return {}
	return {
		"kind": "skill",
		"slot": cast.slot,
		"id": String(cast.skill.id),
		"behavior": int(cast.skill.behavior),
		"phase": int(cast.phase),
		"phase_name": _skill_phase_name(cast.phase),
		"timer_ms": int(ceil(maxf(cast.timer, 0.0) * 1000.0)),
	}


static func _skill_phase_name(phase: int) -> String:
	match phase:
		CombatEnums.SkillPhase.WINDUP:
			return "windup"
		CombatEnums.SkillPhase.CHARGE:
			return "charge"
		CombatEnums.SkillPhase.ACTIVE:
			return "active"
		CombatEnums.SkillPhase.RECOVERY:
			return "recovery"
		CombatEnums.SkillPhase.LAUNCH:
			return "launch"
		CombatEnums.SkillPhase.BURST:
			return "burst"
		CombatEnums.SkillPhase.HOP_UP:
			return "hop_up"
		CombatEnums.SkillPhase.DROP:
			return "drop"
		CombatEnums.SkillPhase.DIVE:
			return "dive"
		CombatEnums.SkillPhase.IMPACT:
			return "impact"
	return "unknown"


func set_skill_cooldown(slot: int, seconds: float) -> void:
	if slot >= 0 and slot < skill_cooldowns.size():
		skill_cooldowns[slot] = maxf(seconds, 0.0)


func set_weapon_cooldown(weapon_index: int, slot: int, seconds: float) -> void:
	if weapon_index >= 0 and weapon_index < weapon_cooldowns.size():
		var timers: Array = weapon_cooldowns[weapon_index]
		if slot >= 0 and slot < timers.size():
			timers[slot] = maxf(seconds, 0.0)


func clear_cooldowns() -> void:
	for cooldowns in weapon_cooldowns:
		for i in range(cooldowns.size()):
			cooldowns[i] = 0.0


func apply_skill_deadlines(deadlines: Dictionary, now_ms: int) -> void:
	for weapon_index in range(_weapons.size()):
		if weapon_index >= weapon_cooldowns.size():
			continue
		var weapon: WeaponDef = _weapons[weapon_index]
		if weapon == null or weapon.skills == null:
			continue
		var timers: Array = weapon_cooldowns[weapon_index]
		for slot in range(mini(timers.size(), weapon.skills.skills.size())):
			var skill: SkillDef = weapon.skills.skills[slot]
			if skill == null:
				continue
			var key := String(skill.id)
			if deadlines.has(key):
				timers[slot] = maxf(
					0.0, float(int(deadlines[key]) - now_ms) / 1000.0
				)
	skill_cooldowns = weapon_cooldowns[active_index]
	emit_skill_state()


func get_dodge_charges() -> int:
	return dodge_charges


func get_dodge_recharge_ratio() -> float:
	if body.dodge_charge_time <= 0.0 or dodge_charges >= body.dodge_max_charges:
		return 1.0
	return clampf(dodge_recharge_timer / body.dodge_charge_time, 0.0, 1.0)


func get_dodge_state() -> Array:
	return [dodge_charges, dodge_recharge_timer, dodge_cooldown]


func restore_dodge_state(charges: int, recharge_timer: float, cooldown: float) -> void:
	dodge_charges = clampi(charges, 0, body.dodge_max_charges)
	dodge_recharge_timer = clampf(
		recharge_timer, 0.0, maxf(body.dodge_charge_time, 0.0)
	)
	dodge_cooldown = maxf(cooldown, 0.0)
	emit_dodge_state()


func set_dodge_cooldown(seconds: float) -> void:
	dodge_cooldown = maxf(seconds, 0.0)


func clear_invulnerability() -> void:
	invuln_timer = 0.0


func get_active_skill_slot() -> int:
	return cast.slot


func is_carrying_enemies() -> bool:
	return cast.is_carrying()


func is_storm_aiming() -> bool:
	return storm.is_aiming()


func is_attacking() -> bool:
	return attack_active


func is_air_slash_available() -> bool:
	return air_slash_available


func is_airborne() -> bool:
	return not body.is_on_floor()


func get_air_jumps_left() -> int:
	return air_jumps_left


func tick(next_intent: ActorIntent, tick_delta: float) -> void:
	intent = next_intent
	delta = tick_delta
	if intent.has_aim:
		body.apply_aim(intent.aim_yaw, intent.aim_pitch)

	if state == CombatEnums.State.DEAD:
		return

	dodge_cooldown = maxf(dodge_cooldown - delta, 0.0)
	dodge_sprint_blend = maxf(dodge_sprint_blend - delta, 0.0)
	_tick_dodge_recharge(delta)
	invuln_timer = maxf(invuln_timer - delta, 0.0)
	attack_buffer = maxf(attack_buffer - delta, 0.0)
	var preserve_air_combo: bool = not body.is_on_floor() and _continues_combo_in_air()
	if not preserve_air_combo:
		combo_grace = maxf(combo_grace - delta, 0.0)
	jump_buffer = maxf(jump_buffer - delta, 0.0)
	wall_jump_cooldown = maxf(wall_jump_cooldown - delta, 0.0)
	_tick_skill_cooldowns(delta)
	emit_skill_state()
	if health_tick.is_valid():
		health_tick.call(delta)

	if body.is_on_floor():
		if was_airborne:
			_on_landed_after_airtime()
		was_airborne = false
		coyote_timer = body.coyote_time
		air_jumps_left = 1
		air_slash_available = true
	else:
		was_airborne = true
		coyote_timer = maxf(coyote_timer - delta, 0.0)

	if combo_grace <= 0.0 and not attack_active and not combo_landing_reset \
		and not preserve_air_combo:
		attack_index = 0

	if state == CombatEnums.State.SKILL:
		cast.process(delta)
		return
	if state == CombatEnums.State.DODGE:
		_process_dodge(delta)
		return

	if storm.is_aiming():
		storm.process(delta)
		return

	_handle_actions()
	if state != CombatEnums.State.NORMAL:
		return

	_update_attack(delta)
	_update_air_slash(delta)
	move(delta)
	_maybe_announce_selection()


## Scenario reset used by tests and reset flows. Returns the body to a live,
## normal, fully charged dodge state with no action phases, buffers, storm
## aiming, invulnerability, or cooldowns. Never teleports, swaps weapons, or
## changes the active skill set.
func reset_scenario() -> void:
	cancel_storm_aim()
	cancel_skill()
	cancel_air_slash()
	cancel_attack()
	state = CombatEnums.State.NORMAL
	attack_buffer = 0.0
	combo_grace = 0.0
	combo_landing_reset = false
	attack_index = 0
	jump_buffer = 0.0
	jump_launch_pending = false
	coyote_timer = 0.0
	wall_jump_cooldown = 0.0
	air_jumps_left = 1
	air_slash_available = true
	air_slash_active = false
	air_slash_timer = 0.0
	dodge_timer = 0.0
	dodge_cooldown = 0.0
	dodge_charges = body.dodge_max_charges
	dodge_recharge_timer = 0.0
	dodge_sprint_blend = 0.0
	invuln_timer = 0.0
	clear_cooldowns()
	emit_skill_state()
	emit_dodge_state()


## Cancels transient action state without touching dodge charges or cooldowns.
func cancel_actions() -> void:
	cancel_storm_aim()
	cancel_skill()
	cancel_air_slash()
	cancel_attack()
	if state != CombatEnums.State.DEAD:
		state = CombatEnums.State.NORMAL


func begin_attack(index: int) -> void:
	if state != CombatEnums.State.NORMAL or active_weapon == null:
		return
	_start_attack(index)


func stage_air_state(
	jumps_left: int,
	coyote: float = 0.0,
	buffer: float = 0.0,
	wall_cooldown: float = 0.0
) -> void:
	air_jumps_left = jumps_left
	coyote_timer = coyote
	jump_buffer = buffer
	wall_jump_cooldown = wall_cooldown
	jump_launch_pending = false


func kill() -> void:
	if state == CombatEnums.State.DEAD:
		return
	state = CombatEnums.State.DEAD
	cancel_storm_aim()
	cancel_skill()
	cancel_air_slash()
	cancel_attack()
	died_event.emit()


# --- Locomotion ------------------------------------------------------------

func set_velocity(value: Vector3) -> void:
	var request := ActorLocomotion.new()
	request.mode = ActorLocomotion.Mode.NONE
	request.planar_velocity = Vector3(value.x, 0.0, value.z)
	request.vertical = ActorLocomotion.Vertical.SET
	request.vertical_velocity = value.y
	body.apply_locomotion(request, delta)


func set_planar_velocity(value: Vector3) -> void:
	var request := ActorLocomotion.new()
	request.mode = ActorLocomotion.Mode.NONE
	request.planar_velocity = Vector3(value.x, 0.0, value.z)
	request.preserve_planar = false
	request.vertical = ActorLocomotion.Vertical.PRESERVE
	body.apply_locomotion(request, delta)


func set_vertical_velocity(value: float) -> void:
	var request := ActorLocomotion.new()
	request.mode = ActorLocomotion.Mode.NONE
	request.preserve_planar = true
	request.vertical = ActorLocomotion.Vertical.SET
	request.vertical_velocity = value
	body.apply_locomotion(request, delta)


func stop_planar() -> void:
	var request := ActorLocomotion.new()
	request.mode = ActorLocomotion.Mode.NONE
	request.planar_velocity = Vector3.ZERO
	request.preserve_planar = false
	request.vertical = ActorLocomotion.Vertical.PRESERVE
	body.apply_locomotion(request, delta)


func move_vertical(value: float, tick_delta: float) -> void:
	var request := ActorLocomotion.new()
	request.mode = ActorLocomotion.Mode.SLIDE
	request.planar_velocity = Vector3.ZERO
	request.vertical = ActorLocomotion.Vertical.SET
	request.vertical_velocity = value
	body.apply_locomotion(request, tick_delta)


func move_preserve_planar(value: float, tick_delta: float) -> void:
	var request := ActorLocomotion.new()
	request.mode = ActorLocomotion.Mode.SLIDE
	request.preserve_planar = true
	request.vertical = ActorLocomotion.Vertical.SET
	request.vertical_velocity = value
	body.apply_locomotion(request, tick_delta)


func move_preserve_planar_gravity(tick_delta: float) -> void:
	var request := ActorLocomotion.new()
	request.mode = ActorLocomotion.Mode.SLIDE
	request.preserve_planar = true
	request.vertical = ActorLocomotion.Vertical.GRAVITY
	body.apply_locomotion(request, tick_delta)


func plant_and_fall(tick_delta: float) -> void:
	var request := ActorLocomotion.new()
	request.mode = ActorLocomotion.Mode.SLIDE
	request.planar_velocity = Vector3.ZERO
	if body.is_on_floor():
		request.vertical = ActorLocomotion.Vertical.SET
		request.vertical_velocity = -0.5
	else:
		request.vertical = ActorLocomotion.Vertical.GRAVITY
	body.apply_locomotion(request, tick_delta)


func dash_step(step_dir: Vector3, step: float) -> void:
	var request := ActorLocomotion.new()
	request.mode = ActorLocomotion.Mode.DASH
	request.dash_dir = step_dir
	request.dash_step = step
	body.apply_locomotion(request, delta)


# --- Weapon loadout --------------------------------------------------------

## Selects the equipped weapon by owned-weapon index, or -1 for unarmed.
##
## An in-flight attack or skill keeps the profile it started with; the new
## equipment is announced (active weapon, skill set, hotbar) once that action
## settles. Cooldown arrays are keyed by the owned weapon order and keep
## ticking for weapons that are currently in the inventory.
func equip_weapon_index(index: int) -> bool:
	if state == CombatEnums.State.DEAD:
		return false
	var target := clampi(index, -1, maxi(_weapons.size() - 1, -1))
	if target == active_index:
		return true

	active_index = target
	active_weapon = _weapon_for_index(active_index)
	skill_cooldowns = (
		weapon_cooldowns[active_index]
		if active_index >= 0 and active_index < weapon_cooldowns.size()
		else []
	)

	if _has_inflight_action():
		selection_announce_pending = true
	else:
		_announce_selection()
	return true


func _weapon_for_index(index: int) -> WeaponDef:
	if index >= 0 and index < _weapons.size() and _weapons[index] != null:
		return _weapons[index]
	return unarmed_weapon


func _has_inflight_action() -> bool:
	return attack_active or air_slash_active \
		or state == CombatEnums.State.SKILL or storm.is_aiming()


func _announce_selection() -> void:
	selection_announce_pending = false
	weapon_changed.emit(active_weapon)
	skill_set_changed.emit(get_skill_set())
	emit_skill_state()


func _maybe_announce_selection() -> void:
	if selection_announce_pending and not _has_inflight_action():
		_announce_selection()


# --- Actions ---------------------------------------------------------------

func _handle_actions() -> void:
	var move_dir: Vector3 = intent.move

	if intent.is_action_pressed(&"jump") and _jump_input_allowed():
		jump_buffer = body.jump_buffer_time
	if try_jump():
		return

	if intent.is_action_pressed(&"dodge") and can_dodge():
		start_dodge(move_dir)
		return

	if try_start_skill():
		return

	if intent.is_action_pressed(&"attack"):
		if attack_active:
			attack_buffer = body.input_buffer_time
		elif body.is_on_floor() or _continues_combo_in_air():
			var next_index := 0
			if combo_grace > 0.0 and attack_index < 2:
				next_index = attack_index + 1
			_start_attack(next_index)
		elif _try_start_air_slash():
			return


func _continues_combo_in_air() -> bool:
	return active_weapon != null \
		and active_weapon.air_mode == WeaponDef.AirMode.CONTINUE_COMBO


func try_jump() -> bool:
	if jump_buffer <= 0.0 or state != CombatEnums.State.NORMAL:
		return false
	if _is_attack_committed():
		return false

	if body.is_on_floor() or coyote_timer > 0.0:
		cancel_attack(_continues_combo_in_air())
		cancel_air_slash()
		set_vertical_velocity(_jump_speed(body.jump_height))
		jump_buffer = 0.0
		coyote_timer = 0.0
		jump_launch_pending = true
		# The ground jump does not consume the midair jump.
		air_jumps_left = 1
		return true

	if wall_jump_cooldown <= 0.0:
		var wall_normal := _wall_jump_contact()
		if wall_normal.length_squared() > 0.0001:
			cancel_attack(_continues_combo_in_air())
			cancel_air_slash()
			# The wall pushes the body up and away. This deliberately does not
			# touch air_jumps_left: a wall jump never refreshes the double jump.
			set_velocity(Vector3(
				wall_normal.x * body.wall_jump_push,
				_jump_speed(body.wall_jump_height),
				wall_normal.z * body.wall_jump_push
			))
			jump_buffer = 0.0
			jump_launch_pending = true
			wall_jump_cooldown = body.wall_jump_cooldown_time
			return true

	if air_jumps_left > 0:
		cancel_attack(_continues_combo_in_air())
		cancel_air_slash()
		air_jumps_left -= 1
		set_vertical_velocity(_jump_speed(body.air_jump_height))
		jump_buffer = 0.0
		return true

	return false


func _jump_speed(height: float) -> float:
	return sqrt(2.0 * body.gravity * height)


## Returns the outward normal of a wall the airborne body can jump from, or
## zero when it is not sliding down a wall. Requiring wall contact and a falling
## body keeps the ordinary double jump working next to tier walls.
func _wall_jump_contact() -> Vector3:
	if not body.is_on_wall() or body.velocity.y > -WALL_JUMP_MIN_FALL_SPEED:
		return Vector3.ZERO
	var contact: Vector3 = body.get_wall_normal()
	contact.y = 0.0
	if contact.length_squared() < 0.0001:
		return Vector3.ZERO
	return contact.normalized()


func _jump_input_allowed() -> bool:
	return not _is_attack_committed()


func _is_attack_committed() -> bool:
	return (attack_active and attack_phase == CombatEnums.AttackPhase.ACTIVE) \
		or (air_slash_active and air_slash_phase == CombatEnums.AttackPhase.ACTIVE)


# --- Air slash -------------------------------------------------------------

func _try_start_air_slash() -> bool:
	if active_weapon == null or active_weapon.air_mode != WeaponDef.AirMode.AIR_SLASH:
		return false
	if not air_slash_available or air_slash_active or attack_active:
		return false
	air_slash_weapon = active_weapon
	air_slash_available = false
	air_slash_active = true
	air_slash_phase = CombatEnums.AttackPhase.WINDUP
	air_slash_timer = active_weapon.air_slash_windup
	air_slash_dir = body.aim_forward_3d()
	request_facing(air_slash_dir, 0.0, true)
	attack_event.emit(0, "air_slash")
	return true


func _update_air_slash(tick_delta: float) -> void:
	if not air_slash_active:
		return
	air_slash_timer -= tick_delta
	if air_slash_timer > 0.0:
		return

	var weapon := air_slash_weapon if air_slash_weapon != null else active_weapon
	match air_slash_phase:
		CombatEnums.AttackPhase.WINDUP:
			air_slash_phase = CombatEnums.AttackPhase.ACTIVE
			air_slash_timer = weapon.air_slash_active
			_perform_air_slash_hit()
		CombatEnums.AttackPhase.ACTIVE:
			air_slash_phase = CombatEnums.AttackPhase.RECOVERY
			air_slash_timer = weapon.air_slash_recovery
		CombatEnums.AttackPhase.RECOVERY:
			air_slash_active = false


func cancel_air_slash() -> void:
	if not air_slash_active:
		return
	air_slash_active = false
	air_slash_timer = 0.0


func _perform_air_slash_hit() -> void:
	var weapon := air_slash_weapon if air_slash_weapon != null else active_weapon
	var report: Array[Dictionary] = body.query_weapon_attack(
		weapon,
		HitZone.WeaponAttack.AIR_SLASH,
		air_slash_dir,
		enemy_targets()
	)
	var hit_any := false

	for enemy in line_of_sight_targets(report):
		var push := Vector3(air_slash_dir.x, 0.0, air_slash_dir.z)
		if push.length_squared() < 0.001:
			push = flat_dir_to(enemy.global_position)
		enemy.apply_hit(
			weapon.air_slash_damage,
			weapon.air_slash_stun,
			push.normalized() * weapon.air_slash_knockback,
			"light",
			body
		)
		hit_any = true

	if hit_any:
		register_hit("light")


# --- Skills ----------------------------------------------------------------

func try_start_skill() -> bool:
	if state == CombatEnums.State.DEAD or state == CombatEnums.State.DODGE:
		return false
	if _is_attack_committed():
		return false

	for slot in range(mini(skill_cooldowns.size(), 5)):
		if not intent.is_action_pressed(StringName("skill_%d" % (slot + 1))):
			continue
		if skill_cooldowns[slot] > 0.0:
			continue
		var skill := _skill_at(slot)
		if skill == null:
			continue
		start_skill(slot, skill)
		return true
	return false


func start_skill(slot: int, skill: SkillDef) -> void:
	cast.start(slot, skill)


func start_storm_aim(slot: int, skill: SkillDef) -> void:
	storm.start(slot, skill)


func cancel_storm_aim() -> void:
	storm.cancel()


func cancel_skill() -> void:
	cast.cancel()


func get_cast() -> SkillCast:
	return cast


# --- Attacks ---------------------------------------------------------------

func _start_attack(index: int) -> void:
	var weapon := active_weapon
	if weapon == null:
		return
	attack_weapon = weapon
	attack_active = true
	attack_index = index
	attack_phase = CombatEnums.AttackPhase.WINDUP
	attack_timer = weapon.finisher_windup if index == 2 else weapon.light_windup
	attack_buffer = 0.0
	combo_landing_reset = false
	request_facing(_dir_from_yaw(body.get_aim_yaw()), 0.0, true)
	attack_event.emit(index, "finisher" if index == 2 else "light")


func _update_attack(tick_delta: float) -> void:
	if not attack_active:
		return

	attack_timer -= tick_delta
	if attack_timer > 0.0:
		return

	var weapon := attack_weapon if attack_weapon != null else active_weapon
	match attack_phase:
		CombatEnums.AttackPhase.WINDUP:
			attack_phase = CombatEnums.AttackPhase.ACTIVE
			attack_timer = weapon.finisher_active if attack_index == 2 else weapon.light_active
			# Lock the live 3D camera aim for the active frames. A level camera
			# keeps the original horizontal arc; a pitched camera lets the same
			# attack reach enemies above or below.
			attack_dir = body.aim_forward_3d()
			_perform_hit()
		CombatEnums.AttackPhase.ACTIVE:
			attack_phase = CombatEnums.AttackPhase.RECOVERY
			attack_timer = weapon.finisher_recovery if attack_index == 2 else weapon.light_recovery
		CombatEnums.AttackPhase.RECOVERY:
			attack_active = false
			if combo_landing_reset:
				attack_index = 0
				combo_grace = 0.0
				combo_landing_reset = false
			else:
				combo_grace = body.combo_window
			if attack_buffer > 0.0 and attack_index < 2 and not combo_landing_reset:
				_start_attack(attack_index + 1)
			else:
				attack_buffer = 0.0


func _perform_hit() -> void:
	var weapon := attack_weapon if attack_weapon != null else active_weapon
	if weapon == null:
		return
	if weapon.attack_mode == WeaponDef.AttackMode.PROJECTILE:
		_fire_basic_arrow()
		return

	var attack := HitZone.WeaponAttack.FINISHER if attack_index == 2 \
		else HitZone.WeaponAttack.LIGHT
	var report: Array[Dictionary] = body.query_weapon_attack(
		weapon, attack, attack_dir, enemy_targets()
	)
	var enemies := line_of_sight_targets(report)

	if attack_index < 2:
		var nearest := best_aim_target(enemies, body.aim_assist_radius)
		if nearest != null:
			var hit_dir := flat_dir_to(nearest.global_position)
			var damage := weapon.light1_damage if attack_index == 0 else weapon.light2_damage
			nearest.apply_hit(
				damage,
				weapon.light_stun,
				hit_dir * weapon.light_knockback,
				"light",
				body
			)
			register_hit("light")
	else:
		var hit_any := false
		for enemy in enemies:
			var hit_dir := flat_dir_to(enemy.global_position)
			enemy.apply_hit(
				weapon.finisher_damage,
				weapon.finisher_stun,
				hit_dir * weapon.finisher_knockback,
				"finisher",
				body
			)
			hit_any = true
		if hit_any:
			register_hit("finisher")


func cancel_attack(preserve_combo: bool = false) -> void:
	attack_active = false
	attack_buffer = 0.0
	if preserve_combo:
		combo_grace = body.combo_window
	else:
		attack_index = 0
		combo_grace = 0.0
		combo_landing_reset = false


func _on_landed_after_airtime() -> void:
	if not _continues_combo_in_air():
		return
	combo_landing_reset = true
	attack_buffer = 0.0
	combo_grace = 0.0
	if not attack_active:
		attack_index = 0


# --- Projectiles -----------------------------------------------------------

func _fire_basic_arrow() -> void:
	var weapon := attack_weapon if attack_weapon != null else active_weapon
	if weapon == null:
		return
	var heavy := attack_index == 2
	var damage := weapon.finisher_damage if heavy else (
		weapon.light1_damage if attack_index == 0 else weapon.light2_damage
	)
	var kind := "arrow"
	var knockback := weapon.finisher_knockback if heavy else weapon.light_knockback
	var stun := weapon.finisher_stun if heavy else weapon.light_stun
	_spawn_arrow(damage, stun, knockback, kind, false, weapon.id, weapon)


## Skill arrows keep the projectile profile of the weapon the skill started
## with, even if the player equips another item mid-cast.
func fire_skill_arrow(skill: SkillDef, weapon: WeaponDef = null) -> void:
	var profile := weapon if weapon != null else active_weapon
	_spawn_arrow(
		skill.damage,
		skill.stun_time,
		skill.knockback_speed,
		skill.hit_kind,
		skill.pierce,
		skill.id,
		profile
	)


func _spawn_arrow(
	damage: float,
	stun_time: float,
	knockback_speed: float,
	kind: String,
	pierce: bool,
	content_id: StringName = &"",
	weapon: WeaponDef = null
) -> void:
	var profile := weapon if weapon != null else active_weapon
	var speed := profile.projectile_speed if profile != null else 0.0
	var lifetime := profile.projectile_lifetime if profile != null else 0.0
	body.spawn_arrow({
		"content_id": content_id,
		"direction": _arrow_aim_direction(),
		"speed": speed,
		"lifetime": lifetime,
		"damage": damage,
		"stun_time": stun_time,
		"knockback_speed": knockback_speed,
		"hit_kind": kind,
		"pierce": pierce,
	})


## Converts the centre reticle into a world point, then aims from the arrow's
## chest-height origin at that point. This keeps the visible projectile on the
## player's line without adding homing or aim assist.
func _arrow_aim_direction() -> Vector3:
	var origin: Vector3 = body.aim_ray_origin()
	var dir: Vector3 = body.aim_ray_dir()
	var hit: Dictionary = body.world_ray(
		origin,
		origin + dir * ARROW_AIM_DISTANCE,
		WORLD_LAYER | ENEMY_LAYER
	)
	var aim_point := origin + dir * ARROW_AIM_DISTANCE
	if not hit.is_empty():
		aim_point = hit.position
	var from: Vector3 = body.global_position + Vector3.UP * ARROW_START_HEIGHT
	var to_aim := aim_point - from
	if to_aim.length_squared() < 0.0001:
		return dir
	return to_aim.normalized()


# --- Dodge -----------------------------------------------------------------

## A dodge needs an unspent charge and the 0.5 s gate between dodge starts.
func _has_dodge_charge() -> bool:
	return dodge_charges > 0 and dodge_cooldown <= 0.0


## Every dodge entry point shares the charge, gate, and committed-frame rules.
func can_dodge() -> bool:
	return _has_dodge_charge() and not _is_attack_committed()


## One shared timer refills charges one at a time. It keeps running while the
## player dodges, uses skills, or is airborne, and pauses once charges are full.
func _tick_dodge_recharge(tick_delta: float) -> void:
	if dodge_charges < body.dodge_max_charges and body.dodge_charge_time > 0.0:
		dodge_recharge_timer += tick_delta
		while dodge_recharge_timer >= body.dodge_charge_time \
			and dodge_charges < body.dodge_max_charges:
			dodge_recharge_timer -= body.dodge_charge_time
			dodge_charges += 1
	if dodge_charges >= body.dodge_max_charges:
		dodge_recharge_timer = 0.0
	emit_dodge_state()


func emit_dodge_state() -> void:
	dodge_state_changed.emit(dodge_charges, body.dodge_max_charges, get_dodge_recharge_ratio())


func start_dodge(move_dir: Vector3) -> void:
	state = CombatEnums.State.DODGE
	cancel_storm_aim()
	cancel_attack()
	cancel_air_slash()
	cancel_skill()
	var velocity: Vector3 = body.velocity
	var horizontal := Vector3(velocity.x, 0.0, velocity.z)
	if move_dir.length_squared() > 0.001:
		dodge_dir = move_dir
	elif not body.is_on_floor() and horizontal.length() > AIR_DODGE_MOMENTUM_MIN_SPEED:
		dodge_dir = horizontal
	else:
		dodge_dir = -body.flat_aim_forward()
	dodge_dir.y = 0.0
	dodge_dir = dodge_dir.normalized()
	dodge_timer = body.dodge_duration
	dodge_sprint_blend = 0.0
	dodge_cooldown = body.dodge_cooldown_time
	dodge_charges = maxi(dodge_charges - 1, 0)
	invuln_timer = body.dodge_iframes
	var speed := _dodge_peak_speed()
	set_planar_velocity(Vector3(dodge_dir.x * speed, 0.0, dodge_dir.z * speed))
	request_facing(dodge_dir, 0.0, true)


## The dodge keeps its horizontal speed for the whole duration, including a
## touchdown mid-flight. Airborne, vertical velocity is preserved and gravity
## keeps acting, so the move follows the jump arc instead of hovering.
func _process_dodge(tick_delta: float) -> void:
	dodge_timer -= tick_delta
	var request := ActorLocomotion.new()
	request.mode = ActorLocomotion.Mode.SLIDE
	request.preserve_planar = true
	if body.is_on_floor():
		request.vertical = ActorLocomotion.Vertical.SET
		request.vertical_velocity = -0.5
	else:
		request.vertical = ActorLocomotion.Vertical.GRAVITY
	body.apply_locomotion(request, tick_delta)

	if dodge_timer <= 0.0:
		state = CombatEnums.State.NORMAL
		if not body.is_on_floor():
			# Keep both components so air control, drag, and gravity take over.
			pass
		elif _sprinting(intent.move):
			# Keep the dodge's momentum and let move() ease it down to sprint
			# speed. Zeroing here is what produced the stop before sprinting.
			set_velocity(dodge_dir * _dodge_peak_speed())
			dodge_sprint_blend = body.dodge_sprint_blend_time
		else:
			set_velocity(Vector3.ZERO)


## Speed the body carries out of a dodge before the sprint blend begins.
func _dodge_peak_speed() -> float:
	return body.dodge_distance / maxf(body.dodge_duration, 0.001)


## True while Shift and a movement direction are held, the same condition that
## turns a held dodge into a sprint.
func _sprinting(input: Vector3) -> bool:
	return not storm.is_aiming() and intent.is_action_held(&"dodge") \
		and input.length_squared() > 0.001


# --- Movement --------------------------------------------------------------

func move(tick_delta: float) -> void:
	var input: Vector3 = intent.move
	var weapon := attack_weapon if attack_active and attack_weapon != null else active_weapon
	var velocity: Vector3 = body.velocity
	var target_speed: float = body.walk_speed
	var current_horizontal := Vector2(velocity.x, velocity.z).length()
	var sprinting := _sprinting(input)

	if not body.is_on_floor():
		target_speed = maxf(
			body.walk_speed * body.air_control,
			minf(current_horizontal, body.sprint_speed)
		)
	elif sprinting:
		target_speed = body.sprint_speed

	if storm.is_aiming():
		target_speed = body.walk_speed

	if attack_active:
		target_speed = body.walk_speed * weapon.light_strafe_multiplier

	if dodge_sprint_blend > 0.0:
		if not sprinting or storm.is_aiming() or attack_active:
			dodge_sprint_blend = 0.0
		else:
			var blend := 1.0 - dodge_sprint_blend / maxf(body.dodge_sprint_blend_time, 0.0001)
			target_speed = lerpf(
				_dodge_peak_speed(),
				body.sprint_speed,
				smoothstep(0.0, 1.0, blend)
			)

	var desired := input * target_speed
	var accel: float = body.acceleration if body.is_on_floor() else body.acceleration * 0.5
	if not body.is_on_floor() and input.length_squared() < 0.001:
		# Preserve jump and sprint momentum instead of braking at the walking
		# air-control rate.
		accel = body.air_drag

	var request := ActorLocomotion.new()
	request.mode = ActorLocomotion.Mode.SLIDE
	request.planar_velocity = Vector3(
		move_toward(velocity.x, desired.x, accel * tick_delta),
		0.0,
		move_toward(velocity.z, desired.z, accel * tick_delta)
	)

	if body.is_on_floor():
		if jump_launch_pending:
			request.vertical = ActorLocomotion.Vertical.GRAVITY
		else:
			request.vertical = ActorLocomotion.Vertical.SET
			request.vertical_velocity = -0.5
	else:
		request.vertical = ActorLocomotion.Vertical.GRAVITY
	jump_launch_pending = false

	# Face the reticle rather than the movement stick, so strafing keeps the
	# character aligned with the camera. Tracking stays live during windup.
	if not attack_active or attack_phase == CombatEnums.AttackPhase.WINDUP:
		request_facing(body.flat_aim_forward(), tick_delta, false)

	body.apply_locomotion(request, tick_delta)


func move_skill_strafe(tick_delta: float) -> void:
	var input: Vector3 = intent.move
	var weapon := cast.weapon if cast.weapon != null else active_weapon
	var target_speed: float = body.walk_speed * weapon.light_strafe_multiplier
	var desired := input * target_speed
	var velocity: Vector3 = body.velocity
	var request := ActorLocomotion.new()
	request.mode = ActorLocomotion.Mode.SLIDE
	request.planar_velocity = Vector3(
		move_toward(velocity.x, desired.x, body.acceleration * tick_delta),
		0.0,
		move_toward(velocity.z, desired.z, body.acceleration * tick_delta)
	)
	if body.is_on_floor():
		request.vertical = ActorLocomotion.Vertical.SET
		request.vertical_velocity = -0.5
	else:
		request.vertical = ActorLocomotion.Vertical.GRAVITY
	body.apply_locomotion(request, tick_delta)


# --- Queries ---------------------------------------------------------------

func enemy_targets() -> Array:
	return body.get_enemy_targets()


func line_of_sight_targets(report: Array[Dictionary]) -> Array:
	return targets.line_of_sight_targets(report)


func best_aim_target(enemies: Array, assist_radius: float) -> Node:
	return targets.best_aim_target(enemies, assist_radius)


func flat_dir_to(point: Vector3) -> Vector3:
	var dir: Vector3 = point - body.global_position
	dir.y = 0.0
	if dir.length_squared() < 0.0001:
		return body.flat_aim_forward()
	return dir.normalized()


func flat_aim_forward() -> Vector3:
	return body.flat_aim_forward()


func aim_forward_3d() -> Vector3:
	return body.aim_forward_3d()


## Grounded dashes clamp downward pitch to flat, so looking down or straight
## ahead never drives the dash into the floor. Looking up launches. Airborne
## dashes use the full camera direction, including dives.
func dash_aim_direction() -> Vector3:
	var dir: Vector3 = body.aim_forward_3d()
	if body.is_on_floor():
		dir.y = maxf(dir.y, 0.0)
		if dir.length_squared() < 0.0001:
			dir = body.flat_aim_forward()
	return dir.normalized()


func flat_right() -> Vector3:
	return body.flat_right()


func query_skill(
	skill: SkillDef, dir: Vector3, candidates: Array
) -> Array[Dictionary]:
	return body.query_skill(skill, dir, candidates)


func raise_carry_onto_floor(enemy: Node, spot: Vector3, carry_dir: Vector3) -> Vector3:
	var forward := Vector3(carry_dir.x, 0.0, carry_dir.z)
	if forward.length_squared() < 0.0001:
		forward = Vector3.FORWARD
	else:
		forward = forward.normalized()
	var floor_y := -INF
	for probe_xz in [spot, spot + forward * enemy.body_radius]:
		var hit: Dictionary = body.world_ray(
			probe_xz + Vector3.UP * 2.0,
			probe_xz + Vector3.DOWN * 2.5,
			WORLD_LAYER,
			[body.get_collision_rid(), enemy.get_rid()]
		)
		if not hit.is_empty():
			floor_y = maxf(floor_y, hit.position.y)
	if floor_y > spot.y:
		spot.y = floor_y
	return spot


## True when the enemy's capsule at the given spot overlaps world geometry.
## The test capsule is lifted a hair so resting exactly on the floor counts
## as clear, while any wall, pillar, or stair overlap still blocks the spot.
func carry_spot_blocked(enemy: Node, spot: Vector3) -> bool:
	return body.shape_blocked(
		enemy.collision_shape.shape,
		Transform3D(
			Basis.IDENTITY,
			spot + enemy.collision_shape.position + Vector3.UP * CARRY_GEOMETRY_LIFT
		),
		WORLD_LAYER,
		[body.get_collision_rid(), enemy.get_rid()]
	)


# --- Cooldowns and snapshot ------------------------------------------------

func _tick_skill_cooldowns(tick_delta: float) -> void:
	for cooldowns in weapon_cooldowns:
		for i in range(cooldowns.size()):
			cooldowns[i] = maxf(cooldowns[i] - tick_delta, 0.0)


func get_combat_snapshot() -> CombatSnapshot:
	var snap := CombatSnapshot.new()
	snap.state = state
	snap.health = float(body.health)
	snap.max_health = float(body.max_health)
	snap.combat_timer = float(body.get_combat_timer())
	snap.pitch = float(body.get_pitch())

	snap.attack_active = attack_active
	snap.attack_index = attack_index
	snap.attack_phase = attack_phase
	snap.attack_timer = attack_timer
	snap.attack_buffer = attack_buffer
	snap.combo_grace = combo_grace
	snap.attack_dir = attack_dir

	snap.air_slash_available = air_slash_available
	snap.air_slash_active = air_slash_active
	snap.air_slash_phase = air_slash_phase
	snap.air_slash_timer = air_slash_timer
	snap.air_slash_dir = air_slash_dir

	snap.skill_slot = cast.slot
	snap.skill_id = cast.skill.id if cast.skill != null else &""
	snap.skill_behavior = int(cast.skill.behavior) if cast.skill != null else -1
	snap.skill_phase = cast.phase
	snap.skill_timer = cast.timer
	snap.skill_cancelable = cast.cancelable()
	snap.skill_dir = cast.dir
	snap.skill_hit_count = cast.hit_ids.size()
	snap.skill_hit_ids = cast.hit_ids.keys()
	snap.skill_carried = cast.carried.size()

	snap.dodge_charges = dodge_charges
	snap.dodge_max_charges = body.dodge_max_charges
	snap.dodge_recharge_ratio = get_dodge_recharge_ratio()
	snap.dodge_recharge_timer = dodge_recharge_timer
	snap.dodge_cooldown = dodge_cooldown
	snap.dodge_timer = dodge_timer
	snap.dodge_duration = body.dodge_duration
	snap.invuln_timer = invuln_timer

	snap.air_jumps_left = air_jumps_left
	snap.coyote_timer = coyote_timer
	snap.jump_buffer = jump_buffer
	snap.jump_launch_pending = jump_launch_pending
	snap.wall_jump_cooldown = wall_jump_cooldown
	snap.on_floor = body.is_on_floor()

	snap.active_weapon_id = get_active_weapon_id()
	snap.active_weapon_index = active_index
	snap.skill_cooldowns = get_skill_remaining()
	snap.weapon_cooldowns = get_weapon_cooldowns()
	snap.sword_visible = body.is_sword_visible()
	snap.bow_visible = body.is_bow_visible()

	snap.storm_aiming = storm.aiming
	snap.storm_target_valid = storm.target_valid
	snap.storm_target = storm.target
	snap.storm_marker_visible = storm.marker_visible
	snap.storm_skill_slot = storm.slot
	return snap.copy()


## Local helper: yaw from a flat direction, matching the body's visual yaw.
func _dir_from_yaw(yaw: float) -> Vector3:
	return Vector3(-sin(yaw), 0.0, -cos(yaw))
