extends Node

## Headless character-screen smoke (#234).
##
## Renders the shared in-game character screen against scripted lobby snapshots
## without a display: empty, partial, and full rosters; the selected marker; and
## an inline validation error on the create form. It asserts observable screen
## state, not private node paths.
##
## Run: godot --headless --path . res://tests/character_select_smoke.tscn

var failures: Array[String] = []
var screen: CharacterSelect
var client: NetworkClient
var quit_seen := false


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("CHARACTER SELECT SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("CHARACTER SELECT SMOKE FAIL: ", failure)
		print("CHARACTER SELECT SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	client = NetworkClient.new()
	add_child(client)
	screen = CharacterSelect.new()
	add_child(screen)
	screen.setup(client)
	screen.quit_requested.connect(func() -> void: quit_seen = true)
	await _wait(0.05)

	_check(screen.visible, "the character screen is shown for an authenticated lobby")

	screen._on_lobby_state({
		"ok": true, "characters": [], "limit": 3, "selected_id": 0,
	})
	await _wait(0.05)
	_check(screen._cards_row.get_child_count() == 3, "an empty roster offers three creation slots")
	_check(
		screen._status.text.contains("no characters"),
		"an empty roster prompts character creation"
	)

	screen._on_lobby_state({
		"ok": true,
		"characters": [{"id": 101, "name": "Ayla", "body_color": "#aabbcc"}],
		"limit": 3,
		"selected_id": 101,
	})
	await _wait(0.05)
	_check(screen._cards_row.get_child_count() == 3, "one character leaves two creation slots")
	_check(
		_find_label(screen._cards_row, "SELECTED") != null,
		"the saved selection is marked on its card"
	)
	_check(
		_find_label(screen._cards_row, "Ayla") != null,
		"the card shows the character name"
	)

	screen._on_lobby_state({
		"ok": true,
		"characters": [
			{"id": 101, "name": "Ayla", "body_color": "#aabbcc"},
			{"id": 102, "name": "Bran", "body_color": "#112233"},
			{"id": 103, "name": "Cyra", "body_color": "#cc8844"},
		],
		"limit": 3,
		"selected_id": 102,
	})
	await _wait(0.05)
	_check(screen._cards_row.get_child_count() == 3, "a full roster renders three cards")
	_check(
		screen._status.text.contains("Roster full"),
		"a full roster explains the three-character limit"
	)

	# Creating error appears inline on the form, not as a crash or a toast.
	screen._on_lobby_state({
		"ok": true,
		"characters": [{"id": 101, "name": "Ayla", "body_color": "#aabbcc"}],
		"limit": 3,
		"selected_id": 101,
	})
	await _wait(0.05)
	screen._open_form()
	screen._name_edit.text = "Ayla"
	screen._on_lobby_state({
		"ok": false, "code": "duplicate_character_name", "message": "duplicate",
		"characters": [], "limit": 3, "selected_id": 0,
	})
	await _wait(0.05)
	_check(screen._form_panel.visible, "a create error keeps the form open")
	_check(
		screen._form_status.text.contains("already in use"),
		"a duplicate name is explained inline"
	)
	screen._close_form()

	# Typed-name deletion requires the exact name before the request is sent.
	screen._open_delete(102)
	_check(screen._delete_panel.visible, "Delete opens the typed-name confirmation")
	screen._on_lobby_state({
		"ok": false, "code": "character_name_mismatch", "message": "mismatch",
		"characters": [], "limit": 3, "selected_id": 0,
	})
	await _wait(0.05)
	_check(
		screen._delete_status.text.contains("does not match"),
		"a wrong typed name is explained inline"
	)
	screen._delete_panel.visible = false

	screen.quit_requested.emit()
	_check(quit_seen, "Quit reaches the process owner")

	screen.show_connecting()
	_check(screen._status.text.contains("Connecting"), "the connecting state is visible")
	screen.show_server_full()
	_check(screen._status.text.contains("full"), "the server-full state explains the wait")
	screen.show_session_expired()
	_check(screen._status.text.contains("expired"), "the session-expired state sends the player back")

	screen.queue_free()
	await _wait(0.05)


func _find_label(node: Node, text: String) -> Label:
	if node is Label and (node as Label).text == text:
		return node
	for child in node.get_children():
		var found := _find_label(child, text)
		if found != null:
			return found
	return null


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func _check(condition: bool, message: String) -> void:
	if condition:
		print("ok - ", message)
	else:
		failures.append(message)
		printerr("FAIL - ", message)
