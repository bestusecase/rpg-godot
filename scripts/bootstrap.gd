extends Node

## Chooses the real main scene for this process. Local play stays the town;
## the dedicated-server export tag always starts the headless server; explicit
## user arguments can select server or online-client mode from any binary.

const DEDICATED_SERVER_SCENE := preload("res://scenes/net/dedicated_server.tscn")
const NETWORK_CLIENT_SCENE := preload("res://scenes/net/network_client.tscn")
const TOWN_SCENE := "res://scenes/town.tscn"


func _ready() -> void:
	# The scene tree is still busy adding this scene during _ready; select the
	# real mode on the next idle step so change_scene can replace it cleanly.
	call_deferred("_enter_mode")


func _enter_mode() -> void:
	var arguments := OS.get_cmdline_user_args()
	# The BuildInfo autoload prints and exits; do not spin up a server or load
	# the town for an identity probe.
	if BuildInfo.PRINT_BUILD_INFO_ARG in arguments:
		return
	if _wants_client(arguments):
		get_tree().change_scene_to_packed(NETWORK_CLIENT_SCENE)
		return
	if OS.has_feature("dedicated_server") or _has_mode(arguments, ["--server", "--host"]):
		get_tree().change_scene_to_packed(DEDICATED_SERVER_SCENE)
		return
	get_tree().change_scene_to_file(TOWN_SCENE)


func _wants_client(arguments: PackedStringArray) -> bool:
	if _has_mode(arguments, ["--client"]):
		return true
	for argument in arguments:
		if argument.begins_with("--connect=") or argument.begins_with("--server-url="):
			return true
	return false


func _has_mode(arguments: PackedStringArray, modes: Array) -> bool:
	for argument in arguments:
		if argument in modes:
			return true
	return false
