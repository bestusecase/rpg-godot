extends CanvasLayer

## Minimal testing HUD: player health, dash cooldown, centre reticle, and the
## death/clear overlay. Built in code so it is easy to replace later.

var health_bar: ProgressBar
var health_label: Label
var health_fill_style: StyleBoxFlat
var dash_bar: ProgressBar
var dash_label: Label
var dash_fill_style: StyleBoxFlat
var overlay: Control
var title_label: Label
var subtitle_label: Label
var crosshair: ColorRect
var controls_label: Label


func _ready() -> void:
	layer = 10
	_build()


func _build() -> void:
	var root := Control.new()
	root.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(root)

	controls_label = Label.new()
	controls_label.text = "LMB  combo      SHIFT  dodge / hold to sprint      1  dash attack      ESC  free cursor"
	controls_label.position = Vector2(24, 18)
	controls_label.add_theme_font_size_override("font_size", 15)
	controls_label.add_theme_color_override("font_color", Color(0.78, 0.81, 0.88, 0.85))
	controls_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	root.add_child(controls_label)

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
	root.add_child(health_label)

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
	root.add_child(health_bar)

	dash_label = Label.new()
	dash_label.text = "DASH ATTACK — READY"
	dash_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	dash_label.anchor_left = 1.0
	dash_label.anchor_top = 1.0
	dash_label.anchor_right = 1.0
	dash_label.anchor_bottom = 1.0
	dash_label.offset_left = -344.0
	dash_label.offset_top = -92.0
	dash_label.offset_right = -24.0
	dash_label.offset_bottom = -68.0
	dash_label.add_theme_font_size_override("font_size", 16)
	dash_label.add_theme_color_override("font_color", Color(0.75, 0.88, 0.95))
	dash_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	root.add_child(dash_label)

	dash_bar = ProgressBar.new()
	dash_bar.max_value = 100.0
	dash_bar.value = 100.0
	dash_bar.show_percentage = false
	dash_bar.anchor_left = 1.0
	dash_bar.anchor_top = 1.0
	dash_bar.anchor_right = 1.0
	dash_bar.anchor_bottom = 1.0
	dash_bar.offset_left = -264.0
	dash_bar.offset_top = -64.0
	dash_bar.offset_right = -24.0
	dash_bar.offset_bottom = -36.0
	dash_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var dash_bg := StyleBoxFlat.new()
	dash_bg.bg_color = Color(0.03, 0.04, 0.06, 0.9)
	dash_bg.corner_radius_top_left = 3
	dash_bg.corner_radius_top_right = 3
	dash_bg.corner_radius_bottom_left = 3
	dash_bg.corner_radius_bottom_right = 3
	dash_fill_style = StyleBoxFlat.new()
	dash_fill_style.bg_color = Color(0.30, 0.72, 0.85)
	dash_fill_style.corner_radius_top_left = 3
	dash_fill_style.corner_radius_top_right = 3
	dash_fill_style.corner_radius_bottom_left = 3
	dash_fill_style.corner_radius_bottom_right = 3
	dash_bar.add_theme_stylebox_override("background", dash_bg)
	dash_bar.add_theme_stylebox_override("fill", dash_fill_style)
	root.add_child(dash_bar)

	crosshair = ColorRect.new()
	crosshair.color = Color(0.95, 0.97, 1.0, 0.7)
	crosshair.set_anchors_preset(Control.PRESET_CENTER)
	crosshair.offset_left = -2.0
	crosshair.offset_top = -2.0
	crosshair.offset_right = 2.0
	crosshair.offset_bottom = 2.0
	crosshair.mouse_filter = Control.MOUSE_FILTER_IGNORE
	root.add_child(crosshair)

	overlay = Control.new()
	overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	overlay.visible = false
	overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	root.add_child(overlay)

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


func set_health(current: float, maximum: float) -> void:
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


func set_dash_state(ratio: float, remaining: float) -> void:
	if dash_bar == null:
		return
	dash_bar.value = clampf(ratio, 0.0, 1.0) * 100.0
	if ratio >= 0.999:
		dash_label.text = "DASH ATTACK — READY"
		dash_fill_style.bg_color = Color(0.30, 0.72, 0.85)
	else:
		dash_label.text = "DASH ATTACK — %.1fs" % remaining
		dash_fill_style.bg_color = Color(0.32, 0.38, 0.46)


func show_end(title: String, color: Color) -> void:
	overlay.visible = true
	title_label.text = title
	title_label.add_theme_color_override("font_color", color)
	subtitle_label.text = "Press R to reload"
	crosshair.visible = false
