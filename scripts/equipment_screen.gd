class_name EquipmentScreen
extends Control

## Full-screen local character sheet built entirely in code. It renders the
## equipped slots, a shared-appearance front-view preview, the derived
## inventory, a compact health bar, and a rule/status line. Double-click is the
## only equip interaction; a single click only explains how to unequip.

const CARD_HEIGHT := 58.0
const ICON_SIZE := 34.0
const SIDE_WIDTH := 230.0
const INVENTORY_HEIGHT := 190.0

var player: PlayerCharacter

var preview_viewport: SubViewport
var preview_root: Node3D
var preview_appearance: CharacterAppearance
var inventory_grid: GridContainer
var inventory_scroll: ScrollContainer
var status_label: Label
var compact_health_bar: ProgressBar
var compact_health_label: Label
var slot_cards: Dictionary = {}
var inventory_cards: Array = []

var _title_label: Label
var _inventory_label: Label
var _preview_container: SubViewportContainer


class ItemIcon extends Control:
	var item_slot := -1
	var visual_style := -1
	var primary := Color(0.55, 0.42, 0.28)
	var secondary := Color(0.34, 0.26, 0.18)
	var accent := Color(0.82, 0.70, 0.42)
	var weapon_style := -1

	func _init() -> void:
		custom_minimum_size = Vector2(EquipmentScreen.ICON_SIZE, EquipmentScreen.ICON_SIZE)
		size = custom_minimum_size
		mouse_filter = Control.MOUSE_FILTER_IGNORE

	func configure_item(item: Resource) -> void:
		item_slot = -1
		visual_style = -1
		weapon_style = -1
		if item is WeaponDef:
			var weapon := item as WeaponDef
			item_slot = EquipmentSlots.Slot.WEAPON
			weapon_style = int(weapon.visual_style)
			primary = Color(0.72, 0.76, 0.84)
			secondary = Color(0.42, 0.46, 0.54)
			accent = Color(0.90, 0.93, 0.98)
		elif item is EquipmentDef:
			var equipment := item as EquipmentDef
			item_slot = equipment.slot
			visual_style = int(equipment.visual_style)
			primary = equipment.primary_color
			secondary = equipment.secondary_color
			accent = equipment.accent_color
		queue_redraw()

	func _draw() -> void:
		var center := size * 0.5
		draw_circle(center, EquipmentScreen.ICON_SIZE * 0.46, Color(0.05, 0.07, 0.10, 0.85))
		if item_slot == EquipmentSlots.Slot.WEAPON:
			if weapon_style == int(WeaponDef.VisualStyle.BOW):
				draw_arc(center + Vector2(-5.0, 0.0), 12.0, -1.2, 1.2, 20, primary, 2.4, true)
				draw_line(
					center + Vector2(-13.0, -10.0),
					center + Vector2(-13.0, 10.0),
					accent,
					1.6,
					true
				)
			else:
				draw_line(center + Vector2(-9.0, 13.0), center + Vector2(9.0, -13.0), primary, 3.2, true)
				draw_line(center + Vector2(1.0, -13.0), center + Vector2(13.0, -13.0), accent, 2.4, true)
			return
		match visual_style:
			EquipmentDef.VisualStyle.HOOD:
				draw_polyline(
					PackedVector2Array([
						center + Vector2(-11.0, 9.0),
						center + Vector2(0.0, -13.0),
						center + Vector2(11.0, 9.0),
					]),
					primary,
					2.6,
					true
				)
				draw_line(center + Vector2(-9.0, 9.0), center + Vector2(9.0, 9.0), secondary, 2.0, true)
			EquipmentDef.VisualStyle.HELM:
				draw_arc(center + Vector2(0.0, 1.0), 11.0, PI, TAU, 20, primary, 2.6, true)
				draw_line(center + Vector2(-12.0, 1.0), center + Vector2(12.0, 1.0), accent, 2.4, true)
			EquipmentDef.VisualStyle.JERKIN:
				draw_rect(Rect2(center + Vector2(-10.0, -10.0), Vector2(20.0, 22.0)), primary, false, 2.4)
				draw_line(center + Vector2(-10.0, 8.0), center + Vector2(10.0, 8.0), secondary, 2.0, true)
			EquipmentDef.VisualStyle.CUIRASS:
				draw_rect(Rect2(center + Vector2(-10.0, -10.0), Vector2(20.0, 22.0)), primary, false, 2.4)
				draw_line(center + Vector2(-9.0, -6.0), center + Vector2(9.0, -6.0), accent, 2.0, true)
			EquipmentDef.VisualStyle.CLOTH_LEGGINGS, EquipmentDef.VisualStyle.PADDED_GREAVES:
				draw_line(center + Vector2(-6.0, -10.0), center + Vector2(-6.0, 12.0), primary, 4.0, true)
				draw_line(center + Vector2(6.0, -10.0), center + Vector2(6.0, 12.0), primary, 4.0, true)
				if visual_style == int(EquipmentDef.VisualStyle.PADDED_GREAVES):
					draw_line(center + Vector2(-9.0, 7.0), center + Vector2(-3.0, 7.0), accent, 2.2, true)
					draw_line(center + Vector2(3.0, 7.0), center + Vector2(9.0, 7.0), accent, 2.2, true)
			EquipmentDef.VisualStyle.BOOTS, EquipmentDef.VisualStyle.PLATE_BOOTS:
				draw_rect(Rect2(center + Vector2(-12.0, 3.0), Vector2(9.0, 8.0)), primary, false, 2.0)
				draw_rect(Rect2(center + Vector2(3.0, 3.0), Vector2(9.0, 8.0)), primary, false, 2.0)
				if visual_style == int(EquipmentDef.VisualStyle.PLATE_BOOTS):
					draw_line(center + Vector2(-11.0, 4.0), center + Vector2(-4.0, 4.0), accent, 2.0, true)
					draw_line(center + Vector2(4.0, 4.0), center + Vector2(11.0, 4.0), accent, 2.0, true)
			EquipmentDef.VisualStyle.BUCKLER:
				draw_circle(center, 12.0, primary)
				draw_circle(center, 4.0, accent)
			EquipmentDef.VisualStyle.LANTERN:
				draw_rect(Rect2(center + Vector2(-6.0, -8.0), Vector2(12.0, 15.0)), primary, false, 2.2)
				draw_circle(center + Vector2(0.0, 0.0), 3.5, accent)
			EquipmentDef.VisualStyle.RING, EquipmentDef.VisualStyle.BRACELET:
				draw_arc(center, 9.0, 0.0, TAU, 24, accent, 2.6, true)
			EquipmentDef.VisualStyle.CHARM:
				draw_line(center + Vector2(0.0, -12.0), center + Vector2(0.0, 2.0), secondary, 1.8, true)
				draw_polyline(
					PackedVector2Array([
						center + Vector2(-5.0, 2.0),
						center + Vector2(0.0, 13.0),
						center + Vector2(5.0, 2.0),
					]),
					accent,
					2.4,
					true
				)
			EquipmentDef.VisualStyle.TAIL:
				draw_arc(center + Vector2(-2.0, 0.0), 9.0, -1.2, 1.5, 20, primary, 3.2, true)
				draw_circle(center + Vector2(6.0, 7.0), 3.5, accent)
			_:
				draw_rect(Rect2(center + Vector2(-9.0, -9.0), Vector2(18.0, 18.0)), primary, false, 2.0)


class EquipmentCard extends PanelContainer:
	signal double_clicked

	var slot := -1
	var item_id: StringName = &""
	var title_label: Label
	var name_label: Label
	var icon: ItemIcon
	var dimmed := false

	func _init(new_slot: int) -> void:
		slot = new_slot
		custom_minimum_size = Vector2(0.0, EquipmentScreen.CARD_HEIGHT)
		mouse_filter = Control.MOUSE_FILTER_STOP
		var style := StyleBoxFlat.new()
		style.bg_color = Color(0.04, 0.06, 0.09, 0.92)
		style.border_color = Color(0.30, 0.38, 0.48, 0.95)
		style.set_border_width_all(1)
		style.set_corner_radius_all(4)
		add_theme_stylebox_override("panel", style)

		var row := HBoxContainer.new()
		row.add_theme_constant_override("separation", 8)
		row.mouse_filter = Control.MOUSE_FILTER_IGNORE
		add_child(row)

		icon = ItemIcon.new()
		row.add_child(icon)

		var text_box := VBoxContainer.new()
		text_box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		text_box.add_theme_constant_override("separation", 0)
		text_box.mouse_filter = Control.MOUSE_FILTER_IGNORE
		row.add_child(text_box)

		title_label = Label.new()
		title_label.text = EquipmentSlots.slot_name(slot)
		title_label.add_theme_font_size_override("font_size", 12)
		title_label.add_theme_color_override("font_color", Color(0.56, 0.68, 0.80, 0.95))
		title_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		text_box.add_child(title_label)

		name_label = Label.new()
		name_label.text = "Empty"
		name_label.add_theme_font_size_override("font_size", 15)
		name_label.add_theme_color_override("font_color", Color(0.91, 0.94, 0.98, 0.95))
		name_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		text_box.add_child(name_label)

	func set_item(item: Resource, inactive: bool = false) -> void:
		dimmed = inactive or item == null
		item_id = &""
		if item is WeaponDef:
			item_id = (item as WeaponDef).id
			name_label.text = (item as WeaponDef).display_name
		elif item is EquipmentDef:
			item_id = (item as EquipmentDef).id
			name_label.text = (item as EquipmentDef).display_name
		if item == null:
			name_label.text = "Empty"
			icon.configure_item(null)
		else:
			icon.configure_item(item)
		if inactive:
			name_label.text += "  (inactive)"
		var color := Color(0.91, 0.94, 0.98, 0.95) if not dimmed else Color(0.48, 0.52, 0.58, 0.85)
		name_label.add_theme_color_override("font_color", color)
		var style: StyleBoxFlat = get_theme_stylebox("panel")
		style.border_color = (
			Color(0.30, 0.38, 0.48, 0.95) if not dimmed
			else Color(0.20, 0.24, 0.30, 0.85)
		)

	func _gui_input(event: InputEvent) -> void:
		handle_gui_input(event)

	## Public input seam shared by the engine callback and headless tests.
	func handle_gui_input(event: InputEvent) -> void:
		if not event is InputEventMouseButton:
			return
		var mouse := event as InputEventMouseButton
		if mouse.button_index != MOUSE_BUTTON_LEFT or not mouse.pressed:
			return
		accept_event()
		if mouse.double_click:
			double_clicked.emit()


class InventoryCard extends PanelContainer:
	signal double_clicked

	var item_id: StringName = &""
	var name_label: Label
	var icon: ItemIcon

	func _init(item: Resource) -> void:
		custom_minimum_size = Vector2(132.0, 110.0)
		mouse_filter = Control.MOUSE_FILTER_STOP
		var style := StyleBoxFlat.new()
		style.bg_color = Color(0.05, 0.07, 0.10, 0.94)
		style.border_color = Color(0.32, 0.40, 0.50, 0.95)
		style.set_border_width_all(1)
		style.set_corner_radius_all(4)
		add_theme_stylebox_override("panel", style)

		var box := VBoxContainer.new()
		box.add_theme_constant_override("separation", 4)
		box.mouse_filter = Control.MOUSE_FILTER_IGNORE
		add_child(box)

		icon = ItemIcon.new()
		icon.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
		box.add_child(icon)
		icon.configure_item(item)

		name_label = Label.new()
		name_label.text = _display_name(item)
		name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		name_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		name_label.add_theme_font_size_override("font_size", 12)
		name_label.add_theme_color_override("font_color", Color(0.88, 0.92, 0.97, 0.96))
		name_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		box.add_child(name_label)

		if item is WeaponDef:
			item_id = (item as WeaponDef).id
		elif item is EquipmentDef:
			item_id = (item as EquipmentDef).id

	func _display_name(item: Resource) -> String:
		if item is WeaponDef:
			return (item as WeaponDef).display_name
		if item is EquipmentDef:
			return (item as EquipmentDef).display_name
		return "Unknown"

	func _gui_input(event: InputEvent) -> void:
		handle_gui_input(event)

	## Public input seam shared by the engine callback and headless tests.
	func handle_gui_input(event: InputEvent) -> void:
		if not event is InputEventMouseButton:
			return
		var mouse := event as InputEventMouseButton
		if mouse.button_index != MOUSE_BUTTON_LEFT or not mouse.pressed:
			return
		accept_event()
		if mouse.double_click:
			double_clicked.emit()


func _init() -> void:
	name = "EquipmentScreen"
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_STOP
	visible = false
	_build()


func setup(new_player: PlayerCharacter) -> void:
	if player != null and player.equipment_changed.is_connected(_on_equipment_changed):
		player.equipment_changed.disconnect(_on_equipment_changed)
	if player != null and player.appearance_changed.is_connected(_on_appearance_changed):
		player.appearance_changed.disconnect(_on_appearance_changed)
	player = new_player
	if player != null:
		player.equipment_changed.connect(_on_equipment_changed)
		player.appearance_changed.connect(_on_appearance_changed)
	refresh(true)


func _build() -> void:
	var dim := ColorRect.new()
	dim.color = Color(0.01, 0.02, 0.04, 0.82)
	dim.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	dim.mouse_filter = Control.MOUSE_FILTER_STOP
	add_child(dim)

	var margin := MarginContainer.new()
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	margin.add_theme_constant_override("margin_left", 32)
	margin.add_theme_constant_override("margin_right", 32)
	margin.add_theme_constant_override("margin_top", 20)
	margin.add_theme_constant_override("margin_bottom", 20)
	margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(margin)

	var layout := VBoxContainer.new()
	layout.add_theme_constant_override("separation", 10)
	layout.mouse_filter = Control.MOUSE_FILTER_IGNORE
	margin.add_child(layout)

	var header := HBoxContainer.new()
	header.add_theme_constant_override("separation", 18)
	header.mouse_filter = Control.MOUSE_FILTER_IGNORE
	layout.add_child(header)

	_title_label = Label.new()
	_title_label.text = "EQUIPMENT"
	_title_label.add_theme_font_size_override("font_size", 26)
	_title_label.add_theme_color_override("font_color", Color(0.94, 0.86, 0.62))
	_title_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	header.add_child(_title_label)

	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	header.add_child(spacer)

	compact_health_label = Label.new()
	compact_health_label.text = "HP 100 / 100"
	compact_health_label.add_theme_font_size_override("font_size", 14)
	compact_health_label.add_theme_color_override("font_color", Color(0.88, 0.92, 0.97, 0.95))
	compact_health_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	header.add_child(compact_health_label)

	compact_health_bar = ProgressBar.new()
	compact_health_bar.custom_minimum_size = Vector2(220.0, 16.0)
	compact_health_bar.max_value = 100.0
	compact_health_bar.value = 100.0
	compact_health_bar.show_percentage = false
	compact_health_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var health_bg := StyleBoxFlat.new()
	health_bg.bg_color = Color(0.03, 0.04, 0.06, 0.92)
	health_bg.set_corner_radius_all(3)
	var health_fill := StyleBoxFlat.new()
	health_fill.bg_color = Color(0.34, 0.72, 0.40)
	health_fill.set_corner_radius_all(3)
	compact_health_bar.add_theme_stylebox_override("background", health_bg)
	compact_health_bar.add_theme_stylebox_override("fill", health_fill)
	header.add_child(compact_health_bar)

	var columns := HBoxContainer.new()
	columns.add_theme_constant_override("separation", 18)
	columns.size_flags_vertical = Control.SIZE_EXPAND_FILL
	columns.mouse_filter = Control.MOUSE_FILTER_IGNORE
	layout.add_child(columns)

	var left := VBoxContainer.new()
	left.custom_minimum_size = Vector2(SIDE_WIDTH, 0.0)
	left.add_theme_constant_override("separation", 8)
	left.mouse_filter = Control.MOUSE_FILTER_IGNORE
	columns.add_child(left)
	_add_slot_heading(left, "ARMOR")
	for slot in EquipmentSlots.ARMOR_SLOTS:
		_add_slot_card(left, slot)

	var center := VBoxContainer.new()
	center.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	center.add_theme_constant_override("separation", 6)
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	columns.add_child(center)
	var preview_label := Label.new()
	preview_label.text = "PREVIEW"
	preview_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	preview_label.add_theme_font_size_override("font_size", 12)
	preview_label.add_theme_color_override("font_color", Color(0.56, 0.68, 0.80, 0.95))
	preview_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	center.add_child(preview_label)
	_build_preview(center)

	var right := VBoxContainer.new()
	right.custom_minimum_size = Vector2(SIDE_WIDTH, 0.0)
	right.add_theme_constant_override("separation", 8)
	right.mouse_filter = Control.MOUSE_FILTER_IGNORE
	columns.add_child(right)
	_add_slot_heading(right, "WEAPON & ACCESSORIES")
	for slot in EquipmentSlots.WEAPON_SIDE_SLOTS:
		_add_slot_card(right, slot)

	var inventory_panel := PanelContainer.new()
	inventory_panel.custom_minimum_size = Vector2(0.0, INVENTORY_HEIGHT)
	inventory_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var inventory_style := StyleBoxFlat.new()
	inventory_style.bg_color = Color(0.03, 0.05, 0.07, 0.88)
	inventory_style.border_color = Color(0.24, 0.32, 0.40, 0.90)
	inventory_style.set_border_width_all(1)
	inventory_style.set_corner_radius_all(4)
	inventory_panel.add_theme_stylebox_override("panel", inventory_style)
	layout.add_child(inventory_panel)

	var inventory_box := VBoxContainer.new()
	inventory_box.add_theme_constant_override("separation", 6)
	inventory_box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	inventory_panel.add_child(inventory_box)

	_inventory_label = Label.new()
	_inventory_label.text = "INVENTORY — double-click an item to equip"
	_inventory_label.add_theme_font_size_override("font_size", 12)
	_inventory_label.add_theme_color_override("font_color", Color(0.56, 0.68, 0.80, 0.95))
	_inventory_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	inventory_box.add_child(_inventory_label)

	inventory_scroll = ScrollContainer.new()
	inventory_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	inventory_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	inventory_scroll.mouse_filter = Control.MOUSE_FILTER_PASS
	inventory_box.add_child(inventory_scroll)

	inventory_grid = GridContainer.new()
	inventory_grid.columns = 7
	inventory_grid.add_theme_constant_override("h_separation", 8)
	inventory_grid.add_theme_constant_override("v_separation", 8)
	inventory_grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	inventory_grid.mouse_filter = Control.MOUSE_FILTER_IGNORE
	inventory_scroll.add_child(inventory_grid)

	status_label = Label.new()
	status_label.text = ""
	status_label.custom_minimum_size = Vector2(0.0, 24.0)
	status_label.add_theme_font_size_override("font_size", 14)
	status_label.add_theme_color_override("font_color", Color(0.96, 0.78, 0.30))
	status_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	layout.add_child(status_label)


func _add_slot_heading(parent: Control, text: String) -> void:
	var label := Label.new()
	label.text = text
	label.add_theme_font_size_override("font_size", 12)
	label.add_theme_color_override("font_color", Color(0.56, 0.68, 0.80, 0.95))
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	parent.add_child(label)


func _add_slot_card(parent: Control, slot: int) -> void:
	var card := EquipmentCard.new(slot)
	card.name = "%sSlot" % EquipmentSlots.slot_name(slot).replace(" ", "").replace("-", "")
	card.double_clicked.connect(_on_slot_double_clicked.bind(slot))
	parent.add_child(card)
	slot_cards[slot] = card


func _on_slot_double_clicked(slot: int) -> void:
	unequip_slot(slot)


func _build_preview(parent: Control) -> void:
	_preview_container = SubViewportContainer.new()
	_preview_container.custom_minimum_size = Vector2(280.0, 300.0)
	_preview_container.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_preview_container.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_preview_container.stretch = true
	_preview_container.mouse_filter = Control.MOUSE_FILTER_IGNORE
	parent.add_child(_preview_container)

	preview_viewport = SubViewport.new()
	preview_viewport.name = "PreviewViewport"
	preview_viewport.transparent_bg = true
	preview_viewport.own_world_3d = true
	preview_viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
	preview_viewport.size = Vector2i(420, 460)
	_preview_container.add_child(preview_viewport)

	preview_root = Node3D.new()
	preview_root.name = "PreviewCharacter"
	preview_viewport.add_child(preview_root)

	var camera := Camera3D.new()
	camera.name = "PreviewCamera"
	camera.position = Vector3(0.0, 1.12, -3.2)
	camera.look_at_from_position(Vector3(0.0, 1.12, -3.2), Vector3(0.0, 0.95, 0.0), Vector3.UP)
	camera.fov = 40.0
	preview_viewport.add_child(camera)

	var key := DirectionalLight3D.new()
	key.name = "PreviewKey"
	key.rotation_degrees = Vector3(-35.0, -30.0, 0.0)
	key.light_energy = 1.4
	preview_viewport.add_child(key)

	var fill := DirectionalLight3D.new()
	fill.name = "PreviewFill"
	fill.rotation_degrees = Vector3(-15.0, 160.0, 0.0)
	fill.light_energy = 0.65
	fill.light_color = Color(0.74, 0.82, 1.0)
	preview_viewport.add_child(fill)

	preview_appearance = CharacterAppearance.new(preview_root)


func refresh(announce := false) -> void:
	if player == null:
		return
	_refresh_slots()
	set_health(player.health, player.max_health)
	_refresh_inventory()
	_refresh_preview()
	if announce:
		_announce_context_status()


func set_status(message: String) -> void:
	if status_label != null:
		status_label.text = message


func clear_status() -> void:
	set_status("")


func equip_item(item_id: StringName) -> EquipmentResult:
	if player == null:
		return EquipmentResult.failure(
			EquipmentResult.Code.NOT_OWNED, "No local character is bound."
		)
	var result := player.equip_item(item_id)
	set_status(result.message)
	refresh(false)
	if result.is_ok() and result.message.is_empty():
		clear_status()
	return result


func unequip_slot(slot: int) -> EquipmentResult:
	if player == null:
		return EquipmentResult.failure(
			EquipmentResult.Code.NOT_OWNED, "No local character is bound."
		)
	var result := player.unequip_slot(slot)
	set_status(result.message)
	refresh(false)
	if result.is_ok() and result.message.is_empty():
		clear_status()
	return result


func _refresh_slots() -> void:
	for slot_key in slot_cards.keys():
		var slot := int(slot_key)
		var card: EquipmentCard = slot_cards[slot]
		var item: Resource = player.get_equipped_item(slot)
		var inactive: bool = slot == EquipmentSlots.Slot.OFF_HAND \
			and item != null and not player.is_off_hand_active()
		card.set_item(item, inactive)


func set_health(current: float, maximum: float) -> void:
	if compact_health_bar == null:
		return
	compact_health_bar.max_value = maxf(maximum, 1.0)
	compact_health_bar.value = current
	compact_health_label.text = "HP %d / %d" % [
		int(round(current)), int(round(maximum))
	]
	var ratio := current / maxf(maximum, 1.0)
	var fill: StyleBoxFlat = compact_health_bar.get_theme_stylebox("fill")
	if ratio > 0.5:
		fill.bg_color = Color(0.34, 0.72, 0.40)
	elif ratio > 0.25:
		fill.bg_color = Color(0.86, 0.60, 0.18)
	else:
		fill.bg_color = Color(0.80, 0.18, 0.18)


func _refresh_inventory() -> void:
	for child in inventory_grid.get_children():
		inventory_grid.remove_child(child)
		child.queue_free()
	inventory_cards.clear()
	var items := player.get_inventory_items()
	_inventory_label.text = "INVENTORY — double-click an item to equip"
	if items.is_empty():
		var empty := Label.new()
		empty.text = "No unequipped items."
		empty.add_theme_font_size_override("font_size", 14)
		empty.add_theme_color_override("font_color", Color(0.62, 0.66, 0.72, 0.95))
		empty.mouse_filter = Control.MOUSE_FILTER_IGNORE
		inventory_grid.add_child(empty)
		return
	for item in items:
		var card := InventoryCard.new(item)
		card.double_clicked.connect(
			_on_inventory_double_clicked.bind(card.item_id)
		)
		inventory_grid.add_child(card)
		inventory_cards.append(card)


func _on_inventory_double_clicked(item_id: StringName) -> void:
	equip_item(item_id)


func _refresh_preview() -> void:
	if preview_appearance == null or player.should_defer_weapon_visuals():
		return
	preview_appearance.set_body_color(player.get_body_color())
	preview_appearance.rebuild(
		player.get_active_weapon(),
		player.get_equipped_cosmetics_by_slot(),
		player.is_off_hand_active()
	)
	if preview_viewport != null:
		preview_viewport.render_target_update_mode = SubViewport.UPDATE_ONCE


func _announce_context_status() -> void:
	if player.get_equipped_item(EquipmentSlots.Slot.OFF_HAND) != null \
		and not player.is_off_hand_active():
		set_status("Off-hand item is inactive while a two-handed weapon is equipped.")
	elif player.get_inventory_items().is_empty():
		set_status("Inventory is empty.")
	else:
		clear_status()


func _on_equipment_changed(_slot: int, _item_id: StringName) -> void:
	refresh(false)


func _on_appearance_changed() -> void:
	_refresh_preview()
