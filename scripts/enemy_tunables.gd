class_name EnemyTunables
extends Resource

## Stable-ID data definition for one enemy archetype: combat stats, awareness
## timings, behaviour selection, ranged-attack numbers, and body/carry
## presentation. Runtime state (health, target, state timers) lives on the enemy
## body. Geometry and navigation remain deploy-only.

enum Behavior {
	MELEE,
	ARCHER,
	SUMMONER,
}

const BEHAVIORS: Array[String] = ["melee", "archer", "summoner"]
const WEAPON_KINDS: Array[String] = ["sword", "club", "dagger", "bow", "staff"]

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
@export var vertical_hit_band: float = 1.2
@export var return_tolerance: float = 0.6

@export_group("Archetype")
## Stable behaviour name: melee, archer, or summoner.
@export_enum("melee", "archer", "summoner") var behavior: String = "melee"
## Hold distance used by the archer and summoner. Ignored by melee archetypes.
@export var preferred_range: float = 10.0
## Maximum flat distance at which an archer performs its close-range bow bash
## instead of starting a draw. Ignored by non-archers.
@export var bash_range: float = 3.0
## Damage dealt by the archer's bow bash. Ignored by non-archers.
@export var bash_damage: float = 6.0
## Horizontal shove speed applied by the bow bash, in m/s. Ignored by
## non-archers.
@export var bash_knockback: float = 14.0
## Telegraph time before the bow bash lands. Ignored by non-archers.
@export var bash_windup_time: float = 0.2
## Seconds between summons while engaged. Ignored by non-summoners.
@export var summon_interval: float = 5.0
## Most living minions one summoner may own at once. Ignored by non-summoners.
@export var max_summons: int = 4
## Stable ID of the `enemy_tunables` entry a summoner calls. A summoner must
## name an existing archetype; validation rejects a dangling ID.
@export var summon_enemy_id: StringName = &"dagger"
## Stable weapon prop name: sword, club, dagger, bow, or staff.
@export_enum("sword", "club", "dagger", "bow", "staff") var weapon_kind: String = "sword"
@export var wear_hat: bool = false
@export var is_brute: bool = false
@export var light_stun_immune: bool = false
@export var body_height: float = 1.5
@export var body_radius: float = 0.35
@export var body_color: Color = Color(0.62, 0.24, 0.19)
@export var weapon_length: float = 0.7
@export var carried_release_stun: float = 0.8

@export_group("Ranged")
## Straight-line projectile speed for the archer arrow or summoner orb.
@export var projectile_speed: float = 45.0
## Summoner orb speed. Slower than an arrow so it can be sidestepped.
@export var orb_speed: float = 20.0
## Seconds between summoner orbs when it is not summoning.
@export var orb_interval: float = 1.5
## Maximum range at which the summoner will lob an orb.
@export var orb_range: float = 18.0
## Lifetime in seconds for the archer arrow or summoner orb.
@export var projectile_lifetime: float = 3.0
