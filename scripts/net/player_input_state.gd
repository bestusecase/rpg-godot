class_name PlayerInputState
extends RefCounted

## Server-side control intent for one authoritative player slot.
##
## A `GameServer` connection owns one instance and attaches it to its player
## body. Commands are applied as they arrive (at the 30 Hz input rate) while the
## body ticks at 60 Hz, so held buttons persist and edge-triggered buttons are
## latched for exactly one physics tick. The server never reads a client
## position: this object carries movement axes, look angles, and button bits.

var active := false
var move := Vector2.ZERO
var look_yaw := 0.0
var look_pitch := 0.0
var held_buttons := 0
var command_seq := -1
var command_tick := -1
var applied_commands := 0

var _pending_buttons := 0
var _tick_buttons := 0
var _tick_held := 0


## Applies one validated command in sequence order. A button transition from
## released to held is latched for the body's next physics tick; repeated held
## buttons do not re-trigger. Redundant commands are filtered by the server
## before they reach this method.
func apply_command(command: Dictionary) -> void:
	active = true
	var buttons := int(command.get("buttons", 0))
	_pending_buttons |= buttons & ~held_buttons
	held_buttons = buttons

	var move_value: Variant = command.get("move", [0.0, 0.0])
	if typeof(move_value) == TYPE_ARRAY and move_value.size() == 2:
		move = Vector2(float(move_value[0]), float(move_value[1]))
	var look_value: Variant = command.get("look", [0.0, 0.0])
	if typeof(look_value) == TYPE_ARRAY and look_value.size() == 2:
		look_yaw = float(look_value[0])
		look_pitch = float(look_value[1])
	command_seq = int(command.get("seq", command_seq))
	command_tick = int(command.get("tick", command_tick))
	applied_commands += 1


## Latches the edges collected since the previous tick. Called once at the top
## of each body physics tick before any action is read.
func begin_tick() -> void:
	_tick_held = held_buttons
	_tick_buttons = _pending_buttons
	_pending_buttons = 0


func is_held(bit: int) -> bool:
	return bit != 0 and (_tick_held & bit) != 0


func just_pressed(bit: int) -> bool:
	return bit != 0 and (_tick_buttons & bit) != 0


static func action_bit(action: StringName) -> int:
	return NetProtocol.button_bit(action)
