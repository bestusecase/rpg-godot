class_name ArrowStorm
extends Node3D

## World-owned Arrow Storm damage zone. It is placed by the player but lives
## under the level, so weapon swaps and player death do not interrupt it.

var radius := 5.0
var duration := 5.0
var tick_interval := 0.5
var tick_damage := 7.0
var hit_kind := "storm"
var attacker: Node
## Stable content ID of the skill that placed this storm.
var content_id: StringName = &""

var _duration_left := duration
var _tick_timer := 0.0
var _ticks_done := 0
var _tick_count := 0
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
	_tick_count = maxi(int(round(duration / maxf(tick_interval, 0.001))), 1)
	_hit_zone = HitZone.new()
	_hit_zone.name = "HitZone"
	add_child(_hit_zone)
	_sync_hit_zone()
	_spawn_falling_arrows()


func _sync_hit_zone() -> void:
	_hit_zone.show_storm(_skill)


func _physics_process(delta: float) -> void:
	_duration_left -= delta
	_sync_hit_zone()

	if _ticks_done < _tick_count:
		_tick_timer -= delta
		if _tick_timer <= 0.0:
			_tick()
			_ticks_done += 1
			_tick_timer += tick_interval

	_visual_timer -= delta
	if _visual_timer <= 0.0:
		_spawn_falling_arrows()
		_visual_timer += 0.25

	if _duration_left <= 0.0:
		queue_free()


func _tick() -> void:
	var targets: Array[Node] = get_tree().get_nodes_in_group("enemies")
	targets.append_array(get_tree().get_nodes_in_group("training_dummies"))
	var hits := _hit_zone.query_storm(_skill, targets)
	var hit_any := false
	for entry in hits:
		var enemy = entry.get("collider")
		if enemy == null or not enemy.has_method("apply_hit"):
			continue
		enemy.apply_hit(tick_damage, 0.0, Vector3.ZERO, hit_kind, attacker)
		hit_any = true

	if hit_any and attacker != null and is_instance_valid(attacker) \
		and attacker.has_method("notify_projectile_hit"):
		attacker.notify_projectile_hit(hit_kind)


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
