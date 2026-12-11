class_name LevelSimulation
extends Node3D

## Authoritative, presentation-free world simulation shared by local play and
## the future dedicated server.
##
## The simulation owns actor slots, world ticking, environmental rules, enemy
## clear tracking, and player deaths. It never touches the HUD, hitstop, mouse
## capture, or scene reloading: those live in LocalPresentation, so a headless
## server can tick the same world with zero players attached.

signal simulation_ready
signal player_spawned(player: PlayerCharacter)
signal player_removed(player: PlayerCharacter)
signal player_died(player: PlayerCharacter)
signal enemy_spawned(enemy: EnemyCharacter)
signal enemy_died(enemy: EnemyCharacter)
signal enemies_changed(remaining: int)
signal enemies_respawned(count: int)
signal hit_landed(kind: String)
signal player_hurt
signal run_ended(outcome: String, title: String, color: Color)
signal run_reset

const NAV_GROUP := "nav_geometry"
const PLAYER_SCENE := preload("res://scenes/player.tscn")
const ENEMY_SCENE := preload("res://scenes/enemy.tscn")
const Blockout = preload("res://scripts/blockout_kit.gd")
const ContentRegistryScript = preload("res://scripts/content/content_registry.gd")
const RuntimeContentApplierScript = preload("res://scripts/content/runtime_content_applier.gd")

const CONTENT_MANIFEST := "res://content/manifest.json"
const PLAYER_TUNABLES_ID := "player_default"
const TOWN_SPAWN_LAYOUT_ID := "coastal_town_spawns"
const TOWN_RULES_ID := "coastal_town_rules"
const GRUNT_TUNABLES_ID := "grunt"
const BRUTE_TUNABLES_ID := "brute"
const DAGGER_TUNABLES_ID := "dagger"
const ARCHER_TUNABLES_ID := "archer"
const SUMMONER_TUNABLES_ID := "summoner"
const REQUIRED_ENEMY_TUNABLES_IDS: Array[String] = [
	GRUNT_TUNABLES_ID,
	BRUTE_TUNABLES_ID,
	DAGGER_TUNABLES_ID,
	ARCHER_TUNABLES_ID,
	SUMMONER_TUNABLES_ID,
]
const SUMMON_SIDE_OFFSET := 1.2
## A reconnect may not place a character on top of a teammate.
const RECONNECT_MIN_PLAYER_SEPARATION := 1.2
## Vertical probe used to prove a saved reconnect position still has ground.
const RECONNECT_GROUND_PROBE_UP := 2.0
const RECONNECT_GROUND_PROBE_DOWN := 6.0

## Timed town respawn. The authored post is preferred; when an active player or
## another freshly respawned enemy occupies it, deterministic navmesh rings are
## searched for a valid nearby point.
const RESPAWN_MIN_ENEMY_SEPARATION := 1.2
const RESPAWN_SEARCH_RADII: Array[float] = [2.0, 3.5, 5.0, 7.0, 9.0, 12.0]
const RESPAWN_SEARCH_STEPS := 16

## A headless server starts without a local body. Local scenes keep this true.
@export var spawn_local_player := true

## Presentation-only mode reuses the town geometry, environment, and content
## anchors for the online client. It never spawns the authored roster, never
## ticks the local simulation, and never owns combat or progression. The online
## presentation adapter creates actor visuals from replicated events instead.
@export var presentation_only := false

## Manifest this simulation validates at startup. Production uses the
## checked-in pack; tests can point it at a generated pack.
@export var content_manifest_path := CONTENT_MANIFEST

## When true, a staged candidate is applied automatically at the first safe
## simulation tick boundary. Tests and deploy tooling can disable this and call
## `apply_content_update()` themselves.
@export var auto_apply_content_updates := true

## The validated pack this simulation resolves its stable IDs through. Null
## before _ready or when the checked-in pack fails validation.
var content: ContentRegistry = null
var content_error := ""

## Runtime stable-ID bindings and the safe-boundary applier. The live registry
## lives in `content`; a candidate stays isolated in the applier until a tick
## boundary, then both references are updated synchronously.
var content_applier: RuntimeContentApplier = null

## Live-content town spawn roster and timeline rules. Geometry and navigation
## remain deploy-only; the layout only names anchors from `TownPosts`.
var spawn_layout: TownSpawnLayout = null
var town_rules: TownRules = null

## Authored enemy roster captured during the initial spawn pass. It is the
## current content-driven roster, not a fixed archetype count, and excludes
## summons or test spawns created after the level has started.
var _enemy_roster: Array[Dictionary] = []
var _recording_roster := false

var players: Array[PlayerCharacter] = []
var enemies: Array[EnemyCharacter] = []
var player_slots: Dictionary = {}
## Per-slot state captured when a body dies, consumed by `respawn_player`.
var _death_captures: Dictionary = {}
var enemy_slots: Dictionary = {}
var enemies_alive := 0
var ended := false
var run_outcome := ""
var simulation_ticks := 0

var _summon_serial := 0
var _content_actor_serial := 0
var _waypoint_markers: Array[Node3D] = []


func _ready() -> void:
	if not _load_content():
		push_error(
			"LevelSimulation: content pack rejected; actors were not spawned:\n%s"
			% content_error
		)
		return
	_build_environment()
	_build_level_geometry()
	_capture_posts()
	_refresh_waypoint_markers()
	if not presentation_only:
		_record_initial_roster()
		_build_navmesh()
	simulation_ready.emit()


## Loads and validates the configured pack through the same validator the
## deploy worker, server, and client use. Returns false with content_error set;
## _ready owns the error output, so tests can exercise a refused pack without
## emitting engine errors. A failed pack never spawns actors from guessed
## defaults.
func _load_content() -> bool:
	var result = ContentRegistryScript.load_and_validate(content_manifest_path)
	if not result.is_valid():
		content_error = result.error_text()
		return false

	var registry: ContentRegistry = result.registry
	var missing: Array[String] = []
	if registry.get_player_tunables(PLAYER_TUNABLES_ID) == null:
		missing.append(PLAYER_TUNABLES_ID)
	for enemy_id in REQUIRED_ENEMY_TUNABLES_IDS:
		if registry.get_enemy_tunables(enemy_id) == null:
			missing.append(enemy_id)
	if not missing.is_empty():
		content_error = "missing required tunables: %s" % ", ".join(PackedStringArray(missing))
		return false

	spawn_layout = registry.get_town_spawn_layout(TOWN_SPAWN_LAYOUT_ID)
	town_rules = registry.get_town_rules(TOWN_RULES_ID)
	if _requires_town_content():
		var missing_town: Array[String] = []
		if spawn_layout == null:
			missing_town.append(TOWN_SPAWN_LAYOUT_ID)
		if town_rules == null:
			missing_town.append(TOWN_RULES_ID)
		if not missing_town.is_empty():
			content_error = "missing required town content: %s" % ", ".join(
				PackedStringArray(missing_town)
			)
			return false

	# Every player slot is armed from these IDs before _ready. This is a
	# LevelSimulation spawn requirement: ContentRegistry and ContentPackStore do
	# not require these defaults, so a pack without them still validates and can
	# activate, but this simulation refuses to spawn half-configured actors.
	var default_loadout := registry.resolve_weapon_loadout(
		PlayerCharacter.DEFAULT_WEAPON_IDS,
		String(PlayerCharacter.DEFAULT_ACTIVE_WEAPON_ID)
	)
	if not default_loadout.is_valid():
		content_error = "missing default weapon loadout:\n%s" % default_loadout.error_text()
		return false

	content = registry
	if content_applier == null:
		content_applier = RuntimeContentApplierScript.new(registry)
	else:
		content_applier.reset_active(registry)
	return true


## Levels whose spawn rosters and timeline come from content override this.
## The arena fixture keeps its deploy-time layout in code.
func _requires_town_content() -> bool:
	return false


## Minimum horizontal distance a timed respawn keeps from a living player.
## Levels without town content (the arena fixture) never run the town respawn,
## so there is no code fallback: the live TownRules is the only source.
func get_respawn_min_player_distance() -> float:
	return town_rules.respawn_min_player_distance_m if town_rules != null else 0.0


## Server-owned respawn waypoint list in stable content order. The client only
## renders these pins and echoes an ID back; it never invents a position.
func get_respawn_waypoints() -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	if town_rules == null:
		return result
	for waypoint in town_rules.waypoints:
		if waypoint == null:
			continue
		var position := get_respawn_waypoint_position(String(waypoint.id))
		if not position.is_finite():
			continue
		result.append(town_rules.describe_waypoint(waypoint, position))
	return result


## Resolves one waypoint ID to its authored town post. Returns an infinite
## vector for an unknown, malformed, or missing waypoint so callers refuse it.
func get_respawn_waypoint_position(waypoint_id: String) -> Vector3:
	if town_rules == null or waypoint_id.is_empty():
		return Vector3.INF
	var waypoint := town_rules.get_waypoint(waypoint_id)
	if waypoint == null:
		return Vector3.INF
	var post_id := String(waypoint.post_id)
	if not TownPosts.has_post(post_id):
		return Vector3.INF
	return TownPosts.position(post_id)


func get_default_respawn_waypoint_id() -> String:
	if town_rules == null:
		return ""
	var waypoint := town_rules.get_default_waypoint()
	return String(waypoint.id) if waypoint != null else ""


func get_player_max_health() -> float:
	if content == null:
		return 100.0
	var tunables: PlayerTunables = content.get_player_tunables(PLAYER_TUNABLES_ID)
	return tunables.max_health if tunables != null else 100.0


## Rebuilds the shared in-world halo for every authored waypoint. Content is
## the only source of positions; a malformed waypoint is skipped rather than
## guessed. Called at startup and after a live content activation.
func _refresh_waypoint_markers() -> void:
	for marker in _waypoint_markers:
		if is_instance_valid(marker):
			marker.queue_free()
	_waypoint_markers.clear()
	if town_rules == null:
		return
	for waypoint in town_rules.waypoints:
		if waypoint == null:
			continue
		var position := get_respawn_waypoint_position(String(waypoint.id))
		if not position.is_finite():
			continue
		var scene: PackedScene = load(String(waypoint.halo_scene_path))
		if scene == null:
			continue
		var marker: Node3D = scene.instantiate()
		marker.name = "Waypoint_%s" % String(waypoint.id)
		add_child(marker)
		marker.global_position = position
		_waypoint_markers.append(marker)


func _physics_process(delta: float) -> void:
	if presentation_only:
		# The server owns movement, damage, AI, and town progression. Presentation
		# nodes are driven only by replicated state.
		return
	# Safe content boundary: the registry swap and every actor/HUD rebind happen
	# synchronously before this tick's actor callbacks. An in-flight action makes
	# the applier defer the whole update to a later tick instead of splitting it.
	if auto_apply_content_updates and content_applier != null \
			and content_applier.has_pending_update():
		apply_content_update()
	simulation_ticks += 1
	_simulate(delta)


## Stages a validated candidate pack without touching the live actors or HUD.
## Returns the applier's UpdateResult (outcome "staged", "invalid", or
## "incompatible").
func stage_content_update(manifest_path: String) -> RuntimeContentApplier.UpdateResult:
	if content_applier == null:
		return null
	return content_applier.stage(manifest_path)


## Attempts to publish the staged pack at the current tick boundary. The
## simulation's live registry, town layout, and rules move together only when
## the applier reports an applied outcome.
func apply_content_update() -> RuntimeContentApplier.UpdateResult:
	if content_applier == null:
		return null
	var result := content_applier.apply_at_tick_boundary()
	if result != null and result.applied:
		content = content_applier.active
		if content != null:
			spawn_layout = content.get_town_spawn_layout(TOWN_SPAWN_LAYOUT_ID)
			town_rules = content.get_town_rules(TOWN_RULES_ID)
			_refresh_waypoint_markers()
	return result


## Binds a local HUD to a player by stable runtime key. Called by the local
## presentation adapter after the HUD is seeded.
func bind_hud(hud: Hud, player: PlayerCharacter) -> void:
	if content_applier == null or hud == null or player == null:
		return
	content_applier.bind_hud("hud:%s" % player.content_binding_key, hud, player)


## World-rule tick. Subclasses add environmental hazards and town timelines.
## Actor movement remains in each actor's own physics process.
func _simulate(_delta: float) -> void:
	pass


## Builds the shared WorldEnvironment, procedural sky, sun, and fill. Subclasses
## tune colors and light values in _tune_environment.
func _build_environment() -> void:
	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	var sky := Sky.new()
	var sky_mat := ProceduralSkyMaterial.new()
	sky.sky_material = sky_mat
	env.sky = sky

	var world_environment := WorldEnvironment.new()
	world_environment.environment = env
	add_child(world_environment)

	var sun := DirectionalLight3D.new()
	sun.shadow_enabled = true
	add_child(sun)

	var fill := DirectionalLight3D.new()
	fill.shadow_enabled = false
	add_child(fill)

	_tune_environment(env, sky_mat, sun, fill)


## Environment tuning hook. Subclasses set sky colors, ambient light, and the
## directions and energies of the two directional lights.
func _tune_environment(
	_env: Environment,
	_sky_mat: ProceduralSkyMaterial,
	_sun: DirectionalLight3D,
	_fill: DirectionalLight3D
) -> void:
	pass


## Geometry hook. Subclasses add their floors, cover, and landmarks.
func _build_level_geometry() -> void:
	pass


## Spawn hook. Subclasses create their player and enemy slots.
func _layout_spawns() -> void:
	pass


## Captures the level's authored placed-enemy roster while `_layout_spawns`
## runs. Summons and later test spawns go through `spawn_enemy` with recording
## disabled, so they never become part of the respawn plan.
func _record_initial_roster() -> void:
	_enemy_roster.clear()
	_recording_roster = true
	_layout_spawns()
	_recording_roster = false


## Safe spawn position for a network player slot. Levels override this with
## their own spawn layout; the fallback keeps a bare simulation spawnable.
func get_player_spawn_position(slot_id: int) -> Vector3:
	return Vector3(float(slot_id) * 1.5, 2.0, 0.0)


## Validates a saved position before a reconnect reattaches the same actor.
## The point must be finite, allowed by the level, clear of every other player,
## and above standable ground. Water, out-of-bounds, or mid-air positions fail
## and the caller falls back to the authoritative slot spawn.
func is_safe_reconnect_position(position: Vector3, slot_id := -1) -> bool:
	if not position.is_finite():
		return false
	if not _is_reconnect_position_allowed(position, slot_id):
		return false
	for body in players:
		if not is_instance_valid(body) or body.player_slot == slot_id:
			continue
		var delta := body.global_position - position
		if Vector2(delta.x, delta.z).length() < RECONNECT_MIN_PLAYER_SEPARATION:
			return false
	return _has_standable_ground(position)


## Proves that a point has ground under it. Shared by reconnect and timed enemy
## respawn so neither path can place a body over water or thin air.
func _has_standable_ground(position: Vector3) -> bool:
	var world := get_world_3d()
	if world == null:
		return false
	var space := world.direct_space_state
	if space == null:
		return false
	var query := PhysicsRayQueryParameters3D.create(
		position + Vector3.UP * RECONNECT_GROUND_PROBE_UP,
		position - Vector3.UP * RECONNECT_GROUND_PROBE_DOWN
	)
	query.collision_mask = 1
	var hit := space.intersect_ray(query)
	return not hit.is_empty()


## Level hook for hazards and world bounds. The town rejects the harbour kill
## plane and everything outside its land footprint.
func _is_reconnect_position_allowed(_position: Vector3, _slot_id: int) -> bool:
	return true


## A valid authored respawn post is finite, inside the level, on standable
## ground, and not on top of an enemy already placed in this respawn pass.
func is_valid_enemy_post(
	position: Vector3,
	occupied_positions: Array = [],
	min_enemy_separation := RESPAWN_MIN_ENEMY_SEPARATION
) -> bool:
	if not position.is_finite():
		return false
	if not _is_reconnect_position_allowed(position, -1):
		return false
	if not _has_standable_ground(position):
		return false
	for other in occupied_positions:
		if typeof(other) != TYPE_VECTOR3:
			continue
		var delta := (other as Vector3) - position
		if Vector2(delta.x, delta.z).length() < min_enemy_separation:
			return false
	return true


## Deep copy of the authored enemy roster captured at level start. Internal
## `name` is server-local bookkeeping; the wire snapshot uses stable slot index
## and content ID only.
func get_enemy_roster() -> Array[Dictionary]:
	return _enemy_roster.duplicate(true)


## Respawns the authored roster without resetting the level, players, geometry,
## navmesh, or simulation tick. Each slot keeps its content ID and authored post
## when that post is still safe. A nearby navmesh point is chosen when an active
## player or an earlier respawn occupies the post. Returns the spawn count.
func respawn_cleared_enemies(min_player_distance := -1.0) -> int:
	if _enemy_roster.is_empty():
		return 0
	var distance := (
		min_player_distance if min_player_distance >= 0.0 else get_respawn_min_player_distance()
	)
	var occupied: Array[Vector3] = []
	var spawned := 0
	for spec in _enemy_roster:
		var node_name := str(spec.get("name", ""))
		if node_name.is_empty():
			continue
		_remove_enemy_corpse(node_name)
		var origin: Vector3 = spec.get("post", Vector3.ZERO)
		var position := _choose_enemy_respawn_position(
			origin, occupied, distance
		)
		var enemy := spawn_enemy(
			node_name, position, str(spec.get("content_id", GRUNT_TUNABLES_ID))
		)
		if enemy == null:
			continue
		enemy.set_post(position)
		occupied.append(position)
		spawned += 1
	if spawned > 0:
		ended = false
		run_outcome = ""
		enemies_respawned.emit(spawned)
	return spawned


## Rebuilds the placed roster from a persisted town timeline without reloading
## the scene, geometry, navmesh, players, or simulation tick. A slot marked dead
## is removed; a surviving slot keeps its body and restores its health. When
## `respawn_all` is set (the stored deadline already elapsed while the server was
## down), every authored slot is placed immediately at a safe post at full
## health, using the same player-separation and navmesh search as the live timed
## respawn. Returns the number of living placed enemies afterwards.
func restore_town_state(
	slots: Array,
	respawn_all := false,
	min_player_distance := -1.0
) -> int:
	var distance := (
		min_player_distance if min_player_distance >= 0.0 else get_respawn_min_player_distance()
	)
	var persisted := {}
	for entry in slots:
		if typeof(entry) != TYPE_DICTIONARY:
			continue
		persisted[int(entry.get("slot", -1))] = entry

	var occupied: Array[Vector3] = []
	for spec in _enemy_roster:
		var slot_index := int(spec.get("slot", -1))
		var node_name := str(spec.get("name", ""))
		if node_name.is_empty():
			continue
		var entry: Dictionary = persisted.get(slot_index, {})
		# A roster slot absent from the stored document is a newly authored
		# enemy; it joins alive at its post instead of disappearing.
		var alive := true if entry.is_empty() else bool(entry.get("alive", true))
		var origin: Vector3 = spec.get("post", Vector3.ZERO)
		var content_id := str(spec.get("content_id", GRUNT_TUNABLES_ID))

		if respawn_all or alive:
			var enemy: EnemyCharacter = enemy_slots.get(node_name, null)
			if enemy == null or not is_instance_valid(enemy) or not enemy.is_alive():
				_remove_enemy_corpse(node_name)
				var position := _choose_enemy_respawn_position(
					origin, occupied, distance
				)
				enemy = spawn_enemy(node_name, position, content_id)
				if enemy == null:
					continue
				enemy.set_post(position)
				occupied.append(position)
			elif respawn_all:
				var position := _choose_enemy_respawn_position(
					origin, occupied, distance
				)
				enemy.global_position = position
				enemy.set_post(position)
				occupied.append(position)
			else:
				occupied.append(enemy.global_position)
			var health := enemy.max_health
			if not respawn_all and not entry.is_empty():
				health = float(entry.get("health", enemy.max_health))
			enemy.restore_health(health)
		else:
			_remove_enemy_slot(node_name)

	if enemies_alive == 0:
		ended = true
		run_outcome = "clear"
	else:
		ended = false
		run_outcome = ""
	enemies_changed.emit(enemies_alive)
	if respawn_all and enemies_alive > 0:
		enemies_respawned.emit(enemies_alive)
	return enemies_alive


## Removes a living placed enemy from the roster bookkeeping. A corpse that the
## death path already removed from the arrays is only freed from the scene.
func _remove_enemy_slot(node_name: String) -> void:
	var enemy: EnemyCharacter = enemy_slots.get(node_name, null)
	if enemy == null or not is_instance_valid(enemy) or not enemy.is_alive():
		_remove_enemy_corpse(node_name)
		return
	enemy_slots.erase(node_name)
	enemies.erase(enemy)
	enemies_alive = maxi(enemies_alive - 1, 0)
	_remove_actor(enemy)



func _remove_enemy_corpse(node_name: String) -> void:
	enemy_slots.erase(node_name)
	for child in get_children():
		if String(child.name) == node_name and child.is_in_group("enemies"):
			_remove_actor(child)
			return


## Authored post first, then deterministic navmesh rings. Candidates that still
## leave an active player inside the minimum gap win immediately. If a fully
## separated point cannot be found, the safest valid point is used instead so a
## respawn never leaves the town empty.
func _choose_enemy_respawn_position(
	origin: Vector3, occupied: Array[Vector3], min_player_distance: float
) -> Vector3:
	var candidates: Array[Vector3] = [origin]
	var map := get_world_3d().navigation_map
	if map.is_valid():
		for radius in RESPAWN_SEARCH_RADII:
			for step in range(RESPAWN_SEARCH_STEPS):
				var angle := TAU * float(step) / float(RESPAWN_SEARCH_STEPS)
				var requested := origin + Vector3(
					cos(angle) * radius, 0.0, sin(angle) * radius
				)
				var candidate := NavigationServer3D.map_get_closest_point(map, requested)
				if not candidate.is_finite():
					continue
				var snap_offset := Vector2(
					candidate.x - requested.x, candidate.z - requested.z
				).length()
				if snap_offset > 3.0:
					continue
				if not candidates.has(candidate):
					candidates.append(candidate)
	var best := origin
	var best_gap := -INF
	var found_valid := false
	for candidate in candidates:
		if not is_valid_enemy_post(candidate, occupied):
			continue
		found_valid = true
		var gap := _nearest_living_player_distance(candidate)
		if gap >= min_player_distance:
			return candidate
		if gap > best_gap:
			best_gap = gap
			best = candidate
	return best if found_valid else origin


func _nearest_living_player_distance(position: Vector3) -> float:
	var nearest := INF
	for body in players:
		if not is_instance_valid(body) or not body.is_alive():
			continue
		var delta := body.global_position - position
		nearest = minf(nearest, Vector2(delta.x, delta.z).length())
	return nearest


## Creates one player slot. `local_control` only decides whether that body owns
## the camera and reads local input; the simulation owns the slot either way.
func spawn_player_slot(slot_id: int, spawn_position: Vector3, local_control := true) -> PlayerCharacter:
	if player_slots.has(slot_id):
		push_error("Player slot %d already exists" % slot_id)
		return player_slots[slot_id]
	if content == null:
		push_error("Player slot %d needs a validated content pack" % slot_id)
		return null
	var tunables: PlayerTunables = content.get_player_tunables(PLAYER_TUNABLES_ID)
	if tunables == null:
		push_error("Player slot %d is missing tunables '%s'" % [slot_id, PLAYER_TUNABLES_ID])
		return null
	var body: PlayerCharacter = PLAYER_SCENE.instantiate()
	body.name = "Player" if slot_id == 0 else "Player%d" % (slot_id + 1)
	body.player_slot = slot_id
	body.local_control = local_control
	body.apply_tunables(tunables)
	if not body.apply_content_loadout(
		content,
		PlayerCharacter.DEFAULT_WEAPON_IDS,
		PlayerCharacter.DEFAULT_ACTIVE_WEAPON_ID
	):
		body.free()
		push_error(
			"Player slot %d could not apply a validated weapon loadout" % slot_id
		)
		return null
	add_child(body)
	body.global_position = spawn_position
	player_slots[slot_id] = body
	players.append(body)
	body.died.connect(_on_player_died.bind(body))
	body.hit_landed.connect(_on_player_hit_landed)
	body.hurt.connect(_on_player_hurt)
	body.projectile_spawned.connect(_on_projectile_spawned)
	body.storm_spawned.connect(_on_storm_spawned)
	if content_applier != null:
		content_applier.bind_player("player_slot:%d" % slot_id, body)
	player_spawned.emit(body)
	return body


func despawn_player_slot(slot_id: int) -> void:
	if not player_slots.has(slot_id):
		return
	var body: PlayerCharacter = player_slots[slot_id]
	body.targetable = false
	player_slots.erase(slot_id)
	players.erase(body)
	_remove_actor(body)
	player_removed.emit(body)


## Local respawn at a content waypoint. The dead body is freed and a fresh body
## with the same slot and loadout spawns at the waypoint with full health and a
## brief invulnerability window from TownRules. Returns null for an unknown
## waypoint so the caller can refuse it without guessing a position.
func respawn_player(player: PlayerCharacter, waypoint_id: String) -> PlayerCharacter:
	if player == null:
		return null
	var position := get_respawn_waypoint_position(waypoint_id)
	if not position.is_finite():
		return null
	var slot := player.player_slot
	# Death must not reset cooldowns, dodge charges, or the loadout. The state
	# captured at the moment of death holds absolute deadlines, so the dead time
	# has already advanced them when it is applied to the new body.
	var capture: Dictionary = _death_captures.get(slot, {})
	_death_captures.erase(slot)
	if capture.is_empty():
		capture = _capture_death(player)
	if content_applier != null:
		content_applier.unbind_actor(player)
	if is_instance_valid(player):
		player.targetable = false
		if player.get_parent() == self:
			remove_child(player)
		player.queue_free()
	var body := spawn_player_slot(slot, position, true)
	if body == null:
		return null
	body.apply_persistent_state(capture["state"], content, Time.get_ticks_msec())
	body.restore_equipment_ids(capture["equipment"])
	body.global_position = position
	body.velocity = Vector3.ZERO
	body.health = body.max_health
	body.health_changed.emit(body.health, body.max_health)
	grant_spawn_protection(body)
	return body


func _capture_death(player: PlayerCharacter) -> Dictionary:
	return {
		"state": player.capture_death_state(Time.get_ticks_msec()),
		"equipment": player.capture_equipment_ids(),
	}


## Brief post-respawn invulnerability from live content. Shared by local play and
## the authoritative server; the death handler never hardcodes a duration.
func grant_spawn_protection(body: PlayerCharacter) -> void:
	var duration_ms := 0
	if town_rules != null:
		duration_ms = town_rules.respawn_invulnerability_ms
	if duration_ms <= 0:
		return
	body.invulnerable = true
	var tree := get_tree()
	if tree == null:
		return
	await tree.create_timer(float(duration_ms) / 1000.0).timeout
	if is_instance_valid(body) and body.is_alive():
		body.invulnerable = false


## Creates one enemy slot from the shared enemy scene. Every archetype resolves
## its combat stats, awareness timings, behaviour, and body from stable-ID
## content instead of a hard-coded profile in the simulation. Placed and
## summoned enemies both use this single spawn path.
func spawn_enemy(
	node_name: String,
	spawn_position: Vector3,
	tunables_id: String = GRUNT_TUNABLES_ID,
	slot_index := -1
) -> EnemyCharacter:
	if enemy_slots.has(node_name):
		push_error("Enemy slot %s already exists" % node_name)
		return enemy_slots[node_name]
	if content == null:
		push_error("Enemy slot %s needs a validated content pack" % node_name)
		return null
	var tunables: EnemyTunables = content.get_enemy_tunables(tunables_id)
	if tunables == null:
		push_error("Enemy slot %s is missing tunables '%s'" % [node_name, tunables_id])
		return null
	var body: EnemyCharacter = ENEMY_SCENE.instantiate()
	body.name = node_name
	body.apply_tunables(tunables)
	body.simulation = self
	add_child(body)
	body.global_position = spawn_position
	enemy_slots[node_name] = body
	enemies.append(body)
	enemies_alive += 1
	body.died.connect(_on_enemy_died.bind(body))
	if content_applier != null:
		var binding_key := ""
		if slot_index >= 0:
			binding_key = "enemy_slot:%d" % slot_index
		else:
			_content_actor_serial += 1
			binding_key = "enemy_actor:%d" % _content_actor_serial
		content_applier.bind_enemy(binding_key, body)
	if _recording_roster:
		_enemy_roster.append({
			"slot": slot_index if slot_index >= 0 else _enemy_roster.size(),
			"name": node_name,
			"post": spawn_position,
			"content_id": tunables_id,
		})
	enemy_spawned.emit(body)
	enemies_changed.emit(enemies_alive)
	return body


## Creates a presentation-only enemy body from the shared scene and content
## tunables. It is never added to the simulation roster, never ticks AI or
## physics, and owns no authority; the online adapter drives its transform and
## health from replicated actor state.
func spawn_presentation_enemy(
	node_name: String,
	spawn_position: Vector3,
	tunables_id: String = GRUNT_TUNABLES_ID
) -> EnemyCharacter:
	if content == null:
		return null
	var tunables: EnemyTunables = content.get_enemy_tunables(tunables_id)
	if tunables == null:
		return null
	var body: EnemyCharacter = ENEMY_SCENE.instantiate()
	body.name = node_name
	body.apply_tunables(tunables)
	body.simulation = self
	add_child(body)
	body.global_position = spawn_position
	body.collision_layer = 0
	body.collision_mask = 0
	body.set_physics_process(false)
	body.set_process(false)
	return body


## Creates a presentation-only remote player body from the shared appearance
## stack. The adapter drives its transform from interpolated snapshots.
func spawn_presentation_player(node_name: String, body_color: String) -> PlayerCharacter:
	if content == null:
		return null
	var tunables: PlayerTunables = content.get_player_tunables(PLAYER_TUNABLES_ID)
	if tunables == null:
		return null
	var body: PlayerCharacter = PLAYER_SCENE.instantiate()
	body.name = node_name
	body.local_control = false
	body.apply_tunables(tunables)
	body.apply_content_loadout(
		content,
		PlayerCharacter.DEFAULT_WEAPON_IDS,
		PlayerCharacter.DEFAULT_ACTIVE_WEAPON_ID
	)
	add_child(body)
	body.targetable = false
	body.set_physics_process(false)
	body.set_process(false)
	if not body_color.is_empty():
		body.set_body_color(Color.from_string(body_color, Color(0.30, 0.45, 0.72)))
	body.camera.current = false
	return body


## A summoner asks through here so the simulation keeps one spawn entry point
## and one naming authority. Returns null when the per-summoner cap is full.
func request_summon(summoner: EnemyCharacter) -> EnemyCharacter:
	if summoner == null or not is_instance_valid(summoner) or not summoner.is_alive():
		return null
	if summoner.living_minion_count() >= summoner.max_summons:
		return null
	_summon_serial += 1
	var node_name := "%sMinion%d" % [summoner.name, _summon_serial]
	var offset := Vector3(SUMMON_SIDE_OFFSET, 0.0, 0.0).rotated(
		Vector3.UP, summoner.visual.rotation.y
	)
	var spawn_position := _snap_to_navmesh(summoner.global_position + offset)
	var summon_id := DAGGER_TUNABLES_ID
	var summoner_tunables: EnemyTunables = content.get_enemy_tunables(
		String(summoner.tunables_id)
	)
	if summoner_tunables != null:
		var authored_id := String(summoner_tunables.summon_enemy_id)
		if not authored_id.is_empty():
			summon_id = authored_id
	var minion := spawn_enemy(node_name, spawn_position, summon_id)
	if minion == null:
		return null
	minion.summon_owner = summoner
	minion.aggro_now()
	return minion


## Summoned minions appear beside the summoner even on uneven ground.
func _snap_to_navmesh(point: Vector3) -> Vector3:
	var map := get_world_3d().navigation_map
	if map.is_valid():
		var snapped := NavigationServer3D.map_get_closest_point(map, point)
		if not snapped.is_finite():
			return point
		return snapped
	return point


func spawn_enemy_group(prefix: String, positions: Array, tunables_id: String) -> void:
	for i in range(positions.size()):
		spawn_enemy("%s%d" % [prefix, i + 1], positions[i], tunables_id)


func spawn_grunt_group(prefix: String, positions: Array) -> void:
	spawn_enemy_group(prefix, positions, GRUNT_TUNABLES_ID)


## Restarts the world in place: actors are replaced, geometry and navmesh stay.
## No client is required, so a headless server can call this directly.
func reset() -> void:
	if content_applier != null:
		content_applier.clear_bindings()
	# Free every actor child, including a corpse still finishing its death
	# tween that already left the active slot arrays.
	for child in get_children():
		if child.is_in_group("player") or child.is_in_group("enemies"):
			_remove_actor(child)
	players.clear()
	enemies.clear()
	player_slots.clear()
	_death_captures.clear()
	enemy_slots.clear()
	enemies_alive = 0
	ended = false
	run_outcome = ""
	simulation_ticks = 0
	_summon_serial = 0
	_content_actor_serial = 0
	_record_initial_roster()
	_capture_posts()
	run_reset.emit()


func get_local_player() -> PlayerCharacter:
	return players[0] if not players.is_empty() else null


func get_living_players() -> Array[PlayerCharacter]:
	var living: Array[PlayerCharacter] = []
	for body in players:
		if is_instance_valid(body) and body.is_alive():
			living.append(body)
	return living


func is_cleared() -> bool:
	return run_outcome == "clear"


func _remove_actor(actor: Node3D) -> void:
	if not is_instance_valid(actor):
		return
	if content_applier != null:
		content_applier.unbind_actor(actor)
	# Remove immediately so a respawn can reuse the canonical node name while
	# the freed actor is still waiting for deferred deletion.
	if actor.get_parent() == self:
		remove_child(actor)
	actor.queue_free()


## Effects copy their damage, timing, and geometry when they spawn. Binding them
## records the stable content ID and lets the applier prove they finish on the
## pack that launched them while the next effect uses the live pack.
func _on_projectile_spawned(projectile: Node) -> void:
	if content_applier == null or projectile == null:
		return
	content_applier.bind_effect(projectile, projectile.content_id)


func _on_storm_spawned(storm: Node) -> void:
	if content_applier == null or storm == null:
		return
	content_applier.bind_effect(storm, storm.content_id)


func _capture_posts() -> void:
	for enemy in enemies:
		if enemy.has_method("set_post"):
			enemy.set_post(enemy.global_position)


func _build_navmesh() -> void:
	var region := NavigationRegion3D.new()
	region.name = "Navigation"

	var nav_mesh := NavigationMesh.new()
	nav_mesh.agent_radius = 0.75
	nav_mesh.agent_height = 2.25
	nav_mesh.agent_max_climb = 0.5
	nav_mesh.agent_max_slope = 45.0
	nav_mesh.cell_size = 0.25
	nav_mesh.cell_height = 0.25
	nav_mesh.geometry_parsed_geometry_type = NavigationMesh.PARSED_GEOMETRY_STATIC_COLLIDERS
	nav_mesh.geometry_source_geometry_mode = NavigationMesh.SOURCE_GEOMETRY_GROUPS_WITH_CHILDREN
	nav_mesh.geometry_source_group_name = NAV_GROUP
	region.navigation_mesh = nav_mesh

	add_child(region)
	region.bake_navigation_mesh(false)


func _on_player_died(player: PlayerCharacter) -> void:
	_death_captures[player.player_slot] = _capture_death(player)
	# A dead body leaves the active slot arrays immediately but stays in the
	# scene for its presentation until reset or the future character menu.
	if content_applier != null:
		content_applier.unbind_actor(player)
	player_slots.erase(player.player_slot)
	players.erase(player)
	player_died.emit(player)
	player_removed.emit(player)
	# Death is temporary in every mode. The presentation layer shows the
	# respawn screen and calls `respawn_player`; the shared run keeps ticking.


func _on_player_hit_landed(kind: String) -> void:
	hit_landed.emit(kind)


func _on_player_hurt() -> void:
	player_hurt.emit()


func _on_enemy_died(enemy: EnemyCharacter) -> void:
	# The enemy frees itself after a short death tween. Drop it from the active
	# slot immediately so world ticks never touch a freed instance.
	if content_applier != null:
		content_applier.unbind_actor(enemy)
	enemies.erase(enemy)
	enemy_slots.erase(String(enemy.name))
	enemy_died.emit(enemy)
	enemies_alive = maxi(enemies_alive - 1, 0)
	enemies_changed.emit(enemies_alive)
	if enemies_alive == 0 and not ended:
		_end_run("clear", "AREA CLEARED", Color(0.96, 0.78, 0.30))


## Marks the run outcome without pausing or reloading the shared simulation.
## The presentation layer owns the overlay and any client-local hitstop.
func _end_run(outcome: String, title: String, color: Color) -> void:
	if ended:
		return
	ended = true
	run_outcome = outcome
	run_ended.emit(outcome, title, color)


func _add_box(
	size: Vector3,
	pos: Vector3,
	material: Material,
	with_mesh: bool,
	nav: bool = true,
	node_name: String = "",
	parent: Node = null
) -> StaticBody3D:
	return Blockout.box(
		self if parent == null else parent,
		size,
		pos,
		material,
		with_mesh,
		nav,
		node_name
	)


func _solid_material(color: Color) -> StandardMaterial3D:
	return Blockout.solid_material(color)


func _checker_material(dark: Color, light: Color, repeat: float) -> StandardMaterial3D:
	return Blockout.checker_material(dark, light, repeat)
