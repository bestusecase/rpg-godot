extends Node

## Headless smoke test for the coastal town level.
## Run: godot --headless --path . res://tests/town_smoke.tscn

var town: Node
var player: Node
var hud: Node
var failures: Array[String] = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("TOWN SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("TOWN SMOKE FAIL: ", failure)
		print("TOWN SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	await _test_zero_player_simulation()
	await _spawn_town()
	await _test_town_loads()
	await _test_fountain_animates()
	await _test_occupying_force()
	await _test_training_yard()
	await _test_camera_collision()
	await _test_navmesh_paths()
	await _test_archer_arrow_and_cover()
	await _test_summoner_cap_and_reset()
	await _test_summoner_survival_and_clear()
	await _test_clear_flow()

	await _spawn_town()
	await _test_water_death()
	await _test_reload()


func _spawn_town() -> void:
	if town != null:
		town.queue_free()
		await _wait(0.1)
	Engine.time_scale = 1.0
	get_tree().paused = false
	town = load("res://scenes/town.tscn").instantiate()
	add_child(town)
	await _wait(0.8)
	player = town.get_node("Player")
	hud = town.get_node("HUD")
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)


func _test_town_loads() -> void:
	_check(town != null, "town scene loads")
	_check(player != null, "town has a player")
	_check(hud != null, "town has the existing HUD")
	_check(get_tree().get_nodes_in_group("enemies").size() == 15, "fifteen enemies are registered")
	_check(town.content != null, "town resolves the validated content registry")
	if town.content != null:
		var tunables: PlayerTunables = town.content.get_player_tunables("player_default")
		_check(tunables != null, "town resolves player tunables by stable ID")
		if tunables != null:
			_check(
				String(player.tunables_id) == "player_default",
				"player records the applied tunables stable ID"
			)
			_check(
				player.max_health == tunables.max_health
					and player.walk_speed == tunables.walk_speed
					and player.sprint_speed == tunables.sprint_speed
					and player.jump_height == tunables.jump_height,
				"player stats come from the live tunables resource"
			)
	_check(player.health == 100.0, "player starts at full health")
	_check(player.is_on_floor(), "player spawns standing on solid ground")
	_check(player.global_position.y > 0.0, "player spawns above the water line")
	_check(
		player.global_position.x > town.LAND_MIN.x + 4.0
			and player.global_position.x < town.LAND_MAX.x - 4.0
			and player.global_position.z > town.LAND_MIN.z + 4.0
			and player.global_position.z < town.LAND_MAX.z - 4.0,
		"player spawns safely inside the town bounds"
	)

	var nearest := INF
	for enemy in get_tree().get_nodes_in_group("enemies"):
		nearest = minf(nearest, player.global_position.distance_to(enemy.global_position))
	_check(nearest > 10.0, "player spawns out of every enemy's aggro range (%.1f m)" % nearest)


func _test_fountain_animates() -> void:
	var water: Node3D = get_tree().get_first_node_in_group("fountain_water")
	_check(water != null, "plaza fountain has animated water")
	if water == null:
		return
	var before := water.global_position.y
	await _wait(0.3)
	_check(
		absf(water.global_position.y - before) > 0.001,
		"fountain water surface animates"
	)


func _test_occupying_force() -> void:
	var counts := {}
	var posts: Array[Vector3] = []
	var post_keys := {}
	var dagger: EnemyCharacter = null
	for enemy in get_tree().get_nodes_in_group("enemies"):
		var tunables_id := String(enemy.tunables_id)
		counts[tunables_id] = int(counts.get(tunables_id, 0)) + 1
		var enemy_tunables: EnemyTunables = (
			town.content.get_enemy_tunables(tunables_id) if town.content != null else null
		)
		_check(
			enemy_tunables != null,
			"%s records the applied '%s' stable ID" % [enemy.name, tunables_id]
		)
		_check(
			enemy_tunables != null
				and enemy.max_health == enemy_tunables.max_health
				and enemy.damage == enemy_tunables.damage
				and enemy.move_speed == enemy_tunables.move_speed
				and enemy.behavior == enemy_tunables.behavior,
			"%s stats and behaviour come from its live tunables resource" % enemy.name
		)
		if tunables_id == "dagger":
			dagger = enemy
		var post: Vector3 = enemy.get_post_position()
		_check(post.y >= 0.0, "%s has a land post" % enemy.name)
		_check(
			post.distance_to(enemy.global_position) < 0.2,
			"%s is posted where it spawned" % enemy.name
		)
		post_keys[Vector2i(roundi(post.x * 10.0), roundi(post.z * 10.0))] = true
		posts.append(post)

	_check(int(counts.get("grunt", 0)) == 6, "six grunts occupy the town (got %d)" % int(counts.get("grunt", 0)))
	_check(int(counts.get("brute", 0)) == 2, "two brutes occupy the town (got %d)" % int(counts.get("brute", 0)))
	_check(int(counts.get("dagger", 0)) == 3, "three dagger skirmishers occupy the town (got %d)" % int(counts.get("dagger", 0)))
	_check(int(counts.get("archer", 0)) == 3, "three archers occupy the town (got %d)" % int(counts.get("archer", 0)))
	_check(int(counts.get("summoner", 0)) == 1, "one summoner occupies the town (got %d)" % int(counts.get("summoner", 0)))
	_check(posts.size() == 15, "every enemy has a post (got %d)" % posts.size())
	_check(post_keys.size() == 15, "every enemy has a distinct post (got %d)" % post_keys.size())

	_check(dagger != null, "the town contains a dagger skirmisher")
	if dagger != null:
		_check(dagger.max_health == 40.0, "dagger health matches its tunables")
		_check(dagger.move_speed == 5.8, "dagger move speed matches its tunables")
		_check(not dagger.is_brute and not dagger.light_stun_immune, "dagger uses non-brute stun and carry rules")


func _test_training_yard() -> void:
	var blob = get_tree().get_first_node_in_group("friendly_blob")
	_check(blob != null, "training yard has the friendly blob")

	var dummies := get_tree().get_nodes_in_group("training_dummies")
	_check(dummies.size() == 3, "training yard has three dummies (got %d)" % dummies.size())
	_check(
		get_tree().get_nodes_in_group("enemies").size() == 15,
		"dummies stay out of the occupying force"
	)
	if dummies.is_empty():
		return

	var dummy = dummies[0]
	_check(dummy.has_method("apply_hit"), "training dummy accepts hits")
	dummy.apply_hit(dummy.max_health + 1.0, 0.0, Vector3.ZERO, "test")
	_check(is_equal_approx(dummy.health, 0.0), "training dummy drains to zero")
	_check(dummy.is_alive(), "training dummy cannot die")
	await _wait(1.3)
	_check(
		is_equal_approx(dummy.health, dummy.max_health),
		"training dummy refills after reaching zero"
	)


func _test_camera_collision() -> void:
	player.global_position = Vector3(38.8, 0.05, 12.0)
	player.velocity = Vector3.ZERO
	player.camera_yaw.rotation.y = -PI * 0.5
	await _wait(0.2)
	_check(
		player.spring_arm.get_hit_length() < 2.5,
		"camera spring arm stops at the house wall (hit %.2f m)" % player.spring_arm.get_hit_length()
	)
	_check(
		player.camera.global_position.x > 36.0,
		"camera stays outside the house wall"
	)


func _test_navmesh_paths() -> void:
	var region: NavigationRegion3D = town.get_node("Navigation")
	var navmesh: NavigationMesh = region.navigation_mesh
	_check(navmesh != null and navmesh.get_polygon_count() > 0, "town navmesh bakes")

	var map: RID = town.get_world_3d().navigation_map
	for _i in range(60):
		if NavigationServer3D.map_get_iteration_id(map) > 0:
			break
		await get_tree().physics_frame
	_check(NavigationServer3D.map_get_iteration_id(map) > 0, "navigation map is active")

	var plaza: Vector3 = town.PLAZA_PATH_TARGET
	for enemy in get_tree().get_nodes_in_group("enemies"):
		var post: Vector3 = enemy.get_post_position() + Vector3.UP * 0.2
		var path := NavigationServer3D.map_get_path(map, post, plaza, true)
		_check(not path.is_empty(), "%s has a nav path to the plaza" % enemy.name)
		if not path.is_empty():
			var end: Vector3 = path[path.size() - 1]
			_check(
				Vector2(end.x - plaza.x, end.z - plaza.z).length() < 2.5,
				"%s's path ends in the plaza" % enemy.name
			)

	for tower in get_tree().get_nodes_in_group("towers"):
		var street: Vector3 = tower.global_position + Vector3(0.0, 0.25, 10.0)
		var parapet: Vector3 = tower.global_position + Vector3.UP * (town.TOWER_HEIGHT + 0.2)
		var path := NavigationServer3D.map_get_path(map, street, parapet, true)
		_check(not path.is_empty(), "%s parapet is reachable" % tower.name)
		if not path.is_empty():
			var end: Vector3 = path[path.size() - 1]
			_check(end.y > town.TOWER_HEIGHT - 0.5, "%s path climbs to the parapet" % tower.name)

	if navmesh != null:
		var wet_vertices := 0
		for vertex in navmesh.get_vertices():
			var in_water_area: bool = vertex.x < town.LAND_MIN.x or vertex.z > town.LAND_MAX.z
			if in_water_area and vertex.y < town.WATER_LEVEL + 0.5:
				wet_vertices += 1
		_check(wet_vertices == 0, "navmesh has no walkable polygons in the water (got %d)" % wet_vertices)


func _test_archer_arrow_and_cover() -> void:
	var archer: EnemyCharacter = _find_enemy("archer")
	_check(archer != null, "the town contains an archer")
	if archer == null:
		return

	_park_all_except([archer])
	player.global_position = Vector3(8.0, 0.05, 20.0)
	player.velocity = Vector3.ZERO
	player.health = 100.0
	player._invuln_timer = 0.0
	archer.global_position = Vector3(8.0, 0.05, 10.0)
	archer.set_post(archer.global_position)
	archer.target = player
	archer.state = EnemyCharacter.State.CHASE
	archer.attack_cd = 0.0
	archer.move_speed = 0.0
	archer.set_physics_process(true)
	await _wait(1.2)
	_check(player.health == 86.0, "an archer arrow damages the player in the open (%.1f)" % player.health)
	_check(not archer.is_brute and not archer.light_stun_immune, "archer uses non-brute stun and carry rules")
	archer.set_physics_process(false)
	for arrow in get_tree().get_nodes_in_group("arrows"):
		arrow.queue_free()
	await _wait(0.1)

	# The same shot is blocked by a house between the archer and the player.
	player.health = 100.0
	player._invuln_timer = 0.0
	player.global_position = Vector3(26.0, 0.05, -2.0)
	player.velocity = Vector3.ZERO
	archer.global_position = Vector3(26.0, 0.05, 6.0)
	archer.set_post(archer.global_position)
	archer.target = player
	archer.state = EnemyCharacter.State.CHASE
	archer.attack_cd = 0.0
	archer.move_speed = 0.0
	archer.set_physics_process(true)
	await _wait(1.2)
	_check(player.health == 100.0, "cover blocks the archer shot")
	archer.set_physics_process(false)
	for arrow in get_tree().get_nodes_in_group("arrows"):
		arrow.queue_free()
	await _wait(0.1)


func _test_summoner_cap_and_reset() -> void:
	var summoner: EnemyCharacter = _find_enemy("summoner")
	_check(summoner != null, "the town contains a summoner")
	if summoner == null:
		return

	_park_all_except([summoner])
	player.global_position = Vector3(8.0, 0.05, 24.0)
	player.velocity = Vector3.ZERO
	summoner.global_position = Vector3(8.0, 0.05, 16.0)
	summoner.set_post(summoner.global_position)
	summoner.target = player
	summoner.state = EnemyCharacter.State.CHASE
	summoner.summon_interval = 0.2
	summoner.summon_timer = 0.2
	summoner.max_summons = 4
	summoner.move_speed = 0.0
	summoner.attack_cd = 999.0
	summoner.set_physics_process(true)

	var deadline := Time.get_ticks_msec() + 2500
	while Time.get_ticks_msec() < deadline:
		for enemy in get_tree().get_nodes_in_group("enemies"):
			if enemy.name.begins_with("SummonedDagger"):
				enemy.set_physics_process(false)
		if get_tree().get_nodes_in_group("enemies").size() >= 19:
			break
		await _wait(0.05)

	var living: Array = get_tree().get_nodes_in_group("enemies")
	_check(living.size() == 19, "the summoner caps its living minions at four (got %d)" % living.size())
	_check(town.enemies_alive == living.size(), "the remaining count includes summoned minions")
	var names := {}
	var summoned := 0
	for enemy in living:
		if not enemy.name.begins_with("SummonedDagger"):
			continue
		summoned += 1
		names[enemy.name] = true
		_check(String(enemy.tunables_id) == "dagger", "%s uses the dagger tunables" % enemy.name)
		_check(enemy.is_aggroed(), "%s attacks immediately" % enemy.name)
	_check(summoned == 4, "four minions are alive at the cap (got %d)" % summoned)
	_check(names.size() == summoned, "summoned minion names are unique")
	summoner.set_physics_process(false)

	town.reset()
	await _wait(0.6)
	player = town.get_node("Player")
	hud = town.get_node("HUD")
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)
	_check(
		get_tree().get_nodes_in_group("enemies").size() == 15,
		"reset removes summoned minions and restores the initial roster"
	)
	_check(town.enemies_alive == 15, "reset restores the initial remaining count")
	_check(_find_enemy("summoner") != null, "reset restores the summoner")
	_check(not _has_summoned_minion(), "reset leaves no summoned minion behind")


func _test_summoner_survival_and_clear() -> void:
	var summoner: EnemyCharacter = _find_enemy("summoner")
	_check(summoner != null, "reset leaves a summoner to test minion survival")
	if summoner == null:
		return

	_park_all_except([summoner])
	player.global_position = Vector3(8.0, 0.05, 24.0)
	player.velocity = Vector3.ZERO
	summoner.global_position = Vector3(8.0, 0.05, 16.0)
	summoner.set_post(summoner.global_position)
	summoner.target = player
	summoner.state = EnemyCharacter.State.CHASE
	summoner.summon_interval = 0.2
	summoner.summon_timer = 0.2
	summoner.max_summons = 4
	summoner.move_speed = 0.0
	summoner.attack_cd = 999.0
	summoner.set_physics_process(true)

	var deadline := Time.get_ticks_msec() + 1200
	while Time.get_ticks_msec() < deadline:
		for enemy in get_tree().get_nodes_in_group("enemies"):
			if enemy.name.begins_with("SummonedDagger"):
				enemy.set_physics_process(false)
		if _summoned_minion_count() >= 1:
			break
		await _wait(0.05)

	var minions_before := _summoned_minion_count()
	_check(minions_before >= 1, "the summoner produces a minion after its first interval while engaged")
	if minions_before < 1:
		return

	summoner.set_physics_process(false)
	summoner.apply_hit(summoner.max_health + 1.0, 0.0, Vector3.ZERO, "finisher")
	_check(not summoner.is_alive(), "the summoner dies when killed")
	await _wait(0.4)
	var surviving := 0
	for enemy in get_tree().get_nodes_in_group("enemies"):
		if enemy.name.begins_with("SummonedDagger") and enemy.is_alive():
			surviving += 1
	_check(surviving == minions_before, "summoned minions survive the summoner's death")
	_check(
		town.enemies_alive == (15 - 1) + surviving,
		"the remaining count still includes surviving minions"
	)

	# Kill the rest of the initial roster and leave only summoned minions.
	for enemy in get_tree().get_nodes_in_group("enemies"):
		if enemy.name.begins_with("SummonedDagger") or not enemy.is_alive():
			continue
		enemy.set_physics_process(false)
		enemy.apply_hit(enemy.max_health + 1.0, 0.0, Vector3.ZERO, "finisher")
	await _wait(0.5)
	_check(not town.ended, "the run is not cleared while summoned minions remain")
	_check(
		town.enemies_alive == surviving,
		"only summoned minions remain in the authoritative roster"
	)


func _test_clear_flow() -> void:
	town.hit_landed.emit("finisher")
	await _wait(0.01)
	_check(Engine.time_scale < 1.0, "hitstop slows the local presentation")
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)
		enemy.apply_hit(999.0, 1.0, Vector3.ZERO, "finisher")
	await _wait(0.35)
	_check(town.ended, "clear ends the run once summoned minions also die")
	_check(is_equal_approx(Engine.time_scale, 1.0), "clear cancels an active hitstop")
	_check(town.run_outcome == "clear", "clear records the shared run outcome")
	_check(not get_tree().paused, "clear does not pause the shared simulation")
	_check(town.simulation_ticks > 0, "the simulation keeps ticking after clear")
	_check(hud.overlay.visible, "clear overlay is visible")
	_check(hud.title_label.text == "AREA CLEARED", "clear title is AREA CLEARED")
	Engine.time_scale = 1.0


func _test_water_death() -> void:
	player.global_position = Vector3(-30.0, 3.0, 32.0)
	player.velocity = Vector3.ZERO
	var died := false
	for _i in range(120):
		await get_tree().physics_frame
		if town.ended:
			died = true
			break
	_check(died, "falling into the water ends the run")
	_check(player.global_position.y < 0.0, "player fell below the town floor into the water")
	_check(town.run_outcome == "death", "environmental death is owned by the simulation")
	_check(not get_tree().paused, "water death does not pause the shared simulation")
	_check(hud.overlay.visible, "water death overlay is visible")
	_check(hud.title_label.text == "YOU DIED", "water death title is YOU DIED")
	Engine.time_scale = 1.0


func _test_reload() -> void:
	var old_town := town
	var old_player := player
	var event := InputEventAction.new()
	event.action = &"reload"
	event.pressed = true
	Input.parse_input_event(event)
	await _wait(0.8)

	_check(town == old_town and is_instance_valid(old_town), "R resets the town in place")
	_check(not get_tree().paused, "reset never pauses the game")
	_check(not old_town.ended, "reset clears the run outcome")
	_check(old_town.run_outcome == "", "reset clears the recorded outcome")
	var new_player = town.get_node_or_null("Player")
	_check(new_player != null and new_player != old_player, "reset respawns the player")
	_check(not is_instance_valid(old_player), "reset frees the previous player")
	_check(not hud.overlay.visible, "reset hides the end overlay")
	_check(
		get_tree().get_nodes_in_group("enemies").size() == 15,
		"reset restores the occupying force"
	)
	_check(not _has_summoned_minion(), "reset removes summoned minions")


func _test_zero_player_simulation() -> void:
	var sim: Node3D = load("res://scripts/town.gd").new()
	sim.spawn_local_player = false
	add_child(sim)
	await _wait(0.8)
	_check(sim.players.is_empty(), "headless town is created with zero players")
	_check(sim.enemies.size() == 15, "headless town owns all fifteen enemy slots")

	var ticks: int = sim.simulation_ticks
	var first_enemy: Node3D = sim.enemies[0]
	await _wait(0.2)
	_check(sim.simulation_ticks > ticks, "headless town ticks without a client attached")

	sim.reset()
	await _wait(0.4)
	_check(sim.players.is_empty(), "headless reset stays player-free")
	_check(sim.enemies.size() == 15, "headless reset restores the enemy slots")
	_check(sim.enemies[0] != first_enemy, "headless reset replaces the actors")
	_check(not sim.ended, "headless reset clears the run state")
	_check(sim.simulation_ticks > 0, "headless reset keeps the world ticking")

	for enemy in sim.enemies:
		enemy.set_physics_process(false)
	var first: PlayerCharacter = sim.spawn_player_slot(0, sim.PLAYER_SPAWN, false)
	var second: PlayerCharacter = sim.spawn_player_slot(1, sim.PLAYER_SPAWN + Vector3(2.0, 0.0, 0.0), false)
	_check(sim.players.size() == 2, "headless town owns multiple player slots")
	var start_xz := Vector2(first.global_position.x, first.global_position.z)
	Input.action_press("move_right")
	await _wait(0.3)
	Input.action_release("move_right")
	var moved := Vector2(first.global_position.x, first.global_position.z).distance_to(start_xz)
	_check(moved < 0.05, "server-owned player slots ignore local input")
	first.take_damage(999.0, Vector3.ZERO)
	await _wait(0.05)
	_check(not sim.ended, "one player death does not end a shared run")
	second.take_damage(999.0, Vector3.ZERO)
	await _wait(0.05)
	_check(sim.ended and sim.run_outcome == "death", "the last player death ends the shared run")

	remove_child(sim)
	sim.queue_free()
	await _wait(0.1)


func _find_enemy(tunables_id: String) -> EnemyCharacter:
	for enemy in get_tree().get_nodes_in_group("enemies"):
		if String(enemy.tunables_id) == tunables_id:
			return enemy
	return null


func _summoned_minion_count() -> int:
	var count := 0
	for enemy in get_tree().get_nodes_in_group("enemies"):
		if enemy.name.begins_with("SummonedDagger"):
			count += 1
	return count


func _has_summoned_minion() -> bool:
	return _summoned_minion_count() > 0


func _park_all_except(keep: Array) -> void:
	var index := 0
	for enemy in get_tree().get_nodes_in_group("enemies"):
		if keep.has(enemy):
			continue
		enemy.global_position = Vector3(-30.0 + float(index) * 0.5, 0.05, -35.0)
		index += 1


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds, true, false, true).timeout


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
