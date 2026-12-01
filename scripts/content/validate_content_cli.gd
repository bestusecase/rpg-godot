extends SceneTree

## Headless CI/deploy-worker entry point for content validation.
##
## Usage:
##   godot --headless --path . -s res://scripts/content/validate_content_cli.gd
##   godot --headless --path . -s res://scripts/content/validate_content_cli.gd \
##       -- --manifest=res://path/to/manifest.json
##
## Exits 0 only when the pack fully validates. A deploy worker should use
## ContentPackStore so it can stage the candidate, inspect the same Result, and
## activate or roll back through the validated path.

const ContentRegistryScript = preload("res://scripts/content/content_registry.gd")
const DEFAULT_MANIFEST := "res://content/manifest.json"


func _init() -> void:
	var manifest_path := DEFAULT_MANIFEST
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--manifest="):
			manifest_path = argument.trim_prefix("--manifest=")

	var result = ContentRegistryScript.load_and_validate(manifest_path)
	if result.is_valid():
		print("CONTENT VALIDATION: PASS")
		print(result.registry.describe())
		quit(0)
		return

	for error in result.errors:
		printerr("CONTENT VALIDATION ERROR: ", error)
	if result.failure == ContentRegistryScript.Failure.INCOMPATIBLE:
		print("CONTENT VALIDATION: INCOMPATIBLE")
	else:
		print("CONTENT VALIDATION: FAIL")
	quit(1)
