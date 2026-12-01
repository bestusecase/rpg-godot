class_name PlayerTunables
extends Resource

## Stable-ID data definition for player health, movement, jump, camera, dodge,
## and combo tuning. Runtime state (health, cooldowns, dodge charges) lives on
## the player body. Geometry, navigation, and code remain deploy-only.

@export_group("Identity")
@export var id: StringName = &""

@export_group("Health")
@export var max_health: float = 100.0

@export_group("Regen")
## Seconds without dealing or taking damage before health regenerates.
@export var regen_delay: float = 10.0
## Health restored per second once regeneration begins.
@export var regen_per_second: float = 10.0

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
