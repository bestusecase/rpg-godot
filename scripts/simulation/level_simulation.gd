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
signal hit_landed(kind: String)
signal player_hurt
signal run_ended(outcome: String, title: String, color: Color)
signal run_reset

const NAV_GROUP := "nav_geometry"
const PLAYER_SCENE := preload("res://scenes/player.tscn")
const ENEMY_SCENE := preload("res://scenes/enemy.tscn")
const Blockout = preload("res://scripts/blockout_kit.gd")
const ContentRegistryScript = preload("res://scripts/content/content_registry.gd")

const CONTENT_MANIFEST := "res://content/manifest.json"
const PLAYER_TUNABLES_ID := "player_default"
const GRUNT_TUNABLES_ID := "grunt"
const BRUTE_TUNABLES_ID := "brute"
const DAGGER_TUNABLES_ID := "dagger"
const ARCHER_TUNABLES_ID := "archer"
const SUMMONER_TUNABLES_ID := "summoner"
const SUMMON_SIDE_OFFSET := 1.2

## A headless server starts without a local body. Local scenes keep this true.
@export var spawn_local_player := true

## Manifest this simulation validates at startup. Production uses the
## checked-in pack; tests can point it at a generated pack.
@export var content_manifest_path := CONTENT_MANIFEST

## The validated pack this simulation resolves its stable IDs through. Null
## before _ready or when the checked-in pack fails validation.
var content: ContentRegistry = null
var content_error := ""

var players: Array[PlayerCharacter] = []
var enemies: Array[EnemyCharacter] = []
var player_slots: Dictionary = {}
var enemy_slots: Dictionary = {}
var enemies_alive := 0
var ended := false
var run_outcome := ""
var simulation_ticks := 0

## Summoned minions are named monotonically within a run so a freed slot can
## never reuse a name. A reset starts a fresh run and counter.
var _summon_serial := 0


func _ready() -> void:
	if not _load_content():
		push_error(
			"LevelSimulation: content pack rejected; actors were not spawned:\n%s"
			% content_error
		)
		return
	_build_environment()
	_build_level_geometry()
	_layout_spawns()
	_capture_posts()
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
	if registry.get_enemy_tunables(GRUNT_TUNABLES_ID) == null:
		missing.append(GRUNT_TUNABLES_ID)
	if registry.get_enemy_tunables(BRUTE_TUNABLES_ID) == null:
		missing.append(BRUTE_TUNABLES_ID)
	if registry.get_enemy_tunables(DAGGER_TUNABLES_ID) == null:
		missing.append(DAGGER_TUNABLES_ID)
	if registry.get_enemy_tunables(ARCHER_TUNABLES_ID) == null:
		missing.append(ARCHER_TUNABLES_ID)
	if registry.get_enemy_tunables(SUMMONER_TUNABLES_ID) == null:
		missing.append(SUMMONER_TUNABLES_ID)
	if not missing.is_empty():
		content_error = "missing required tunables: %s" % ", ".join(PackedStringArray(missing))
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
	return true


func _physics_process(delta: float) -> void:
	simulation_ticks += 1
	_simulate(delta)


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


## Safe spawn position for a network player slot. Levels override this with
## their own spawn layout; the fallback keeps a bare simulation spawnable.
func get_player_spawn_position(slot_id: int) -> Vector3:
	return Vector3(float(slot_id) * 1.5, 2.0, 0.0)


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
	player_spawned.emit(body)
	return body


func despawn_player_slot(slot_id: int) -> void:
	if not player_slots.has(slot_id):
		return
	var body: PlayerCharacter = player_slots[slot_id]
	player_slots.erase(slot_id)
	players.erase(body)
	_remove_actor(body)
	player_removed.emit(body)


## Creates one enemy slot from the shared enemy scene. Every archetype resolves
## its combat stats, awareness timings, behaviour, and body from a stable content
## ID instead of a hard-coded profile. Placed and summoned enemies share this
## path, so spawn signals, death tracking, replication, and clear counting stay
## uniform.
func spawn_enemy(
	node_name: String, spawn_position: Vector3, tunables_id: String = GRUNT_TUNABLES_ID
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
	add_child(body)
	body.global_position = spawn_position
	enemy_slots[node_name] = body
	enemies.append(body)
	enemies_alive += 1
	body.died.connect(_on_enemy_died.bind(body))
	if body.behavior == EnemyTunables.Behavior.SUMMONER:
		body.summon_requested.connect(_on_summon_requested)
	enemy_spawned.emit(body)
	enemies_changed.emit(enemies_alive)
	return body


func spawn_grunt_group(prefix: String, positions: Array) -> void:
	for i in range(positions.size()):
		spawn_enemy("%s%d" % [prefix, i + 1], positions[i])


## Restarts the world in place: actors are replaced, geometry and navmesh stay.
## No client is required, so a headless server can call this directly.
func reset() -> void:
	# Free every actor child, including a corpse still finishing its death
	# tween that already left the active slot arrays.
	for child in get_children():
		if child.is_in_group("player") or child.is_in_group("enemies"):
			_remove_actor(child)
	players.clear()
	enemies.clear()
	player_slots.clear()
	enemy_slots.clear()
	enemies_alive = 0
	ended = false
	run_outcome = ""
	simulation_ticks = 0
	_summon_serial = 0
	_layout_spawns()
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
	# Remove immediately so a respawn can reuse the canonical node name while
	# the freed actor is still waiting for deferred deletion.
	if actor.get_parent() == self:
		remove_child(actor)
	actor.queue_free()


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
	# A dead body leaves the active slot arrays immediately but stays in the
	# scene for its presentation until reset or the future character menu.
	player_slots.erase(player.player_slot)
	players.erase(player)
	player_died.emit(player)
	player_removed.emit(player)
	# The run ends when the last local body dies. Future co-op slots keep the
	# world running while another player is still alive.
	if get_living_players().is_empty():
		_end_run("death", "YOU DIED", Color(0.92, 0.20, 0.20))


func _on_player_hit_landed(kind: String) -> void:
	hit_landed.emit(kind)


func _on_player_hurt() -> void:
	player_hurt.emit()


## A summoner asks the world for a minion. The simulation owns the unique name
## and snaps the spawn to the baked navmesh; the summoner owns its own cap and
## has already checked it before emitting.
func _on_summon_requested(summoner: EnemyCharacter) -> void:
	if ended or not is_instance_valid(summoner) or not summoner.is_alive():
		return
	if not summoner.can_summon_more():
		return
	var living_players := get_living_players()
	if living_players.is_empty():
		return
	var target_player: PlayerCharacter = living_players[0]

	var to_target := target_player.global_position - summoner.global_position
	to_target.y = 0.0
	var side := Vector3(-to_target.z, 0.0, to_target.x)
	if side.length_squared() < 0.0001:
		side = Vector3.RIGHT
	side = side.normalized()
	var spawn_position := summoner.global_position + side * SUMMON_SIDE_OFFSET

	var map := get_world_3d().navigation_map
	if NavigationServer3D.map_get_iteration_id(map) > 0:
		spawn_position = NavigationServer3D.map_get_closest_point(map, spawn_position)
	spawn_position.y += 0.05

	var minion_name := ""
	while minion_name.is_empty() or enemy_slots.has(minion_name):
		_summon_serial += 1
		minion_name = "SummonedDagger%d" % _summon_serial

	var minion := spawn_enemy(minion_name, spawn_position, DAGGER_TUNABLES_ID)
	if minion == null:
		return
	minion.force_aggro_on(target_player)
	summoner.register_summoned_minion(minion)


func _on_enemy_died(enemy: EnemyCharacter) -> void:
	# The enemy frees itself after a short death tween. Drop it from the active
	# slot immediately so world ticks never touch a freed instance.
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
