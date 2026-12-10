class_name CombatSnapshot
extends RefCounted

## Read-only, domain-level view of one actor's combat state. The actor returns a
## fresh copy from `get_combat_snapshot()`, so mutating this object can never
## change live combat state.

# Actor body
var state := 0
var health := 0.0
var max_health := 0.0
var combat_timer := 0.0
var pitch := 0.0

# Ground combo
var attack_active := false
var attack_index := 0
var attack_phase := 0
var attack_timer := 0.0
var attack_buffer := 0.0
var combo_grace := 0.0
var attack_dir := Vector3.ZERO

# Air slash
var air_slash_available := true
var air_slash_active := false
var air_slash_phase := 0
var air_slash_timer := 0.0
var air_slash_dir := Vector3.ZERO

# Active skill
var skill_slot := -1
var skill_id: StringName = &""
var skill_behavior := -1
var skill_phase := 0
var skill_timer := 0.0
var skill_cancelable := true
var skill_dir := Vector3.ZERO
var skill_hit_count := 0
## Instance ids already struck by the active skill, in insertion order.
var skill_hit_ids: Array = []
var skill_carried := 0

# Dodge
var dodge_charges := 0
var dodge_max_charges := 0
var dodge_recharge_ratio := 1.0
var dodge_recharge_timer := 0.0
var dodge_cooldown := 0.0
var dodge_timer := 0.0
var dodge_duration := 0.0
var invuln_timer := 0.0

# Jump
var air_jumps_left := 0
var coyote_timer := 0.0
var jump_buffer := 0.0
var jump_launch_pending := false
var wall_jump_cooldown := 0.0
var on_floor := false

# Weapons and cooldowns
var active_weapon_id: StringName = &""
var active_weapon_index := 0
var skill_cooldowns: Array[float] = []
## One array per equipped weapon, in swap order. Spent cooldowns keep ticking
## on the unequipped weapon.
var weapon_cooldowns: Array = []
var sword_visible := true
var bow_visible := false

# Arrow storm aiming
var storm_aiming := false
var storm_target_valid := false
var storm_target := Vector3.ZERO
var storm_marker_visible := false
var storm_skill_slot := -1


## Returns an independent copy. Arrays are duplicated so a caller cannot reach
## into live cooldown storage through the returned value.
func copy() -> CombatSnapshot:
	var out := CombatSnapshot.new()
	out.state = state
	out.health = health
	out.max_health = max_health
	out.combat_timer = combat_timer
	out.pitch = pitch
	out.attack_active = attack_active
	out.attack_index = attack_index
	out.attack_phase = attack_phase
	out.attack_timer = attack_timer
	out.attack_buffer = attack_buffer
	out.combo_grace = combo_grace
	out.attack_dir = attack_dir
	out.air_slash_available = air_slash_available
	out.air_slash_active = air_slash_active
	out.air_slash_phase = air_slash_phase
	out.air_slash_timer = air_slash_timer
	out.air_slash_dir = air_slash_dir
	out.skill_slot = skill_slot
	out.skill_id = skill_id
	out.skill_behavior = skill_behavior
	out.skill_phase = skill_phase
	out.skill_timer = skill_timer
	out.skill_cancelable = skill_cancelable
	out.skill_dir = skill_dir
	out.skill_hit_count = skill_hit_count
	out.skill_hit_ids = skill_hit_ids.duplicate()
	out.skill_carried = skill_carried
	out.dodge_charges = dodge_charges
	out.dodge_max_charges = dodge_max_charges
	out.dodge_recharge_ratio = dodge_recharge_ratio
	out.dodge_recharge_timer = dodge_recharge_timer
	out.dodge_cooldown = dodge_cooldown
	out.dodge_timer = dodge_timer
	out.dodge_duration = dodge_duration
	out.invuln_timer = invuln_timer
	out.air_jumps_left = air_jumps_left
	out.coyote_timer = coyote_timer
	out.jump_buffer = jump_buffer
	out.jump_launch_pending = jump_launch_pending
	out.wall_jump_cooldown = wall_jump_cooldown
	out.on_floor = on_floor
	out.active_weapon_id = active_weapon_id
	out.active_weapon_index = active_weapon_index
	out.skill_cooldowns = skill_cooldowns.duplicate()
	out.weapon_cooldowns = weapon_cooldowns.duplicate(true)
	out.sword_visible = sword_visible
	out.bow_visible = bow_visible
	out.storm_aiming = storm_aiming
	out.storm_target_valid = storm_target_valid
	out.storm_target = storm_target
	out.storm_marker_visible = storm_marker_visible
	out.storm_skill_slot = storm_skill_slot
	return out
