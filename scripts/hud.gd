class_name Hud
extends CanvasLayer

## Minimal testing HUD: player health, a five-slot skill hotbar, centre
## reticle, the temporary-death map, the run-end overlay, and the pre-entry
## status screen. Built in code so it is easy to replace later.

const SLOT_SIZE := 64.0
const SLOT_GAP := 8.0
const SLOT_COUNT := 5
const SLOT_TOTAL_HEIGHT := 84.0
const BAR_BOTTOM_MARGIN := 24.0

const PlayerAppearanceScene = preload("res://scenes/player_appearance.tscn")

## Character-sheet layout order: armor slots on the left, weapon/off-hand and
## accessories on the right, inventory across the bottom.
const EQUIPMENT_LEFT_SLOTS: Array[int] = [
	EquipmentDef.Slot.HELMET,
	EquipmentDef.Slot.CHEST,
	EquipmentDef.Slot.LEGGINGS,
	EquipmentDef.Slot.BOOTS,
]
const EQUIPMENT_RIGHT_SLOTS: Array[int] = [
	EquipmentDef.Slot.WEAPON,
	EquipmentDef.Slot.OFF_HAND,
	EquipmentDef.Slot.ACCESSORY_1,
	EquipmentDef.Slot.ACCESSORY_2,
]
const EQUIPMENT_SLOT_LABELS := {
	EquipmentDef.Slot.WEAPON: "WEAPON",
	EquipmentDef.Slot.HELMET: "HELMET",
	EquipmentDef.Slot.CHEST: "CHEST",
	EquipmentDef.Slot.LEGGINGS: "LEGGINGS",
	EquipmentDef.Slot.BOOTS: "BOOTS",
	EquipmentDef.Slot.OFF_HAND: "OFF-HAND",
	EquipmentDef.Slot.ACCESSORY_1: "ACCESSORY 1",
	EquipmentDef.Slot.ACCESSORY_2: "ACCESSORY 2",
}
const INVENTORY_CARD_WIDTH := 148.0

var health_bar: ProgressBar
var health_label: Label
var health_fill_style: StyleBoxFlat
var hotbar: HBoxContainer
var skill_slots: Array = []
var overlay: Control
var title_label: Label
var subtitle_label: Label
var crosshair: ColorRect
var controls_label: Label
var aim_prompt: Label
var dodge_label: Label
var dodge_pips: Control
## Online presence roster (teammates only), top-right. The local health bar is
## never driven by these rows.
var presence_panel: VBoxContainer
var presence_rows: Dictionary = {}
var local_name_label: Label
## Shared online town countdown. Hidden in local play and while enemies live.
var town_countdown_label: Label

## Local equipment screen. Built once in code and populated on open/refresh.
var equipment_panel: Control
var equipment_player: PlayerCharacter
var equipment_left: VBoxContainer
var equipment_right: VBoxContainer
var equipment_inventory: HBoxContainer
var equipment_status: Label
var equipment_health_bar: ProgressBar
var equipment_health_label: Label
var equipment_preview_viewport: SubViewport
var equipment_preview: PlayerAppearance
var equipment_slot_holders: Dictionary = {}
var _equipment_status_override := ""
var _equipment_normal_visibility: Dictionary = {}

var _root: Control

## Temporary-death screen. The red tint and Respawn action are shared by local
## and online play; the map is a live orthographic render of the playing scene,
## with pins projected from the server/content waypoint positions.
var death_overlay: Control
var death_map: Control
var death_map_viewport: SubViewport
var death_map_camera: Camera3D
var death_pins: Control
var respawn_button: Button
var death_title_label: Label
var death_waypoints: Array = []
var death_map_visible := false
var _death_focus := Vector3.ZERO
var _death_extent := 60.0

signal respawn_requested(waypoint_id: String)
signal status_retry_requested
signal status_quit_requested

var status_overlay: Control
var status_title_label: Label
var status_message_label: Label
var status_retry_button: Button
var status_quit_button: Button
var _status_message := ""
var _status_exit_remaining := -1.0


## Two pips next to the health bar. Full charges are bright, spent charges are
## dim, and the next charge fills its pip from left to right.
class DodgePips extends Control:
	const PIP_WIDTH := 46.0
	const PIP_HEIGHT := 12.0
	const PIP_GAP := 6.0
	const BRIGHT := Color(0.36, 0.78, 1.0)
	const DIM := Color(0.20, 0.27, 0.34, 0.95)
	const EMPTY := Color(0.07, 0.09, 0.12, 0.92)
	const BORDER := Color(0.36, 0.48, 0.58, 0.95)

	var charges := 2
	var maximum := 2
	var recharge_ratio := 1.0

	func _init() -> void:
		mouse_filter = Control.MOUSE_FILTER_IGNORE
		_update_size()

	func set_state(new_charges: int, new_maximum: int, ratio: float) -> void:
		maximum = maxi(new_maximum, 0)
		charges = clampi(new_charges, 0, maximum)
		recharge_ratio = clampf(ratio, 0.0, 1.0)
		_update_size()
		queue_redraw()

	func _update_size() -> void:
		var width := float(maximum) * PIP_WIDTH + float(maxi(maximum - 1, 0)) * PIP_GAP
		custom_minimum_size = Vector2(width, PIP_HEIGHT)
		size = custom_minimum_size

	func _draw() -> void:
		for i in range(maximum):
			var rect := Rect2(
				float(i) * (PIP_WIDTH + PIP_GAP),
				0.0,
				PIP_WIDTH,
				PIP_HEIGHT
			)
			draw_rect(rect, DIM)
			if i < charges:
				draw_rect(rect.grow(-1.0), BRIGHT)
			elif i == charges:
				# The next charge fills the pip as its shared timer advances.
				draw_rect(rect.grow(-1.0), EMPTY)
				var fill_width := (PIP_WIDTH - 2.0) * recharge_ratio
				if fill_width > 0.0:
					draw_rect(
						Rect2(
							rect.position + Vector2.ONE,
							Vector2(fill_width, PIP_HEIGHT - 2.0)
						),
						BRIGHT.darkened(0.12)
					)
			draw_rect(rect, BORDER, false, 1.5)


class SkillSlot extends Control:
	const SIZE := 64.0
	const TOTAL_HEIGHT := 84.0

	var skill: SkillDef
	var key_label: Label
	var name_label: Label
	var cooldown_label: Label
	var ratio := 1.0
	var remaining := 0.0

	func _init(index: int, definition: SkillDef) -> void:
		skill = definition
		custom_minimum_size = Vector2(SIZE, TOTAL_HEIGHT)
		size = custom_minimum_size
		mouse_filter = Control.MOUSE_FILTER_IGNORE

		key_label = Label.new()
		key_label.text = str(index + 1)
		key_label.position = Vector2(6.0, 2.0)
		key_label.add_theme_font_size_override("font_size", 13)
		key_label.add_theme_color_override("font_color", Color(0.92, 0.94, 0.98, 0.9))
		key_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		add_child(key_label)

		name_label = Label.new()
		name_label.text = skill.display_name if skill != null else ""
		name_label.position = Vector2(0.0, SIZE + 2.0)
		name_label.size = Vector2(SIZE, 16.0)
		name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		name_label.add_theme_font_size_override("font_size", 11)
		name_label.add_theme_color_override("font_color", Color(0.78, 0.81, 0.88, 0.85))
		name_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		add_child(name_label)

		cooldown_label = Label.new()
		cooldown_label.text = ""
		cooldown_label.position = Vector2(0.0, 0.0)
		cooldown_label.size = Vector2(SIZE, SIZE)
		cooldown_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		cooldown_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
		cooldown_label.add_theme_font_size_override("font_size", 19)
		cooldown_label.add_theme_constant_override("outline_size", 4)
		cooldown_label.add_theme_color_override("font_outline_color", Color(0.0, 0.0, 0.0, 0.9))
		cooldown_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		cooldown_label.visible = false
		add_child(cooldown_label)

	func set_state(new_ratio: float, new_remaining: float) -> void:
		ratio = clampf(new_ratio, 0.0, 1.0)
		remaining = new_remaining
		var cooling := skill != null and ratio < 0.999
		cooldown_label.visible = cooling
		if cooling:
			cooldown_label.text = "%.1f" % remaining
		else:
			cooldown_label.text = ""
		queue_redraw()

	func _draw() -> void:
		var square := Rect2(0.0, 0.0, SIZE, SIZE)
		draw_rect(square, Color(0.03, 0.04, 0.06, 0.92))

		if skill == null:
			draw_rect(square, Color(0.22, 0.24, 0.28, 0.95), false, 2.0)
			return

		var cooling := ratio < 0.999
		if cooling:
			var fill_height := SIZE * (1.0 - ratio)
			draw_rect(
				Rect2(0.0, SIZE - fill_height, SIZE, fill_height),
				Color(0.0, 0.0, 0.0, 0.55)
			)

		var border := Color(0.36, 0.38, 0.43) if cooling else skill.color
		draw_rect(square, border, false, 2.0)
		var glyph_color := skill.color.darkened(0.45) if cooling else skill.color
		_draw_glyph(glyph_color)

	func _draw_glyph(color: Color) -> void:
		var c := Vector2(SIZE * 0.5, SIZE * 0.52)
		match skill.behavior:
			SkillDef.Behavior.DASH:
				_chevron(Vector2(c.x - 14.0, c.y), color)
				_chevron(Vector2(c.x - 3.0, c.y), color)
			SkillDef.Behavior.RADIAL:
				draw_arc(c, 10.0, 0.0, TAU, 28, color, 2.5, true)
				for angle in [0.0, PI * 0.5, PI, PI * 1.5]:
					var from := c + Vector2(cos(angle), sin(angle)) * 13.0
					var to := c + Vector2(cos(angle), sin(angle)) * 19.0
					draw_line(from, to, color, 2.5, true)
			SkillDef.Behavior.OVERHEAD:
				_draw_down_arrow(c + Vector2(0.0, -4.0), color)
				var font := ThemeDB.fallback_font
				draw_string(
					font,
					c + Vector2(5.0, 18.0),
					"×2",
					HORIZONTAL_ALIGNMENT_LEFT,
					-1.0,
					10,
					color
				)
			SkillDef.Behavior.JUMP_SLAM:
				_draw_down_arrow(c + Vector2(0.0, -7.0), color)
				draw_line(
					c + Vector2(-14.0, 11.0),
					c + Vector2(14.0, 11.0),
					color,
					2.5,
					true
				)
			SkillDef.Behavior.CHARGED_ARC:
				draw_arc(c + Vector2(0.0, 5.0), 13.0, PI * 1.12, PI * 1.88, 24, color, 3.0, true)
				var tip := c + Vector2(13.0, 9.0)
				draw_polyline(
					PackedVector2Array([
						tip + Vector2(-5.0, -6.0),
						tip,
						tip + Vector2(2.0, -8.0),
					]),
					color,
					3.0,
					true
				)
			SkillDef.Behavior.SINGLE_SHOT:
				_draw_arrow(c + Vector2(-15.0, 0.0), c + Vector2(13.0, 0.0), color)
			SkillDef.Behavior.BURST_SHOT:
				for offset in [-8.0, 0.0, 8.0]:
					_draw_arrow(
						c + Vector2(-13.0, offset),
						c + Vector2(9.0, offset),
						color
					)
			SkillDef.Behavior.PIERCE_SHOT:
				draw_line(c + Vector2(-16.0, 0.0), c + Vector2(16.0, 0.0), color, 3.0, true)
				draw_arc(c + Vector2(-5.0, 0.0), 5.0, 0.0, TAU, 16, color, 2.0, true)
				draw_arc(c + Vector2(6.0, 0.0), 5.0, 0.0, TAU, 16, color, 2.0, true)
			SkillDef.Behavior.STORM:
				for offset in [-9.0, 0.0, 9.0]:
					_draw_down_arrow(c + Vector2(offset, -4.0), color)

	func _chevron(origin: Vector2, color: Color) -> void:
		draw_polyline(
			PackedVector2Array([
				origin + Vector2(-5.0, -11.0),
				origin + Vector2(6.0, 0.0),
				origin + Vector2(-5.0, 11.0),
			]),
			color,
			3.0,
			true
		)

	func _draw_down_arrow(origin: Vector2, color: Color) -> void:
		draw_line(origin + Vector2(0.0, -10.0), origin + Vector2(0.0, 9.0), color, 3.0, true)
		draw_polyline(
			PackedVector2Array([
				origin + Vector2(-7.0, 1.0),
				origin + Vector2(0.0, 10.0),
				origin + Vector2(7.0, 1.0),
			]),
			color,
			3.0,
			true
		)

	func _draw_arrow(from: Vector2, to: Vector2, color: Color) -> void:
		draw_line(from, to, color, 3.0, true)
		draw_polyline(
			PackedVector2Array([
				to + Vector2(-7.0, -6.0),
				to,
				to + Vector2(-7.0, 6.0),
			]),
			color,
			3.0,
			true
		)


## Code-drawn 2D item glyph derived from the slot, visual style, and palette.
## No external item art is introduced.
class ItemIcon extends Control:
	var slot := EquipmentDef.Slot.HELMET
	var visual_style: StringName = &""
	var primary := Color(0.6, 0.5, 0.4)
	var secondary := Color(0.3, 0.25, 0.2)
	var is_bow := false

	func _init(
		item_slot: int,
		style: StringName,
		primary_color: Color,
		secondary_color: Color,
		bow := false
	) -> void:
		slot = item_slot
		visual_style = style
		primary = primary_color
		secondary = secondary_color
		is_bow = bow
		custom_minimum_size = Vector2(40.0, 40.0)
		mouse_filter = Control.MOUSE_FILTER_IGNORE

	func _draw() -> void:
		var rect := Rect2(Vector2.ZERO, size)
		draw_rect(rect, Color(0.04, 0.05, 0.07, 0.95))
		draw_rect(rect, secondary.darkened(0.2), false, 1.5)
		var c := size * 0.5
		match slot:
			EquipmentDef.Slot.WEAPON:
				if is_bow:
					draw_arc(c, 13.0, -PI * 0.42, PI * 0.42, 20, primary, 3.0, true)
					draw_line(
						c + Vector2(-9.0, -9.0), c + Vector2(-9.0, 9.0),
						secondary.lightened(0.35), 1.5, true
					)
				else:
					draw_line(c + Vector2(-9.0, 13.0), c + Vector2(9.0, -13.0), primary, 4.0, true)
					draw_line(c + Vector2(-12.0, 4.0), c + Vector2(-4.0, 12.0), secondary, 3.0, true)
			EquipmentDef.Slot.HELMET:
				draw_arc(c + Vector2(0.0, 3.0), 12.0, PI, TAU, 20, primary, 4.0, true)
				draw_line(c + Vector2(-13.0, 4.0), c + Vector2(13.0, 4.0), secondary, 3.0, true)
			EquipmentDef.Slot.CHEST:
				draw_rect(Rect2(c + Vector2(-11.0, -12.0), Vector2(22.0, 24.0)), primary)
				draw_line(c + Vector2(-11.0, 2.0), c + Vector2(11.0, 2.0), secondary, 2.5, true)
			EquipmentDef.Slot.LEGGINGS:
				draw_rect(Rect2(c + Vector2(-10.0, -12.0), Vector2(7.0, 24.0)), primary)
				draw_rect(Rect2(c + Vector2(3.0, -12.0), Vector2(7.0, 24.0)), primary)
			EquipmentDef.Slot.BOOTS:
				draw_polyline(
					PackedVector2Array([
						c + Vector2(-9.0, -12.0),
						c + Vector2(-9.0, 5.0),
						c + Vector2(10.0, 5.0),
						c + Vector2(10.0, 11.0),
						c + Vector2(-11.0, 11.0),
						c + Vector2(-11.0, -12.0),
					]),
					primary,
					4.0,
					true
				)
			EquipmentDef.Slot.OFF_HAND:
				if visual_style == &"lantern":
					draw_rect(Rect2(c + Vector2(-7.0, -9.0), Vector2(14.0, 18.0)), primary)
					draw_circle(c, 4.0, secondary)
				else:
					draw_circle(c, 13.0, primary)
					draw_arc(c, 13.0, 0.0, TAU, 24, secondary, 2.5, true)
					draw_circle(c, 3.0, secondary)
			_:
				draw_arc(c, 9.0, 0.0, TAU, 20, primary, 3.5, true)
				draw_circle(c + Vector2(0.0, -10.0), 3.5, secondary)


## Double-clickable card used for both equipped slots and inventory items.
## Single clicks never equip; drag-and-drop is deliberately not implemented.
class EquipmentCard extends Control:
	var item_id := ""
	var double_clicked: Callable

	func _init(
		id: String,
		title: String,
		item_slot: int,
		style: StringName,
		primary: Color,
		secondary: Color,
		width: float,
		dimmed := false,
		bow := false
	) -> void:
		item_id = id
		custom_minimum_size = Vector2(width, 58.0)
		mouse_filter = Control.MOUSE_FILTER_STOP
		mouse_default_cursor_shape = Control.CURSOR_POINTING_HAND
		if dimmed:
			modulate = Color(1.0, 1.0, 1.0, 0.45)

		var icon := ItemIcon.new(item_slot, style, primary, secondary, bow)
		icon.position = Vector2(8.0, 9.0)
		icon.size = Vector2(40.0, 40.0)
		add_child(icon)

		var name_label := Label.new()
		name_label.text = title
		name_label.position = Vector2(56.0, 8.0)
		name_label.size = Vector2(width - 62.0, 22.0)
		name_label.add_theme_font_size_override("font_size", 14)
		name_label.add_theme_color_override("font_color", Color(0.92, 0.94, 0.98))
		name_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
		add_child(name_label)

		if dimmed:
			var note := Label.new()
			note.text = "inactive"
			note.position = Vector2(56.0, 30.0)
			note.size = Vector2(width - 62.0, 18.0)
			note.add_theme_font_size_override("font_size", 11)
			note.add_theme_color_override("font_color", Color(0.82, 0.66, 0.36))
			note.mouse_filter = Control.MOUSE_FILTER_IGNORE
			add_child(note)

	func _draw() -> void:
		draw_rect(Rect2(Vector2.ZERO, size), Color(0.06, 0.07, 0.10, 0.94))
		draw_rect(Rect2(Vector2.ZERO, size), Color(0.30, 0.36, 0.44, 0.9), false, 1.5)

	## The single equip interaction. The engine calls this from a double-click;
	## tests and other presentation surfaces may call it directly.
	func activate() -> void:
		if double_clicked.is_valid():
			double_clicked.call(item_id)

	## Single clicks are deliberately not an equip gesture.
	static func is_double_click(event: InputEvent) -> bool:
		return (
			event is InputEventMouseButton
			and event.button_index == MOUSE_BUTTON_LEFT
			and event.pressed
			and event.double_click
		)

	func _gui_input(event: InputEvent) -> void:
		if is_double_click(event):
			accept_event()
			activate()


func _ready() -> void:
	layer = 10
	_build()


func _build() -> void:
	_root = Control.new()
	_root.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(_root)

	controls_label = Label.new()
	controls_label.text = "SPACE  jump / double jump      LMB  combo / air attack      SHIFT  dodge / sprint      1-5  skills      I  equipment      ESC  free cursor"
	controls_label.position = Vector2(24, 18)
	controls_label.add_theme_font_size_override("font_size", 15)
	controls_label.add_theme_color_override("font_color", Color(0.78, 0.81, 0.88, 0.85))
	controls_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_root.add_child(controls_label)

	local_name_label = Label.new()
	local_name_label.text = ""
	local_name_label.position = Vector2(24, 42)
	local_name_label.add_theme_font_size_override("font_size", 15)
	local_name_label.add_theme_color_override("font_color", Color(0.62, 0.86, 1.0, 0.9))
	local_name_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_root.add_child(local_name_label)

	presence_panel = VBoxContainer.new()
	presence_panel.anchor_left = 1.0
	presence_panel.anchor_right = 1.0
	presence_panel.offset_left = -300.0
	presence_panel.offset_right = -24.0
	presence_panel.offset_top = 64.0
	presence_panel.add_theme_constant_override("separation", 8)
	presence_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	presence_panel.visible = false
	_root.add_child(presence_panel)

	town_countdown_label = Label.new()
	town_countdown_label.text = ""
	town_countdown_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	town_countdown_label.anchor_left = 0.5
	town_countdown_label.anchor_right = 0.5
	town_countdown_label.offset_left = -310.0
	town_countdown_label.offset_right = 310.0
	town_countdown_label.offset_top = 24.0
	town_countdown_label.offset_bottom = 58.0
	town_countdown_label.add_theme_font_size_override("font_size", 22)
	town_countdown_label.add_theme_color_override("font_color", Color(0.96, 0.78, 0.30))
	town_countdown_label.add_theme_constant_override("outline_size", 5)
	town_countdown_label.add_theme_color_override("font_outline_color", Color(0.0, 0.0, 0.0, 0.9))
	town_countdown_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	town_countdown_label.visible = false
	_root.add_child(town_countdown_label)

	aim_prompt = Label.new()
	aim_prompt.text = "ARROW STORM — LMB place      Esc / 3 cancel"
	aim_prompt.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	aim_prompt.anchor_left = 0.5
	aim_prompt.anchor_right = 0.5
	aim_prompt.anchor_top = 1.0
	aim_prompt.anchor_bottom = 1.0
	aim_prompt.offset_left = -260.0
	aim_prompt.offset_right = 260.0
	aim_prompt.offset_top = -152.0
	aim_prompt.offset_bottom = -122.0
	aim_prompt.add_theme_font_size_override("font_size", 18)
	aim_prompt.add_theme_color_override("font_color", Color(0.58, 0.86, 1.0, 0.95))
	aim_prompt.add_theme_constant_override("outline_size", 4)
	aim_prompt.add_theme_color_override("font_outline_color", Color(0.0, 0.0, 0.0, 0.9))
	aim_prompt.mouse_filter = Control.MOUSE_FILTER_IGNORE
	aim_prompt.visible = false
	_root.add_child(aim_prompt)

	health_label = Label.new()
	health_label.text = "HP 100 / 100"
	health_label.anchor_left = 0.0
	health_label.anchor_top = 1.0
	health_label.anchor_right = 0.0
	health_label.anchor_bottom = 1.0
	health_label.offset_left = 24.0
	health_label.offset_top = -92.0
	health_label.offset_right = 324.0
	health_label.offset_bottom = -68.0
	health_label.add_theme_font_size_override("font_size", 18)
	health_label.add_theme_color_override("font_color", Color(0.92, 0.94, 0.98))
	health_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_root.add_child(health_label)

	health_bar = ProgressBar.new()
	health_bar.max_value = 100.0
	health_bar.value = 100.0
	health_bar.show_percentage = false
	health_bar.anchor_left = 0.0
	health_bar.anchor_top = 1.0
	health_bar.anchor_right = 0.0
	health_bar.anchor_bottom = 1.0
	health_bar.offset_left = 24.0
	health_bar.offset_top = -64.0
	health_bar.offset_right = 324.0
	health_bar.offset_bottom = -36.0
	health_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var health_bg := StyleBoxFlat.new()
	health_bg.bg_color = Color(0.03, 0.04, 0.06, 0.9)
	health_bg.corner_radius_top_left = 3
	health_bg.corner_radius_top_right = 3
	health_bg.corner_radius_bottom_left = 3
	health_bg.corner_radius_bottom_right = 3
	health_fill_style = StyleBoxFlat.new()
	health_fill_style.bg_color = Color(0.78, 0.20, 0.20)
	health_fill_style.corner_radius_top_left = 3
	health_fill_style.corner_radius_top_right = 3
	health_fill_style.corner_radius_bottom_left = 3
	health_fill_style.corner_radius_bottom_right = 3
	health_bar.add_theme_stylebox_override("background", health_bg)
	health_bar.add_theme_stylebox_override("fill", health_fill_style)
	_root.add_child(health_bar)

	dodge_label = Label.new()
	dodge_label.text = "DODGE"
	dodge_label.anchor_left = 0.0
	dodge_label.anchor_top = 1.0
	dodge_label.anchor_right = 0.0
	dodge_label.anchor_bottom = 1.0
	dodge_label.offset_left = 24.0
	dodge_label.offset_top = -126.0
	dodge_label.offset_right = 100.0
	dodge_label.offset_bottom = -102.0
	dodge_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	dodge_label.add_theme_font_size_override("font_size", 14)
	dodge_label.add_theme_color_override("font_color", Color(0.64, 0.76, 0.86, 0.9))
	dodge_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_root.add_child(dodge_label)

	dodge_pips = DodgePips.new()
	dodge_pips.anchor_left = 0.0
	dodge_pips.anchor_top = 1.0
	dodge_pips.anchor_right = 0.0
	dodge_pips.anchor_bottom = 1.0
	dodge_pips.offset_left = 104.0
	dodge_pips.offset_top = -123.0
	dodge_pips.offset_right = 202.0
	dodge_pips.offset_bottom = -111.0
	_root.add_child(dodge_pips)
	dodge_pips.set_state(2, 2, 1.0)

	crosshair = ColorRect.new()
	crosshair.color = Color(0.95, 0.97, 1.0, 0.7)
	crosshair.set_anchors_preset(Control.PRESET_CENTER)
	crosshair.offset_left = -2.0
	crosshair.offset_top = -2.0
	crosshair.offset_right = 2.0
	crosshair.offset_bottom = 2.0
	crosshair.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_root.add_child(crosshair)

	overlay = Control.new()
	overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	overlay.visible = false
	overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_root.add_child(overlay)

	var dim := ColorRect.new()
	dim.color = Color(0.0, 0.0, 0.0, 0.68)
	dim.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	dim.mouse_filter = Control.MOUSE_FILTER_IGNORE
	overlay.add_child(dim)

	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	overlay.add_child(center)

	var box := VBoxContainer.new()
	box.alignment = BoxContainer.ALIGNMENT_CENTER
	box.add_theme_constant_override("separation", 18)
	box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	center.add_child(box)

	title_label = Label.new()
	title_label.text = "YOU DIED"
	title_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title_label.add_theme_font_size_override("font_size", 76)
	title_label.add_theme_constant_override("outline_size", 8)
	title_label.add_theme_color_override("font_outline_color", Color(0.0, 0.0, 0.0, 0.8))
	title_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(title_label)

	subtitle_label = Label.new()
	subtitle_label.text = "Press R to reload"
	subtitle_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	subtitle_label.add_theme_font_size_override("font_size", 24)
	subtitle_label.add_theme_color_override("font_color", Color(0.86, 0.88, 0.92))
	subtitle_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_child(subtitle_label)

	_build_equipment_screen()
	_build_death_screen()
	_build_status_screen()


func setup_skills(skill_set: WeaponSkillSet) -> void:
	if hotbar != null:
		hotbar.queue_free()
		hotbar = null
	skill_slots.clear()

	var bar_width := SLOT_COUNT * SLOT_SIZE + (SLOT_COUNT - 1) * SLOT_GAP
	hotbar = HBoxContainer.new()
	hotbar.add_theme_constant_override("separation", int(SLOT_GAP))
	hotbar.anchor_left = 0.5
	hotbar.anchor_right = 0.5
	hotbar.anchor_top = 1.0
	hotbar.anchor_bottom = 1.0
	hotbar.offset_left = -bar_width * 0.5
	hotbar.offset_right = bar_width * 0.5
	hotbar.offset_top = -(SLOT_TOTAL_HEIGHT + BAR_BOTTOM_MARGIN)
	hotbar.offset_bottom = -BAR_BOTTOM_MARGIN
	hotbar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_root.add_child(hotbar)

	for i in range(SLOT_COUNT):
		var definition: SkillDef = null
		if skill_set != null and i < skill_set.skills.size():
			definition = skill_set.skills[i]
		var slot := SkillSlot.new(i, definition)
		hotbar.add_child(slot)
		skill_slots.append(slot)

	# A weapon change rebuilds the hotbar while the equipment sheet may be open;
	# never let the fresh bar appear above the sheet.
	if is_equipment_open():
		hotbar.visible = false

	# The end overlay is built first; keep it above the hotbar when shown.
	overlay.move_to_front()


## Rebinds the hotbar to a new skill set while carrying each slot's cooldown
## progress across by stable skill ID, not by array position. A reordered or
## renamed boundary keeps the same binding because the ID is the identity.
func rebind_skills(
	skill_set: WeaponSkillSet,
	ratios: Array[float] = [],
	remaining: Array[float] = []
) -> void:
	var previous: Dictionary = {}
	for slot in skill_slots:
		var definition: SkillDef = slot.skill
		if definition == null:
			continue
		previous[String(definition.id)] = [slot.ratio, slot.remaining]

	setup_skills(skill_set)
	for i in range(skill_slots.size()):
		var slot: SkillSlot = skill_slots[i]
		var id := String(slot.skill.id) if slot.skill != null else ""
		if previous.has(id):
			var saved: Array = previous[id]
			slot.set_state(float(saved[0]), float(saved[1]))
		else:
			var ratio := ratios[i] if i < ratios.size() else 1.0
			var left := remaining[i] if i < remaining.size() else 0.0
			slot.set_state(ratio, left)


func set_skill_state(ratios: Array[float], remaining: Array[float]) -> void:
	for i in range(skill_slots.size()):
		var slot: SkillSlot = skill_slots[i]
		var ratio := ratios[i] if i < ratios.size() else 1.0
		var left := remaining[i] if i < remaining.size() else 0.0
		slot.set_state(ratio, left)


func set_dodge_state(charges: int, maximum: int, ratio: float) -> void:
	if dodge_pips == null:
		return
	dodge_pips.set_state(charges, maximum, ratio)


func set_storm_prompt_visible(active: bool) -> void:
	if aim_prompt != null:
		aim_prompt.visible = active


func set_health(current: float, maximum: float) -> void:
	if health_bar == null:
		return
	health_bar.max_value = maximum
	health_bar.value = current
	health_label.text = "HP %d / %d" % [int(round(current)), int(round(maximum))]
	health_fill_style.bg_color = _health_color(current / maxf(maximum, 1.0))
	if is_equipment_open():
		_update_equipment_health()


func _health_color(ratio: float) -> Color:
	if ratio > 0.5:
		return Color(0.30, 0.72, 0.38)
	if ratio > 0.25:
		return Color(0.86, 0.60, 0.18)
	return Color(0.80, 0.18, 0.18)


## Shows the local character's own name. The local health bar and skill bar are
## the only widgets bound to this character; teammates live in `set_presence`.
func set_local_identity(name: String) -> void:
	if local_name_label == null:
		return
	local_name_label.text = name
	local_name_label.visible = not name.is_empty()


## Replaces the teammate roster. Entries are `{actor_id, name, health,
## max_health, alive}` and must exclude the local actor. The local health bar is
## intentionally untouched here.
func set_presence(entries: Array) -> void:
	if presence_panel == null:
		return
	var live_ids := {}
	for entry in entries:
		if typeof(entry) != TYPE_DICTIONARY:
			continue
		var actor_id := int(entry.get("actor_id", -1))
		if actor_id < 0:
			continue
		live_ids[actor_id] = true
		var row: Dictionary = presence_rows.get(actor_id, {})
		if row.is_empty():
			row = _build_presence_row(actor_id)
			presence_rows[actor_id] = row
		_update_presence_row(row, entry)
	for actor_id in presence_rows.keys():
		if not live_ids.has(actor_id):
			var row: Dictionary = presence_rows[actor_id]
			(row["root"] as Control).queue_free()
			presence_rows.erase(actor_id)
	presence_panel.visible = not presence_rows.is_empty()


func _build_presence_row(actor_id: int) -> Dictionary:
	var row := VBoxContainer.new()
	row.add_theme_constant_override("separation", 2)
	row.mouse_filter = Control.MOUSE_FILTER_IGNORE

	var name_label := Label.new()
	name_label.text = "Player"
	name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	name_label.add_theme_font_size_override("font_size", 14)
	name_label.add_theme_color_override("font_color", Color(0.90, 0.93, 0.98, 0.92))
	name_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	row.add_child(name_label)

	var bar := ProgressBar.new()
	bar.custom_minimum_size = Vector2(250.0, 12.0)
	bar.max_value = 100.0
	bar.value = 100.0
	bar.show_percentage = false
	bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var bg := StyleBoxFlat.new()
	bg.bg_color = Color(0.03, 0.04, 0.06, 0.9)
	var fill := StyleBoxFlat.new()
	fill.bg_color = Color(0.34, 0.68, 0.42)
	bar.add_theme_stylebox_override("background", bg)
	bar.add_theme_stylebox_override("fill", fill)
	row.add_child(bar)

	presence_panel.add_child(row)
	return {
		"root": row,
		"name": name_label,
		"bar": bar,
		"fill": fill,
		"actor_id": actor_id,
	}


func _update_presence_row(row: Dictionary, entry: Dictionary) -> void:
	var name := String(entry.get("name", "Player"))
	var alive := bool(entry.get("alive", true))
	var name_label: Label = row["name"]
	name_label.text = name if alive else "%s (down)" % name
	name_label.add_theme_color_override(
		"font_color",
		Color(0.90, 0.93, 0.98, 0.92) if alive else Color(0.72, 0.42, 0.42, 0.92)
	)
	var bar: ProgressBar = row["bar"]
	var maximum := float(entry.get("max_health", 100.0))
	var current := maxf(float(entry.get("health", maximum)), 0.0)
	bar.max_value = maxf(maximum, 1.0)
	bar.value = current if alive else 0.0
	var ratio := current / maxf(maximum, 1.0)
	var fill: StyleBoxFlat = row["fill"]
	if not alive:
		fill.bg_color = Color(0.45, 0.18, 0.18)
	elif ratio > 0.5:
		fill.bg_color = Color(0.34, 0.68, 0.42)
	elif ratio > 0.25:
		fill.bg_color = Color(0.86, 0.60, 0.18)
	else:
		fill.bg_color = Color(0.80, 0.18, 0.18)


## Shared online clear countdown. The server owns the absolute deadline; this
## label only renders the remaining milliseconds the client received.
func set_town_countdown(remaining_ms: int, active: bool) -> void:
	if town_countdown_label == null:
		return
	town_countdown_label.visible = active and remaining_ms > 0
	if town_countdown_label.visible:
		var seconds := maxi(1, int(ceil(float(remaining_ms) / 1000.0)))
		town_countdown_label.text = (
			"AREA CLEARED — REINFORCEMENTS IN %d" % seconds
		)


func show_end(title: String, color: Color) -> void:
	close_equipment()
	overlay.visible = true
	title_label.text = title
	title_label.add_theme_color_override("font_color", color)
	subtitle_label.text = "Press R to restart"
	crosshair.visible = false


func hide_end() -> void:
	overlay.visible = false
	crosshair.visible = true


# --- Temporary death and respawn ------------------------------------------

func show_death(waypoints: Array, focus := Vector3.ZERO, map_extent := 60.0) -> void:
	close_equipment()
	death_waypoints = waypoints.duplicate(true)
	_death_focus = focus
	_death_extent = maxf(map_extent, 1.0)
	death_overlay.visible = true
	death_map_visible = false
	if death_map != null:
		death_map.visible = false
	if respawn_button != null:
		respawn_button.disabled = death_waypoints.is_empty()
		respawn_button.grab_focus()
	if death_pins != null and death_pins.has_method("set_data"):
		death_pins.call("set_data", null, death_waypoints)
	crosshair.visible = false
	overlay.visible = false


func hide_death() -> void:
	if death_overlay != null:
		death_overlay.visible = false
	if death_map != null:
		death_map.visible = false
	death_map_visible = false
	crosshair.visible = true


func is_death_visible() -> bool:
	return death_overlay != null and death_overlay.visible


func is_death_map_visible() -> bool:
	return death_map_visible and death_map != null and death_map.visible


func show_death_map() -> void:
	if death_overlay == null or not death_overlay.visible:
		return
	if death_map == null:
		return
	# The live map shares the playing scene's World3D, so terrain, buildings,
	# and the current world state are rendered rather than a painted texture.
	if death_map_viewport != null and get_viewport() != null:
		death_map_viewport.world_3d = get_viewport().world_3d
	if death_map_camera != null:
		death_map_camera.position = _death_focus + Vector3(0.0, 70.0, 0.0)
		death_map_camera.rotation_degrees = Vector3(-90.0, 0.0, 0.0)
		death_map_camera.size = _death_extent * 2.0
		death_map_camera.current = true
	if death_pins != null and death_pins.has_method("set_data"):
		death_pins.call("set_data", death_map_camera, death_waypoints)
	death_map.visible = true
	death_map_visible = true


func hide_death_map() -> void:
	death_map_visible = false
	if death_map != null:
		death_map.visible = false


func get_death_waypoints() -> Array:
	return death_waypoints.duplicate(true)


func _on_respawn_pressed() -> void:
	show_death_map()


func _on_death_map_back_pressed() -> void:
	hide_death_map()


func _on_death_pin_clicked(waypoint_id: String) -> void:
	if waypoint_id.is_empty():
		return
	hide_death()
	respawn_requested.emit(waypoint_id)


## A drawn circular arrow, so the Respawn control carries a real icon instead of
## depending on a font glyph.
static func _respawn_icon() -> ImageTexture:
	var size := 32
	var image := Image.create(size, size, false, Image.FORMAT_RGBA8)
	var centre := Vector2(size, size) * 0.5
	for y in size:
		for x in size:
			var offset := Vector2(x + 0.5, y + 0.5) - centre
			var radius := offset.length()
			var angle := fposmod(offset.angle(), TAU)
			var on_ring := radius >= 8.5 and radius <= 12.0 and not (angle > 5.2 or angle < 0.25)
			var tip := Vector2(x + 0.5, y + 0.5) - (centre + Vector2(10.3, -4.0))
			var on_head := (
				tip.y > -5.0 and tip.y < 0.0 and absf(tip.x) < (tip.y + 5.0) * 1.2
			)
			if on_ring or on_head:
				image.set_pixel(x, y, Color(1.0, 0.93, 0.90))
	return ImageTexture.create_from_image(image)


func _build_death_screen() -> void:
	death_overlay = Control.new()
	death_overlay.name = "DeathOverlay"
	death_overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	death_overlay.visible = false
	death_overlay.mouse_filter = Control.MOUSE_FILTER_STOP
	_root.add_child(death_overlay)

	var tint := ColorRect.new()
	tint.color = Color(0.52, 0.04, 0.04, 0.42)
	tint.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	tint.mouse_filter = Control.MOUSE_FILTER_IGNORE
	death_overlay.add_child(tint)

	var margins := MarginContainer.new()
	margins.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	margins.add_theme_constant_override("margin_left", 48)
	margins.add_theme_constant_override("margin_right", 48)
	margins.add_theme_constant_override("margin_top", 32)
	margins.add_theme_constant_override("margin_bottom", 40)
	margins.mouse_filter = Control.MOUSE_FILTER_IGNORE
	death_overlay.add_child(margins)

	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 10)
	column.mouse_filter = Control.MOUSE_FILTER_IGNORE
	margins.add_child(column)

	var title := Label.new()
	death_title_label = title
	title.text = "YOU DIED"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_font_size_override("font_size", 76)
	title.add_theme_constant_override("outline_size", 8)
	title.add_theme_color_override("font_outline_color", Color(0.0, 0.0, 0.0, 0.8))
	title.add_theme_color_override("font_color", Color(0.96, 0.30, 0.28))
	title.mouse_filter = Control.MOUSE_FILTER_IGNORE
	column.add_child(title)

	var subtitle := Label.new()
	subtitle.text = "Your character survives. Choose where to return."
	subtitle.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	subtitle.add_theme_font_size_override("font_size", 22)
	subtitle.add_theme_color_override("font_color", Color(0.95, 0.88, 0.86))
	subtitle.mouse_filter = Control.MOUSE_FILTER_IGNORE
	column.add_child(subtitle)

	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	spacer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	column.add_child(spacer)

	respawn_button = Button.new()
	respawn_button.text = " RESPAWN"
	respawn_button.icon = _respawn_icon()
	respawn_button.expand_icon = false
	respawn_button.custom_minimum_size = Vector2(280.0, 58.0)
	respawn_button.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	respawn_button.add_theme_font_size_override("font_size", 24)
	respawn_button.pressed.connect(_on_respawn_pressed)
	column.add_child(respawn_button)

	var hint := Label.new()
	hint.text = "Press Esc in the map to go back without respawning"
	hint.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	hint.add_theme_font_size_override("font_size", 14)
	hint.add_theme_color_override("font_color", Color(0.92, 0.80, 0.78, 0.85))
	hint.mouse_filter = Control.MOUSE_FILTER_IGNORE
	column.add_child(hint)

	death_map = Control.new()
	death_map.name = "DeathMap"
	death_map.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	death_map.visible = false
	death_map.mouse_filter = Control.MOUSE_FILTER_STOP
	death_overlay.add_child(death_map)

	var map_dim := ColorRect.new()
	map_dim.color = Color(0.01, 0.02, 0.03, 0.92)
	map_dim.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	map_dim.mouse_filter = Control.MOUSE_FILTER_IGNORE
	death_map.add_child(map_dim)

	death_map_viewport = SubViewport.new()
	death_map_viewport.name = "DeathMapViewport"
	death_map_viewport.size = Vector2i(1280, 720)
	death_map_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	death_map.add_child(death_map_viewport)

	death_map_camera = Camera3D.new()
	death_map_camera.name = "DeathMapCamera"
	death_map_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	death_map_camera.current = true
	death_map_viewport.add_child(death_map_camera)

	var map_texture := TextureRect.new()
	map_texture.texture = death_map_viewport.get_texture()
	map_texture.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	map_texture.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	map_texture.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_COVERED
	map_texture.mouse_filter = Control.MOUSE_FILTER_IGNORE
	death_map.add_child(map_texture)

	death_pins = DeathMapPins.new()
	death_pins.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	death_pins.mouse_filter = Control.MOUSE_FILTER_STOP
	death_pins.connect("waypoint_clicked", _on_death_pin_clicked)
	death_map.add_child(death_pins)

	var header := Label.new()
	header.text = "RESPAWN AT A WAYPOINT"
	header.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	header.add_theme_font_size_override("font_size", 30)
	header.add_theme_constant_override("outline_size", 6)
	header.add_theme_color_override("font_outline_color", Color(0.0, 0.0, 0.0, 0.85))
	header.set_anchors_preset(Control.PRESET_CENTER_TOP)
	header.offset_left = -320.0
	header.offset_right = 320.0
	header.offset_top = 22.0
	header.offset_bottom = 66.0
	header.mouse_filter = Control.MOUSE_FILTER_IGNORE
	death_map.add_child(header)

	var back := Button.new()
	back.text = "BACK"
	back.custom_minimum_size = Vector2(160.0, 44.0)
	back.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	back.offset_left = -80.0
	back.offset_right = 80.0
	back.offset_top = -64.0
	back.offset_bottom = -20.0
	back.name = "BackButton"
	back.pressed.connect(_on_death_map_back_pressed)
	death_map.add_child(back)


## Projected map pins. Positions come only from the server/content waypoint
## list; the control never derives or invents a point.
class DeathMapPins extends Control:
	signal waypoint_clicked(waypoint_id: String)

	const PIN_RADIUS := 15.0
	var camera: Camera3D
	var waypoints: Array = []
	var hovered := -1

	func set_data(new_camera: Camera3D, new_waypoints: Array) -> void:
		camera = new_camera
		waypoints = new_waypoints.duplicate(true)
		hovered = -1
		queue_redraw()

	func _pin_position(index: int) -> Vector2:
		if camera == null or index < 0 or index >= waypoints.size():
			return Vector2(-10000.0, -10000.0)
		var entry: Dictionary = waypoints[index]
		var values: Variant = entry.get("position", [])
		if typeof(values) != TYPE_ARRAY or (values as Array).size() != 3:
			return Vector2(-10000.0, -10000.0)
		var raw: Array = values
		var world := Vector3(float(raw[0]), float(raw[1]), float(raw[2]))
		if not world.is_finite():
			return Vector2(-10000.0, -10000.0)
		return camera.unproject_position(world)

	func _draw() -> void:
		for index in waypoints.size():
			var point := _pin_position(index)
			var entry: Dictionary = waypoints[index]
			var selected := index == hovered
			var colour := Color(0.36, 0.78, 1.0) if not selected else Color(0.75, 0.93, 1.0)
			draw_circle(point, PIN_RADIUS + (4.0 if selected else 0.0), Color(0.02, 0.10, 0.18, 0.82))
			draw_circle(point, PIN_RADIUS, colour)
			draw_arc(point, PIN_RADIUS + 6.0, 0.0, TAU, 32, Color(0.62, 0.90, 1.0, 0.9), 2.0)
			draw_string(
				ThemeDB.fallback_font,
				point + Vector2(-60.0, PIN_RADIUS + 24.0),
				String(entry.get("name", entry.get("id", "Waypoint"))),
				HORIZONTAL_ALIGNMENT_CENTER,
				120.0,
				16,
				Color(0.92, 0.97, 1.0)
			)

	func _gui_input(event: InputEvent) -> void:
		if event is InputEventMouseMotion:
			var next := _nearest(event.position)
			if next != hovered:
				hovered = next
				queue_redraw()
			return
		if event is InputEventMouseButton and event.pressed \
				and event.button_index == MOUSE_BUTTON_LEFT:
			var index := _nearest(event.position)
			if index >= 0:
				var entry: Dictionary = waypoints[index]
				waypoint_clicked.emit(String(entry.get("id", "")))
				accept_event()

	func _nearest(point: Vector2) -> int:
		var best := -1
		var best_distance := PIN_RADIUS * 2.0
		for index in waypoints.size():
			var distance := point.distance_to(_pin_position(index))
			if distance <= best_distance:
				best_distance = distance
				best = index
		return best


func _unhandled_input(event: InputEvent) -> void:
	if not is_death_map_visible():
		return
	var close := event.is_action_pressed("ui_cancel")
	if event is InputEventKey and event.pressed and not event.is_echo():
		close = close or event.physical_keycode == KEY_ESCAPE or event.keycode == KEY_ESCAPE
	if close:
		hide_death_map()
		get_viewport().set_input_as_handled()


# --- Pre-entry / connection status screens --------------------------------

## Stable-code rejection screen used before entry and by the online client.
## Incompatibility is handled by the caller (it exits for the launcher); see
## `PreEntryScreens` for which actions each code offers. Quit is always shown.
## A positive `exit_after` counts down on screen and then emits
## `status_quit_requested` by itself.
func show_status(title: String, message: String, can_retry := true, exit_after := 0.0) -> void:
	close_equipment()
	if status_overlay == null:
		return
	status_overlay.visible = true
	status_title_label.text = title
	_status_message = message
	status_message_label.text = message
	_status_exit_remaining = exit_after if exit_after > 0.0 else -1.0
	status_retry_button.visible = can_retry
	(status_retry_button if can_retry else status_quit_button).grab_focus()
	if death_overlay != null:
		death_overlay.visible = false
	crosshair.visible = false


func hide_status() -> void:
	_status_exit_remaining = -1.0
	if status_overlay != null:
		status_overlay.visible = false
	crosshair.visible = true


func _process(delta: float) -> void:
	if _status_exit_remaining < 0.0:
		return
	_status_exit_remaining -= delta
	if _status_exit_remaining <= 0.0:
		_status_exit_remaining = -1.0
		status_quit_requested.emit()
		return
	status_message_label.text = "%s\nClosing in %d…" % [_status_message, ceili(_status_exit_remaining)]


func is_status_visible() -> bool:
	return status_overlay != null and status_overlay.visible


func _build_status_screen() -> void:
	status_overlay = Control.new()
	status_overlay.name = "StatusOverlay"
	status_overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	status_overlay.visible = false
	status_overlay.mouse_filter = Control.MOUSE_FILTER_STOP
	_root.add_child(status_overlay)

	var dim := ColorRect.new()
	dim.color = Color(0.01, 0.02, 0.035, 0.92)
	dim.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	dim.mouse_filter = Control.MOUSE_FILTER_IGNORE
	status_overlay.add_child(dim)

	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	status_overlay.add_child(center)

	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", 16)
	column.custom_minimum_size = Vector2(560.0, 0.0)
	center.add_child(column)

	status_title_label = Label.new()
	status_title_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	status_title_label.add_theme_font_size_override("font_size", 46)
	status_title_label.add_theme_color_override("font_color", Color(0.94, 0.96, 1.0))
	column.add_child(status_title_label)

	status_message_label = Label.new()
	status_message_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	status_message_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	status_message_label.add_theme_font_size_override("font_size", 19)
	status_message_label.add_theme_color_override("font_color", Color(0.78, 0.84, 0.92))
	column.add_child(status_message_label)

	var buttons := HBoxContainer.new()
	buttons.alignment = BoxContainer.ALIGNMENT_CENTER
	buttons.add_theme_constant_override("separation", 18)
	column.add_child(buttons)

	status_retry_button = Button.new()
	status_retry_button.text = "RETRY"
	status_retry_button.custom_minimum_size = Vector2(160.0, 48.0)
	status_retry_button.pressed.connect(func() -> void: status_retry_requested.emit())
	buttons.add_child(status_retry_button)

	status_quit_button = Button.new()
	status_quit_button.text = "QUIT"
	status_quit_button.custom_minimum_size = Vector2(160.0, 48.0)
	status_quit_button.pressed.connect(func() -> void:
		_status_exit_remaining = -1.0
		status_quit_requested.emit()
	)
	buttons.add_child(status_quit_button)


# --- Equipment screen ------------------------------------------------------

func _build_equipment_screen() -> void:
	equipment_panel = Control.new()
	equipment_panel.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	equipment_panel.mouse_filter = Control.MOUSE_FILTER_STOP
	equipment_panel.visible = false
	_root.add_child(equipment_panel)

	var dim := ColorRect.new()
	dim.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	dim.color = Color(0.015, 0.02, 0.03, 0.82)
	dim.mouse_filter = Control.MOUSE_FILTER_STOP
	equipment_panel.add_child(dim)

	var margins := MarginContainer.new()
	margins.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	margins.add_theme_constant_override("margin_left", 36)
	margins.add_theme_constant_override("margin_right", 36)
	margins.add_theme_constant_override("margin_top", 24)
	margins.add_theme_constant_override("margin_bottom", 24)
	equipment_panel.add_child(margins)

	var page := VBoxContainer.new()
	page.add_theme_constant_override("separation", 12)
	margins.add_child(page)

	var header := HBoxContainer.new()
	header.add_theme_constant_override("separation", 18)
	page.add_child(header)

	var title := Label.new()
	title.text = "EQUIPMENT"
	title.add_theme_font_size_override("font_size", 30)
	title.add_theme_color_override("font_color", Color(0.93, 0.95, 0.99))
	header.add_child(title)

	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	header.add_child(spacer)

	equipment_health_label = Label.new()
	equipment_health_label.text = "HP 100 / 100"
	equipment_health_label.add_theme_font_size_override("font_size", 15)
	equipment_health_label.add_theme_color_override("font_color", Color(0.92, 0.94, 0.98))
	header.add_child(equipment_health_label)

	equipment_health_bar = ProgressBar.new()
	equipment_health_bar.custom_minimum_size = Vector2(220.0, 16.0)
	equipment_health_bar.max_value = 100.0
	equipment_health_bar.value = 100.0
	equipment_health_bar.show_percentage = false
	equipment_health_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var health_bg := StyleBoxFlat.new()
	health_bg.bg_color = Color(0.03, 0.04, 0.06, 0.9)
	var health_fill := StyleBoxFlat.new()
	health_fill.bg_color = Color(0.78, 0.20, 0.20)
	equipment_health_bar.add_theme_stylebox_override("background", health_bg)
	equipment_health_bar.add_theme_stylebox_override("fill", health_fill)
	header.add_child(equipment_health_bar)

	var hint := Label.new()
	hint.text = "I / Esc  close          double-click  equip / unequip"
	hint.add_theme_font_size_override("font_size", 13)
	hint.add_theme_color_override("font_color", Color(0.62, 0.68, 0.76, 0.9))
	header.add_child(hint)

	var columns := HBoxContainer.new()
	columns.size_flags_vertical = Control.SIZE_EXPAND_FILL
	columns.add_theme_constant_override("separation", 24)
	page.add_child(columns)

	equipment_left = VBoxContainer.new()
	equipment_left.custom_minimum_size = Vector2(260.0, 0.0)
	equipment_left.add_theme_constant_override("separation", 10)
	columns.add_child(equipment_left)

	var center := VBoxContainer.new()
	center.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	center.alignment = BoxContainer.ALIGNMENT_CENTER
	center.add_theme_constant_override("separation", 6)
	columns.add_child(center)

	var preview_label := Label.new()
	preview_label.text = "EQUIPPED APPEARANCE"
	preview_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	preview_label.add_theme_font_size_override("font_size", 13)
	preview_label.add_theme_color_override("font_color", Color(0.62, 0.70, 0.82))
	center.add_child(preview_label)

	var viewport_container := SubViewportContainer.new()
	viewport_container.custom_minimum_size = Vector2(340.0, 420.0)
	viewport_container.stretch = true
	viewport_container.size_flags_vertical = Control.SIZE_EXPAND_FILL
	viewport_container.mouse_filter = Control.MOUSE_FILTER_IGNORE
	center.add_child(viewport_container)

	equipment_preview_viewport = SubViewport.new()
	equipment_preview_viewport.size = Vector2i(340, 420)
	equipment_preview_viewport.transparent_bg = true
	equipment_preview_viewport.own_world_3d = true
	equipment_preview_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	viewport_container.add_child(equipment_preview_viewport)
	_build_preview_world()

	equipment_right = VBoxContainer.new()
	equipment_right.custom_minimum_size = Vector2(260.0, 0.0)
	equipment_right.add_theme_constant_override("separation", 10)
	columns.add_child(equipment_right)

	for slot in EQUIPMENT_LEFT_SLOTS:
		_add_equipment_slot(equipment_left, slot)
	for slot in EQUIPMENT_RIGHT_SLOTS:
		_add_equipment_slot(equipment_right, slot)

	var inventory_label := Label.new()
	inventory_label.text = "INVENTORY"
	inventory_label.add_theme_font_size_override("font_size", 15)
	inventory_label.add_theme_color_override("font_color", Color(0.72, 0.80, 0.92))
	page.add_child(inventory_label)

	var inventory_scroll := ScrollContainer.new()
	inventory_scroll.custom_minimum_size = Vector2(0.0, 132.0)
	inventory_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_AUTO
	inventory_scroll.vertical_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	page.add_child(inventory_scroll)

	equipment_inventory = HBoxContainer.new()
	equipment_inventory.add_theme_constant_override("separation", 10)
	equipment_inventory.size_flags_vertical = Control.SIZE_EXPAND_FILL
	inventory_scroll.add_child(equipment_inventory)

	equipment_status = Label.new()
	equipment_status.text = ""
	equipment_status.custom_minimum_size = Vector2(0.0, 26.0)
	equipment_status.add_theme_font_size_override("font_size", 15)
	equipment_status.add_theme_color_override("font_color", Color(0.96, 0.78, 0.42))
	page.add_child(equipment_status)


func _build_preview_world() -> void:
	var world_root := Node3D.new()
	world_root.name = "PreviewWorld"
	equipment_preview_viewport.add_child(world_root)

	var environment := Environment.new()
	environment.background_mode = Environment.BG_CLEAR_COLOR
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color(0.52, 0.58, 0.70)
	environment.ambient_light_energy = 1.2
	var world_environment := WorldEnvironment.new()
	world_environment.environment = environment
	world_root.add_child(world_environment)

	var key := DirectionalLight3D.new()
	key.rotation_degrees = Vector3(-24.0, 26.0, 0.0)
	key.light_energy = 1.6
	key.light_color = Color(1.0, 0.96, 0.90)
	world_root.add_child(key)

	var fill := DirectionalLight3D.new()
	fill.rotation_degrees = Vector3(-12.0, -140.0, 0.0)
	fill.light_energy = 0.55
	fill.light_color = Color(0.62, 0.74, 1.0)
	world_root.add_child(fill)

	var camera := Camera3D.new()
	camera.position = Vector3(0.0, 1.18, 3.25)
	camera.look_at_from_position(Vector3(0.0, 1.18, 3.25), Vector3(0.0, 1.0, 0.0), Vector3.UP)
	camera.fov = 38.0
	camera.current = true
	world_root.add_child(camera)

	equipment_preview = PlayerAppearanceScene.instantiate()
	world_root.add_child(equipment_preview)


func _add_equipment_slot(parent: VBoxContainer, slot: int) -> void:
	var label := Label.new()
	label.text = String(EQUIPMENT_SLOT_LABELS.get(slot, "SLOT"))
	label.add_theme_font_size_override("font_size", 12)
	label.add_theme_color_override("font_color", Color(0.62, 0.69, 0.80))
	parent.add_child(label)

	var holder := MarginContainer.new()
	holder.custom_minimum_size = Vector2(0.0, 58.0)
	parent.add_child(holder)
	equipment_slot_holders[slot] = holder


func is_equipment_open() -> bool:
	return equipment_panel != null and equipment_panel.visible


## Opens the character sheet for one local player. The normal HUD hides, but
## the world keeps running and the compact health bar stays visible.
func open_equipment(player: PlayerCharacter) -> void:
	if equipment_panel == null or player == null:
		return
	if equipment_player != null and is_instance_valid(equipment_player) \
		and equipment_player.equipment_changed.is_connected(_on_equipment_changed):
		equipment_player.equipment_changed.disconnect(_on_equipment_changed)
	equipment_player = player
	if not equipment_player.equipment_changed.is_connected(_on_equipment_changed):
		equipment_player.equipment_changed.connect(_on_equipment_changed)
	_equipment_status_override = ""
	_set_normal_hud_hidden(true)
	equipment_panel.visible = true
	refresh_equipment()


func close_equipment() -> void:
	if equipment_panel == null:
		return
	var was_open := equipment_panel.visible
	equipment_panel.visible = false
	if equipment_player != null and is_instance_valid(equipment_player) \
		and equipment_player.equipment_changed.is_connected(_on_equipment_changed):
		equipment_player.equipment_changed.disconnect(_on_equipment_changed)
	equipment_player = null
	_equipment_status_override = ""
	if was_open:
		_set_normal_hud_hidden(false)


## Rebuilds every slot card, the inventory, the preview, and the status line
## from the player's public equipment queries.
func refresh_equipment() -> void:
	if not is_equipment_open() or equipment_player == null \
		or not is_instance_valid(equipment_player):
		return
	for slot in EQUIPMENT_LEFT_SLOTS:
		_refresh_equipment_slot(slot)
	for slot in EQUIPMENT_RIGHT_SLOTS:
		_refresh_equipment_slot(slot)
	_refresh_inventory()
	_refresh_preview()
	_update_equipment_health()
	_update_equipment_status()


## Public HUD command: equip one inventory item for the open player.
func equip_equipment_item(item_id: String) -> void:
	if equipment_player == null or not is_instance_valid(equipment_player):
		return
	var result := equipment_player.equip_item(item_id)
	_equipment_status_override = "" if result.ok else result.message
	refresh_equipment()


## Public HUD command: clear one equipment slot for the open player.
func unequip_equipment_slot(slot: int) -> void:
	if equipment_player == null or not is_instance_valid(equipment_player):
		return
	var result := equipment_player.unequip_slot(slot)
	_equipment_status_override = "" if result.ok else result.message
	refresh_equipment()


func _on_equipment_changed() -> void:
	if is_equipment_open():
		refresh_equipment()


func _refresh_equipment_slot(slot: int) -> void:
	var holder := equipment_slot_holders.get(slot) as Control
	if holder == null:
		return
	for child in holder.get_children():
		holder.remove_child(child)
		child.queue_free()

	var equipment := equipment_player.get_equipment()
	var item_id := equipment.get_equipped_id(slot)
	if item_id.is_empty():
		var empty := Label.new()
		empty.text = "— empty —"
		empty.add_theme_font_size_override("font_size", 14)
		empty.add_theme_color_override("font_color", Color(0.48, 0.53, 0.60))
		empty.mouse_filter = Control.MOUSE_FILTER_IGNORE
		holder.add_child(empty)
		return

	var data := _item_card_data(item_id)
	var dimmed := slot == EquipmentDef.Slot.OFF_HAND and not equipment.is_off_hand_active()
	var card := EquipmentCard.new(
		item_id,
		String(data["name"]),
		slot,
		data["style"],
		data["primary"],
		data["secondary"],
		240.0,
		dimmed,
		bool(data["bow"])
	)
	card.double_clicked = _unequip_from_card
	holder.add_child(card)


func _refresh_inventory() -> void:
	for child in equipment_inventory.get_children():
		equipment_inventory.remove_child(child)
		child.queue_free()

	var equipment := equipment_player.get_equipment()
	var item_ids := equipment.get_inventory_ids()
	if item_ids.is_empty():
		var empty := Label.new()
		empty.text = PlayerEquipment.EMPTY_INVENTORY_MESSAGE
		empty.add_theme_font_size_override("font_size", 14)
		empty.add_theme_color_override("font_color", Color(0.60, 0.66, 0.74))
		equipment_inventory.add_child(empty)
		return

	for item_id in item_ids:
		var data := _item_card_data(item_id)
		var card := EquipmentCard.new(
			item_id,
			String(data["name"]),
			int(data["slot"]),
			data["style"],
			data["primary"],
			data["secondary"],
			INVENTORY_CARD_WIDTH,
			false,
			bool(data["bow"])
		)
		card.double_clicked = _equip_from_card
		equipment_inventory.add_child(card)


func _refresh_preview() -> void:
	if equipment_preview == null:
		return
	var equipment := equipment_player.get_equipment()
	var cosmetics: Array[EquipmentDef] = []
	for item in equipment.get_equipped_cosmetics():
		# The preview omits an inactive off-hand entirely; the in-world model
		# keeps the equipped node hidden so activity can be restored without a
		# rebuild.
		if item.slot == EquipmentDef.Slot.OFF_HAND and not equipment.is_off_hand_active():
			continue
		cosmetics.append(item)
	equipment_preview.set_body_color(equipment_player.get_body_color())
	equipment_preview.show_weapon(equipment.get_equipped_weapon())
	equipment_preview.set_cosmetics(cosmetics)


func _update_equipment_health() -> void:
	if equipment_health_bar == null or equipment_player == null:
		return
	var maximum := maxf(equipment_player.max_health, 1.0)
	var current := clampf(equipment_player.health, 0.0, maximum)
	equipment_health_bar.max_value = maximum
	equipment_health_bar.value = current
	equipment_health_label.text = "HP %d / %d" % [int(round(current)), int(round(maximum))]
	var fill := equipment_health_bar.get_theme_stylebox("fill") as StyleBoxFlat
	if fill != null:
		fill.bg_color = _health_color(current / maximum)


func _update_equipment_status() -> void:
	if equipment_status == null:
		return
	var text := _equipment_status_override
	if text.is_empty():
		text = equipment_player.get_equipment().get_status_message()
	if text.is_empty():
		var equipment := equipment_player.get_equipment()
		if equipment.get_inventory_ids().is_empty():
			text = PlayerEquipment.EMPTY_INVENTORY_MESSAGE
	equipment_status.text = text


func _equip_from_card(item_id: String) -> void:
	equip_equipment_item(item_id)


func _unequip_from_card(item_id: String) -> void:
	var equipment := equipment_player.get_equipment()
	var slot := equipment.get_equipped_slot(item_id)
	if slot >= 0:
		unequip_equipment_slot(slot)


func _item_card_data(item_id: String) -> Dictionary:
	var equipment := equipment_player.get_equipment()
	var resource := equipment.get_item_resource(item_id)
	var slot := equipment.get_item_slot(item_id)
	var display := equipment.get_item_name(item_id)
	var style: StringName = &""
	var primary := Color(0.62, 0.64, 0.70)
	var secondary := Color(0.32, 0.35, 0.42)
	var bow := false
	if resource is EquipmentDef:
		var item := resource as EquipmentDef
		style = item.visual_style
		primary = item.primary_color
		secondary = item.secondary_color
	elif resource is WeaponDef:
		var weapon := resource as WeaponDef
		bow = weapon.visual_style == WeaponDef.VisualStyle.BOW
		primary = Color(0.78, 0.82, 0.90)
		secondary = Color(0.38, 0.42, 0.50)
	return {
		"name": display,
		"slot": slot,
		"style": style,
		"primary": primary,
		"secondary": secondary,
		"bow": bow,
	}


## Hides every normal HUD widget while the character sheet is open. The compact
## health bar lives inside the sheet because the world keeps running.
func _set_normal_hud_hidden(hidden: bool) -> void:
	var widgets := [
		controls_label, local_name_label, health_label, health_bar,
		dodge_label, dodge_pips, crosshair, hotbar, aim_prompt,
		presence_panel, town_countdown_label,
	]
	if hidden:
		_equipment_normal_visibility.clear()
		for widget in widgets:
			if widget != null:
				_equipment_normal_visibility[widget] = widget.visible
				widget.visible = false
		return
	for widget in widgets:
		if widget != null:
			widget.visible = bool(_equipment_normal_visibility.get(widget, true))
	_equipment_normal_visibility.clear()
	if presence_panel != null:
		presence_panel.visible = not presence_rows.is_empty()
