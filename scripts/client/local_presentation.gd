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
	simulation.run_ended.connect(_on_run_ended)
	simulation.run_reset.connect(_on_run_reset)
	simulation.hit_landed.connect(_on_hit_landed)
	simulation.player_hurt.connect(_on_player_hurt)
	if not simulation.players.is_empty():
		_on_player_spawned(simulation.players[0])


func _on_player_spawned(new_player: PlayerCharacter) -> void:
	player = new_player
	if hud == null:
		return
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
	if hud != null:
		hud.show_end(title, color)
	if DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE


func _on_run_reset() -> void:
	if hud != null:
		hud.hide_end()
	if DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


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


func _unhandled_input(event: InputEvent) -> void:
	if simulation == null or not simulation.ended:
		return
	if event is InputEventKey and event.is_echo():
		return
	if event.is_action_pressed("reload"):
		get_viewport().set_input_as_handled()
		Engine.time_scale = 1.0
		_hitstop_id += 1
		if DisplayServer.get_name() != "headless":
			Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
		simulation.reset()
