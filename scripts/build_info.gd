extends Node

## Stable build identity for every exported binary.
##
## The dedicated-server export sets the `dedicated_server` feature tag, so the
## same project can report which binary started without duplicating scenes.
##
## Usage from a build:
##   ./rpg-godot-server.x86_64 --headless -- --print-build-info
##   ./rpg-godot.x86_64 --headless -- --print-build-info

const BUILD_VERSION := "0.1.3"
const PROTOCOL_VERSION := 1

const MODE_CLIENT := "client"
const MODE_DEDICATED_SERVER := "dedicated_server"

const PRINT_BUILD_INFO_ARG := "--print-build-info"


func _enter_tree() -> void:
	if not PRINT_BUILD_INFO_ARG in OS.get_cmdline_user_args():
		return
	print_build_info()
	get_tree().quit(0)


func build_mode() -> String:
	return MODE_DEDICATED_SERVER if OS.has_feature("dedicated_server") else MODE_CLIENT


func print_build_info() -> void:
	# One line, stable prefix, JSON body: easy for CI and launchers to parse
	# without a dependency on Godot's version banner.
	print(
		"RPG_GODOT_BUILD ",
		JSON.stringify({
			"build": BUILD_VERSION,
			"protocol": PROTOCOL_VERSION,
			"mode": build_mode(),
			"engine": Engine.get_version_info()["string"],
		})
	)
