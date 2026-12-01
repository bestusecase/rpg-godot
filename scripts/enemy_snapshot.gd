class_name EnemySnapshot
extends RefCounted

## Read-only, domain-level view of one enemy's awareness and action state.
## Returns a fresh copy from `EnemyCharacter.get_enemy_snapshot()`.

var state := 0
var state_timer := 0.0
var attack_cd := 0.0
var health := 0.0
var max_health := 0.0
var dead := false
var aggroed := false
var behavior := ""
var target_id := 0

# Awareness
var provoked := false
var claimed := false
var lost_sight_time := 0.0
var has_line_of_sight := false
var post_position := Vector3.ZERO

# Weakness, carry, and presentation
var weakness_time := 0.0
var weakness_visible := false
var weakness_label := ""
var carried := false
var health_ratio := 0.0
var health_bar_visible := false
var telegraph_visible := false


func copy() -> EnemySnapshot:
	var out := EnemySnapshot.new()
	out.state = state
	out.state_timer = state_timer
	out.attack_cd = attack_cd
	out.health = health
	out.max_health = max_health
	out.dead = dead
	out.aggroed = aggroed
	out.behavior = behavior
	out.target_id = target_id
	out.provoked = provoked
	out.claimed = claimed
	out.lost_sight_time = lost_sight_time
	out.has_line_of_sight = has_line_of_sight
	out.post_position = post_position
	out.weakness_time = weakness_time
	out.weakness_visible = weakness_visible
	out.weakness_label = weakness_label
	out.carried = carried
	out.health_ratio = health_ratio
	out.health_bar_visible = health_bar_visible
	out.telegraph_visible = telegraph_visible
	return out
