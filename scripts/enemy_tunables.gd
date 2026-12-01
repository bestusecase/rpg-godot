class_name EnemyTunables
extends Resource

## Stable-ID data definition for one enemy archetype: combat stats, awareness
## timings, and body/carry presentation. Runtime state (health, target, state
## timers) lives on the enemy body. Geometry and navigation remain deploy-only.

@export_group("Identity")
@export var id: StringName = &""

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
## The player may not stray this far from the enemy's post while chased.
@export var leash_radius: float = 15.0
@export var vertical_hit_band: float = 1.2
@export var return_tolerance: float = 0.6

@export_group("Archetype")
@export var is_brute: bool = false
@export var light_stun_immune: bool = false
@export var body_height: float = 1.5
@export var body_radius: float = 0.35
@export var body_color: Color = Color(0.62, 0.24, 0.19)
@export var weapon_length: float = 0.7
@export var carried_release_stun: float = 0.8
