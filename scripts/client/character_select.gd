class_name CharacterSelect
extends CanvasLayer

## In-game character screen backed by the server-brokered lobby (#234).
##
## The screen renders up to three character cards with a live 3D preview from
## the shared player appearance scene, a create form with a body-colour palette
## and live preview, inline server errors, and a typed-name delete confirmation.
## It never talks to the portal and never sees the lobby token.
##
## An expired or revoked lobby (or session) is terminal: the screen shows the
## reason, drops every card and dialog so only Quit remains, and requests the
## process exit by itself after `exit_delay_seconds` (or at once on Quit) so the
## launcher can clear the session and show login.

const PlayerAppearanceScene = preload("res://scenes/player_appearance.tscn")

const PALETTE: Array[String] = [
	"#aabbcc", "#112233", "#cc8844", "#64b15f", "#c45a7a", "#7b6cc4",
]

signal quit_requested
## Emitted once when an expired or revoked lobby ends the screen.
signal closed(code: String)

## Seconds a closed lobby stays on screen before the exit is requested.
const EXIT_DELAY_SECONDS := PreEntryScreens.EXIT_DELAY_SECONDS

var exit_delay_seconds := EXIT_DELAY_SECONDS
## Stable reason the lobby closed with, or empty while the screen is live.
var closed_code := ""

var client: NetworkClient
var _root: Control
var _cards_row: HBoxContainer
var _status: Label
var _form_panel: Control
var _name_edit: LineEdit
var _form_status: Label
var _preview: PlayerAppearance
var _preview_viewport: SubViewport
var _selected_color := PALETTE[0]
var _delete_panel: Control
var _delete_name: LineEdit
var _delete_target := -1
var _delete_status: Label
var _quit_button: Button
var _exit_remaining := -1.0
var _closed_reason := ""
var _roster: Array = []
var _limit := 3
var _selected_id := 0


func setup(network_client: NetworkClient, local_appearance: PlayerAppearance = null) -> void:
	client = network_client
	if local_appearance != null:
		_selected_color = "#" + local_appearance.get_body_color().to_html(false)
	if client != null and not client.lobby_state_received.is_connected(_on_lobby_state):
		client.lobby_state_received.connect(_on_lobby_state)
	if client != null and not client.world_state_applied.is_connected(_on_world_state):
		client.world_state_applied.connect(_on_world_state)
	if client != null and not client.rejected.is_connected(_on_rejected):
		client.rejected.connect(_on_rejected)


func _ready() -> void:
	layer = 10
	process_mode = Node.PROCESS_MODE_ALWAYS
	_build()


func _build() -> void:
	_root = Control.new()
	_root.name = "CharacterSelect"
	_root.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	add_child(_root)

	var bg := ColorRect.new()
	bg.color = Color(0.012, 0.022, 0.038, 0.97)
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_root.add_child(bg)

	var margins := MarginContainer.new()
	margins.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	margins.add_theme_constant_override("margin_left", 56)
	margins.add_theme_constant_override("margin_right", 56)
	margins.add_theme_constant_override("margin_top", 34)
	margins.add_theme_constant_override("margin_bottom", 28)
	_root.add_child(margins)

	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 16)
	margins.add_child(column)

	var header := HBoxContainer.new()
	column.add_child(header)
	var title := Label.new()
	title.text = "CHOOSE YOUR CHARACTER"
	title.add_theme_font_size_override("font_size", 40)
	title.add_theme_color_override("font_color", Color(0.95, 0.97, 1.0))
	header.add_child(title)
	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	header.add_child(spacer)
	_quit_button = Button.new()
	_quit_button.text = "QUIT"
	_quit_button.custom_minimum_size = Vector2(120.0, 42.0)
	_quit_button.pressed.connect(_on_quit_pressed)
	header.add_child(_quit_button)

	_status = Label.new()
	_status.text = "Connecting to the town…"
	_status.add_theme_font_size_override("font_size", 18)
	_status.add_theme_color_override("font_color", Color(0.72, 0.82, 0.92))
	column.add_child(_status)

	_cards_row = HBoxContainer.new()
	_cards_row.add_theme_constant_override("separation", 22)
	_cards_row.size_flags_vertical = Control.SIZE_EXPAND_FILL
	column.add_child(_cards_row)

	var hint := Label.new()
	hint.text = "Click a card to enter the town. Creating a character selects it."
	hint.add_theme_font_size_override("font_size", 15)
	hint.add_theme_color_override("font_color", Color(0.62, 0.72, 0.82))
	column.add_child(hint)

	_build_form()
	_build_delete_panel()


func _build_form() -> void:
	_form_panel = Control.new()
	_form_panel.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_form_panel.visible = false
	_root.add_child(_form_panel)
	var dim := ColorRect.new()
	dim.color = Color(0.0, 0.0, 0.0, 0.75)
	dim.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_form_panel.add_child(dim)
	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_form_panel.add_child(center)
	var panel := PanelContainer.new()
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.045, 0.065, 0.09, 0.98)
	style.border_color = Color(0.24, 0.36, 0.48)
	style.set_border_width_all(1)
	style.set_corner_radius_all(6)
	panel.add_theme_stylebox_override("panel", style)
	center.add_child(panel)
	var margin := MarginContainer.new()
	margin.add_theme_constant_override("margin_left", 28)
	margin.add_theme_constant_override("margin_right", 28)
	margin.add_theme_constant_override("margin_top", 22)
	margin.add_theme_constant_override("margin_bottom", 22)
	panel.add_child(margin)
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 12)
	margin.add_child(column)

	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 24)
	column.add_child(row)
	var preview_frame := PanelContainer.new()
	preview_frame.custom_minimum_size = Vector2(220.0, 300.0)
	row.add_child(preview_frame)
	_preview_viewport = SubViewport.new()
	_preview_viewport.size = Vector2i(220, 300)
	_preview_viewport.transparent_bg = true
	_preview_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	preview_frame.add_child(_preview_viewport)
	var camera := Camera3D.new()
	camera.position = Vector3(0.0, 1.15, 3.1)
	camera.look_at_from_position(camera.position, Vector3(0.0, 1.0, 0.0))
	camera.current = true
	_preview_viewport.add_child(camera)
	_preview = PlayerAppearanceScene.instantiate()
	_preview_viewport.add_child(_preview)
	_preview.set_body_color(Color.from_string(_selected_color, Color(0.30, 0.45, 0.72)))
	var texture := TextureRect.new()
	texture.texture = _preview_viewport.get_texture()
	texture.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	texture.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	texture.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	preview_frame.add_child(texture)

	var fields := VBoxContainer.new()
	fields.add_theme_constant_override("separation", 10)
	fields.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(fields)
	var form_title := Label.new()
	form_title.text = "CREATE CHARACTER"
	form_title.add_theme_font_size_override("font_size", 26)
	fields.add_child(form_title)
	var name_label := Label.new()
	name_label.text = "Name"
	fields.add_child(name_label)
	_name_edit = LineEdit.new()
	_name_edit.placeholder_text = "%d-%d characters" % [
		CharacterStore.NAME_MIN_LENGTH, CharacterStore.NAME_MAX_LENGTH
	]
	_name_edit.custom_minimum_size = Vector2(300.0, 38.0)
	fields.add_child(_name_edit)
	var colour_label := Label.new()
	colour_label.text = "Body colour"
	fields.add_child(colour_label)
	var palette := HBoxContainer.new()
	palette.add_theme_constant_override("separation", 8)
	fields.add_child(palette)
	for colour in PALETTE:
		var swatch := Button.new()
		swatch.custom_minimum_size = Vector2(40.0, 40.0)
		var swatch_style := StyleBoxFlat.new()
		swatch_style.bg_color = Color.from_string(colour, Color.WHITE)
		swatch.add_theme_stylebox_override("normal", swatch_style)
		swatch.pressed.connect(_on_palette_selected.bind(colour))
		palette.add_child(swatch)
	_form_status = Label.new()
	_form_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_form_status.custom_minimum_size = Vector2(320.0, 0.0)
	_form_status.add_theme_color_override("font_color", Color(0.98, 0.48, 0.42))
	fields.add_child(_form_status)
	var buttons := HBoxContainer.new()
	buttons.add_theme_constant_override("separation", 12)
	buttons.alignment = BoxContainer.ALIGNMENT_END
	fields.add_child(buttons)
	var cancel := Button.new()
	cancel.text = "CANCEL"
	cancel.custom_minimum_size = Vector2(120.0, 42.0)
	cancel.pressed.connect(_close_form)
	buttons.add_child(cancel)
	var create := Button.new()
	create.text = "CREATE"
	create.custom_minimum_size = Vector2(140.0, 42.0)
	create.pressed.connect(_submit_create)
	buttons.add_child(create)


func _build_delete_panel() -> void:
	_delete_panel = Control.new()
	_delete_panel.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_delete_panel.visible = false
	_root.add_child(_delete_panel)
	var dim := ColorRect.new()
	dim.color = Color(0.0, 0.0, 0.0, 0.78)
	dim.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_delete_panel.add_child(dim)
	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_delete_panel.add_child(center)
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 12)
	center.add_child(column)
	var title := Label.new()
	title.text = "TYPE THE CHARACTER NAME TO DELETE"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_font_size_override("font_size", 24)
	column.add_child(title)
	_delete_name = LineEdit.new()
	_delete_name.custom_minimum_size = Vector2(360.0, 40.0)
	_delete_name.alignment = HORIZONTAL_ALIGNMENT_CENTER
	column.add_child(_delete_name)
	_delete_status = Label.new()
	_delete_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_delete_status.custom_minimum_size = Vector2(360.0, 0.0)
	_delete_status.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_delete_status.add_theme_color_override("font_color", Color(0.98, 0.48, 0.42))
	column.add_child(_delete_status)
	var buttons := HBoxContainer.new()
	buttons.alignment = BoxContainer.ALIGNMENT_CENTER
	buttons.add_theme_constant_override("separation", 14)
	column.add_child(buttons)
	var cancel := Button.new()
	cancel.text = "CANCEL"
	cancel.custom_minimum_size = Vector2(130.0, 42.0)
	cancel.pressed.connect(func() -> void: _delete_panel.visible = false)
	buttons.add_child(cancel)
	var confirm := Button.new()
	confirm.text = "DELETE"
	confirm.custom_minimum_size = Vector2(130.0, 42.0)
	confirm.pressed.connect(_submit_delete)
	buttons.add_child(confirm)


func _process(delta: float) -> void:
	if _exit_remaining < 0.0:
		return
	_exit_remaining -= delta
	if _exit_remaining <= 0.0:
		_exit_remaining = -1.0
		quit_requested.emit()
		return
	_status.text = "%s\nClosing in %d…" % [_closed_reason, ceili(_exit_remaining)]


func is_closed() -> bool:
	return not closed_code.is_empty()


## Ends the screen on a stale lobby or session: shows `reason`, removes every
## way to act on the lobby except Quit, and schedules the automatic exit.
func close_with_reason(code: String, reason: String) -> void:
	if is_closed():
		return
	closed_code = code
	_closed_reason = reason
	_status.text = reason
	_roster = []
	for child in _cards_row.get_children():
		_cards_row.remove_child(child)
		child.queue_free()
	_form_panel.visible = false
	_delete_panel.visible = false
	_exit_remaining = exit_delay_seconds
	closed.emit(code)


func _on_quit_pressed() -> void:
	_exit_remaining = -1.0
	quit_requested.emit()


func _on_rejected(code: String, _message: String) -> void:
	if CharacterStore.is_lobby_refusal(code) and not _is_entered():
		close_with_reason(code, _error_text(code, ""))


func _on_lobby_state(state: Dictionary) -> void:
	if _is_entered() or is_closed():
		return
	if not bool(state.get("ok", true)):
		var code := String(state.get("code", ""))
		if CharacterStore.is_lobby_refusal(code):
			close_with_reason(code, _error_text(code, ""))
			return
		var message := _error_text(code, String(state.get("message", "")))
		if _form_panel.visible:
			_form_status.text = message
		elif _delete_panel.visible:
			_delete_status.text = message
		else:
			_status.text = message
		return
	_roster = state.get("characters", [])
	_limit = maxi(int(state.get("limit", 3)), 0)
	_selected_id = int(state.get("selected_id", 0))
	_status.text = (
		"Select a character to enter the town."
		if not _roster.is_empty()
		else "You have no characters yet. Create one to enter the town."
	)
	_refresh_cards()


func _refresh_cards() -> void:
	for child in _cards_row.get_children():
		child.queue_free()
	for character in _roster:
		_cards_row.add_child(_build_card(character))
	var empty := _limit - _roster.size()
	for _index in range(maxi(empty, 0)):
		_cards_row.add_child(_build_empty_card())
	if empty <= 0:
		_status.text = "Roster full — delete a character to free a slot."


func _build_card(character: Dictionary) -> Control:
	var panel := PanelContainer.new()
	panel.custom_minimum_size = Vector2(250.0, 380.0)
	panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var style := StyleBoxFlat.new()
	var selected := int(character.get("id", 0)) == _selected_id
	style.bg_color = Color(0.07, 0.10, 0.14, 0.98) if not selected else Color(0.10, 0.17, 0.23, 0.98)
	style.border_color = Color(0.30, 0.55, 0.75) if selected else Color(0.18, 0.26, 0.34)
	style.set_border_width_all(2 if selected else 1)
	style.set_corner_radius_all(6)
	panel.add_theme_stylebox_override("panel", style)

	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 8)
	panel.add_child(column)

	var viewport := SubViewport.new()
	viewport.size = Vector2i(250, 260)
	viewport.transparent_bg = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	column.add_child(viewport)
	var camera := Camera3D.new()
	camera.position = Vector3(0.0, 1.15, 3.1)
	camera.look_at_from_position(camera.position, Vector3(0.0, 1.0, 0.0))
	camera.current = true
	viewport.add_child(camera)
	var appearance := PlayerAppearanceScene.instantiate()
	viewport.add_child(appearance)
	appearance.set_body_color(
		Color.from_string(String(character.get("body_color", "")), Color(0.30, 0.45, 0.72))
	)
	var preview_frame := PanelContainer.new()
	preview_frame.custom_minimum_size = Vector2(250.0, 260.0)
	column.add_child(preview_frame)
	var texture := TextureRect.new()
	texture.texture = viewport.get_texture()
	texture.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	texture.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	texture.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	preview_frame.add_child(texture)

	var name_label := Label.new()
	name_label.text = String(character.get("name", "Character"))
	name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	name_label.add_theme_font_size_override("font_size", 22)
	column.add_child(name_label)
	if selected:
		var marker := Label.new()
		marker.text = "SELECTED"
		marker.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		marker.add_theme_font_size_override("font_size", 13)
		marker.add_theme_color_override("font_color", Color(0.45, 0.82, 1.0))
		column.add_child(marker)

	var enter := Button.new()
	enter.text = "ENTER TOWN" if selected else "SELECT & ENTER"
	enter.custom_minimum_size = Vector2(0.0, 40.0)
	enter.pressed.connect(_on_enter_pressed.bind(int(character.get("id", 0))))
	column.add_child(enter)
	var delete := Button.new()
	delete.text = "Delete"
	delete.pressed.connect(_open_delete.bind(int(character.get("id", 0))))
	column.add_child(delete)
	return panel


func _build_empty_card() -> Control:
	var panel := PanelContainer.new()
	panel.custom_minimum_size = Vector2(250.0, 380.0)
	panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.04, 0.06, 0.085, 0.95)
	style.border_color = Color(0.15, 0.22, 0.30)
	style.set_border_width_all(1)
	style.set_corner_radius_all(6)
	panel.add_theme_stylebox_override("panel", style)
	var button := Button.new()
	button.text = "+ CREATE CHARACTER"
	button.flat = true
	button.pressed.connect(_open_form)
	panel.add_child(button)
	return panel


func _on_enter_pressed(character_id: int) -> void:
	if client == null or is_closed():
		return
	client.request_lobby_enter(character_id)


func _open_form() -> void:
	if is_closed():
		return
	if _roster.size() >= _limit:
		_status.text = "Roster full — delete a character to free a slot."
		return
	_form_status.text = ""
	_name_edit.text = ""
	_form_panel.visible = true
	_name_edit.grab_focus()


func _close_form() -> void:
	_form_panel.visible = false


func _on_palette_selected(colour: String) -> void:
	_selected_color = colour
	if _preview != null:
		_preview.set_body_color(Color.from_string(colour, Color(0.30, 0.45, 0.72)))


func _submit_create() -> void:
	if client == null or is_closed():
		return
	_form_status.text = ""
	client.request_lobby_create(_name_edit.text.strip_edges(), _selected_color)


func _open_delete(character_id: int) -> void:
	if is_closed():
		return
	_delete_target = character_id
	_delete_name.text = ""
	_delete_status.text = ""
	_delete_panel.visible = true
	_delete_name.grab_focus()


func _submit_delete() -> void:
	if client == null or _delete_target <= 0 or is_closed():
		return
	_delete_status.text = ""
	client.request_lobby_delete(_delete_target, _delete_name.text)


func _on_world_state(_state: Dictionary) -> void:
	if _is_entered():
		visible = false


func _is_entered() -> bool:
	return client != null and int(client.welcome.get("slot", -1)) >= 0


func _error_text(code: String, fallback: String) -> String:
	match code:
		"duplicate_character_name":
			return "That name is already in use. Try another."
		"invalid_character_name":
			return "Names are %d-%d characters using letters, numbers, spaces, hyphens, and apostrophes." % [
				CharacterStore.NAME_MIN_LENGTH, CharacterStore.NAME_MAX_LENGTH
			]
		"invalid_body_color":
			return "That body colour is not supported."
		"character_limit_reached":
			return "You already have three characters. Delete one to free a slot."
		"character_name_mismatch":
			return "The typed name does not match this character."
		"character_online":
			return "That character is already online on another machine."
		"lobby_expired":
			return "The lobby expired. Quit and sign in again from the launcher."
		"lobby_logged_out":
			return "You signed out. Quit and sign in again from the launcher."
		"lobby_reset":
			return "Your password was reset. Quit and sign in again from the launcher."
		"invalid_lobby_token":
			return "The lobby is no longer valid. Quit and sign in again from the launcher."
		_:
			return fallback if not fallback.is_empty() else "The server rejected that change."


## Screen-level states used before entry and by a rejected lobby.
func show_connecting() -> void:
	if _status != null and not is_closed():
		_status.text = "Connecting to the town…"


func show_server_full() -> void:
	if _status != null and not is_closed():
		_status.text = "The town is full. Retry in a moment or quit to the launcher."


func show_session_expired() -> void:
	close_with_reason(
		"session_expired", "Your session expired. Quit and sign in again from the launcher."
	)


## Public screen surface for smoke tests and diagnostics. Actions mirror the
## buttons; the returned snapshot is the observable state, so tests never read
## private node fields.
func apply_lobby_state(state: Dictionary) -> void:
	_on_lobby_state(state)


func open_create_form() -> void:
	_open_form()


func close_create_form() -> void:
	_close_form()


func open_delete(character_id: int) -> void:
	_open_delete(character_id)


func close_delete_form() -> void:
	_delete_panel.visible = false


func enter_character(character_id: int) -> void:
	_on_enter_pressed(character_id)


func set_create_name(name: String) -> void:
	_name_edit.text = name


func quit_available() -> bool:
	return _quit_button != null and not _quit_button.disabled


func press_quit() -> void:
	if _quit_button != null:
		_quit_button.pressed.emit()


func snapshot() -> Dictionary:
	return {
		"card_count": _cards_row.get_child_count(),
		"card_labels": _card_labels(),
		"status": _status.text,
		"create_form_visible": _form_panel.visible,
		"create_form_status": _form_status.text,
		"delete_form_visible": _delete_panel.visible,
		"delete_form_status": _delete_status.text,
	}


func _card_labels() -> Array[String]:
	var labels: Array[String] = []
	_collect_labels(_cards_row, labels)
	return labels


func _collect_labels(node: Node, labels: Array[String]) -> void:
	if node is Label:
		labels.append((node as Label).text)
	for child in node.get_children():
		_collect_labels(child, labels)
