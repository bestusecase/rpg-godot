class_name MovementPrediction
extends RefCounted

## Client-side prediction and smooth reconciliation for the local character.
##
## The client integrates the same planar locomotion model the authoritative
## player body uses (walk/sprint target speed, acceleration, camera-relative
## input axes) and keeps every unacknowledged command in a short history. Each
## snapshot names the newest input sequence the server applied for this actor;
## the client rewinds to that authoritative position, replays only newer
## commands, and carries the visual difference as a decaying render offset. The
## result is responsive local movement with no visible snap when the server
## corrects it. Vertical position stays authoritative because gravity, jumps,
## and collision resolution are server-side.

const DEFAULT_WALK_SPEED := 5.5
const DEFAULT_SPRINT_SPEED := 8.0
const DEFAULT_ACCELERATION := 35.0
const DEFAULT_SMOOTHING_MS := 120
const CORRECTION_DEADZONE := 0.01
const MAX_HISTORY := 128

var walk_speed := DEFAULT_WALK_SPEED
var sprint_speed := DEFAULT_SPRINT_SPEED
var acceleration := DEFAULT_ACCELERATION
var smoothing_ms := DEFAULT_SMOOTHING_MS

var position := Vector3.ZERO
var velocity := Vector3.ZERO
var yaw := 0.0
var pitch := 0.0

var last_acked_seq := -1
var corrections := 0
var max_correction := 0.0
var last_error := 0.0
var commands_predicted := 0

var _history: Array[Dictionary] = []
var _last_buttons := 0
var _initialized := false
var _render_offset := Vector3.ZERO
var _render_offset_started_ms := 0


func _init(
	initial_walk_speed := DEFAULT_WALK_SPEED,
	initial_sprint_speed := DEFAULT_SPRINT_SPEED,
	initial_acceleration := DEFAULT_ACCELERATION
) -> void:
	walk_speed = initial_walk_speed
	sprint_speed = initial_sprint_speed
	acceleration = initial_acceleration


func reset(authoritative_position: Vector3) -> void:
	position = authoritative_position
	velocity = Vector3.ZERO
	last_acked_seq = -1
	_history.clear()
	_last_buttons = 0
	_initialized = true
	_render_offset = Vector3.ZERO


## Integrates one newly created command. The caller invokes this exactly once
## per sequence, no matter how many times the message is actually transmitted.
func push_command(command: Dictionary, delta: float, now_ms: int) -> void:
	if not _initialized:
		reset(Vector3.ZERO)
	var sequence := int(command.get("seq", -1))
	if sequence <= last_acked_seq or _has_sequence(sequence):
		return

	var look_value: Variant = command.get("look", [yaw, pitch])
	if typeof(look_value) == TYPE_ARRAY and look_value.size() == 2:
		yaw = float(look_value[0])
		pitch = float(look_value[1])

	var buttons := int(command.get("buttons", 0))
	var move := Vector2.ZERO
	var move_value: Variant = command.get("move", [0.0, 0.0])
	if typeof(move_value) == TYPE_ARRAY and move_value.size() == 2:
		move = Vector2(float(move_value[0]), float(move_value[1]))
	move = move.limit_length(1.0)

	_integrate(move, buttons, delta)
	_last_buttons = buttons
	_history.append({
		"seq": sequence,
		"move": move,
		"buttons": buttons,
		"yaw": yaw,
		"dt": delta,
	})
	while _history.size() > MAX_HISTORY:
		_history.pop_front()
	commands_predicted += 1


## Rewinds to the server's authoritative transform for this actor and replays
## every command newer than `ack_seq`. The difference between the pre-rewind
## render position and the reconciled one becomes a decaying render offset, so
## the visible body glides to the corrected position instead of snapping.
func apply_authoritative(
	record: Dictionary,
	ack_seq: int,
	now_ms: int
) -> void:
	if record.is_empty():
		return
	var authoritative := NetProtocol.record_vector(record, "pos")
	if not _initialized:
		reset(authoritative)
		last_acked_seq = ack_seq
		return

	var rendered_before := render_position(now_ms)
	last_acked_seq = maxi(last_acked_seq, ack_seq)

	var replay: Array[Dictionary] = []
	for entry in _history:
		if int(entry["seq"]) > last_acked_seq:
			replay.append(entry)
	_history = replay

	position = authoritative
	velocity = Vector3.ZERO
	_last_buttons = 0
	for entry in replay:
		yaw = float(entry.get("yaw", yaw))
		_integrate(entry["move"], int(entry["buttons"]), float(entry["dt"]))
		_last_buttons = int(entry["buttons"])

	last_error = rendered_before.distance_to(position)
	if last_error > CORRECTION_DEADZONE:
		corrections += 1
		max_correction = maxf(max_correction, last_error)
		_render_offset = rendered_before - position
		_render_offset_started_ms = now_ms


## The position a presentation layer should draw this instant: the predicted
## position plus the still-decaying correction offset.
func render_position(now_ms: int) -> Vector3:
	if not _initialized:
		return Vector3.ZERO
	return position + _render_offset * _smoothing_alpha(now_ms)


func pending_commands() -> int:
	return _history.size()


func get_state(now_ms: int) -> Dictionary:
	return {
		"position": position,
		"render_position": render_position(now_ms),
		"velocity": velocity,
		"yaw": yaw,
		"pitch": pitch,
		"last_acked_seq": last_acked_seq,
		"pending_commands": _history.size(),
		"corrections": corrections,
		"max_correction": max_correction,
		"last_error": last_error,
		"commands_predicted": commands_predicted,
		"smoothing_ms": smoothing_ms,
	}


func _has_sequence(sequence: int) -> bool:
	for entry in _history:
		if int(entry["seq"]) == sequence:
			return true
	return false


func _integrate(move: Vector2, buttons: int, delta: float) -> void:
	if delta <= 0.0:
		return
	var direction := _world_direction(move)
	var target_speed := walk_speed
	if move.length_squared() > 0.0001 \
		and (buttons & NetProtocol.INPUT_BUTTON_SPRINT) != 0:
		target_speed = sprint_speed
	var desired := direction * target_speed
	var accel := acceleration
	velocity.x = move_toward(velocity.x, desired.x, accel * delta)
	velocity.z = move_toward(velocity.z, desired.z, accel * delta)
	position.x += velocity.x * delta
	position.z += velocity.z * delta


func _world_direction(move: Vector2) -> Vector3:
	# camera_yaw basis: -Z is forward, +X is right.
	var forward := Vector3(-sin(yaw), 0.0, -cos(yaw))
	var right := Vector3(cos(yaw), 0.0, -sin(yaw))
	var direction := right * move.x + forward * move.y
	if direction.length_squared() > 1.0:
		direction = direction.normalized()
	return direction


func _smoothing_alpha(now_ms: int) -> float:
	if _render_offset.length_squared() < 0.000001:
		return 0.0
	if smoothing_ms <= 0:
		return 0.0
	var elapsed := maxf(float(now_ms - _render_offset_started_ms), 0.0)
	var remaining := clampf(1.0 - elapsed / float(smoothing_ms), 0.0, 1.0)
	return remaining
