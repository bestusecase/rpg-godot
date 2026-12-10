extends Node3D

## Headless shape tests for HitZone. This fixture boots no player, enemy scene,
## or arena: it stages simple collision bodies on the same physics layers the
## combat code uses, then observes the four domain verbs and their ordered hit
## reports.
## Run: godot --headless --path . res://tests/hit_zone_smoke.tscn

const Greatsword = preload("res://resources/weapons/greatsword.tres")
const DashSkill = preload("res://resources/skills/dash_attack.tres")
const RepulseSkill = preload("res://resources/skills/repulse.tres")
const OverheadSkill = preload("res://resources/skills/weakening_overhead.tres")
const SlamSkill = preload("res://resources/skills/jump_slam.tres")
const ChargedSweepSkill = preload("res://resources/skills/charged_sweep.tres")
const StormSkill = preload("res://resources/skills/arrow_storm.tres")

const PLAYER_LAYER := 2
const ENEMY_LAYER := 4

var actor: StaticBody3D
var zone: HitZone
var targets: Array[Node] = []
var walls: Array[StaticBody3D] = []
var failures: Array[String] = []


## Minimal staged body. The combat actors are CharacterBody3D on the player and
## enemy layers; a capsule on the same layer is enough to exercise shape queries.
class FixtureTarget:
	extends StaticBody3D

	var alive := true
	var layer := 4
	var aim_height := 1.0
	var vertical_hit_band := 1.2
	var attack_range := 1.8

	func _ready() -> void:
		collision_layer = layer
		collision_mask = 0
		var collider := CollisionShape3D.new()
		var capsule := CapsuleShape3D.new()
		capsule.radius = 0.4
		capsule.height = 1.8
		collider.shape = capsule
		collider.position = Vector3(0.0, 0.9, 0.0)
		add_child(collider)

	func is_alive() -> bool:
		return alive

	func get_aim_point() -> Vector3:
		return global_position + Vector3.UP * aim_height

	func get_vertical_hit_band() -> float:
		return vertical_hit_band

	func get_attack_range() -> float:
		return attack_range

	func apply_hit(
		_damage: float,
		_stun_time: float,
		_knockback_velocity: Vector3,
		_kind: String
	) -> void:
		pass


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	actor = FixtureTarget.new()
	actor.name = "Actor"
	actor.layer = ENEMY_LAYER
	add_child(actor)
	zone = HitZone.new()
	zone.name = "HitZone"
	actor.add_child(zone)
	await get_tree().physics_frame
	await _run()
	print("")
	if failures.is_empty():
		print("HIT ZONE SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("HIT ZONE SMOKE FAIL: ", failure)
		print("HIT ZONE SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	await _test_shape_table()
	await _test_shape_visibility_and_cache()
	await _test_sphere_sector_targets()
	await _test_weapon_body_touch_reach()
	await _test_dash_forward_only()
	await _test_storm_cylinder()
	await _test_slam_box()
	await _test_enemy_swing()
	await _test_path_query()
	await _test_target_filtering()


func _test_shape_table() -> void:
	await _fresh_fixture()

	var light_arc := 168.5
	var finisher_arc := 191.5

	zone.show_weapon_attack(
		Greatsword, HitZone.WeaponAttack.LIGHT, Vector3.FORWARD
	)
	_check_shape(
		HitZone.ShapeKind.SPHERE_SECTOR,
		{
			"radius": 2.4,
			"center_height": 1.0,
			"arc_degrees": light_arc,
			"band": 1.2,
			"direction": Vector3.FORWARD,
		},
		"light"
	)
	_check(zone.visible and zone.mesh != null, "light draws its volume")

	zone.show_weapon_attack(
		Greatsword, HitZone.WeaponAttack.FINISHER, Vector3.FORWARD
	)
	_check_shape(
		HitZone.ShapeKind.SPHERE_SECTOR,
		{
			"radius": 3.2,
			"center_height": 1.0,
			"arc_degrees": finisher_arc,
			"band": 1.2,
		},
		"finisher"
	)
	_check(zone.visible and zone.mesh != null, "finisher draws its volume")

	zone.show_weapon_attack(
		Greatsword, HitZone.WeaponAttack.AIR_SLASH, Vector3.FORWARD
	)
	_check_shape(
		HitZone.ShapeKind.CONE,
		{
			"radius": 2.8,
			"center_height": 1.1,
			"arc_degrees": 130.0,
			"direction": Vector3.FORWARD,
		},
		"air slash"
	)
	_check(zone.visible and zone.mesh != null, "air slash draws its volume")

	zone.show_skill(DashSkill, Vector3.FORWARD)
	_check_shape(
		HitZone.ShapeKind.SPHERE_SECTOR,
		{
			"radius": 1.2,
			"center_height": 1.0,
			"arc_degrees": 180.0,
			"band": 1.2,
		},
		"dash"
	)
	_check(zone.visible and zone.mesh != null, "dash draws its forward half")

	zone.show_skill(RepulseSkill, Vector3.FORWARD)
	_check_shape(
		HitZone.ShapeKind.SPHERE_SECTOR,
		{"radius": 3.2, "arc_degrees": 360.0, "band": 1.2},
		"repulse"
	)

	zone.show_skill(OverheadSkill, Vector3.FORWARD)
	_check_shape(
		HitZone.ShapeKind.SPHERE_SECTOR,
		{"radius": 2.8, "arc_degrees": 360.0, "band": 1.2},
		"overhead"
	)

	zone.show_skill(SlamSkill, Vector3.FORWARD)
	_check_shape(
		HitZone.ShapeKind.BOX,
		{
			"width": 2.4,
			"height": 3.0,
			"length": 5.0,
			"offset": 0.4,
			"band": 1.2,
		},
		"slam"
	)
	_check(zone.visible and zone.mesh != null, "slam draws its clipped box")

	zone.show_skill(ChargedSweepSkill, Vector3.FORWARD)
	_check_shape(
		HitZone.ShapeKind.SPHERE_SECTOR,
		{
			"radius": 4.0,
			"arc_degrees": 180.0,
			"band": 1.2,
		},
		"charged sweep"
	)

	zone.show_enemy_swing(Vector3.FORWARD)
	_check_shape(
		HitZone.ShapeKind.HALF_CYLINDER,
		{
			"radius": 2.25,
			"band": 1.2,
			"arc_degrees": 180.0,
			"direction": Vector3.FORWARD,
		},
		"enemy swing"
	)
	_check(zone.visible and zone.mesh != null, "enemy swing draws its half-cylinder")

	zone.show_enemy_swing(Vector3.FORWARD, 3.0)
	_check_shape(
		HitZone.ShapeKind.HALF_CYLINDER,
		{
			"radius": 3.45,
			"band": 1.2,
			"arc_degrees": 180.0,
			"direction": Vector3.FORWARD,
		},
		"bow bash override"
	)

	zone.show_storm(StormSkill)
	_check_shape(
		HitZone.ShapeKind.CYLINDER,
		{
			"radius": 5.0,
			"height_band": 1.5,
		},
		"storm"
	)
	_check(zone.visible and zone.mesh != null, "storm draws its ring and cylinder")

	zone.query_only = true
	zone.query_path(Vector3(0.0, 1.0, 0.0), Vector3(0.0, 1.0, -4.0), [])
	_check_shape(
		HitZone.ShapeKind.PATH,
		{
			"from": Vector3(0.0, 1.0, 0.0),
			"to": Vector3(0.0, 1.0, -4.0),
			"length": 4.0,
		},
		"arrow path"
	)


func _test_shape_visibility_and_cache() -> void:
	await _fresh_fixture()

	zone.show_weapon_attack(
		Greatsword, HitZone.WeaponAttack.LIGHT, Vector3.FORWARD
	)
	var cached_mesh: Mesh = zone.mesh
	_check(zone.visible, "a shown shape is visible")
	zone.show_weapon_attack(
		Greatsword, HitZone.WeaponAttack.LIGHT, Vector3.FORWARD
	)
	_check(zone.mesh == cached_mesh, "an unchanged shape reuses its cached mesh")
	zone.show_weapon_attack(
		Greatsword, HitZone.WeaponAttack.FINISHER, Vector3.FORWARD
	)
	_check(zone.mesh != cached_mesh, "a changed shape rebuilds its mesh")
	zone.hide_zone()
	_check(not zone.visible, "hide_zone hides the volume")
	_check(
		int(zone.get_shape_description().get("kind", -1)) == HitZone.ShapeKind.NONE,
		"hiding clears the shape description"
	)


func _test_sphere_sector_targets() -> void:
	await _fresh_fixture()
	var front := _spawn_target(Vector3(0.0, 0.0, -1.2))
	var side := _spawn_target(Vector3(1.2, 0.0, 0.0))
	var beyond := _spawn_target(Vector3(0.0, 0.0, -3.4))
	var above := _spawn_target(Vector3(0.0, 1.6, -1.2))
	var dead := _spawn_target(Vector3(0.3, 0.0, -1.0), false)
	await _settle()

	var report := zone.query_weapon_attack(
		Greatsword, HitZone.WeaponAttack.LIGHT, Vector3.FORWARD, targets
	)
	_check(_has_collider(report, front), "light report includes the front target")
	_check(not _has_collider(report, side), "light report skips the target outside its sector")
	_check(not _has_collider(report, beyond), "light report skips a target beyond reach")
	_check(not _has_collider(report, above), "light report skips a target above the band")
	_check(not _has_collider(report, dead), "light report skips a dead target")
	_check(not _has_collider(report, actor), "light report excludes the attacker")
	_check(report.size() == 1, "light report contains only the valid target")

	var finisher_report := zone.query_weapon_attack(
		Greatsword, HitZone.WeaponAttack.FINISHER, Vector3.FORWARD, targets
	)
	_check(
		_has_collider(finisher_report, side),
		"finisher report includes the wider side target"
	)


func _test_weapon_body_touch_reach() -> void:
	await _fresh_fixture()
	var touching := _spawn_target(Vector3(0.0, 0.0, -2.6))
	var outside := _spawn_target(Vector3(0.0, 0.0, -2.9))
	var radial_outside := _spawn_target(Vector3(0.0, 0.0, -3.4))
	await _settle()

	var report := zone.query_weapon_attack(
		Greatsword, HitZone.WeaponAttack.LIGHT, Vector3.FORWARD, targets
	)
	_check(
		_has_collider(report, touching),
		"a light keeps its original body-touch reach beyond the root radius"
	)
	_check(
		not _has_collider(report, outside),
		"a body fully outside the light sphere is still missed"
	)

	var radial_report := zone.query_skill(
		RepulseSkill, Vector3.FORWARD, targets
	)
	_check(
		_has_collider(radial_report, touching),
		"a radial skill includes a target root inside its listed range"
	)
	_check(
		not _has_collider(radial_report, radial_outside),
		"a radial skill still requires the root inside its listed range"
	)


func _test_dash_forward_only() -> void:
	await _fresh_fixture()
	var forward := _spawn_target(Vector3(0.0, 0.0, -0.9))
	var backward := _spawn_target(Vector3(0.0, 0.0, 0.9))
	await _settle()

	var report := zone.query_skill(
		DashSkill, Vector3.FORWARD, targets
	)
	_check(_has_collider(report, forward), "dash hits the enemy in front of it")
	_check(not _has_collider(report, backward), "dash misses the enemy behind it")

	var sideways := _spawn_target(Vector3(1.0, 0.0, 0.0))
	await _settle()
	report = zone.query_skill(DashSkill, Vector3.FORWARD, targets)
	_check(
		not _has_collider(report, sideways),
		"dash misses a target exactly beside its forward half"
	)


func _test_storm_cylinder() -> void:
	await _fresh_fixture()
	var inside := _spawn_target(Vector3(2.0, 0.0, 0.0))
	var above := _spawn_target(Vector3(0.0, 2.0, 0.0))
	var below := _spawn_target(Vector3(0.0, -2.0, 0.0))
	var outside := _spawn_target(Vector3(5.3, 0.0, 0.0))
	await _settle()

	var report := zone.query_storm(StormSkill, targets)
	_check(_has_collider(report, inside), "storm hits inside the cylinder")
	_check(not _has_collider(report, above), "storm misses above the height band")
	_check(not _has_collider(report, below), "storm misses below the height band")
	_check(not _has_collider(report, outside), "storm misses beyond the radius")
	_check(not _has_collider(report, actor), "storm excludes the attacker")


func _test_slam_box() -> void:
	await _fresh_fixture()
	var inside := _spawn_target(Vector3(0.0, 0.0, -3.0))
	var high_inside := _spawn_target(Vector3(0.0, 1.0, -3.0))
	var beyond := _spawn_target(Vector3(0.0, 0.0, -6.0))
	var beside := _spawn_target(Vector3(2.2, 0.0, -3.0))
	var above := _spawn_target(Vector3(0.0, 1.6, -3.0))
	var behind := _spawn_target(Vector3(0.0, 0.0, 0.4))
	await _settle()

	var report := zone.query_skill(
		SlamSkill, Vector3.FORWARD, targets
	)
	_check(_has_collider(report, inside), "slam hits inside the corridor")
	_check(
		_has_collider(report, high_inside),
		"slam query matches the drawn box above the root"
	)
	_check(not _has_collider(report, beyond), "slam misses beyond the corridor")
	_check(not _has_collider(report, beside), "slam misses beside the corridor")
	_check(not _has_collider(report, above), "slam misses above the clipped box")
	_check(not _has_collider(report, behind), "slam misses behind its offset")


func _test_enemy_swing() -> void:
	await _fresh_fixture()
	var player_front := _spawn_target(Vector3(0.0, 0.0, -1.5), true, PLAYER_LAYER)
	var player_behind := _spawn_target(Vector3(0.0, 0.0, 1.5), true, PLAYER_LAYER)
	var enemy_front := _spawn_target(Vector3(0.0, 0.0, -1.4), true, ENEMY_LAYER)
	await _settle()

	var report := zone.query_enemy_swing(
		Vector3.FORWARD, [player_front]
	)
	_check(
		_has_collider(report, player_front),
		"enemy swing hits the player in front of it"
	)
	_check(
		not _has_collider(report, player_behind),
		"enemy swing misses the player behind it"
	)
	_check(
		not _has_collider(report, enemy_front),
		"enemy swing ignores an enemy outside the player target set"
	)

	actor.attack_range = 2.4
	report = zone.query_enemy_swing(
		Vector3.FORWARD, [player_front, player_behind, enemy_front, actor]
	)
	_check(
		_has_collider(report, enemy_front),
		"enemy swing can target any supplied body of the right layer"
	)
	_check(not _has_collider(report, actor), "enemy swing excludes the attacker")

	var far := _spawn_target(Vector3(0.0, 0.0, -3.0), true, PLAYER_LAYER)
	await _settle()
	report = zone.query_enemy_swing(Vector3.FORWARD, [far])
	_check(not _has_collider(report, far), "enemy swing misses beyond its padded reach")

	actor.attack_range = 14.0
	report = zone.query_enemy_swing(Vector3.FORWARD, [far], 3.0)
	_check(
		_has_collider(report, far),
		"bow bash range override hits at 3 m despite the 14 m shot range"
	)
	report = zone.query_enemy_swing(Vector3.FORWARD, [far])
	_check(
		_has_collider(report, far),
		"enemy swing without a range override keeps using the host attack range"
	)
	actor.attack_range = 1.8


func _test_path_query() -> void:
	await _fresh_fixture()
	var near := _spawn_target(Vector3(0.0, 0.0, -2.0))
	var far := _spawn_target(Vector3(0.0, 0.0, -4.0))
	_add_wall(Vector3(0.0, 2.0, -6.0), Vector3(6.0, 4.0, 0.2))
	await _settle()

	var report := zone.query_path(
		Vector3(0.0, 1.0, 0.0), Vector3(0.0, 1.0, -10.0), targets
	)
	_check(report.size() == 3, "path report carries two targets and the wall")
	if report.size() == 3:
		_check(report[0].get("collider") == near, "path report reaches the near target first")
		_check(report[1].get("collider") == far, "path report reaches the far target second")
		_check(report[2].get("is_world_stop") == true, "path report ends at the world stop")
		_check(
			(report[0].get("position") as Vector3).z
				> (report[1].get("position") as Vector3).z,
			"path hit positions follow travel order"
		)

	await _fresh_fixture()
	var covered := _spawn_target(Vector3(0.0, 0.0, -3.0))
	_add_wall(Vector3(0.0, 2.0, -1.0), Vector3(6.0, 4.0, 0.2))
	await _settle()
	report = zone.query_path(
		Vector3(0.0, 1.0, 0.0), Vector3(0.0, 1.0, -10.0), targets
	)
	_check(report.size() == 1, "a wall in front ends the path report")
	if report.size() == 1:
		_check(report[0].get("is_world_stop") == true, "the only path hit is the wall")
	_check(not _has_collider(report, covered), "a target behind the wall is not reported")

	await _fresh_fixture()
	var dead := _spawn_target(Vector3(0.0, 0.0, -2.0), false)
	var alive := _spawn_target(Vector3(0.0, 0.0, -4.0))
	await _settle()
	report = zone.query_path(
		Vector3(0.0, 1.0, 0.0), Vector3(0.0, 1.0, -6.0), targets
	)
	_check(not _has_collider(report, dead), "a dead target does not absorb the path")
	_check(_has_collider(report, alive), "the path continues through a dead target")


func _test_target_filtering() -> void:
	await _fresh_fixture()
	var listed := _spawn_target(Vector3(0.0, 0.0, -1.5))
	var unlisted := _spawn_target(Vector3(0.0, 0.0, -1.0))
	await _settle()

	var report := zone.query_weapon_attack(
		Greatsword, HitZone.WeaponAttack.LIGHT, Vector3.FORWARD, [listed]
	)
	_check(_has_collider(report, listed), "a supplied target is queried")
	_check(
		not _has_collider(report, unlisted),
		"a body outside the supplied target set is ignored"
	)


func _fresh_fixture() -> void:
	for target in targets:
		if is_instance_valid(target):
			target.queue_free()
	targets.clear()
	for wall in walls:
		if is_instance_valid(wall):
			wall.queue_free()
	walls.clear()
	zone.hide_zone()
	await get_tree().physics_frame
	await get_tree().physics_frame


func _spawn_target(
	position: Vector3, alive: bool = true, layer: int = ENEMY_LAYER
) -> Node:
	var target := FixtureTarget.new()
	target.alive = alive
	target.layer = layer
	add_child(target)
	target.global_position = position
	targets.append(target)
	return target


func _add_wall(position: Vector3, size: Vector3) -> StaticBody3D:
	var wall := StaticBody3D.new()
	wall.collision_layer = 1
	wall.collision_mask = 0
	var collider := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = size
	collider.shape = box
	wall.add_child(collider)
	add_child(wall)
	wall.global_position = position
	walls.append(wall)
	return wall


func _settle() -> void:
	await get_tree().physics_frame
	await get_tree().physics_frame


func _check_shape(kind: int, expected: Dictionary, label: String) -> void:
	var shape := zone.get_shape_description()
	_check(
		int(shape.get("kind", HitZone.ShapeKind.NONE)) == kind,
		"%s shape kind (got %d)" % [label, int(shape.get("kind", -1))]
	)
	for key in expected:
		var want = expected[key]
		var got = shape.get(key)
		if want is float:
			_check(
				got is float and absf(got - want) < 0.05,
				"%s %s (expected %.3f, got %s)" % [label, key, want, str(got)]
			)
		elif want is Vector3:
			_check(
				got is Vector3 and (got as Vector3).is_equal_approx(want),
				"%s %s (expected %s, got %s)" % [label, key, str(want), str(got)]
			)
		else:
			_check(
				got == want,
				"%s %s (expected %s, got %s)" % [label, key, str(want), str(got)]
			)


func _has_collider(report: Array[Dictionary], node: Node) -> bool:
	for entry in report:
		if entry.get("collider") == node:
			return true
	return false


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
