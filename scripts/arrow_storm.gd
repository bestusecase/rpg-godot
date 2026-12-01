class_name ArrowStorm
extends Node3D

## World-owned Arrow Storm damage zone. It is placed by the player but lives
## under the level, so weapon swaps and player death do not interrupt it.

var radius := 5.0
var duration := 5.0
var tick_interval := 0.5
var tick_damage := 7.0
var height_band := 1.5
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

var _ring: MeshInstance3D


func configure(skill: SkillDef) -> void:
	content_id = skill.id
	radius = skill.storm_radius
	duration = skill.storm_duration
	tick_interval = skill.storm_tick_interval
	tick_damage = skill.storm_tick_damage
	height_band = skill.storm_height_band
	hit_kind = skill.hit_kind


func _ready() -> void:
	add_to_group("arrow_storms")
	_rng.randomize()
	_duration_left = duration
	_tick_count = maxi(int(round(duration / maxf(tick_interval, 0.001))), 1)
	_build_ring()
	_spawn_falling_arrows()


func _build_ring() -> void:
	_ring = MeshInstance3D.new()
	var torus := TorusMesh.new()
	torus.inner_radius = maxf(radius - 0.12, 0.01)
	torus.outer_radius = radius
	torus.rings = 64
	torus.ring_segments = 8
	_ring.mesh = torus
	var material := StandardMaterial3D.new()
	material.albedo_color = Color(0.48, 0.82, 1.0, 0.45)
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.cull_mode = BaseMaterial3D.CULL_DISABLED
	_ring.material_override = material
	_ring.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_ring.position.y = 0.06
	add_child(_ring)


func _physics_process(delta: float) -> void:
	_duration_left -= delta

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
	var hit_any := false
	var targets: Array[Node] = get_tree().get_nodes_in_group("enemies")
	targets.append_array(get_tree().get_nodes_in_group("training_dummies"))
	for enemy in targets:
		if not is_instance_valid(enemy) or not enemy.has_method("apply_hit"):
			continue
		if enemy.has_method("is_alive") and not enemy.is_alive():
			continue
		var offset: Vector3 = enemy.global_position - global_position
		if Vector2(offset.x, offset.z).length() > radius:
			continue
		if absf(offset.y) > height_band:
			continue
		enemy.apply_hit(tick_damage, 0.0, Vector3.ZERO, hit_kind)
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
