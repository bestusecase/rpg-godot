class_name OnlineWorldPresentation
extends Node

## Presentation-only driver for the online client (#236).
##
## It owns no authority. The town scene is loaded in `presentation_only` mode:
## geometry, environment, and content anchors are shared with local play, while
## the local simulation, AI, damage, and progression are disabled. This adapter
## maps replicated actor lifecycle, snapshots, and local prediction onto scene
## nodes. Server snapshots always win; local prediction is cosmetic.

const NAME_LABEL_HEIGHT := 2.15

var simulation: LevelSimulation
var client: NetworkClient
var hud: Hud

var local_body: PlayerCharacter
var local_actor_id := -1
var _enemies: Dictionary = {}
## Last authoritative action state presented for each enemy actor.
var _enemy_states: Dictionary = {}
var _remote_players: Dictionary = {}

var death_events_applied := 0
var respawn_events_applied := 0
var _dead := false
var _death_screen: DeathPresentation
var _last_death_id := 0
var _bound_health := false
var _bound_skills := false


func setup(world: LevelSimulation, network_client: NetworkClient, target_hud: Hud) -> void:
	simulation = world
	client = network_client
	hud = target_hud
	_death_screen = DeathPresentation.new(hud)
	if client == null:
		return
	client.joined.connect(_on_joined)
	client.world_state_applied.connect(_on_world_state_applied)
	client.snapshot_applied.connect(_on_snapshot_applied)
	client.actor_spawned.connect(_on_actor_spawned)
	client.actor_died.connect(_on_actor_died)
	client.actor_despawned.connect(_on_actor_despawned)
	client.prediction_updated.connect(_on_prediction_updated)
	client.player_death_received.connect(_on_local_death)
	client.player_respawned.connect(_on_local_respawned)
	client.combat_event_received.connect(_on_combat_event)
	client.content_applied.connect(_on_content_applied)
	if hud != null and not hud.respawn_requested.is_connected(_on_respawn_requested):
		hud.respawn_requested.connect(_on_respawn_requested)


## Replicated enemy count with a live presentation body. Read-only view for
## tests and diagnostics; presentation ownership stays here.
func enemy_presentation_count() -> int:
	return _enemies.size()


## Remote player bodies. Read-only view for tests and diagnostics.
func remote_player_bodies() -> Array:
	return _remote_players.values()


## Whether a replicated enemy currently has a presentation body.
func has_enemy_presentation(actor_id: int) -> bool:
	return _enemies.has(actor_id)


## One replicated enemy's presentation body, or null when it has none.
func enemy_presentation(actor_id: int) -> EnemyCharacter:
	return _enemies.get(actor_id, null)


## Actor ids with a live enemy presentation body. Read-only view for tests.
func enemy_presentation_ids() -> Array:
	return _enemies.keys()


func _process(_delta: float) -> void:
	if client == null or simulation == null:
		return
	if local_body != null and is_instance_valid(local_body):
		var predicted: Dictionary = client.get_prediction_state()
		var raw: Variant = predicted.get("render_position", predicted.get("position", null))
		if raw is Vector3 and (raw as Vector3).is_finite():
			local_body.global_position = raw
			var yaw := float(predicted.get("yaw", 0.0))
			if is_finite(yaw):
				local_body.rotation.y = yaw
	var now := Time.get_ticks_msec()
	_update_enemy_positions(now)
	_update_remote_positions(now)


func _on_joined(welcome: Dictionary) -> void:
	var slot := int(welcome.get("slot", -1))
	local_actor_id = int(welcome.get("actor_id", -1))
	if simulation != null and slot >= 0:
		var origin := simulation.get_player_spawn_position(slot)
		local_body = simulation.spawn_player_slot(slot, origin, true)
		if local_body != null:
			local_body.display_name = String(welcome.get("character", {}).get("name", "Player"))
			local_body.camera.current = true
			var colour := String(welcome.get("character", {}).get("body_color", ""))
			if not colour.is_empty():
				local_body.set_body_color(Color.from_string(colour, Color(0.30, 0.45, 0.72)))
	_dead = false
	_last_death_id = 0
	if hud != null:
		hud.hide_death()
		_bind_hud()


func _bind_hud() -> void:
	if hud == null or local_body == null:
		return
	if not _bound_health:
		local_body.health_changed.connect(hud.set_health)
		_bound_health = true
	if not _bound_skills:
		local_body.skill_state_changed.connect(hud.set_skill_state)
		local_body.dodge_state_changed.connect(hud.set_dodge_state)
		local_body.skill_set_changed.connect(_on_skill_set_changed)
		_bound_skills = true
	hud.set_local_identity(local_body.display_name)
	hud.setup_skills(local_body.skill_set)
	hud.set_health(local_body.health, local_body.max_health)
	hud.set_skill_state(local_body.get_skill_ratios(), local_body.get_skill_remaining())
	hud.set_dodge_state(
		local_body.get_dodge_charges(),
		local_body.dodge_max_charges,
		local_body.get_dodge_recharge_ratio()
	)


func _on_skill_set_changed(new_set: WeaponSkillSet) -> void:
	if hud == null or local_body == null:
		return
	hud.rebind_skills(new_set, local_body.get_skill_ratios(), local_body.get_skill_remaining())


func _on_world_state_applied(_state: Dictionary) -> void:
	_sync_actors()


func _on_snapshot_applied(_snapshot: Dictionary) -> void:
	_sync_actors()
	if hud != null:
		var local := client.get_local_presence()
		if not local.is_empty():
			hud.set_health(float(local.get("health", 100.0)), float(local.get("max_health", 100.0)))
		hud.set_presence(client.get_teammates())


func _sync_actors() -> void:
	for actor_id in client.get_actor_ids():
		var actor := client.get_actor(actor_id)
		if actor == null:
			continue
		if actor_id == local_actor_id:
			continue
		match actor.kind:
			NetProtocol.ACTOR_KIND_PLAYER:
				if not _remote_players.has(actor_id):
					_spawn_remote_player(actor)
			NetProtocol.ACTOR_KIND_ENEMY:
				if not _enemies.has(actor_id):
					_spawn_enemy(actor)


func _on_actor_spawned(message: Dictionary) -> void:
	var record: Dictionary = message.get("actor", {})
	var actor_id := int(record.get("actor_id", -1))
	if actor_id <= 0 or actor_id == local_actor_id:
		return
	var actor := client.get_actor(actor_id)
	if actor == null:
		return
	match actor.kind:
		NetProtocol.ACTOR_KIND_PLAYER:
			if not _remote_players.has(actor_id):
				_spawn_remote_player(actor)
		NetProtocol.ACTOR_KIND_ENEMY:
			if not _enemies.has(actor_id):
				_spawn_enemy(actor)


func _on_actor_died(message: Dictionary) -> void:
	var record: Dictionary = message.get("actor", {})
	var actor_id := int(record.get("actor_id", -1))
	var enemy: EnemyCharacter = _enemies.get(actor_id, null)
	if enemy != null and is_instance_valid(enemy):
		# Let the shared death tween play, then remove the presentation body.
		_present_enemy_state(actor_id, enemy, "dead")
		await get_tree().create_timer(0.6).timeout
		if is_instance_valid(enemy):
			enemy.queue_free()
		_enemies.erase(actor_id)
		_enemy_states.erase(actor_id)


func _on_actor_despawned(message: Dictionary) -> void:
	var record: Dictionary = message.get("actor", {})
	var actor_id := int(record.get("actor_id", -1))
	if _enemies.has(actor_id):
		var enemy: EnemyCharacter = _enemies[actor_id]
		if is_instance_valid(enemy):
			enemy.queue_free()
		_enemies.erase(actor_id)
		_enemy_states.erase(actor_id)
	if _remote_players.has(actor_id):
		var remote: PlayerCharacter = _remote_players[actor_id]
		if is_instance_valid(remote):
			remote.queue_free()
		_remote_players.erase(actor_id)


func _on_prediction_updated(state: Dictionary) -> void:
	if local_body == null or not is_instance_valid(local_body):
		return
	var raw: Variant = state.get("render_position", state.get("position", null))
	if raw is Vector3 and (raw as Vector3).is_finite():
		local_body.global_position = raw


## Reliable combat feedback. The server stays authoritative; this only maps an
## already-applied event to the shared presentation primitives.
func _on_combat_event(event: Dictionary) -> void:
	var kind := String(event.get("event", ""))
	match kind:
		"swing":
			var attacker := int(event.get("attacker", -1))
			var enemy: EnemyCharacter = _enemies.get(attacker, null)
			if enemy != null and is_instance_valid(enemy) and enemy.presentation != null:
				enemy.presentation.swing_weapon()
		"damage":
			var target := int(event.get("target", -1))
			if target == local_actor_id and local_body != null and is_instance_valid(local_body):
				if local_body.appearance != null:
					local_body.appearance.flash()
				return
			var enemy: EnemyCharacter = _enemies.get(target, null)
			if enemy != null and is_instance_valid(enemy):
				if enemy.presentation != null:
					enemy.presentation.flash()
					enemy.presentation.update_health_bar()
		"death":
			var target := int(event.get("target", -1))
			var enemy: EnemyCharacter = _enemies.get(target, null)
			if enemy != null and is_instance_valid(enemy) and enemy.presentation != null:
				enemy.presentation.set_dead()


## The server activated a compatible live pack. Rebind the presentation to the
## new tunables at the same boundary; geometry remains deploy-only.
func _on_content_applied(_version: String, _fingerprint: String) -> void:
	if simulation == null or client == null or client.content == null:
		return
	simulation.content = client.content
	simulation.spawn_layout = client.content.get_town_spawn_layout("coastal_town_spawns")
	simulation.town_rules = client.content.get_town_rules("coastal_town_rules")
	for actor_id in _enemies:
		var enemy: EnemyCharacter = _enemies[actor_id]
		var actor := client.get_actor(actor_id)
		if enemy != null and is_instance_valid(enemy) and actor != null:
			enemy.rebind_content(client.content.get_enemy_tunables(actor.content_id))


## The single owner of the online death and respawn presentation: the red
## screen, the waypoint map and pins, the local body, and the HUD and cursor
## transitions. A death carries a monotonic id and a respawn creates a fresh
## actor, so a replayed event is recognised and ignored.
func _on_local_death(event: Dictionary) -> void:
	var death_id := int(event.get("death_id", 0))
	if death_id > 0 and death_id <= _last_death_id:
		return
	if death_id == 0 and _dead:
		return
	_dead = true
	_last_death_id = maxi(_last_death_id, death_id)
	death_events_applied += 1
	if local_body != null and is_instance_valid(local_body):
		local_body.visible = false
		local_body.set_physics_process(false)
	var waypoints: Array = event.get("waypoints", [])
	_death_screen.show(waypoints)
	print(
		"CLIENT PLAYER DEATH ",
		JSON.stringify({
			"death_id": death_id,
			"cause": event.get("cause", ""),
			"can_respawn": event.get("can_respawn", false),
			"waypoints": waypoints.size(),
		})
	)


## The server owns respawn placement; the client only echoes the chosen
## waypoint ID from the death map.
func _on_respawn_requested(waypoint_id: String) -> void:
	if client != null:
		client.request_respawn(waypoint_id)


func _on_local_respawned(event: Dictionary) -> void:
	if not bool(event.get("ok", false)):
		printerr(
			"CLIENT RESPAWN FAIL ",
			JSON.stringify({"code": event.get("code", ""), "message": event.get("message", "")})
		)
		return
	var actor_id := int(event.get("actor_id", local_actor_id))
	if not _dead and actor_id == local_actor_id:
		return
	_dead = false
	respawn_events_applied += 1
	var position_raw: Variant = event.get("position", [])
	var position := Vector3.ZERO
	if position_raw is Array and (position_raw as Array).size() == 3:
		var values: Array = position_raw
		position = Vector3(float(values[0]), float(values[1]), float(values[2]))
	if local_body == null or not is_instance_valid(local_body):
		var slot := int(client.welcome.get("slot", -1))
		if simulation != null and slot >= 0:
			local_body = simulation.spawn_player_slot(slot, position, true)
	else:
		local_body.global_position = position
		local_body.visible = true
		local_body.health = local_body.max_health
		local_body.health_changed.emit(local_body.health, local_body.max_health)
		local_body.set_physics_process(true)
	if local_body != null:
		local_body.camera.current = true
	local_actor_id = actor_id
	_death_screen.hide()
	print(
		"CLIENT PLAYER RESPAWNED ",
		JSON.stringify({
			"actor_id": actor_id,
			"slot": event.get("slot", -1),
			"position": event.get("position", []),
		})
	)


func _spawn_remote_player(actor: ClientActorRegistry.Actor) -> void:
	var body := simulation.spawn_presentation_player(
		"RemotePlayer%d" % actor.actor_id, ""
	)
	if body == null:
		return
	body.global_position = actor.position
	var label := Label3D.new()
	label.name = "Nameplate"
	label.text = actor.player_name if not actor.player_name.is_empty() else "Player"
	label.position = Vector3(0.0, NAME_LABEL_HEIGHT, 0.0)
	label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	label.font_size = 42
	label.outline_size = 8
	label.modulate = Color(0.92, 0.97, 1.0)
	body.add_child(label)
	_remote_players[actor.actor_id] = body


func _spawn_enemy(actor: ClientActorRegistry.Actor) -> void:
	var content_id := actor.content_id
	if content_id.is_empty():
		content_id = "grunt"
	var enemy := simulation.spawn_presentation_enemy(
		"OnlineEnemy%d" % actor.actor_id, actor.position, content_id
	)
	if enemy == null:
		return
	enemy.health = actor.health if actor.health >= 0.0 else enemy.max_health
	if enemy.presentation != null:
		enemy.presentation.update_health_bar()
	_enemies[actor.actor_id] = enemy


func _update_enemy_positions(now_ms: int) -> void:
	for actor_id in _enemies.keys():
		var enemy: EnemyCharacter = _enemies.get(actor_id, null)
		if enemy == null or not is_instance_valid(enemy):
			_enemies.erase(actor_id)
			continue
		var interpolation := client.get_interpolation(actor_id, now_ms)
		var position: Variant = interpolation.get("position", null)
		if position is Vector3 and (position as Vector3).is_finite():
			enemy.global_position = position
		var actor := client.get_actor(actor_id)
		if actor != null:
			_present_enemy_state(actor_id, enemy, "dead" if not actor.alive else actor.state)
		if actor != null and actor.health >= 0.0 and not is_equal_approx(enemy.health, actor.health):
			enemy.health = actor.health
			if enemy.presentation != null:
				enemy.presentation.update_health_bar()


## The last action state shown for an enemy ("windup", "active", ...), or an
## empty string for an unknown actor.
func get_presented_enemy_state(actor_id: int) -> String:
	return String(_enemy_states.get(actor_id, ""))


## Maps the authoritative enemy action state onto the shared enemy presentation.
## The server owns the timeline: windup raises the weapon with the amber
## telegraph, active swings it, recover and the rest clear the telegraph. A state
## is applied once per change; a snapshot that skipped `active` still swings on
## the way into `recover`.
func _present_enemy_state(actor_id: int, enemy: EnemyCharacter, state: String) -> void:
	var previous := String(_enemy_states.get(actor_id, ""))
	if previous == state or state.is_empty() or enemy.presentation == null:
		return
	_enemy_states[actor_id] = state
	var look := enemy.presentation
	match state:
		"windup":
			look.set_telegraph(true)
			look.raise_weapon(enemy.windup_time)
			look.apply_body_color(CombatEnums.EnemyState.WINDUP)
		"active":
			look.set_telegraph(false)
			look.swing_weapon()
			look.apply_body_color(CombatEnums.EnemyState.ACTIVE)
		"recover":
			look.set_telegraph(false)
			if previous == "windup":
				look.swing_weapon()
			look.apply_body_color(CombatEnums.EnemyState.RECOVER)
		"dead":
			look.set_dead()
		_:
			look.set_telegraph(false)
			if previous != "active" and previous != "recover":
				look.reset_weapon()
			look.apply_body_color(
				CombatEnums.EnemyState.STUN if state == "stun" else CombatEnums.EnemyState.CHASE
			)


func _update_remote_positions(now_ms: int) -> void:
	for actor_id in _remote_players.keys():
		var body: PlayerCharacter = _remote_players.get(actor_id, null)
		if body == null or not is_instance_valid(body):
			_remote_players.erase(actor_id)
			continue
		var interpolation := client.get_interpolation(actor_id, now_ms)
		var position: Variant = interpolation.get("position", null)
		if position is Vector3 and (position as Vector3).is_finite():
			body.global_position = position
