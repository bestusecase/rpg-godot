class_name EnemyAwareness
extends RefCounted

## Awareness and chase policy for one enemy body: target acquisition, the
## first-attacker claim, line-of-sight give-up, return-to-post, and the melee,
## archer, and summoner archetype movement. It owns no attack timeline; it only
## decides when to ask EnemyAction to start one.

const ARCHER_HOLD_MARGIN := 2.0

var body: Object
var target: Node3D
var home_position := Vector3.ZERO
var provoked := false
## True once a player has damaged this enemy. The first attacker owns the
## target until it dies or detaches; ordinary sight only acquires while
## unclaimed.
var claimed := false
var lost_sight_time := 0.0
var summon_timer := 0.0
var orb_timer := 0.0


func _init(actor_body: Object) -> void:
	body = actor_body


## Initial state captured at `_ready`, matching the original body's setup.
func setup() -> void:
	target = body.get_tree().get_first_node_in_group("player")
	home_position = body.global_position
	summon_timer = body.summon_interval
	orb_timer = body.orb_interval


func ensure_target() -> void:
	if target == null or not is_instance_valid(target):
		target = first_targetable_player()


## Advances awareness and the movement owned by the current awareness state.
## The action timeline is ticked separately, in the same physics tick.
func tick(delta: float) -> void:
	update_awareness(delta)
	if body.behavior == "summoner" \
		and body.is_aggroed() \
		and body.action.state != CombatEnums.EnemyState.STUN:
		summon_timer -= delta
		orb_timer -= delta

	match body.action.state:
		CombatEnums.EnemyState.IDLE:
			_tick_idle(delta)
		CombatEnums.EnemyState.RETURN:
			_tick_return(delta)
		CombatEnums.EnemyState.CHASE:
			_tick_chase(delta)


## Scenario seam: run one awareness decision without waiting for a physics
## tick. Tests use this with physics disabled to observe acquisition timing.
func update_awareness(delta: float) -> void:
	if not target_is_alive():
		var replacement := acquire_visible_target(INF)
		if replacement != null:
			set_target(replacement)
			lost_sight_time = 0.0
			if body.action.state == CombatEnums.EnemyState.IDLE \
				or body.action.state == CombatEnums.EnemyState.RETURN:
				begin_chase()
		elif body.action.state != CombatEnums.EnemyState.IDLE \
			and body.action.state != CombatEnums.EnemyState.RETURN:
			begin_return()
		return

	var visible := has_line_of_sight()

	if body.action.state == CombatEnums.EnemyState.IDLE \
		or body.action.state == CombatEnums.EnemyState.RETURN:
		if body.action.state == CombatEnums.EnemyState.RETURN \
			and body.global_position.distance_to(home_position) <= body.return_tolerance:
			enter_idle()
			return
		# Unclaimed acquisition is deterministic: the first targetable player
		# in slot order that is both inside aggro range and visible.
		var acquired := acquire_visible_target()
		if acquired != null:
			set_target(acquired)
			begin_chase()
		return

	# There is no hard post leash: an engaged enemy keeps chasing while it can
	# see the player, no matter how far it has been pulled from its post. A
	# brief sight break is held. Only after more than give_up_time seconds does
	# it look for another visible player and otherwise return to its post.
	if visible:
		lost_sight_time = 0.0
		return

	lost_sight_time += delta
	if lost_sight_time < body.give_up_time:
		return
	# Any visible player can take over after the grace, not only one already
	# inside the original aggro radius.
	var retarget := acquire_visible_target(INF)
	if retarget != null:
		set_target(retarget)
		lost_sight_time = 0.0
		begin_chase()
		return
	begin_return()


## Locks this enemy onto the first player that damages it. A later attacker
## cannot steal a live claim; it only takes over when the current target has
## died or left the world.
func claim_target(attacker: Node) -> bool:
	if not body.is_alive() or not is_targetable_player(attacker):
		return false
	if claimed and target_is_alive() and target != attacker:
		return false
	target = attacker
	claimed = true
	return true


func is_claimed() -> bool:
	return claimed


func get_target() -> Node3D:
	return target


## Any hit makes the damaged enemy retaliate, even from beyond its normal aggro
## radius. Only the enemy that took the hit is provoked. The first attacker
## claims the target; later attackers cannot steal it while it lives.
func provoke(attacker: Node = null) -> void:
	if not body.is_alive():
		return
	var claimant := attacker
	if not is_targetable_player(claimant):
		claimant = first_targetable_player()
	if claimant != null:
		var keep_claim := claimed and target_is_alive()
		if not keep_claim:
			target = claimant
		claimed = true
	provoked = true
	lost_sight_time = 0.0
	if body.action.state == CombatEnums.EnemyState.IDLE \
		or body.action.state == CombatEnums.EnemyState.RETURN:
		begin_chase()


func begin_chase() -> void:
	if body.action.state == CombatEnums.EnemyState.CHASE:
		return
	body.action.enter_chase()
	lost_sight_time = 0.0
	body.notify_aggro(true)


func begin_return() -> void:
	if body.action.state == CombatEnums.EnemyState.RETURN \
		or body.action.state == CombatEnums.EnemyState.DEAD:
		return
	body.action.enter_return()
	lost_sight_time = 0.0
	provoked = false
	claimed = false
	body.notify_aggro(false)


func enter_idle() -> void:
	body.action.enter_idle()
	lost_sight_time = 0.0
	provoked = false
	claimed = false


## Forces an aggroed state at spawn. Summoned minions use this so they attack
## immediately instead of waiting to notice the player.
func aggro_now() -> void:
	target = first_targetable_player()
	if target == null:
		return
	claimed = false
	provoked = true
	lost_sight_time = 0.0
	summon_timer = body.summon_interval
	orb_timer = body.orb_interval
	begin_chase()


## Clears awareness bookkeeping without touching the action state. Used by
## scenario staging so a test does not hand-assemble private fields.
func reset() -> void:
	provoked = false
	lost_sight_time = 0.0


func set_post(post: Vector3) -> void:
	home_position = post


func get_post_position() -> Vector3:
	return home_position


func get_summon_timer() -> float:
	return summon_timer


func get_orb_timer() -> float:
	return orb_timer


## Public line-of-sight query used by tests, diagnostics, and the action strike.
func has_line_of_sight() -> bool:
	if target == null or not is_instance_valid(target):
		return false
	return has_line_of_sight_to(target)


func has_line_of_sight_to(candidate: Node3D) -> bool:
	if candidate == null or not is_instance_valid(candidate):
		return false
	var from: Vector3 = body.global_position + Vector3.UP * (body.body_height * 0.85)
	var to: Vector3 = candidate.get_aim_point() \
		if candidate.has_method("get_aim_point") \
		else candidate.global_position + Vector3.UP * 1.0
	var query := PhysicsRayQueryParameters3D.create(from, to, 1)
	query.collide_with_bodies = true
	query.collide_with_areas = false
	return body.get_world_3d().direct_space_state.intersect_ray(query).is_empty()


## Deterministic acquisition order for co-op: stable player slot, then instance
## id as a final tie-break for bodies outside the normal slot layout.
func targetable_players() -> Array:
	var candidates: Array = []
	for node in body.get_tree().get_nodes_in_group("player"):
		if is_targetable_player(node):
			candidates.append(node)
	candidates.sort_custom(func(a: Node, b: Node) -> bool:
		var a_slot := int(a.get("player_slot"))
		var b_slot := int(b.get("player_slot"))
		if a_slot != b_slot:
			return a_slot < b_slot
		return a.get_instance_id() < b.get_instance_id()
	)
	return candidates


func first_targetable_player() -> Node3D:
	var candidates := targetable_players()
	return candidates[0] if not candidates.is_empty() else null


func is_targetable_player(node: Variant) -> bool:
	if not (node is Node) or not is_instance_valid(node):
		return false
	if not (node as Node).is_inside_tree():
		return false
	if node.has_method("is_targetable"):
		return bool(node.is_targetable())
	if node.has_method("is_alive"):
		return bool(node.is_alive())
	return true


## First targetable player inside `max_distance` with a clear eye-to-chest ray.
func acquire_visible_target(max_distance: float = -1.0) -> Node3D:
	var limit: float = body.aggro_radius if max_distance < 0.0 else max_distance
	for candidate in targetable_players():
		if body.global_position.distance_to(candidate.global_position) > limit:
			continue
		if has_line_of_sight_to(candidate):
			return candidate
	return null


func set_target(new_target: Node3D) -> void:
	if new_target == null:
		return
	target = new_target


func target_is_alive() -> bool:
	if target == null or not is_instance_valid(target):
		return false
	if not target.is_inside_tree():
		return false
	if target.has_method("is_targetable"):
		return bool(target.is_targetable())
	if target.has_method("is_alive"):
		return target.is_alive()
	return true


# --- Chase movement -------------------------------------------------------

func _tick_idle(delta: float) -> void:
	body.velocity.x = move_toward(body.velocity.x, 0.0, 20.0 * delta)
	body.velocity.z = move_toward(body.velocity.z, 0.0, 20.0 * delta)


func _tick_return(delta: float) -> void:
	if body.global_position.distance_to(home_position) <= body.return_tolerance:
		enter_idle()
		return

	var dir := _path_dir_to(home_position)
	body.presentation.face_dir(dir)
	body.velocity.x = move_toward(body.velocity.x, dir.x * body.move_speed, 18.0 * delta)
	body.velocity.z = move_toward(body.velocity.z, dir.z * body.move_speed, 18.0 * delta)


func _tick_chase(delta: float) -> void:
	if not target_is_alive():
		body.velocity.x = move_toward(body.velocity.x, 0.0, 20.0 * delta)
		body.velocity.z = move_toward(body.velocity.z, 0.0, 20.0 * delta)
		return

	match body.behavior:
		"archer":
			_tick_archer_chase(delta)
		"summoner":
			_tick_summoner_chase(delta)
		_:
			_tick_melee_chase(delta)


func _tick_melee_chase(delta: float) -> void:
	var flat_distance := flat_distance_to_target()
	var vertical_gap := absf(target.global_position.y - body.global_position.y)
	var move_dir := _path_dir_to(target.global_position)
	var can_reach: bool = flat_distance <= body.attack_range + HitZone.ENEMY_REACH_PADDING \
		and vertical_gap <= body.vertical_hit_band \
		and has_line_of_sight()

	body.presentation.face_dir(move_dir)

	if can_reach and body.action.attack_cd <= 0.0:
		body.action.start_windup()
		return

	if flat_distance > body.attack_range * 0.92 or not can_reach:
		var push := _separation()
		var desired: Vector3 = move_dir * body.move_speed + push * 2.5
		desired.y = 0.0
		desired = desired.limit_length(body.move_speed)
		body.velocity.x = move_toward(body.velocity.x, desired.x, 18.0 * delta)
		body.velocity.z = move_toward(body.velocity.z, desired.z, 18.0 * delta)
	else:
		body.velocity.x = move_toward(body.velocity.x, 0.0, 20.0 * delta)
		body.velocity.z = move_toward(body.velocity.z, 0.0, 20.0 * delta)


## The archer holds the 8-14 m band: retreats inside 8 m, closes beyond its
## 14 m range, and strafes between. The band only drives movement: it fires with
## line of sight at any distance inside its attack range, including inside 8 m.
## Vertical separation never gates a shot, so a rooftop player inside the flat
## range is still a target while the sight ray is clear. Inside bash range it
## bashes instead of starting a draw, but the bash stays inside its hit band.
func _tick_archer_chase(delta: float) -> void:
	var flat_distance := flat_distance_to_target()
	var vertical_gap := absf(target.global_position.y - body.global_position.y)
	var move_dir := _path_dir_to(target.global_position)
	var visible := has_line_of_sight()
	var hold_inner: float = maxf(body.preferred_range - ARCHER_HOLD_MARGIN, 0.5)
	var hold_outer: float = body.attack_range
	body.presentation.face_dir(move_dir)

	if visible and body.action.attack_cd <= 0.0:
		if flat_distance <= body.bash_range \
			and vertical_gap <= body.vertical_hit_band:
			body.action.start_bash()
			return
		if flat_distance <= hold_outer:
			body.action.start_windup()
			return

	var desired := Vector3.ZERO
	if not visible:
		# Move toward the last sightline to reacquire the player.
		desired = move_dir * body.move_speed
	elif flat_distance < hold_inner:
		desired = -move_dir * body.move_speed
	elif flat_distance > hold_outer:
		desired = move_dir * body.move_speed
	else:
		desired = lateral(move_dir) * body.move_speed * 0.55

	desired += _separation() * 2.0
	desired.y = 0.0
	desired = desired.limit_length(body.move_speed)
	body.velocity.x = move_toward(body.velocity.x, desired.x, 18.0 * delta)
	body.velocity.z = move_toward(body.velocity.z, desired.z, 18.0 * delta)


## The summoner never melees. It flees, summons on its interval while engaged,
## and lobs a slow orb whenever it is waiting out the cooldown or at the cap.
func _tick_summoner_chase(delta: float) -> void:
	var flat_distance := flat_distance_to_target()
	var vertical_gap := absf(target.global_position.y - body.global_position.y)
	var move_dir := _path_dir_to(target.global_position)
	var visible := has_line_of_sight()
	body.presentation.face_dir(move_dir)

	if summon_timer <= 0.0:
		summon_timer = body.summon_interval
		if body.can_summon():
			body.perform_summon()
			return

	if visible and body.action.attack_cd <= 0.0 and orb_timer <= 0.0 \
		and flat_distance <= body.orb_range and vertical_gap <= body.vertical_hit_band:
		orb_timer = body.orb_interval
		body.action.start_windup()
		return

	var desired := Vector3.ZERO
	if not visible:
		desired = move_dir * body.move_speed
	elif flat_distance < body.preferred_range:
		desired = -move_dir * body.move_speed
	else:
		desired = lateral(move_dir) * body.move_speed * 0.35

	desired += _separation() * 2.0
	desired.y = 0.0
	desired = desired.limit_length(body.move_speed)
	body.velocity.x = move_toward(body.velocity.x, desired.x, 18.0 * delta)
	body.velocity.z = move_toward(body.velocity.z, desired.z, 18.0 * delta)


func lateral(dir: Vector3) -> Vector3:
	var flat := Vector3(dir.x, 0.0, dir.z)
	if flat.length_squared() < 0.0001:
		return Vector3.RIGHT
	return Vector3(-flat.z, 0.0, flat.x).normalized()


func flat_dir_to_target() -> Vector3:
	var dir: Vector3 = target.global_position - body.global_position
	dir.y = 0.0
	if dir.length_squared() < 0.0001:
		return Vector3.FORWARD
	return dir.normalized()


func flat_distance_to_target() -> float:
	var offset: Vector3 = target.global_position - body.global_position
	offset.y = 0.0
	return offset.length()


func _separation() -> Vector3:
	var push := Vector3.ZERO
	for other in body.get_tree().get_nodes_in_group("enemies"):
		if other == body or not is_instance_valid(other):
			continue
		if other.state == CombatEnums.EnemyState.DEAD \
			or other.state == CombatEnums.EnemyState.CARRIED:
			continue
		var away: Vector3 = body.global_position - other.global_position
		away.y = 0.0
		var length: float = away.length()
		if length > 0.001 and length < 1.15:
			push += away.normalized() * (1.15 - length)
	return push


## Follows the runtime navmesh so the enemy can take stairs between tiers.
## Falls back to a direct line while the navigation map is still syncing.
func _path_dir_to(point: Vector3) -> Vector3:
	var next := point
	if body.nav_agent != null:
		body.nav_agent.target_position = point
		var candidate: Vector3 = body.nav_agent.get_next_path_position()
		if candidate.distance_squared_to(body.global_position) > 0.01:
			next = candidate

	var dir: Vector3 = next - body.global_position
	dir.y = 0.0
	if dir.length_squared() < 0.0001:
		return Vector3.FORWARD
	return dir.normalized()
