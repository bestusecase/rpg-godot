class_name RespawnWaypoint
extends Node3D

## Shared in-world respawn marker: a hovering blue halo above a glowing blue
## ground circle. Local play and the online client instance the same scene at
## the same content-resolved post, so the marker can never drift from the
## position the server respawns a body at.

const HALO_COLOR := Color(0.30, 0.72, 1.0)

@export var bob_height := 0.25
@export var bob_speed := 1.6
@export var pulse_speed := 2.4

var _halo: MeshInstance3D
var _ground: MeshInstance3D
var _light: OmniLight3D
var _time := 0.0


func _ready() -> void:
	var halo_material := StandardMaterial3D.new()
	halo_material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	halo_material.albedo_color = HALO_COLOR
	halo_material.emission_enabled = true
	halo_material.emission = HALO_COLOR
	halo_material.emission_energy_multiplier = 2.4
	halo_material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	halo_material.albedo_color.a = 0.85

	var torus := TorusMesh.new()
	torus.inner_radius = 0.62
	torus.outer_radius = 0.82
	_halo = MeshInstance3D.new()
	_halo.name = "Halo"
	_halo.mesh = torus
	_halo.material_override = halo_material
	_halo.position = Vector3(0.0, 2.0, 0.0)
	add_child(_halo)

	var disc_material := StandardMaterial3D.new()
	disc_material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	disc_material.albedo_color = Color(0.20, 0.58, 0.95, 0.55)
	disc_material.emission_enabled = true
	disc_material.emission = HALO_COLOR
	disc_material.emission_energy_multiplier = 1.6
	disc_material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	disc_material.cull_mode = BaseMaterial3D.CULL_DISABLED

	var disc := CylinderMesh.new()
	disc.top_radius = 1.15
	disc.bottom_radius = 1.15
	disc.height = 0.02
	disc.radial_segments = 40
	_ground = MeshInstance3D.new()
	_ground.name = "GroundCircle"
	_ground.mesh = disc
	_ground.material_override = disc_material
	_ground.position = Vector3(0.0, 0.04, 0.0)
	add_child(_ground)

	_light = OmniLight3D.new()
	_light.name = "Glow"
	_light.light_color = HALO_COLOR
	_light.light_energy = 1.1
	_light.omni_range = 4.5
	_light.position = Vector3(0.0, 1.0, 0.0)
	add_child(_light)


func _process(delta: float) -> void:
	_time += delta
	if _halo != null:
		_halo.position.y = 2.0 + sin(_time * bob_speed) * bob_height
		_halo.rotation.y = _time * 0.65
	var pulse := 1.0 + sin(_time * pulse_speed) * 0.06
	if _ground != null:
		_ground.scale = Vector3(pulse, 1.0, pulse)
	if _light != null:
		_light.light_energy = 0.9 + sin(_time * pulse_speed) * 0.25
