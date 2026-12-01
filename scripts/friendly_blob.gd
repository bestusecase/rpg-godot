class_name FriendlyBlob
extends Node3D

## A non-combat spawn mascot. It bobs in place and shows a billboarded speech
## bubble. Everything is built from primitive meshes so it needs no art assets.

const Blockout = preload("res://scripts/blockout_kit.gd")

const BUBBLE_TEXT := "Eep!! They are murder town!!\nPlz help uwu..."
const BODY_COLOR := Color(0.56, 0.86, 0.74)
const BUBBLE_COLOR := Color(1.0, 0.97, 0.88, 0.97)
const BUBBLE_BORDER := Color(0.10, 0.08, 0.13, 0.96)

@export var bob_height := 0.07
@export var bob_speed := 2.0

var _time := 0.0
var _visual: Node3D
var _bubble: Node3D


func _ready() -> void:
	add_to_group("friendly_blob")
	_build_visual()
	_build_bubble()


func _process(delta: float) -> void:
	_time += delta
	if _visual != null:
		_visual.position.y = sin(_time * bob_speed) * bob_height
		var squash := 1.0 + sin(_time * bob_speed) * 0.02
		_visual.scale = Vector3(1.0 / squash, squash, 1.0 / squash)
	if _bubble != null:
		_bubble.position.y = 2.0 + sin(_time * bob_speed + 0.5) * 0.025


func _build_visual() -> void:
	_visual = Node3D.new()
	_visual.name = "Visual"
	add_child(_visual)

	var body := MeshInstance3D.new()
	body.name = "Body"
	var sphere := SphereMesh.new()
	sphere.radius = 0.5
	sphere.height = 0.9
	sphere.radial_segments = 24
	sphere.rings = 12
	body.mesh = sphere
	body.material_override = Blockout.solid_material(BODY_COLOR, 0.55)
	body.scale = Vector3(1.15, 0.95, 1.15)
	body.position.y = 0.45
	_visual.add_child(body)

	var eye_mat := Blockout.solid_material(Color(0.08, 0.09, 0.12), 0.35)
	var shine_mat := Blockout.solid_material(Color.WHITE, 0.2)
	for side in [-1.0, 1.0]:
		var eye := MeshInstance3D.new()
		var eye_mesh := SphereMesh.new()
		eye_mesh.radius = 0.085
		eye_mesh.height = 0.17
		eye.mesh = eye_mesh
		eye.material_override = eye_mat
		eye.position = Vector3(side * 0.16, 0.60, 0.52)
		_visual.add_child(eye)

		var shine := MeshInstance3D.new()
		var shine_mesh := SphereMesh.new()
		shine_mesh.radius = 0.028
		shine_mesh.height = 0.056
		shine.mesh = shine_mesh
		shine.material_override = shine_mat
		shine.position = Vector3(side * 0.16 + 0.03, 0.64, 0.59)
		_visual.add_child(shine)

	var mouth := MeshInstance3D.new()
	var mouth_mesh := SphereMesh.new()
	mouth_mesh.radius = 0.07
	mouth_mesh.height = 0.05
	mouth.mesh = mouth_mesh
	mouth.material_override = eye_mat
	mouth.scale = Vector3(1.0, 0.55, 0.4)
	mouth.position = Vector3(0.0, 0.43, 0.56)
	_visual.add_child(mouth)


func _build_bubble() -> void:
	_bubble = Node3D.new()
	_bubble.name = "SpeechBubble"
	_bubble.position = Vector3(0.0, 2.0, 0.0)
	add_child(_bubble)

	var texture := _rounded_texture()

	var border := Sprite3D.new()
	border.texture = texture
	border.pixel_size = 0.01
	border.scale = Vector3(2.45, 2.20, 1.0)
	border.modulate = BUBBLE_BORDER
	border.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	border.shaded = false
	border.no_depth_test = true
	border.render_priority = 8
	_bubble.add_child(border)

	var panel := Sprite3D.new()
	panel.texture = texture
	panel.pixel_size = 0.01
	panel.scale = Vector3(2.32, 2.00, 1.0)
	panel.modulate = BUBBLE_COLOR
	panel.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	panel.shaded = false
	panel.no_depth_test = true
	panel.render_priority = 9
	_bubble.add_child(panel)

	var label := Label3D.new()
	label.text = BUBBLE_TEXT
	label.font_size = 40
	label.pixel_size = 0.008
	label.width = 430.0
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	label.modulate = Color(0.14, 0.11, 0.17)
	label.outline_size = 0
	label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	label.no_depth_test = true
	label.render_priority = 10
	_bubble.add_child(label)


## A small white rounded rectangle used by both the bubble panel and its border.
func _rounded_texture() -> ImageTexture:
	var size := Vector2i(160, 80)
	var image := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBA8)
	image.fill(Color(0.0, 0.0, 0.0, 0.0))
	var radius := 20
	for y in range(size.y):
		for x in range(size.x):
			var dx := 0
			var dy := 0
			if x < radius:
				dx = radius - x
			elif x >= size.x - radius:
				dx = x - (size.x - radius - 1)
			if y < radius:
				dy = radius - y
			elif y >= size.y - radius:
				dy = y - (size.y - radius - 1)
			if dx * dx + dy * dy <= radius * radius:
				image.set_pixel(x, y, Color.WHITE)
	return ImageTexture.create_from_image(image)
