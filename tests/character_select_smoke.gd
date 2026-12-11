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

	screen.apply_lobby_state({
		"ok": true, "characters": [], "limit": 3, "selected_id": 0,
	})
	await _wait(0.05)
	var empty := screen.snapshot()
	_check(empty.card_count == 3, "an empty roster offers three creation slots")
	_check(
		String(empty.status).contains("no characters"),
		"an empty roster prompts character creation"
	)

	screen.apply_lobby_state({
		"ok": true,
		"characters": [{"id": 101, "name": "Ayla", "body_color": "#aabbcc"}],
		"limit": 3,
		"selected_id": 101,
	})
	await _wait(0.05)
	var partial := screen.snapshot()
	_check(partial.card_count == 3, "one character leaves two creation slots")
	_check(
		"SELECTED" in partial.card_labels,
		"the saved selection is marked on its card"
	)
	_check(
		"Ayla" in partial.card_labels,
		"the card shows the character name"
	)

	screen.apply_lobby_state({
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
	var full := screen.snapshot()
	_check(full.card_count == 3, "a full roster renders three cards")
	_check(
		String(full.status).contains("Roster full"),
		"a full roster explains the three-character limit"
	)

	# Creating error appears inline on the form, not as a crash or a toast.
	screen.apply_lobby_state({
		"ok": true,
		"characters": [{"id": 101, "name": "Ayla", "body_color": "#aabbcc"}],
		"limit": 3,
		"selected_id": 101,
	})
	await _wait(0.05)
	screen.open_create_form()
	screen.set_create_name("Ayla")
	screen.apply_lobby_state({
		"ok": false, "code": "duplicate_character_name", "message": "duplicate",
		"characters": [], "limit": 3, "selected_id": 0,
	})
	await _wait(0.05)
	var create_error := screen.snapshot()
	_check(bool(create_error.create_form_visible), "a create error keeps the form open")
	_check(
		String(create_error.create_form_status).contains("already in use"),
		"a duplicate name is explained inline"
	)
	screen.close_create_form()

	# Typed-name deletion requires the exact name before the request is sent.
	screen.open_delete(102)
	var delete_open := screen.snapshot()
	_check(bool(delete_open.delete_form_visible), "Delete opens the typed-name confirmation")
	screen.apply_lobby_state({
		"ok": false, "code": "character_name_mismatch", "message": "mismatch",
		"characters": [], "limit": 3, "selected_id": 0,
	})
	await _wait(0.05)
	var delete_error := screen.snapshot()
	_check(
		String(delete_error.delete_form_status).contains("does not match"),
		"a wrong typed name is explained inline"
	)
	screen.close_delete_form()

	screen.quit_requested.emit()
	_check(quit_seen, "Quit reaches the process owner")

	screen.show_connecting()
	_check(String(screen.snapshot().status).contains("Connecting"), "the connecting state is visible")
	screen.show_server_full()
	_check(String(screen.snapshot().status).contains("full"), "the server-full state explains the wait")
	screen.show_session_expired()
	_check(String(screen.snapshot().status).contains("expired"), "the session-expired state sends the player back")

	screen.queue_free()
	await _wait(0.05)


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func _check(condition: bool, message: String) -> void:
	if condition:
		print("ok - ", message)
	else:
		failures.append(message)
		printerr("FAIL - ", message)
