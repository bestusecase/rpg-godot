class_name EnemyCharacter
extends CharacterBody3D

## Shared enemy body for the combat prototype. This node owns collision, health,
## the HitZone host, visual-node hosting, actor-level signals, and tunables.
## `EnemyAction` runs the attack timeline, `EnemyAwareness` owns perception and
## chase policy, and `EnemyPresentation` owns the health bar, weakness label,
## materials, telegraph flash, and weapon tween.
##
## Stats, awareness timings, behaviour selection, ranged-attack numbers, and
## archetype presentation come from the validated EnemyTunables resource
## resolved by the simulation (grunt, brute, dagger, archer, or summoner).

signal died
signal aggro_changed(active: bool)
signal summoned_minion(minion: Node3D)
## One authoritative damage application. The dedicated server relays this as a
## reliable combat event; local play ignores it. `attacker` may be null for
## environmental damage.
signal damaged(amount: float, attacker: Node, kind: String)

## Canonical enemy state values live in CombatEnums. The alias keeps existing
## `EnemyCharacter.State` call sites working.
const State = CombatEnums.EnemyState

## Runtime tuning copied from the validated EnemyTunables resource by
## apply_tunables before _ready. The content registry is the only source: the
## body deliberately has no exported or literal gameplay defaults, so an actor
## cannot enter the world with values a content pack never supplied.
var max_health: float
var move_speed: float
var damage: float
var attack_range: float
var windup_time: float
var active_time: float
var recovery_time: float
var attack_interval: float
var gravity: float

## The player must be within this true 3D distance and visible to aggro.
var aggro_radius: float
## Seconds without line of sight before an aggroed enemy gives up.
var give_up_time: float
var vertical_hit_band: float
var return_tolerance: float

## Stable behaviour name: melee, archer, or summoner.
var behavior: String
## Archer/summoner hold distance.
var preferred_range: float
## Archer close-range bow bash statistics.
var bash_range: float
var bash_damage: float
var bash_knockback: float
var bash_windup_time: float
var summon_interval: float
var max_summons: int
## Stable weapon prop name: sword, club, dagger, bow, or staff.
var weapon_kind: String
var wear_hat := false
var is_brute := false
var light_stun_immune := false
var body_height: float
var body_radius: float
var body_color: Color
var weapon_length: float
var carried_release_stun: float

var projectile_speed: float
var orb_speed: float
var orb_interval: float
var orb_range: float
var projectile_lifetime: float

@onready var hit_zone: HitZone = $HitZone
@onready var collision_shape: CollisionShape3D = $CollisionShape3D
@onready var visual: Node3D = $Visual
@onready var body_mesh: MeshInstance3D = $Visual/Body
@onready var facing_mesh: MeshInstance3D = $Visual/Facing
@onready var weapon_pivot: Node3D = $Visual/WeaponPivot
@onready var weapon_mesh: MeshInstance3D = $Visual/WeaponPivot/Weapon
@onready var nav_agent: NavigationAgent3D = $NavigationAgent3D

var health: float
var weakness_time := 0.0

## Stable ID of the validated EnemyTunables resource applied at spawn.
var tunables_id: StringName = &""

## Stable runtime binding key owned by RuntimeContentApplier. Never a node
## path or engine instance ID.
var content_binding_key := ""
## The simulation owns spawn naming and the per-summoner cap. Summoned bodies
## point back at it so they use the exact placed-enemy spawn path.
var simulation: Node = null
## Living minions this body has summoned. Entries may become freed instances;
## the count filters on is_instance_valid.
var summoned_minions: Array[Node3D] = []
## Set on summoned bodies so a reset and the clear counter can tell them apart.
var summon_owner: Node3D = null
## Presentation/test observability for the ranged archetypes.
var projectiles_fired := 0
var last_projectile_content_id: StringName = &""
var last_projectile_speed := 0.0

var _dead := false
var _action: EnemyAction
var _awareness: EnemyAwareness
var _presentation: EnemyPresentation


## Read-only module access for the body's own composition and for future debug
## overlays. Tests still observe through the snapshot and staging verbs.
var action: EnemyAction:
	get:
		return _action


var awareness: EnemyAwareness:
	get:
		return _awareness


var presentation: EnemyPresentation:
	get:
		return _presentation


## Compatibility surface for existing call sites. Runtime data is owned by the
## action and awareness modules.
var state: int:
	get:
		return _action.state if _action != null else State.IDLE
	set(value):
		if _action != null:
			_action.state = value


var state_timer: float:
	get:
		return _action.state_timer if _action != null else 0.0
	set(value):
		if _action != null:
			_action.state_timer = value


var attack_cd: float:
	get:
		return _action.attack_cd if _action != null else 0.0
	set(value):
		if _action != null:
			_action.attack_cd = value


var knockback: Vector3:
	get:
		return _action.knockback if _action != null else Vector3.ZERO
	set(value):
		if _action != null:
			_action.knockback = value


var target: Node3D:
	get:
		return _awareness.target if _awareness != null else null
	set(value):
		if _awareness != null:
			_awareness.target = value


var home_position: Vector3:
	get:
		return _awareness.home_position if _awareness != null else Vector3.ZERO
	set(value):
		if _awareness != null:
			_awareness.home_position = value


## Copies a validated archetype definition onto the body. The simulation calls
## this before add_child, so _ready builds the collider, mesh, and health bar
## from the final content values.
func apply_tunables(tunables: EnemyTunables) -> void:
	if tunables == null:
		return
	tunables_id = tunables.id
	max_health = tunables.max_health
	move_speed = tunables.move_speed
	damage = tunables.damage
	attack_range = tunables.attack_range
	windup_time = tunables.windup_time
	active_time = tunables.active_time
	recovery_time = tunables.recovery_time
	attack_interval = tunables.attack_interval
	gravity = tunables.gravity
	aggro_radius = tunables.aggro_radius
	give_up_time = tunables.give_up_time
	vertical_hit_band = tunables.vertical_hit_band
	return_tolerance = tunables.return_tolerance
	behavior = tunables.behavior
	preferred_range = tunables.preferred_range
	bash_range = tunables.bash_range
	bash_damage = tunables.bash_damage
	bash_knockback = tunables.bash_knockback
	bash_windup_time = tunables.bash_windup_time
	summon_interval = tunables.summon_interval
	max_summons = tunables.max_summons
	weapon_kind = tunables.weapon_kind
	wear_hat = tunables.wear_hat
	is_brute = tunables.is_brute
	light_stun_immune = tunables.light_stun_immune
	body_height = tunables.body_height
	body_radius = tunables.body_radius
	body_color = tunables.body_color
	weapon_length = tunables.weapon_length
	carried_release_stun = tunables.carried_release_stun
	projectile_speed = tunables.projectile_speed
	orb_speed = tunables.orb_speed
	orb_interval = tunables.orb_interval
	orb_range = tunables.orb_range
	projectile_lifetime = tunables.projectile_lifetime


## Rebinds live stats from the same stable enemy archetype ID while preserving
## the current health fraction. The applier only calls this outside windup,
## active, recovery, stun, and carry, so an in-flight strike finishes on the
## values it started with.
func rebind_content(tunables: EnemyTunables) -> bool:
	if tunables == null or not is_node_ready():
		return false
	var health_ratio := health / max_health if max_health > 0.0 else 1.0
	apply_tunables(tunables)
	health = 0.0 if _dead else clampf(health_ratio * max_health, 0.0, max_health)
	if _presentation != null:
		_presentation.update_health_bar()
	return true


func _ready() -> void:
	health = max_health
	_action = EnemyAction.new(self)
	_awareness = EnemyAwareness.new(self)
	_presentation = EnemyPresentation.new(
		self, visual, body_mesh, facing_mesh, weapon_pivot, weapon_mesh
	)
	_action.attack_cd = randf_range(0.2, 0.7)
	_awareness.setup()
	_setup_visuals()
	_presentation.setup_overlays()


## Virtual seam kept for TrainingDummy, which extends the silhouette after the
## shared presentation builds the body and weapon props.
func _setup_visuals() -> void:
	_presentation.setup_visuals()


func _physics_process(delta: float) -> void:
	_sync_hit_zone()
	_tick_weakness(delta)
	if _action == null:
		return
	if _action.state == State.DEAD or _action.state == State.CARRIED:
		return

	_awareness.ensure_target()
	_action.tick_cooldown(delta)

	if is_on_floor():
		velocity.y = -0.5
	else:
		velocity.y = maxf(velocity.y - gravity * delta, -40.0)

	_awareness.tick(delta)
	_action.tick(delta)

	move_and_slide()


func _tick_weakness(delta: float) -> void:
	if weakness_time <= 0.0:
		return
	weakness_time = maxf(weakness_time - delta, 0.0)
	_presentation.set_weakness(weakness_time, _dead)


func apply_weakness(duration: float) -> void:
	if _dead or duration <= 0.0:
		return
	weakness_time += duration
	_presentation.set_weakness(weakness_time, _dead)


## Read-only status view for the replicated actor record (#85). Weakness,
## stun, knockback, and carry are decided here on the authoritative body; the
## client only mirrors the result and never derives or submits these values.
## `carrier` is filled by the actor registry with the stable carrier actor id
## when the carrier has one.
func get_network_status_state() -> Dictionary:
	var status := {
		"weakness_ms": int(ceil(maxf(weakness_time, 0.0) * 1000.0)),
		"stun_ms": 0,
		"knockback": [0.0, 0.0, 0.0],
		"carried": false,
		"carrier": -1,
	}
	if _action == null:
		return status
	status["carried"] = _action.state == State.CARRIED
	if _action.state == State.STUN:
		status["stun_ms"] = int(ceil(maxf(_action.state_timer, 0.0) * 1000.0))
		status["knockback"] = [
			snappedf(_action.knockback.x, 0.01),
			snappedf(_action.knockback.y, 0.01),
			snappedf(_action.knockback.z, 0.01),
		]
	return status


## The player body currently carrying this enemy, or null. The authoritative
## action module owns the reference; this is only a read seam for replication.
func get_carrier() -> Node3D:
	return _action.carrier if _action != null else null


## Locks this enemy onto the first player that damages it. A later attacker
## cannot steal a live claim; it only takes over when the current target has
## died or left the world.
func claim_target(attacker: Node) -> bool:
	return _awareness.claim_target(attacker)


func is_claimed() -> bool:
	return _awareness != null and _awareness.is_claimed()


## The player this enemy is currently tracking, for tests and diagnostics.
func get_target() -> Node3D:
	return _awareness.target if _awareness != null else null


func set_post(post: Vector3) -> void:
	_awareness.set_post(post)


func get_post_position() -> Vector3:
	return _awareness.get_post_position() if _awareness != null else Vector3.ZERO


## Chest-height point used by aim assist and line-of-sight rays.
func get_aim_point() -> Vector3:
	var center_height: float = clampf(body_height * 0.5, 0.5, 1.2)
	return global_position + Vector3.UP * center_height


## The vertical slice an attack shape may reach, read by HitZone.
func get_vertical_hit_band() -> float:
	return vertical_hit_band


## The enemy's listed melee reach, read by HitZone before adding its padding.
func get_attack_range() -> float:
	return attack_range


func is_aggroed() -> bool:
	if _action == null:
		return false
	return _action.state == State.CHASE \
		or _action.state == State.WINDUP \
		or _action.state == State.ACTIVE \
		or _action.state == State.RECOVER \
		or _action.state == State.STUN


func is_idle() -> bool:
	return _action != null and _action.state == State.IDLE


func is_returning() -> bool:
	return _action != null and _action.state == State.RETURN


func get_behavior() -> String:
	return behavior


## Read-only enemy view for tests, diagnostics, and a future debug overlay.
func get_enemy_snapshot() -> EnemySnapshot:
	var snap := EnemySnapshot.new()
	if _action != null:
		snap.state = _action.state
		snap.state_timer = _action.state_timer
		snap.attack_cd = _action.attack_cd
		snap.carried = _action.state == State.CARRIED
	snap.health = health
	snap.max_health = max_health
	snap.dead = _dead
	snap.aggroed = is_aggroed()
	snap.behavior = behavior
	if _awareness != null:
		snap.target_id = _awareness.target.get_instance_id() \
			if _awareness.target != null and is_instance_valid(_awareness.target) else 0
		snap.provoked = _awareness.provoked
		snap.claimed = _awareness.claimed
		snap.lost_sight_time = _awareness.lost_sight_time
		snap.post_position = _awareness.home_position
		snap.has_line_of_sight = has_line_of_sight()
	snap.weakness_time = weakness_time
	if _presentation != null:
		snap.weakness_visible = _presentation.is_weakness_visible()
		snap.weakness_label = _presentation.get_weakness_text()
		snap.health_bar_visible = _presentation.is_health_bar_visible()
		snap.telegraph_visible = _presentation.telegraph_on
	snap.health_ratio = health / max_health if max_health > 0.0 else 0.0
	return snap.copy()


## Clears awareness bookkeeping without touching the action state. Used by
## scenario staging so a test does not hand-assemble private fields.
func reset_awareness() -> void:
	if _awareness != null:
		_awareness.reset()


## Clears weakness and hides its label in one scenario step.
func clear_weakness() -> void:
	weakness_time = 0.0
	if _presentation != null:
		_presentation.set_weakness(0.0, _dead)


## Public line-of-sight query used by tests and diagnostics.
func has_line_of_sight() -> bool:
	return _awareness.has_line_of_sight() if _awareness != null else false


## Public candidate line-of-sight query used by tests and diagnostics.
func has_line_of_sight_to(candidate: Node3D) -> bool:
	return _awareness.has_line_of_sight_to(candidate) if _awareness != null else false


func is_summoner() -> bool:
	return behavior == "summoner"


## Forces an aggroed state at spawn. Summoned minions use this so they attack
## immediately instead of waiting to notice the player.
func aggro_now() -> void:
	if _awareness != null:
		_awareness.aggro_now()


# --- Scenario staging -----------------------------------------------------

## Places this enemy at a fresh post and clears health, cooldown, knockback,
## weakness, and awareness in one deterministic step. Scenario/debug control
## only; production combat never calls it.
func stage_at_post(
	post: Vector3,
	new_state: int = State.IDLE,
	health_value: float = -1.0,
	attack_cooldown: float = 999.0
) -> void:
	global_position = post
	_awareness.home_position = post
	health = max_health if health_value < 0.0 else maxf(health_value, 0.0)
	velocity = Vector3.ZERO
	weakness_time = 0.0
	_action.state = new_state
	_action.state_timer = 0.0
	_action.attack_cd = attack_cooldown
	_action.knockback = Vector3.ZERO
	_action.carrier = null
	_action.bashing = false
	_awareness.reset()
	_presentation.update_health_bar()
	_presentation.set_weakness(0.0, _dead)
	_presentation.set_telegraph(false)
	_presentation.reset_weapon()
	_presentation.apply_body_color(new_state)
	hit_zone.hide_zone()


## Points this enemy at a specific body without running acquisition. The claim
## flag defaults on so a staged first-attacker test has the same bookkeeping as
## a real hit.
func force_target(new_target: Node3D, claim := true) -> void:
	_awareness.target = new_target
	_awareness.claimed = claim and new_target != null
	_awareness.lost_sight_time = 0.0


## Forces a named action/awareness state. CHASE, IDLE, and RETURN use their
## normal transition side effects; the timeline states accept an optional
## starting timer.
func force_state(new_state: int, timer := 0.0) -> void:
	match new_state:
		State.CHASE:
			_awareness.begin_chase()
		State.IDLE:
			_awareness.enter_idle()
		State.RETURN:
			_awareness.begin_return()
		_:
			_action.state = new_state
			_action.state_timer = timer
			_action.knockback = Vector3.ZERO
			_action.carrier = null
			_action.bashing = false
			velocity.x = 0.0
			velocity.z = 0.0
			hit_zone.hide_zone()
			_presentation.set_telegraph(new_state == State.WINDUP)
			if new_state == State.WINDUP:
				_presentation.raise_weapon(windup_time)
			else:
				_presentation.reset_weapon()
			_presentation.apply_body_color(new_state)


## Makes the next attack instant without touching the action state. The
## summoner orb timer is included because it gates the ranged windup.
func force_attack_ready() -> void:
	_action.attack_cd = 0.0
	_awareness.orb_timer = 0.0


## Scenario seam: run one awareness decision without waiting for a physics
## tick. Tests use this with physics disabled to observe acquisition timing.
func advance_awareness(delta: float) -> void:
	_awareness.update_awareness(delta)


# --- Combat and carry -----------------------------------------------------

func apply_hit(
	amount: float,
	stun_time: float,
	knockback_velocity: Vector3,
	kind: String,
	attacker: Node = null
) -> void:
	if _dead or _action.state == State.CARRIED:
		return

	var before := health
	if weakness_time > 0.0:
		amount *= 2.0
	health = maxf(health - amount, 0.0)
	var applied := before - health
	_presentation.update_health_bar()
	_presentation.flash()
	if applied > 0.0:
		damaged.emit(applied, attacker, kind)

	var can_stun := stun_time > 0.0
	if kind == "light" and light_stun_immune:
		can_stun = false

	if is_brute:
		knockback_velocity = Vector3.ZERO
		if kind == "dash":
			stun_time = minf(stun_time, 0.5)

	if can_stun:
		_action.enter_stun(stun_time, knockback_velocity)
	else:
		# Basic attacks can shove without interrupting the enemy's state.
		velocity.x += knockback_velocity.x
		velocity.z += knockback_velocity.z

	if health <= 0.0:
		_die()
		return

	_awareness.provoke(attacker)


func begin_carry(carrier: Node3D) -> bool:
	if _dead or is_brute:
		return false
	if _action.state == State.CARRIED:
		return true
	_action.enter_carry(carrier)
	collision_layer = 0
	collision_mask = 0
	return true


func release_from_carry(direction: Vector3, stun_time: float = -1.0) -> void:
	if _dead:
		return
	_action.release_from_carry(direction, stun_time)
	collision_layer = 4
	collision_mask = 1


func is_alive() -> bool:
	return not _dead


## Restores authoritative health from a persisted town timeline. Used only for a
## surviving placed enemy across a server restart; it never applies damage,
## stun, knockback, death, aggro, or hit feedback.
func restore_health(value: float) -> void:
	if _dead or max_health <= 0.0:
		return
	health = clampf(value, 0.001, max_health)
	_presentation.update_health_bar()


func is_stunned() -> bool:
	return _action != null and _action.state == State.STUN


# --- Summoning ------------------------------------------------------------

func living_minion_count() -> int:
	var count := 0
	for minion in summoned_minions:
		if is_instance_valid(minion) and minion.is_alive():
			count += 1
	return count


func can_summon() -> bool:
	return living_minion_count() < max_summons


func register_minion(minion: Node3D) -> void:
	if minion == null:
		return
	var living: Array[Node3D] = []
	for entry in summoned_minions:
		if is_instance_valid(entry):
			living.append(entry)
	living.append(minion)
	summoned_minions = living


func perform_summon() -> void:
	if simulation == null or not simulation.has_method("request_summon"):
		return
	var minion: Node3D = simulation.request_summon(self)
	if minion == null:
		return
	register_minion(minion)
	summoned_minion.emit(minion)
	_presentation.play_summon_flash()


# --- Frame helpers and presentation compatibility -------------------------

## The flat facing used by both the swing hit test and its visual zone.
func facing_dir() -> Vector3:
	var facing := -visual.global_transform.basis.z
	facing.y = 0.0
	if facing.length_squared() < 0.0001:
		return Vector3.FORWARD
	return facing.normalized()


## Public host seam for the action timeline; the visibility rule stays here.
func sync_hit_zone() -> void:
	_sync_hit_zone()


## The host owns visibility. It asks the live action state every tick, so
## cancels, death, and overlapping windows cannot leave a stale volume.
func _sync_hit_zone() -> void:
	if _dead or _action == null or _action.state != State.ACTIVE:
		hit_zone.hide_zone()
		return
	if behavior == "melee":
		hit_zone.show_enemy_swing(facing_dir())
	elif behavior == "archer" and _action.is_bashing():
		hit_zone.show_enemy_swing(facing_dir(), bash_range)
	else:
		hit_zone.hide_zone()


func notify_aggro(active: bool) -> void:
	aggro_changed.emit(active)


## TrainingDummy calls this inherited hook after its own health changes.
func _update_health_bar() -> void:
	if _presentation != null:
		_presentation.update_health_bar()


## TrainingDummy calls this inherited hook after its own health changes.
func _flash() -> void:
	if _presentation != null:
		_presentation.flash()


func _die() -> void:
	if _dead:
		return
	_dead = true
	_action.mark_dead()
	health = 0.0
	collision_layer = 0
	collision_mask = 0
	hit_zone.hide_zone()
	_presentation.set_dead()
	died.emit()

	var tween := create_tween()
	tween.tween_property(visual, "scale", Vector3(0.02, 0.02, 0.02), 0.25)
	tween.parallel().tween_property(visual, "rotation:z", 0.7, 0.25)
	await tween.finished
	queue_free()
