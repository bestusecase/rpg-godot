class_name DeathPresentation
extends RefCounted

## The one death-screen transition shared by local and online play (#233).
## It shows the red overlay with the live waypoint map and restores the HUD and
## cursor on respawn. Each mode only decides when a death or respawn happened
## and how the server or simulation places the body; the screen, map, pins, and
## cursor handling live here and in the Hud.

var hud: Hud


func _init(target_hud: Hud) -> void:
	hud = target_hud


## `waypoints` use the replicated shape: `{id, name, position: [x, y, z]}`. The
## map centres on the first pin, or on `fallback_focus` when there is none.
func show(waypoints: Array, fallback_focus := Vector3.ZERO) -> void:
	var focus := fallback_focus
	if not waypoints.is_empty():
		var raw: Variant = (waypoints[0] as Dictionary).get("position", [])
		if raw is Array and (raw as Array).size() == 3:
			var values: Array = raw
			focus = Vector3(float(values[0]), float(values[1]), float(values[2]))
	if hud != null:
		hud.show_death(waypoints, focus, 70.0)
	if DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE


func hide() -> void:
	if hud != null:
		hud.hide_death()
	if DisplayServer.get_name() != "headless":
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
