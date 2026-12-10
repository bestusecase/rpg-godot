extends SceneTree

## Prepares the two candidate packs used by the WSS synchronized-reload
## scenario. Run before the server starts:
##
##   godot --headless --path . -s res://tests/net/prepare_content_reload.gd \
##     -- --out-dir=/tmp/content-reload
##
## Pack A is a compatible scalar update: player_default max_health changes and
## the manifest version becomes 1.10.0. Pack B is well formed but requires
## protocol 2, so the server must keep it staged while every client stays on
## the previous compatible pack.

const BASE_MANIFEST := "res://content/manifest.json"
const PLAYER_SOURCE := "res://resources/tunables/player_default.tres"
const SHARED_RESOURCE_DIR := "user://content_reload_harness"
const VERSION_A := "1.10.0"
const VERSION_B := "2.0.0"

var out_dir := ""


func _init() -> void:
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--out-dir="):
			out_dir = argument.substr("--out-dir=".length())
	if out_dir.is_empty():
		_fail("missing --out-dir")
		return

	var data := _read_json(BASE_MANIFEST)
	if data.is_empty():
		_fail("cannot read the base manifest")
		return

	var resource_path := "%s/player_default.tres" % SHARED_RESOURCE_DIR
	var player: PlayerTunables = load(PLAYER_SOURCE)
	if player == null:
		_fail("cannot load player tunables")
		return
	var updated := player.duplicate(true)
	updated.max_health = 130.0
	updated.regen_per_second = 1.5
	DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path(resource_path.get_base_dir())
	)
	var save_error := ResourceSaver.save(updated, resource_path)
	if save_error != OK:
		_fail("cannot write %s (%s)" % [resource_path, error_string(save_error)])
		return

	var valid := data.duplicate(true)
	valid["content_version"] = VERSION_A
	for entry in valid["resources"]:
		if String(entry.get("id", "")) == "player_default":
			entry["path"] = resource_path
	var valid_manifest := "%s/pack-valid/content/manifest.json" % out_dir
	if not _write_json(valid_manifest, valid):
		return

	var incompatible := data.duplicate(true)
	incompatible["content_version"] = VERSION_B
	incompatible["compatibility"]["min_protocol_version"] = 2
	incompatible["compatibility"]["max_protocol_version"] = 2
	var incompatible_manifest := "%s/pack-incompatible/content/manifest.json" % out_dir
	if not _write_json(incompatible_manifest, incompatible):
		return

	print("CONTENT RELOAD PREP: PASS")
	quit(0)


func _read_json(path: String) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return {}
	var text := file.get_as_text()
	file.close()
	var parsed: Variant = JSON.parse_string(text)
	return parsed if typeof(parsed) == TYPE_DICTIONARY else {}


func _write_json(path: String, data: Dictionary) -> bool:
	var directory := path.get_base_dir()
	DirAccess.make_dir_recursive_absolute(directory)
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		_fail("cannot write %s (%s)" % [path, error_string(FileAccess.get_open_error())])
		return false
	file.store_string(JSON.stringify(data, "\t"))
	file.close()
	return true


func _fail(message: String) -> void:
	printerr("CONTENT RELOAD PREP FAIL: ", message)
	quit(1)
