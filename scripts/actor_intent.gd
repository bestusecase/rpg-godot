class_name ActorIntent
extends RefCounted

## One tick of sampled actor input. The move-set runtime consumes this plain
## value and never reads Input, camera nodes, or the command stream directly.
##
## Held bits describe actions that stay down across ticks (sprint/dodge hold).
## Pressed bits are latched once per physics tick so a one-tick tap keeps the
## same buffering a real press gets inside the runtime.

const JUMP := 1 << 0
const ATTACK := 1 << 1
const DODGE := 1 << 2
const SPRINT := 1 << 3
## Reserved and unused: the local equipment screen replaces the old instant
## weapon swap, and the matching network button bit is intentionally not
## renumbered while online equipment commands are deferred.
const SWAP_WEAPON := 1 << 4
const CANCEL := 1 << 5
const SKILL_1 := 1 << 6
const SKILL_2 := 1 << 7
const SKILL_3 := 1 << 8
const SKILL_4 := 1 << 9
const SKILL_5 := 1 << 10

## Every action the move set can observe. Order is not significant; the actor
## samples the same list for local play and the command stream.
const ACTIONS: Array[StringName] = [
	&"jump",
	&"attack",
	&"dodge",
	&"ui_cancel",
	&"skill_1",
	&"skill_2",
	&"skill_3",
	&"skill_4",
	&"skill_5",
]

## Camera-relative planar movement direction. Length is clamped to 1 by the
## actor sampler; the move set applies the walk/sprint/air tuning.
var move := Vector3.ZERO
## Absolute aim, not a mouse delta. When `has_aim` is false the actor keeps its
## current camera orientation.
var aim_yaw := 0.0
var aim_pitch := 0.0
var has_aim := false
var pressed := 0
var held := 0


static func bit_for(action: StringName) -> int:
	match action:
		&"jump":
			return JUMP
		&"attack":
			return ATTACK
		&"dodge":
			return DODGE
		&"sprint":
			return SPRINT
		&"ui_cancel":
			return CANCEL
		&"skill_1":
			return SKILL_1
		&"skill_2":
			return SKILL_2
		&"skill_3":
			return SKILL_3
		&"skill_4":
			return SKILL_4
		&"skill_5":
			return SKILL_5
	return 0


func press(bit: int) -> void:
	pressed |= bit


func hold(bit: int, on: bool = true) -> void:
	if on:
		held |= bit
	else:
		held &= ~bit


func is_pressed(bit: int) -> bool:
	return bit != 0 and (pressed & bit) != 0


func is_held(bit: int) -> bool:
	return bit != 0 and (held & bit) != 0


func press_action(action: StringName) -> void:
	press(bit_for(action))


func hold_action(action: StringName, on: bool = true) -> void:
	hold(bit_for(action), on)


func is_action_pressed(action: StringName) -> bool:
	return is_pressed(bit_for(action))


func is_action_held(action: StringName) -> bool:
	return is_held(bit_for(action))
