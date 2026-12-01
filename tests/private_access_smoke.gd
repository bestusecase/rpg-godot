extends Node

## Guards the actor seams: test scripts must drive player and enemy behavior
## through intents, snapshots, and staging verbs, never through private fields.
## Test-fixture helpers (`town`, `arena`, `simulation`) are allowed because they
## build the world rather than an actor under test.
##
## Run: godot --headless --path . res://tests/private_access_smoke.tscn

const PATTERN := "\\b([A-Za-z_][A-Za-z0-9_]*)\\._([A-Za-z0-9_]+)"
const ALLOWED_OWNERS := ["town", "arena", "simulation"]

var failures: Array[String] = []


func _ready() -> void:
	_scan("res://tests")
	print("")
	if failures.is_empty():
		print("PRIVATE ACCESS SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("PRIVATE ACCESS SMOKE FAIL: ", failure)
		print("PRIVATE ACCESS SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _scan(dir_path: String) -> void:
	var dir := DirAccess.open(dir_path)
	if dir == null:
		failures.append("cannot open %s" % dir_path)
		return
	for file in dir.get_files():
		if file.ends_with(".gd"):
			_scan_file(dir_path.path_join(file))
	for subdir in dir.get_directories():
		_scan(dir_path.path_join(subdir))


func _scan_file(path: String) -> void:
	var text := FileAccess.get_file_as_string(path)
	var regex := RegEx.new()
	if regex.compile(PATTERN) != OK:
		failures.append("cannot compile private-access pattern")
		return
	for found in regex.search_all(text):
		var owner_name := found.get_string(1)
		if owner_name in ALLOWED_OWNERS:
			continue
		var line := text.substr(0, found.get_start()).count("\n") + 1
		failures.append(
			"%s:%d accesses private %s._%s"
			% [path, line, owner_name, found.get_string(2)]
		)
