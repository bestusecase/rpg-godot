class_name Hud
extends CanvasLayer

## Minimal testing HUD: player health, a five-slot skill hotbar, centre
## reticle, and the death/clear overlay. Built in code so it is easy to
## replace later.

const SLOT_SIZE := 64.0
const SLOT_GAP := 8.0
const SLOT_COUNT := 5
const SLOT_TOTAL_HEIGHT := 84.0
const BAR_BOTTOM_MARGIN := 24.0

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
## Local character sheet opened with I. The HUD always constructs it, but only
## the local presentation layer binds a player; network clients never show it.
var equipment_screen: EquipmentScreen
var equipment_open := false

var _root: Control
var _equipment_player: PlayerCharacter
var _hidden_for_equipment: Array[Control] = []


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

	equipment_screen = EquipmentScreen.new()
	_root.add_child(equipment_screen)
	_hidden_for_equipment = [
		controls_label,
		local_name_label,
		health_label,
		health_bar,
		dodge_label,
		dodge_pips,
		crosshair,
		aim_prompt,
	]


## Binds the local character sheet to a player. Called only by the local
## presentation layer; there is no network path.
func bind_equipment(player: PlayerCharacter) -> void:
	if equipment_screen == null or player == null:
		return
	_equipment_player = player
	equipment_screen.setup(player)


func is_equipment_open() -> bool:
	return equipment_open


func open_equipment() -> void:
	if equipment_screen == null or _equipment_player == null \
		or not is_instance_valid(_equipment_player):
		return
	if equipment_open:
		return
	equipment_open = true
	equipment_screen.visible = true
	equipment_screen.move_to_front()
	_set_normal_hud_visible(false)
	equipment_screen.refresh(true)


func close_equipment() -> void:
	if equipment_screen == null or not equipment_open:
		return
	equipment_open = false
	equipment_screen.visible = false
	equipment_screen.clear_status()
	_set_normal_hud_visible(true)
	if aim_prompt != null:
		aim_prompt.visible = false


func refresh_equipment() -> void:
	if equipment_screen != null:
		equipment_screen.refresh(false)


func equip_item(item_id: StringName) -> EquipmentResult:
	if equipment_screen == null:
		return EquipmentResult.failure(
			EquipmentResult.Code.NOT_OWNED, "No local character is bound."
		)
	return equipment_screen.equip_item(item_id)


func unequip_slot(slot: int) -> EquipmentResult:
	if equipment_screen == null:
		return EquipmentResult.failure(
			EquipmentResult.Code.NOT_OWNED, "No local character is bound."
		)
	return equipment_screen.unequip_slot(slot)


func _set_normal_hud_visible(visible_state: bool) -> void:
	for widget in _hidden_for_equipment:
		if widget == null:
			continue
		if widget == crosshair and overlay != null and overlay.visible:
			widget.visible = false
		else:
			widget.visible = visible_state
	if hotbar != null:
		hotbar.visible = visible_state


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
	hotbar.visible = not equipment_open
	_root.add_child(hotbar)

	for i in range(SLOT_COUNT):
		var definition: SkillDef = null
		if skill_set != null and i < skill_set.skills.size():
			definition = skill_set.skills[i]
		var slot := SkillSlot.new(i, definition)
		hotbar.add_child(slot)
		skill_slots.append(slot)

	# The end overlay is built first; keep it above the hotbar when shown, but
	# the open equipment sheet still owns the screen until it closes.
	overlay.move_to_front()
	if equipment_open and equipment_screen != null:
		equipment_screen.move_to_front()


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
	if equipment_screen != null:
		equipment_screen.set_health(current, maximum)
	if health_bar == null:
		return
	health_bar.max_value = maximum
	health_bar.value = current
	health_label.text = "HP %d / %d" % [int(round(current)), int(round(maximum))]
	var ratio := current / maxf(maximum, 1.0)
	if ratio > 0.5:
		health_fill_style.bg_color = Color(0.30, 0.72, 0.38)
	elif ratio > 0.25:
		health_fill_style.bg_color = Color(0.86, 0.60, 0.18)
	else:
		health_fill_style.bg_color = Color(0.80, 0.18, 0.18)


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
	crosshair.visible = not equipment_open
