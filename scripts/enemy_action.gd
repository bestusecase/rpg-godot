class_name EnemyAction
extends RefCounted

## Action timeline for one enemy body: windup, active, recovery, stun, and
## carry, plus attack execution and the attack cooldown. Awareness decides when
## to start an attack; this module runs the timeline and turns the strike into
## damage, projectiles, and presentation requests.

const ArrowProjectileScript = preload("res://scripts/arrow.gd")
const SUMMON_CONTENT_ID := &"summoner_orb"
const ARCHER_ARROW_CONTENT_ID := &"archer_arrow"

var body: Object
var state := CombatEnums.EnemyState.IDLE
var state_timer := 0.0
var attack_cd := 0.0
var knockback := Vector3.ZERO
## The player body holding this enemy while `state == CARRIED`. It is cleared
## on release, death, and scenario staging so a stale carrier can never keep an
## enemy in a carried pose.
var carrier: Node3D = null


func _init(actor_body: Object) -> void:
	body = actor_body


func tick_cooldown(delta: float) -> void:
	attack_cd = maxf(attack_cd - delta, 0.0)


## Advances the attack timeline. CHASE, IDLE, and RETURN movement live in
## EnemyAwareness, so those states are deliberately ignored here.
func tick(delta: float) -> void:
	match state:
		CombatEnums.EnemyState.WINDUP:
			_tick_windup(delta)
		CombatEnums.EnemyState.ACTIVE:
			_tick_active(delta)
		CombatEnums.EnemyState.RECOVER:
			_tick_recover(delta)
		CombatEnums.EnemyState.STUN:
			_tick_stun(delta)


func enter_chase() -> void:
	if state == CombatEnums.EnemyState.CHASE:
		return
	state = CombatEnums.EnemyState.CHASE
	attack_cd = maxf(attack_cd, 0.2)


func enter_return() -> void:
	state = CombatEnums.EnemyState.RETURN
	state_timer = 0.0
	body.velocity.x = 0.0
	body.velocity.z = 0.0
	body.hit_zone.hide_zone()
	body.presentation.set_telegraph(false)
	body.presentation.reset_weapon()
	body.presentation.apply_body_color(state)


func enter_idle() -> void:
	state = CombatEnums.EnemyState.IDLE
	state_timer = 0.0
	body.velocity.x = 0.0
	body.velocity.z = 0.0
	body.hit_zone.hide_zone()
	body.presentation.set_telegraph(false)
	body.presentation.reset_weapon()


func start_windup() -> void:
	state = CombatEnums.EnemyState.WINDUP
	state_timer = body.windup_time
	body.velocity.x = 0.0
	body.velocity.z = 0.0
	body.presentation.set_telegraph(true)
	body.presentation.raise_weapon(body.windup_time)


func enter_stun(duration: float, impulse: Vector3) -> void:
	var previous := state_timer if state == CombatEnums.EnemyState.STUN else 0.0
	state = CombatEnums.EnemyState.STUN
	carrier = null
	state_timer = maxf(previous, duration)
	knockback = Vector3(impulse.x, 0.0, impulse.z)
	body.hit_zone.hide_zone()
	body.presentation.set_telegraph(false)
	body.presentation.reset_weapon()
	body.presentation.apply_body_color(state)


func enter_carry(carrier_body: Node3D = null) -> void:
	state = CombatEnums.EnemyState.CARRIED
	carrier = carrier_body
	body.velocity = Vector3.ZERO
	knockback = Vector3.ZERO
	body.hit_zone.hide_zone()
	body.presentation.set_telegraph(false)
	body.presentation.reset_weapon()
	body.presentation.apply_body_color(state)


func release_from_carry(direction: Vector3, stun_time: float = -1.0) -> void:
	var flat := Vector3(direction.x, 0.0, direction.z)
	if flat.length_squared() > 0.001:
		flat = flat.normalized()
	carrier = null
	knockback = flat * 7.0
	state = CombatEnums.EnemyState.STUN
	state_timer = body.carried_release_stun if stun_time < 0.0 else stun_time
	body.hit_zone.hide_zone()
	body.presentation.apply_body_color(state)


func mark_dead() -> void:
	carrier = null
	state = CombatEnums.EnemyState.DEAD


func _tick_windup(delta: float) -> void:
	if body.behavior == "archer" and body.awareness.target_is_alive():
		# The archer side-steps while drawing but never advances or retreats.
		var dir: Vector3 = body.awareness.flat_dir_to_target()
		body.presentation.face_dir(dir)
		var lateral: Vector3 = body.awareness.lateral(dir) * body.move_speed * 0.35
		body.velocity.x = move_toward(body.velocity.x, lateral.x, 12.0 * delta)
		body.velocity.z = move_toward(body.velocity.z, lateral.z, 12.0 * delta)
	elif body.behavior == "summoner" and body.awareness.target_is_alive():
		body.presentation.face_dir(body.awareness.flat_dir_to_target())
		body.velocity.x = 0.0
		body.velocity.z = 0.0
	else:
		body.velocity.x = 0.0
		body.velocity.z = 0.0
		if body.awareness.target_is_alive():
			body.presentation.face_dir(body.awareness.flat_dir_to_target())
	state_timer -= delta
	if state_timer <= 0.0:
		state = CombatEnums.EnemyState.ACTIVE
		state_timer = body.active_time
		body.sync_hit_zone()
		strike()
		body.presentation.swing_weapon()
		body.presentation.set_telegraph(false)


func _tick_active(delta: float) -> void:
	body.velocity.x = 0.0
	body.velocity.z = 0.0
	state_timer -= delta
	if state_timer <= 0.0:
		state = CombatEnums.EnemyState.RECOVER
		state_timer = body.recovery_time
		body.sync_hit_zone()


func _tick_recover(delta: float) -> void:
	body.velocity.x = 0.0
	body.velocity.z = 0.0
	state_timer -= delta
	if state_timer <= 0.0:
		state = CombatEnums.EnemyState.CHASE
		attack_cd = body.attack_interval


func _tick_stun(delta: float) -> void:
	body.velocity.x = knockback.x
	body.velocity.z = knockback.z
	knockback = knockback.move_toward(Vector3.ZERO, 30.0 * delta)
	state_timer -= delta
	if state_timer <= 0.0:
		state = CombatEnums.EnemyState.CHASE
		attack_cd = minf(attack_cd, 0.25)
		body.presentation.apply_body_color(state)
		body.presentation.set_weapon_rest()


func strike() -> void:
	if not body.awareness.target_is_alive():
		return
	match body.behavior:
		"archer":
			_fire_arrow()
		"summoner":
			_fire_orb()
		_:
			_strike_melee()


func _strike_melee() -> void:
	var report: Array = body.hit_zone.query_enemy_swing(body.facing_dir(), [body.awareness.target])
	if report.is_empty():
		return
	if not body.awareness.has_line_of_sight():
		return
	body.awareness.target.take_damage(body.damage, body.global_position)


## Fires at the player's chest at release with no predictive lead. The arrow
## targets only the player group, so it can never damage another enemy.
func _fire_arrow() -> void:
	var from: Vector3 = body.global_position + Vector3.UP * (body.body_height * 0.7)
	_fire_projectile(from, body.projectile_speed, ARCHER_ARROW_CONTENT_ID, "enemy_arrow", false)


## A slow straight-line orb. It reuses the arrow's swept-path query under the
## existing arrow actor kind, so it cannot tunnel through the player.
func _fire_orb() -> void:
	var from: Vector3 = body.global_position + Vector3.UP * (body.body_height * 0.75)
	_fire_projectile(from, body.orb_speed, SUMMON_CONTENT_ID, "orb", true)


func _fire_projectile(
	from: Vector3, speed: float, content_id: StringName, kind: String, is_orb: bool
) -> void:
	var target: Node3D = body.awareness.target
	var to: Vector3 = target.get_aim_point() \
		if target.has_method("get_aim_point") \
		else target.global_position + Vector3.UP * 1.0
	var direction := to - from
	if direction.length_squared() < 0.0001:
		direction = body.facing_dir()
	var shot = ArrowProjectileScript.new()
	shot.content_id = content_id
	shot.target_group = &"player"
	shot.direction = direction.normalized()
	shot.speed = speed
	shot.damage = body.damage
	shot.stun_time = 0.0
	shot.knockback_speed = 0.0
	shot.hit_kind = kind
	shot.pierce = false
	shot.attacker = body
	shot.orb = is_orb
	shot.lifetime = body.projectile_lifetime
	body.get_parent().add_child(shot)
	shot.global_position = from
	body.projectiles_fired += 1
	body.last_projectile_content_id = content_id
	body.last_projectile_speed = speed
