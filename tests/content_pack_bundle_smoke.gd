extends Node

## Regression coverage for content packs read from a deployed project tree.
##
## A data-deploy pack mirrors the project: `content/manifest.json` plus the
## resources its `res://` paths name. This scenario proves the transport reads
## the pack's own bytes (not the checked-in copies) and that the server stages
## a writable install whose registry carries those bytes. An exported server
## depends on this because its PCK holds remapped/binary copies of the build's
## resources, not the newer pack.
##
## Run: godot --headless --path . res://tests/content_pack_bundle_smoke.tscn

const Bundle = preload("res://scripts/content/content_pack_bundle.gd")
const Store = preload("res://scripts/content/content_pack_store.gd")

const ROOT := "user://content_pack_bundle_smoke/root"
const CACHE := "user://content_pack_bundle_smoke/cache"
const RESOURCE_PATH := "res://resources/tunables/player_default.tres"
const SOURCE_RESOURCE := "res://resources/tunables/player_default.tres"
const UPDATED_HEALTH := 137.0

var failures: Array[String] = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_remove_tree("user://content_pack_bundle_smoke")
	_run()
	_remove_tree("user://content_pack_bundle_smoke")
	print("")
	if failures.is_empty():
		print("CONTENT PACK BUNDLE SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("CONTENT PACK BUNDLE SMOKE FAIL: ", failure)
		print("CONTENT PACK BUNDLE SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	var manifest_path := _write_pack()
	if manifest_path.is_empty():
		return

	var pack := Bundle.read_pack(manifest_path)
	_check(bool(pack.get("ok", false)), "a deployed pack reads from its own tree")
	if not bool(pack.get("ok", false)):
		return
	var files: Array = pack.get("files", [])
	_check(files.size() == 1, "the pack carries one resource")
	if files.is_empty():
		return
	var file: Dictionary = files[0]
	_check(String(file.get("path", "")) == RESOURCE_PATH, "the wire keeps the res:// path")
	_check(
		String(file.get("text", "")).contains("max_health = %s" % UPDATED_HEALTH),
		"the bundle carries the pack's value, not the checked-in copy"
	)
	_check(
		Bundle.fingerprint(String(pack.get("manifest_text", "")), files)
			== String(pack.get("fingerprint", "")),
		"the fingerprint covers the pack bytes"
	)

	var version := "9.9.9-bundle"
	var fingerprint := String(pack.get("fingerprint", ""))
	var installed := Bundle.install(
		version, fingerprint, String(pack.get("manifest_text", "")), files, CACHE
	)
	_check(bool(installed.get("ok", false)), "the pack installs into a writable cache")
	if not bool(installed.get("ok", false)):
		return
	var installed_manifest := String(installed.get("manifest_path", ""))
	var manifest_text := FileAccess.get_file_as_string(installed_manifest)
	_check(manifest_text.contains(CACHE), "the installed manifest names user:// files")

	_check_escape_is_refused()
	_check_partial_pack_falls_back()

	var staged := Store.new().stage(installed_manifest)
	_check(staged.is_staged(), "the installed pack validates through the store")
	if not staged.is_staged():
		for error in staged.errors:
			printerr("STAGE ERROR: ", error)
		return
	var tunables: PlayerTunables = staged.registry.get_player_tunables("player_default")
	_check(tunables != null, "the registry resolves the pack resource")
	_check(
		tunables != null and is_equal_approx(tunables.max_health, UPDATED_HEALTH),
		"the staged registry carries the pack's value"
	)


func _check_escape_is_refused() -> void:
	_write_text("user://content_pack_bundle_smoke/outside.tres", "secret")
	var path := "%s/content/escape.json" % ROOT
	_write_text(
		path,
		JSON.stringify({"resources": [{"path": "res://../outside.tres"}]})
	)
	var pack := Bundle.read_pack(path)
	_check(not bool(pack.get("ok", false)), "a pack cannot read outside its source root")


func _check_partial_pack_falls_back() -> void:
	var shared := "res://resources/skills/dash_attack.tres"
	var path := "%s/content/partial.json" % ROOT
	_write_text(
		path,
		JSON.stringify({
			"resources": [
				{"path": RESOURCE_PATH},
				{"path": shared},
			],
		})
	)
	var pack := Bundle.read_pack(path)
	_check(bool(pack.get("ok", false)), "a partial pack can share resources from its build")
	var files: Array = pack.get("files", [])
	_check(files.size() == 2, "the partial pack carries both entries")
	if files.size() == 2:
		_check(
			String((files[1] as Dictionary).get("path", "")) == shared
				and not String((files[1] as Dictionary).get("text", "")).is_empty(),
			"a missing mirror entry falls back to the build's res:// copy"
		)


func _write_pack() -> String:
	var text := FileAccess.get_file_as_string(SOURCE_RESOURCE)
	if text.is_empty():
		_check(false, "the source tunables file loads")
		return ""
	var updated := text.replace("max_health = 100.0", "max_health = %s" % UPDATED_HEALTH)
	var resource_path := "%s/resources/tunables/player_default.tres" % ROOT
	if not _write_text(resource_path, updated):
		return ""

	var manifest := {
		"content_schema_version": 1,
		"content_version": "9.9.9-bundle",
		"source_commit": "local",
		"compatibility": {
			"min_protocol_version": 1,
			"max_protocol_version": 1,
			"min_content_schema_version": 1,
			"max_content_schema_version": 1,
		},
		"resources": [
			{
				"id": "player_default",
				"type": "player_tunables",
				"path": RESOURCE_PATH,
				"references": [],
			},
		],
	}
	var manifest_path := "%s/content/manifest.json" % ROOT
	if not _write_text(manifest_path, JSON.stringify(manifest, "\t")):
		return ""
	return manifest_path


func _write_text(path: String, text: String) -> bool:
	var absolute := ProjectSettings.globalize_path(path)
	DirAccess.make_dir_recursive_absolute(absolute.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		_check(false, "could not write %s: %s" % [path, error_string(FileAccess.get_open_error())])
		return false
	file.store_string(text)
	file.close()
	return true


func _remove_tree(path: String) -> void:
	var absolute := ProjectSettings.globalize_path(path)
	var directory := DirAccess.open(absolute)
	if directory == null:
		return
	directory.list_dir_begin()
	while true:
		var name := directory.get_next()
		if name.is_empty():
			break
		if name == "." or name == "..":
			continue
		var child := absolute.path_join(name)
		if directory.current_is_dir():
			_remove_tree(ProjectSettings.localize_path(child))
		else:
			DirAccess.remove_absolute(child)
	directory.list_dir_end()
	DirAccess.remove_absolute(absolute)


func _check(condition: bool, message: String) -> void:
	if condition:
		print("PASS: ", message)
	else:
		failures.append(message)
		printerr("FAIL: ", message)
