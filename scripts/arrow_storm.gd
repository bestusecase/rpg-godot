class_name ArrowStorm
extends Node3D

## World-owned Arrow Storm damage zone. It is placed by the player but lives
## under the level, so equipment changes and player death do not interrupt it.
##
## The dedicated server owns spawn, ticks, damage, lifetime, and cleanup. Ticks
## are emitted as domain signals so `GameServer` can label them with a stable
## tick identity and broadcast a reliable presentation event before the zone
## expires. Cosmetic falling arrows are client-side only.

## One authoritative tick is starting. The server uses this to allocate the
## stable combat identity for the tick's damage events before any hit applies.
signal tick_started(zone: Node, tick_index: int)
## One authoritative tick finished applying damage. `targets` contains the
## enemy nodes that took damage this tick.
signal tick_applied(zone: Node, tick_index: int, targets: Array)
## The zone reached the end of its authoritative lifetime.
signal finished(zone: Node)

## Geometry, cadence, and damage are copied from the validated SkillDef by
## configure before the zone enters the tree.
var radius: float
var duration: float
var tick_interval: float
var tick_damage: float
var hit_kind := "storm"
var attacker: Node
## Stable content ID of the skill that placed this storm.
var content_id: StringName = &""
## Stable identity assigned by the authoritative server. It is not a node path.
var attacker_actor_id := -1
## Server-only ownership tag for disconnect cleanup. Never serialized.
var owner_connection_id := -1
## Absolute Unix-millisecond lifetime boundaries, assigned by the server.
var started_at_ms := 0
var ends_at_ms := 0
## Total planned ticks and the number already applied. Both are replicated so
## every client can render the same tick cadence and remaining lifetime.
var tick_count := 1
var ticks_done := 0

var _duration_left: float
var _tick_timer := 0.0
var _visual_timer := 0.0
var _rng := RandomNumberGenerator.new()
var _skill: SkillDef
var _hit_zone: HitZone


func configure(skill: SkillDef) -> void:
	_skill = skill
	content_id = skill.id
	radius = skill.storm_radius
	duration = skill.storm_duration
	tick_interval = skill.storm_tick_interval
	tick_damage = skill.storm_tick_damage
	hit_kind = skill.hit_kind


func _ready() -> void:
	add_to_group("arrow_storms")
	_rng.randomize()
	_duration_left = duration
	tick_count = maxi(int(round(duration / maxf(tick_interval, 0.001))), 1)
	if ends_at_ms <= 0:
		# Local-play fallback. The dedicated server replaces both boundaries
		# with absolute server-clock values before broadcasting the zone.
		started_at_ms = Time.get_ticks_msec()
		ends_at_ms = started_at_ms + int(round(duration * 1000.0))
	_hit_zone = HitZone.new()
	_hit_zone.name = "HitZone"
	add_child(_hit_zone)
	_sync_hit_zone()
	_spawn_falling_arrows()


func _sync_hit_zone() -> void:
	_hit_zone.show_storm(_skill)


func get_tick_count() -> int:
	return tick_count


func get_ticks_done() -> int:
	return ticks_done


func get_remaining_ms(now_ms := -1) -> int:
	# The fixed-step countdown is the authoritative lifetime. `ends_at_ms` is an
	# absolute diagnostic boundary; mixing it with the monotonic uptime clock
	# would report an absurd remaining time, so never use it here.
	return int(round(maxf(_duration_left, 0.0) * 1000.0))


func _physics_process(delta: float) -> void:
	_duration_left -= delta
	_sync_hit_zone()

	if ticks_done < tick_count:
		_tick_timer -= delta
		if _tick_timer <= 0.0:
			_tick()
			_tick_timer += tick_interval

	_visual_timer -= delta
	if _visual_timer <= 0.0:
		_spawn_falling_arrows()
		_visual_timer += 0.25

	if _duration_left <= 0.0:
		finished.emit(self)
		queue_free()


func _tick() -> void:
	var index := ticks_done
	tick_started.emit(self, index)
	var targets: Array[Node] = get_tree().get_nodes_in_group("enemies")
	targets.append_array(get_tree().get_nodes_in_group("training_dummies"))
	var hits := _hit_zone.query_storm(_skill, targets)
	var damaged: Array[Node] = []
	var hit_any := false
	for entry in hits:
		var enemy = entry.get("collider")
		if enemy == null or not enemy.has_method("apply_hit"):
			continue
		var before := float(enemy.health)
		enemy.apply_hit(tick_damage, 0.0, Vector3.ZERO, hit_kind, attacker)
		# A dead or carried enemy ignores the hit. Only report targets whose
		# authoritative health actually changed this tick.
		if float(enemy.health) >= before:
			continue
		damaged.append(enemy)
		hit_any = true

	ticks_done = index + 1
	tick_applied.emit(self, index, damaged)

	if hit_any and attacker != null and is_instance_valid(attacker) \
		and attacker.has_method("notify_projectile_hit"):
		attacker.notify_projectile_hit(hit_kind)


## Cosmetic only: falling arrows are never authoritative actors and never deal
## damage. A real client may run the same animation locally.
func _spawn_falling_arrows() -> void:
	for _i in range(2):
		var visual := ArrowProjectile.build_visual()
		var angle := _rng.randf_range(0.0, TAU)
		var distance := sqrt(_rng.randf()) * radius * 0.92
		visual.position = Vector3(cos(angle) * distance, 7.0, sin(angle) * distance)
		visual.rotation.x = -PI * 0.5
		visual.add_to_group("storm_arrows")
		add_child(visual)
		var ground_y := 0.15
		var fall_time := _rng.randf_range(0.30, 0.45)
		var tween := create_tween()
		tween.tween_property(visual, "position:y", ground_y, fall_time)
		tween.tween_callback(visual.queue_free)
