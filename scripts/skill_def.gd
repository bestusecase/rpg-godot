class_name SkillDef
extends Resource

## Pure-data definition of one weapon skill. Runtime state (cooldowns, phase
## timers, hit ids, targets) lives on the player so shared definitions stay
## immutable.

enum Behavior {
	DASH,
	RADIAL,
	OVERHEAD,
	JUMP_SLAM,
	CHARGED_ARC,
}

@export_group("Identity")
@export var id: StringName = &""
@export var display_name: String = ""
@export var color: Color = Color.WHITE
@export var behavior: Behavior = Behavior.DASH

@export_group("Cooldown")
@export var cooldown: float = 5.0

@export_group("Hit")
@export var damage: float = 0.0
@export var hit_kind: String = "light"
@export var stun_time: float = 0.0
@export var knockback_speed: float = 0.0
@export var weakness_duration: float = 0.0

@export_group("Shape")
@export var range: float = 2.4
@export var radius: float = 2.4
@export var arc_degrees: float = 180.0
@export var aim_assist_radius: float = 0.9
@export var line_length: float = 5.0
@export var line_width: float = 2.4
@export var line_offset: float = 0.4

@export_group("Timing")
@export var windup_time: float = 0.0
@export var active_time: float = 0.0
@export var recovery_time: float = 0.0
@export var charge_time: float = 0.0

@export_group("Dash")
@export var dash_distance: float = 8.0
@export var dash_duration: float = 0.3
@export var dash_hit_radius: float = 1.2
@export var dash_release_stun: float = 0.8

@export_group("Slam")
@export var hop_height: float = 1.4
@export var hop_up_time: float = 0.25
@export var hop_down_time: float = 0.25
@export var dive_speed: float = 18.0
