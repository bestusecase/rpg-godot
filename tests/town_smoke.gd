extends Node

## Headless smoke test for the coastal town level.
## Run: godot --headless --path . res://tests/town_smoke.tscn

const EnemyScript = preload("res://scripts/enemy.gd")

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
	await _test_summoner_flow()
	await _spawn_town()
	await _test_town_loads()
	await _test_fountain_animates()
	await _test_occupying_force()
	await _test_archetype_presentation()
	await _test_archer_behavior()
	await _test_dagger_pressure()
	await _test_training_yard()
	await _test_camera_collision()
	await _test_navmesh_paths()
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
	_check(town.spawn_layout != null, "town resolves the live spawn layout")
	_check(town.town_rules != null, "town resolves the live town rules")
	if town.spawn_layout != null and town.town_rules != null:
		_check(
			town.spawn_layout.player_post_ids.size() == 4,
			"the spawn layout authors four co-op entry posts"
		)
		var roster: Array[Dictionary] = town.get_enemy_roster()
		_check(
			roster.size() == town.spawn_layout.slots.size(),
			"the spawned roster matches the live layout slots"
		)
		var slots_by_index := {}
		for spec in town.spawn_layout.slots:
			slots_by_index[spec.slot] = spec
		for spec in roster:
			var authored: TownSpawnSlot = slots_by_index.get(int(spec.get("slot", -1)), null)
			_check(
				authored != null
					and String(authored.enemy_id) == str(spec.get("content_id", ""))
					and TownPosts.position(String(authored.post_id)) == (spec.get("post") as Vector3),
				"roster slot %d comes from its authored enemy and post" % int(spec.get("slot", -1))
			)
		_check(
			town.town_rules.clear_countdown_ms == 60_000,
			"the clear countdown comes from live town rules"
		)
		_check(
			town.town_rules.respawn_cooldown_ms >= 0
				and town.town_rules.respawn_min_player_distance_m > 0.0,
			"the respawn cooldown and safe distance are valid content values"
		)
		_check(
			town.town_rules.waypoints.size() == 1
				and String(town.town_rules.waypoints[0].id) == "town_spawn",
			"the live rules author the town respawn waypoint"
		)
		_check(
			town.get_respawn_waypoints().size() == 1
				and town.get_respawn_waypoint_position("town_spawn").is_finite(),
			"the simulation resolves the waypoint position from content"
		)
		_check(
			town.has_node("Waypoint_town_spawn"),
			"the shared in-world waypoint marker is installed"
		)
		_check(
			town.get_respawn_min_player_distance()
				== town.town_rules.respawn_min_player_distance_m,
			"timed respawn uses the live safe distance"
		)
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
	var counts := {"grunt": 0, "brute": 0, "dagger": 0, "archer": 0, "summoner": 0}
	var posts: Array[Vector3] = []
	for enemy in get_tree().get_nodes_in_group("enemies"):
		var tunables_id := String(enemy.tunables_id)
		_check(counts.has(tunables_id), "%s records a known archetype ID" % enemy.name)
		if not counts.has(tunables_id):
			continue
		counts[tunables_id] += 1
		var enemy_tunables: EnemyTunables = (
			town.content.get_enemy_tunables(tunables_id) if town.content != null else null
		)
		_check(
			enemy_tunables != null
				and enemy.max_health == enemy_tunables.max_health
				and enemy.damage == enemy_tunables.damage
				and enemy.move_speed == enemy_tunables.move_speed
				and enemy.behavior == enemy_tunables.behavior,
			"%s stats and behaviour come from its live tunables resource" % enemy.name
		)
		var post: Vector3 = enemy.get_post_position()
		_check(post.y >= 0.0, "%s is posted on land (y=%.2f)" % [enemy.name, post.y])
		posts.append(post)

	_check(counts["grunt"] == 6, "six grunts occupy the town (got %d)" % counts["grunt"])
	_check(counts["brute"] == 2, "two brutes occupy the town (got %d)" % counts["brute"])
	_check(counts["dagger"] == 3, "three dagger skirmishers occupy the town (got %d)" % counts["dagger"])
	_check(counts["archer"] == 3, "three archers occupy the town (got %d)" % counts["archer"])
	_check(counts["summoner"] == 1, "one summoner holds the plaza (got %d)" % counts["summoner"])
	_check(posts.size() == 15, "every enemy has a post")


func _test_archetype_presentation() -> void:
	for enemy in get_tree().get_nodes_in_group("enemies"):
		var visual: Node = enemy.get_node("Visual")
		var pivot: Node = visual.get_node("WeaponPivot")
		match String(enemy.tunables_id):
			"grunt":
				_check(enemy.weapon_kind == "sword", "grunt carries a sword prop")
			"brute":
				_check(enemy.weapon_kind == "club", "brute carries a club prop")
				_check(pivot.get_node_or_null("ClubHead") != null, "brute club has a heavy head")
			"dagger":
				_check(enemy.weapon_kind == "dagger", "dagger skirmisher carries a dagger prop")
				_check(pivot.get_node_or_null("DaggerGuard") != null, "dagger has a visible guard")
			"archer":
				_check(enemy.weapon_kind == "bow", "archer carries a bow prop")
				_check(
					pivot.get_node_or_null("BowUpper") != null
						and pivot.get_node_or_null("BowLower") != null,
					"archer bow has an upper and lower limb"
				)
			"summoner":
				_check(enemy.weapon_kind == "staff", "summoner carries a staff prop")
				_check(pivot.get_node_or_null("StaffOrb") != null, "summoner staff has an orb")
				_check(visual.get_node_or_null("Hat") != null, "summoner wears a cone hat")
		_check(enemy.body_height > 0.0, "%s has a readable body height" % enemy.name)


func _test_archer_behavior() -> void:
	var archer: Node = town.spawn_enemy("TestArcher", Vector3(8.0, 0.05, 10.0), "archer")
	_check(archer != null, "an archer spawns through the stable-ID spawn path")
	if archer == null:
		return
	for enemy in get_tree().get_nodes_in_group("enemies"):
		if enemy != archer:
			enemy.set_physics_process(false)
	player.set_physics_process(false)
	player.global_position = Vector3(8.0, 0.05, 16.0)
	player.velocity = Vector3.ZERO
	player.health = 100.0
	player.clear_invulnerability()
	archer.attack_cd = 999.0
	await _wait(0.3)
	_check(archer.is_aggroed(), "archer aggros with line of sight")

	var before: float = archer.global_position.distance_to(player.global_position)
	await _wait(0.6)
	var after: float = archer.global_position.distance_to(player.global_position)
	_check(after > before + 0.3, "archer backs away when the player is inside 8 m")

	# The 8 m band only drives retreat: a ready archer still draws and fires
	# inside it. Wait for the fire itself rather than a still-flying arrow, since
	# a live arrow now damages the player and despawns on contact.
	archer.global_position = Vector3(8.0, 0.05, 10.0)
	archer.set_post(archer.global_position)
	player.global_position = Vector3(8.0, 0.05, 16.0)
	player.health = 100.0
	archer.attack_cd = 0.0
	await _wait(0.25)
	_check(
		archer.state == EnemyScript.State.WINDUP,
		"archer stops and winds up before loosing (state=%d)" % archer.state
	)
	_check(
		archer.get_enemy_snapshot().telegraph_visible,
		"archer telegraph glow is visible during the draw"
	)
	var shots_before: int = archer.projectiles_fired
	for _i in range(60):
		if archer.projectiles_fired > shots_before:
			break
		await _wait(0.02)
	_check(
		archer.projectiles_fired > shots_before,
		"archer fires while the player is inside the 8 m retreat band"
	)
	var arrow = _first_enemy_arrow(archer)
	_check(arrow != null and String(arrow.content_id) == "archer_arrow", "archer arrow carries its content ID")
	_check(arrow != null and arrow.speed == 45.0, "archer arrow uses the shared arrow speed")
	var health_before: float = player.health
	await _wait(0.4)
	_check(
		is_equal_approx(health_before - player.health, archer.damage),
		"enemy arrow damages the player (%.1f -> %.1f)" % [health_before, player.health]
	)

	# A draw that began before the player closed inside 3 m still finishes; it
	# does not get replaced by a bash.
	archer.global_position = Vector3(8.0, 0.05, 10.0)
	archer.set_post(archer.global_position)
	player.global_position = Vector3(8.0, 0.05, 16.0)
	player.health = 100.0
	archer.force_state(EnemyScript.State.CHASE)
	archer.attack_cd = 0.0
	await _wait(0.1)
	_check(
		archer.state == EnemyScript.State.WINDUP,
		"archer starts a draw outside bash range"
	)
	player.global_position = Vector3(8.0, 0.05, 11.5)
	var committed_before: int = archer.projectiles_fired
	await _wait(0.05)
	_check(
		archer.state == EnemyScript.State.WINDUP and not archer.action.is_bashing(),
		"archer finishes an in-progress draw after the player closes inside 3 m"
	)
	for _i in range(60):
		if archer.projectiles_fired > committed_before:
			break
		await _wait(0.02)
	_check(
		archer.projectiles_fired > committed_before,
		"the committed draw looses an arrow instead of bashing"
	)
	await _wait(0.3)
	player.health = 100.0
	player.global_position = Vector3(8.0, 0.05, 16.0)

	# Cover blocks both aggro fire and the shot itself.
	archer.attack_cd = 0.0
	archer.state = EnemyScript.State.CHASE
	var cover: Node3D = town._add_box(
		Vector3(6.0, 4.0, 1.0),
		Vector3(8.0, 2.0, 14.0),
		town._solid_material(Color(0.3, 0.3, 0.3)),
		true,
		false,
		"TestCover"
	)
	await _wait(0.2)
	var covered_before: int = archer.projectiles_fired
	await _wait(1.2)
	_check(archer.projectiles_fired == covered_before, "cover blocks the archer's shot")
	_check(archer.state != EnemyScript.State.WINDUP, "archer does not wind up without line of sight")
	cover.queue_free()
	await _wait(0.1)

	# Inside 3 m a ready archer bashes instead of drawing. The bash deals less
	# than a shot, shoves the player, and never spawns an arrow.
	player.set_physics_process(true)
	player.global_position = Vector3(8.0, 0.05, 11.5)
	player.velocity = Vector3.ZERO
	player.health = 100.0
	player.clear_invulnerability()
	archer.global_position = Vector3(8.0, 0.05, 10.0)
	archer.set_post(archer.global_position)
	archer.force_state(EnemyScript.State.CHASE)
	archer.attack_cd = 0.0
	var bash_start: Vector3 = player.global_position
	var bash_shots_before: int = archer.projectiles_fired
	await _wait(0.1)
	_check(
		archer.state == EnemyScript.State.WINDUP and archer.action.is_bashing(),
		"archer winds up a bow bash inside 3 m"
	)
	await _wait(0.6)
	_check(
		is_equal_approx(100.0 - player.health, archer.bash_damage),
		"bow bash deals its content damage (%.1f -> %.1f)" % [100.0, player.health]
	)
	_check(
		player.global_position.distance_to(bash_start) > 0.4,
		"bow bash shoves the player away from the archer"
	)
	_check(
		archer.projectiles_fired == bash_shots_before,
		"bow bash does not fire an arrow"
	)

	# A wall and a large vertical gap still protect the player at point-blank.
	player.health = 100.0
	player.global_position = Vector3(8.0, 0.05, 11.5)
	player.velocity = Vector3.ZERO
	archer.global_position = Vector3(8.0, 0.05, 10.0)
	archer.set_post(archer.global_position)
	var bash_cover: Node3D = town._add_box(
		Vector3(4.0, 4.0, 0.2),
		Vector3(8.0, 2.0, 10.75),
		town._solid_material(Color(0.3, 0.3, 0.3)),
		true,
		false,
		"TestBashCover"
	)
	await _wait(0.2)
	archer.force_state(EnemyScript.State.CHASE)
	archer.attack_cd = 0.0
	await _wait(0.5)
	_check(
		is_equal_approx(player.health, 100.0) and not archer.action.is_bashing(),
		"cover blocks the point-blank bow bash"
	)
	bash_cover.queue_free()
	await _wait(0.1)

	player.set_physics_process(false)
	player.global_position = Vector3(8.0, 4.05, 11.5)
	player.health = 100.0
	archer.force_state(EnemyScript.State.CHASE)
	archer.attack_cd = 0.0
	var rooftop_shots_before: int = archer.projectiles_fired
	await _wait(0.2)
	_check(
		archer.state == EnemyScript.State.WINDUP and not archer.action.is_bashing(),
		"archer draws on a rooftop player above its bash band"
	)
	for _i in range(60):
		if archer.projectiles_fired > rooftop_shots_before:
			break
		await _wait(0.02)
	_check(
		archer.projectiles_fired > rooftop_shots_before,
		"archer fires at a rooftop player with line of sight"
	)
	await _wait(0.4)
	_check(
		is_equal_approx(100.0 - player.health, archer.damage),
		"rooftop shot damages the player (%.1f -> %.1f)" % [100.0, player.health]
	)

	player.health = 100.0
	archer.apply_hit(999.0, 0.0, Vector3.ZERO, "test")
	await _wait(0.4)
	player.set_physics_process(true)
	player.global_position = town.get_player_spawn_position(0)
	await _wait(0.2)


func _test_dagger_pressure() -> void:
	var dagger: Node = town.spawn_enemy("TestDagger", Vector3(8.0, 0.05, 12.0), "dagger")
	_check(dagger != null, "a dagger skirmisher spawns through the stable-ID spawn path")
	if dagger == null:
		return
	player.set_physics_process(false)
	player.global_position = Vector3(8.0, 0.05, 17.0)
	player.velocity = Vector3.ZERO
	player.health = 100.0
	player.clear_invulnerability()
	dagger.attack_cd = 999.0
	var start_gap: float = dagger.global_position.distance_to(player.global_position)
	await _wait(0.5)
	_check(
		dagger.global_position.distance_to(player.global_position) < start_gap - 1.0,
		"dagger closes faster than a walk"
	)
	dagger.global_position = Vector3(8.0, 0.05, 15.9)
	dagger.velocity = Vector3.ZERO
	dagger.attack_cd = 0.0
	await _wait(0.2)
	_check(dagger.state == EnemyScript.State.WINDUP, "dagger telegraphs its quick swing")
	var before: float = player.health
	await _wait(0.5)
	_check(player.health < before, "dagger swing pressures the player (%.1f -> %.1f)" % [before, player.health])
	_check(is_equal_approx(before - player.health, 8.0), "dagger swing deals 8 (got %.1f)" % (before - player.health))

	_check(dagger.max_health == 40.0, "dagger has 40 HP")
	dagger.health = 40.0
	dagger.apply_hit(12.0, 0.0, Vector3.ZERO, "light")
	_check(dagger.is_alive() and is_equal_approx(dagger.health, 28.0), "one greatsword light leaves the dagger alive")
	dagger.apply_hit(14.0, 0.0, Vector3.ZERO, "light")
	_check(dagger.is_alive() and is_equal_approx(dagger.health, 14.0), "two greatsword lights leave the dagger alive")
	dagger.apply_hit(14.0, 0.0, Vector3.ZERO, "light")
	_check(not dagger.is_alive(), "a third light kills the dagger")

	player.health = 100.0
	player.set_physics_process(true)
	player.global_position = town.get_player_spawn_position(0)
	await _wait(0.3)


func _first_enemy_arrow(attacker: Node) -> Node:
	for arrow in get_tree().get_nodes_in_group("arrows"):
		if is_instance_valid(arrow) and arrow.attacker == attacker:
			return arrow
	return null


## Headless summoner flow on a separate town instance so the cap, clear state,
## and reset can be asserted without disturbing the presentation tests.
func _test_summoner_flow() -> void:
	var sim: Node3D = load("res://scripts/town.gd").new()
	sim.spawn_local_player = false
	add_child(sim)
	await _wait(0.8)

	var summoner: Node = null
	for enemy in sim.enemies:
		summoner = enemy if String(enemy.tunables_id) == "summoner" else summoner
	_check(summoner != null, "the town roster contains a summoner")
	if summoner == null:
		remove_child(sim)
		sim.queue_free()
		return

	for enemy in sim.enemies.duplicate():
		enemy.set_physics_process(false)
		if enemy != summoner:
			enemy.apply_hit(999.0, 0.0, Vector3.ZERO, "test")
	await _wait(0.4)
	_check(sim.enemies_alive == 1, "the isolated summoner is the last initial enemy")
	_check(sim.run_outcome != "clear", "a living summoner keeps the run uncleared")

	var player: PlayerCharacter = sim.spawn_player_slot(0, Vector3(8.0, 0.05, 18.0), false)
	_check(player != null, "the summoner test has a player target")
	if player == null:
		remove_child(sim)
		sim.queue_free()
		return
	player.set_physics_process(false)

	summoner.global_position = Vector3(8.0, 0.05, 8.0)
	summoner.velocity = Vector3.ZERO
	summoner.set_post(summoner.global_position)
	summoner.summon_interval = 0.12
	summoner.orb_interval = 0.2
	summoner.max_summons = 4
	summoner.aggro_now()
	summoner.set_physics_process(true)

	var start_gap: float = summoner.global_position.distance_to(player.global_position)
	await _wait(0.4)
	_check(
		summoner.global_position.distance_to(player.global_position) > start_gap,
		"summoner flees instead of trading blows"
	)
	await _wait(1.0)

	var minions: Array[Node] = []
	for enemy in sim.enemies:
		if enemy.summon_owner == summoner:
			minions.append(enemy)
	_check(minions.size() == 4, "summoner reaches the four-minion cap (got %d)" % minions.size())
	_check(sim.enemies_alive == 5, "summoned minions count toward the remaining-enemy total")
	for minion in minions:
		_check(minion.is_aggroed(), "%s attacks immediately" % minion.name)
		_check(is_equal_approx(minion.health, minion.max_health), "%s spawns at full health" % minion.name)
		_check(String(minion.tunables_id) == "dagger", "%s reuses the dagger archetype" % minion.name)
	var names := {}
	for minion in minions:
		names[String(minion.name)] = true
	_check(names.size() == 4, "summoned minion names are unique within the run")

	await _wait(0.5)
	var capped := 0
	for enemy in sim.enemies:
		if enemy.summon_owner == summoner:
			capped += 1
	_check(capped == 4, "the summoner never exceeds four living minions")
	# Bring the chase back into orb range so the test observes the at-cap
	# behaviour rather than a summoner that has fled out of range.
	summoner.global_position = Vector3(8.0, 0.05, 10.0)
	summoner.velocity = Vector3.ZERO
	player.global_position = Vector3(8.0, 0.05, 20.0)
	summoner.state = EnemyScript.State.CHASE
	summoner.reset_awareness()
	summoner.force_attack_ready()
	var orbs_before: int = summoner.projectiles_fired
	await _wait(0.9)
	_check(
		summoner.projectiles_fired > orbs_before,
		"the summoner lobs slow orbs while at the cap"
	)
	_check(
		String(summoner.last_projectile_content_id) == "summoner_orb",
		"the summoner orb carries its content ID"
	)
	_check(summoner.last_projectile_speed == 20.0, "summoner orbs travel at 20 m/s")

	summoner.apply_hit(999.0, 0.0, Vector3.ZERO, "test")
	await _wait(0.3)
	var survivors: Array[Node] = []
	for enemy in sim.enemies:
		if enemy.summon_owner == summoner:
			survivors.append(enemy)
	_check(survivors.size() == 4, "summoned minions survive the summoner's death")
	_check(sim.enemies_alive == 4, "surviving minions keep the remaining count alive")

	for i in range(3):
		if i < survivors.size():
			survivors[i].apply_hit(999.0, 0.0, Vector3.ZERO, "test")
	await _wait(0.3)
	_check(sim.enemies_alive == 1, "three minion deaths leave one enemy")
	_check(sim.run_outcome != "clear", "the run stays uncleared while a summoned minion lives")
	survivors[3].apply_hit(999.0, 0.0, Vector3.ZERO, "test")
	await _wait(0.3)
	_check(sim.run_outcome == "clear", "the AREA CLEARED condition includes summoned minions")

	sim.reset()
	await _wait(0.5)
	_check(sim.enemies.size() == 15, "reset restores the fifteen-enemy initial roster")
	var summoned_after_reset := 0
	for enemy in sim.enemies:
		if enemy.summon_owner != null:
			summoned_after_reset += 1
	_check(summoned_after_reset == 0, "reset removes every summoned minion")

	remove_child(sim)
	sim.queue_free()
	await _wait(0.2)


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


func _test_clear_flow() -> void:
	town.hit_landed.emit("finisher")
	await _wait(0.01)
	_check(Engine.time_scale < 1.0, "hitstop slows the local presentation")
	for enemy in get_tree().get_nodes_in_group("enemies"):
		enemy.set_physics_process(false)
		enemy.apply_hit(999.0, 1.0, Vector3.ZERO, "finisher")
	await _wait(0.3)
	_check(town.ended, "clear ends the run")
	_check(is_equal_approx(Engine.time_scale, 1.0), "clear cancels an active hitstop")
	_check(town.run_outcome == "clear", "clear records the shared run outcome")
	_check(not get_tree().paused, "clear does not pause the shared simulation")
	_check(town.simulation_ticks > 0, "the simulation keeps ticking after clear")
	_check(hud.overlay.visible, "clear overlay is visible")
	_check(hud.title_label.text == "AREA CLEARED", "clear title is AREA CLEARED")
	# The town-clear restart key is unchanged.
	var old_player := player
	var event := InputEventAction.new()
	event.action = &"reload"
	event.pressed = true
	Input.parse_input_event(event)
	await _wait(0.5)
	_check(not town.ended, "R restarts the cleared town")
	_check(
		town.get_node_or_null("Player") != old_player,
		"R respawns the player after a clear"
	)
	Engine.time_scale = 1.0


func _test_water_death() -> void:
	player.equip_item("bow")
	player.equip_item("iron_helm")
	var armed_cooldown_s := 8.0
	var weapon_before: String = String(player.get_active_weapon_id())
	var armed_skill := String(player.weapons[player.active_weapon_index].skills.skills[0].id)
	var armed_now := Time.get_ticks_msec()
	player.stage_skill_deadlines(
		{armed_skill: armed_now + int(armed_cooldown_s * 1000.0)}, armed_now
	)
	player.stage_dodge_state(0, 0.0, 0.0)
	player.global_position = Vector3(-30.0, 3.0, 32.0)
	player.velocity = Vector3.ZERO
	var died := false
	for _i in range(120):
		await get_tree().physics_frame
		if hud.is_death_visible():
			died = true
			break
	_check(died, "falling into the water opens the death screen")
	var death_msec := Time.get_ticks_msec()
	_check(player.global_position.y < 0.0, "player fell below the town floor into the water")
	_check(not town.ended, "environmental death no longer ends the shared run")
	_check(town.run_outcome != "death", "death is not a run outcome")
	_check(not get_tree().paused, "water death does not pause the shared simulation")
	_check(hud.is_death_visible(), "water death shows the shared death screen")
	_check(hud.death_title_label.text == "YOU DIED", "water death title is YOU DIED")
	_check(hud.get_death_waypoints().size() == 1, "the death screen lists the town waypoint")

	_check(hud.respawn_button != null and hud.respawn_button.is_visible_in_tree(), "the death screen shows a Respawn control")
	_check(
		hud.respawn_button != null and hud.respawn_button.text.to_upper().contains("RESPAWN"),
		"the Respawn control is labelled"
	)
	_check(
		hud.respawn_button != null and hud.respawn_button.icon != null,
		"the Respawn control carries an icon"
	)
	_check(not hud.is_death_map_visible(), "the map starts closed on the death screen")
	_check(hud.respawn_button.has_focus(), "the Respawn control has focus so Enter takes the obvious next action")
	await _press_key(KEY_ENTER)
	await _wait(0.1)
	_check(hud.is_death_map_visible(), "pressing Respawn opens the live top-down map")
	_check(hud.death_waypoints.size() == 1, "the map carries the waypoint pin")
	await _press_key(KEY_ESCAPE)
	await _wait(0.1)
	_check(not hud.is_death_map_visible(), "Esc closes the map through the real input path")
	_check(hud.is_death_visible(), "closing the map keeps the death screen")
	_check(not player.is_alive() and town.players.is_empty(), "closing the map with Esc does not respawn")
	hud.respawn_button.grab_focus()
	await _press_key(KEY_ENTER)
	await _wait(0.1)
	_check(hud.is_death_map_visible(), "Respawn reopens the map")
	var back: Button = hud.death_map.get_node("BackButton")
	back.grab_focus()
	await _press_key(KEY_ENTER)
	await _wait(0.1)
	_check(not hud.is_death_map_visible(), "the Back button closes the map through real key input")
	_check(hud.is_death_visible() and town.players.is_empty(), "Back keeps the death screen without respawning")

	hud.show_death_map()
	await _wait(1.0)
	hud.respawn_requested.emit("town_spawn")
	await _wait(0.2)
	var respawned: PlayerCharacter = town.get_node_or_null("Player") as PlayerCharacter
	_check(respawned != null and respawned.is_alive(), "the waypoint respawns the local body")
	if respawned != null:
		_check(is_equal_approx(respawned.health, respawned.max_health), "the local respawn restores full health")
		_check(
			respawned.global_position.distance_to(TownPosts.position("player_east_gate")) < 0.5,
			"the local body returns at the content waypoint"
		)
		_check(
			respawned.get_active_weapon_id() == weapon_before,
			"the local respawn keeps the equipped weapon"
		)
		var dead_s := float(Time.get_ticks_msec() - death_msec) / 1000.0
		var remaining := float(respawned.get_skill_remaining()[0])
		_check(
			remaining > 0.0 and remaining <= armed_cooldown_s - dead_s * 0.8,
			"the local skill cooldown advanced while dead (%.2fs left after %.2fs)" % [remaining, dead_s]
		)
		_check(
			remaining >= armed_cooldown_s - dead_s - 1.0,
			"the local cooldown is not skipped past the dead time (%.2fs left)" % remaining
		)
		_check(
			respawned.get_dodge_charges() > 0 or respawned.get_dodge_recharge_ratio() > 0.15,
			"the local dodge recharge advanced while dead"
		)
		_check(
			respawned.get_equipment().get_equipped_id(EquipmentDef.Slot.HELMET) == "iron_helm",
			"the local respawn keeps the pre-death cosmetics"
		)
		player = respawned
	_check(not hud.is_death_visible(), "a successful local respawn hides the death screen")
	Engine.time_scale = 1.0


func _press_key(keycode: Key) -> void:
	for pressed in [true, false]:
		var key := InputEventKey.new()
		key.keycode = keycode
		key.physical_keycode = keycode
		key.pressed = pressed
		Input.parse_input_event(key)
		await get_tree().process_frame


func _test_reload() -> void:
	var old_town := town
	var old_player := player
	# The restart key remains the town-clear path. A temporary death no longer
	# ends the run, so this test resets the shared simulation directly.
	town.reset()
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
	var first: PlayerCharacter = sim.spawn_player_slot(0, sim.get_player_spawn_position(0), false)
	var second: PlayerCharacter = sim.spawn_player_slot(1, sim.get_player_spawn_position(1), false)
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
	_check(not sim.ended and sim.run_outcome != "death", "the last player death stays temporary")

	remove_child(sim)
	sim.queue_free()
	await _wait(0.1)


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds, true, false, true).timeout


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
