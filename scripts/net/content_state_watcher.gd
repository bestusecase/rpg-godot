class_name ContentStateWatcher
extends RefCounted

## Reads the data-deploy worker's `state.json` (#106) and reports when the
## active pack pointer changes.
##
## The worker owns validation and monotonic activation. The game server only
## follows the pointer: it asks ContentSyncServer to stage the pack at
## `<active.path>/content/manifest.json`, then negotiates it with connected
## clients before publishing. A malformed or missing state document never
## changes the live pack.

var state_path := ""
var poll_interval_ms := 1000

var _last_poll_ms := -1000000000
var _last_version := ""
var _last_error := ""


func _init(path: String = "", interval_ms: int = 1000) -> void:
	state_path = path
	poll_interval_ms = maxi(100, interval_ms)


## Polls at most once per interval. Returns an empty dictionary until the
## worker publishes a different active version. A result with `ok:false`
## describes a pointer that could not be read; the caller logs and keeps the
## current pack.
func poll(now_ms: int) -> Dictionary:
	if state_path.is_empty():
		return {}
	if now_ms - _last_poll_ms < poll_interval_ms:
		return {}
	_last_poll_ms = now_ms

	var file := FileAccess.open(state_path, FileAccess.READ)
	if file == null:
		return _error("cannot read %s" % state_path)
	var text := file.get_as_text()
	file.close()

	var parsed: Variant = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return _error("state document is not a JSON object")
	var document: Dictionary = parsed
	var active_value: Variant = document.get("active")
	if typeof(active_value) != TYPE_DICTIONARY:
		return {}
	var active: Dictionary = active_value
	var version := String(active.get("version", ""))
	var pack_path := String(active.get("path", ""))
	if version.is_empty() or pack_path.is_empty():
		return _error("active pack has no version or path")
	if version == _last_version:
		return {}
	_last_version = version
	_last_error = ""
	return {
		"ok": true,
		"version": version,
		"commit": String(active.get("commit", "")),
		"path": pack_path,
		"manifest_path": pack_path.path_join("content/manifest.json"),
	}


func latest_error() -> String:
	return _last_error


func reset() -> void:
	_last_version = ""
	_last_error = ""
	_last_poll_ms = -1000000000


func _error(message: String) -> Dictionary:
	_last_error = message
	return {"ok": false, "error": message}
