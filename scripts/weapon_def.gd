class_name WeaponDef
extends Resource

## Pure-data definition of one equipped weapon: its skill loadout, basic-attack
## profile, air-attack mode, and placeholder visual style. Runtime state
## (cooldowns, attack phase, combo index) lives on the player.

enum AttackMode {
	MELEE_ARC,
	PROJECTILE,
}

enum AirMode {
	AIR_SLASH,
	CONTINUE_COMBO,
}

enum VisualStyle {
	GREATSWORD,
	BOW,
	## No weapon mesh. Used by the code-built unarmed profile.
	NONE,
}

@export_group("Identity")
@export var id: StringName = &""
@export var display_name: String = ""
@export var visual_style: VisualStyle = VisualStyle.GREATSWORD
@export var attack_mode: AttackMode = AttackMode.MELEE_ARC
@export var air_mode: AirMode = AirMode.AIR_SLASH
## A two-handed weapon keeps an equipped off-hand item in its slot but makes it
## inactive: no effect, no world appearance, and a dimmed HUD entry.
@export var two_handed := false
@export var skills: WeaponSkillSet

@export_group("Combo")
@export var light1_damage: float = 12.0
@export var light2_damage: float = 14.0
@export var finisher_damage: float = 35.0
@export var light_range: float = 2.4
@export var finisher_range: float = 3.2
@export var light_windup: float = 0.12
@export var light_active: float = 0.10
@export var light_recovery: float = 0.25
@export var finisher_windup: float = 0.35
@export var finisher_active: float = 0.12
@export var finisher_recovery: float = 0.45
## Horizontal speed multiplier while any basic attack is active.
@export var light_strafe_multiplier: float = 0.6
@export var light_stun: float = 0.0
@export var finisher_stun: float = 0.0
@export var finisher_knockback: float = 10.0
@export var light_knockback: float = 2.5

@export_group("Projectile")
@export var projectile_speed: float = 45.0
## Seconds a fired projectile from this weapon stays alive.
@export var projectile_lifetime: float = 3.0

@export_group("Air Slash")
## Values used when air_mode is AIR_SLASH. The bow uses CONTINUE_COMBO
## instead and leaves these unused.
@export var air_slash_damage: float = 12.0
@export var air_slash_stun: float = 0.0
@export var air_slash_knockback: float = 2.5
@export var air_slash_range: float = 2.8
@export var air_slash_arc_degrees: float = 130.0
@export var air_slash_windup: float = 0.12
@export var air_slash_active: float = 0.10
@export var air_slash_recovery: float = 0.25
