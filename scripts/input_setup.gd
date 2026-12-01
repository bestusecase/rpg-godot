extends Node

## Registers the prototype's input actions before the main scene loads.
## Keeping this in code avoids hand-editing the verbose InputMap section of
## project.godot.


func _enter_tree() -> void:
	_key("move_forward", KEY_W)
	_key("move_back", KEY_S)
	_key("move_left", KEY_A)
	_key("move_right", KEY_D)
	_key("jump", KEY_SPACE)
	_key("dodge", KEY_SHIFT)
	_key("skill_1", KEY_1)
	_key("skill_2", KEY_2)
	_key("skill_3", KEY_3)
	_key("skill_4", KEY_4)
	_key("skill_5", KEY_5)
	_key("swap_weapon", KEY_QUOTELEFT)
	_key("reload", KEY_R)
	_mouse("attack", MOUSE_BUTTON_LEFT)
	_mouse("zoom", MOUSE_BUTTON_RIGHT)


func _key(action: StringName, keycode: int) -> void:
	if not InputMap.has_action(action):
		InputMap.add_action(action, 0.2)
	var event := InputEventKey.new()
	event.physical_keycode = keycode
	InputMap.action_add_event(action, event)


func _mouse(action: StringName, button: int) -> void:
	if not InputMap.has_action(action):
		InputMap.add_action(action, 0.2)
	var event := InputEventMouseButton.new()
	event.button_index = button
	InputMap.action_add_event(action, event)
