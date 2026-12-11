class_name LocalPresentation
extends Node

## Client-side presentation adapter for one LevelSimulation.
##
## Owns everything that must not run on a dedicated server: the HUD, end
## overlays, mouse capture, hitstop, and the reload key. The simulation keeps
## ticking while an overlay is visible, and reset replaces actors in place
## instead of reloading the scene.

@export var hud_path: NodePath = ^"../HUD"

var simulation: LevelSimulation
var hud: Hud
var player: PlayerCharacter

var _hitstop_id := 0


func _ready() -> void:
	simulation = get_parent() as LevelSimulation
	hud = get_node_or_null(hud_path) as Hud
	if simulation == null:
		push_error("LocalPresentation must be a child of a LevelSimulation")
		return
	simulation.player_spawned.connect(_on_player_spawned)
	simulation.player_removed.connect(_on_player_removed)
	simulation.run_ended.connect(_on_run_ended)
	simulation.run_reset.connect(_on_run_reset)
	simulation.hit_landed.connect(_on_hit_landed)
	simulation.player_hurt.connect(_on_player_hurt)
	if hud != null and not hud.respawn_requested.is_connected(_on_respawn_requested):
		hud.respawn_requested.connect(_on_respawn_requested)
	if not simulation.players.is_empty():
		_on_player_spawned(simulation.players[0])


func _on_player_spawned(new_player: PlayerCharacter) -> void:
	if player != null and player != new_player and is_instance_valid(player):
		if player.died.is_connected(_on_local_player_died):
			player.died.disconnect(_on_local_player_died)
	player = new_player
	if player != null and not player.died.is_connected(_on_local_player_died):
		player.died.connect(_on_local_player_died)
	if hud == null:
		return
	hud.hide_death()
	player.health_changed.connect(hud.set_health)
	player.skill_state_changed.connect(hud.set_skill_state)
	player.dodge_state_changed.connect(hud.set_dodge_state)
	player.skill_set_changed.connect(_on_skill_set_changed)
	player.storm_target_changed.connect(hud.set_storm_prompt_visible)
	_seed_hud()
	# Bind the HUD by the player's stable runtime key so a live content update
	# rebinds hotbar definitions without a scene reload.
	if simulation.has_method("bind_hud"):
		simulation.bind_hud(hud, player)


func _seed_hud() -> void:
	if hud == null or player == null:
		return
	hud.set_local_identity(player.display_name if not player.display_name.is_empty() else "Local")
	# Local play has no replicated teammates; the roster stays empty.
	hud.set_presence([])
	hud.set_health(player.health, player.max_health)
	hud.setup_skills(player.skill_set)
	hud.set_skill_state(player.get_skill_ratios(), player.get_skill_remaining())
	hud.set_dodge_state(
		player.get_dodge_charges(),
		player.dodge_max_charges,
		player.get_dodge_recharge_ratio()
	)


func _on_skill_set_changed(new_set: WeaponSkillSet) -> void:
	if hud == null or player == null:
		return
	# Stable skill IDs carry each slot's cooldown progress across the rebind.
	hud.rebind_skills(
		new_set, player.get_skill_ratios(), player.get_skill_remaining()
	)


func _on_run_ended(_outcome: String, title: String, color: Color) -> void:
	# A lethal hit can arrive during hitstop. Cancel it here so the world keeps
	# running at normal speed while the end overlay is visible.
	_hitstop_id += 1
	Engine.time_scale = 1.0
	_close_equipment(false)
	if hud != null:
		hud.show_end(title, color)
	if DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE


func _on_run_reset() -> void:
	_close_equipment(false)
	if hud != null:
		hud.hide_end()
		hud.hide_death()
	if DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


func _on_local_player_died() -> void:
	_close_equipment(false)
	_show_cursor()
	if hud != null and player != null and is_instance_valid(player):
		var focus := player.global_position
		if simulation != null and simulation.town_rules != null:
			var waypoint_position := simulation.get_respawn_waypoint_position(
				simulation.get_default_respawn_waypoint_id()
			)
			if waypoint_position.is_finite():
				focus = waypoint_position
		hud.show_death(simulation.get_respawn_waypoints(), focus, 70.0)


## The player chose a waypoint on the death map. The simulation validates the
## content ID, frees the corpse, and spawns a fresh body at full health.
func _on_respawn_requested(waypoint_id: String) -> void:
	if simulation == null or player == null:
		return
	var respawned := simulation.respawn_player(player, waypoint_id)
	if respawned == null:
		return
	player = respawned
	if hud != null:
		hud.hide_death()
	if DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


func _on_player_removed(removed: PlayerCharacter) -> void:
	# A lost local body (despawn, handoff, or death) must never leave a modal
	# equipment screen behind.
	if removed == player:
		_close_equipment(false)
		_show_cursor()


func _show_cursor() -> void:
	if DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE


## Opens the local equipment screen. The world keeps running and the player
## stays damageable; only camera look and combat input are suppressed.
func open_equipment() -> bool:
	if hud == null or player == null or not is_instance_valid(player):
		return false
	if simulation == null or simulation.ended or not player.is_alive():
		return false
	if hud.is_equipment_open():
		return true
	player.modal_input = true
	hud.open_equipment(player)
	if DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	return true


func close_equipment() -> void:
	_close_equipment(true)


func is_equipment_open() -> bool:
	return hud != null and hud.is_equipment_open()


func _close_equipment(restore_cursor: bool) -> void:
	if hud != null:
		hud.close_equipment()
	if player != null and is_instance_valid(player):
		player.modal_input = false
	if restore_cursor and DisplayServer.get_name() != "headless":
		if simulation != null and simulation.ended:
			Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		else:
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


func _unhandled_input(event: InputEvent) -> void:
	if simulation == null:
		return
	if event is InputEventKey and event.is_echo():
		return

	if is_equipment_open():
		if event.is_action_pressed("equipment") or _is_escape(event):
			get_viewport().set_input_as_handled()
			close_equipment()
		return

	if not simulation.ended and event.is_action_pressed("equipment"):
		get_viewport().set_input_as_handled()
		open_equipment()
		return

	if not simulation.ended:
		return
	if event.is_action_pressed("reload"):
		get_viewport().set_input_as_handled()
		Engine.time_scale = 1.0
		_hitstop_id += 1
		if DisplayServer.get_name() != "headless":
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
		simulation.reset()


func _is_escape(event: InputEvent) -> bool:
	if event.is_action_pressed("ui_cancel"):
		return true
	if event is InputEventKey:
		return event.physical_keycode == KEY_ESCAPE or event.keycode == KEY_ESCAPE
	return false


const HITSTOP_DURATIONS := {
	"light": 0.035,
	"finisher": 0.09,
	"dash": 0.06,
	"spin": 0.06,
	"overhead": 0.07,
	"slam": 0.09,
	"charged": 0.11,
	"arrow": 0.035,
	"burst": 0.03,
	"knockback": 0.06,
}


func _on_hit_landed(kind: String) -> void:
	if simulation == null or simulation.ended:
		return
	if HITSTOP_DURATIONS.has(kind):
		_hitstop(HITSTOP_DURATIONS[kind])


func _on_player_hurt() -> void:
	_hitstop(0.05)


func _hitstop(duration: float) -> void:
	if simulation == null or simulation.ended:
		return
	_hitstop_id += 1
	var id := _hitstop_id
	Engine.time_scale = 0.05
	await get_tree().create_timer(duration, true, false, true).timeout
	if id == _hitstop_id and not simulation.ended:
		Engine.time_scale = 1.0
