class_name ContentPackBundle
extends RefCounted

## Wire transport for one validated content pack.
##
## The manifest and every `.tres` file it names travel together as one
## deterministic payload. A SHA-256 fingerprint covers the exact bytes, so a
## client can prove the received pack is the version the server advertised
## before it writes anything to disk. The bundle is base64 encoded and split
## into chunks that fit inside the protocol's 16 KiB message cap.
##
## Installing rewrites only resource paths:
## - manifest `path` fields become `user://` locations under the client's cache;
## - `ext_resource path="res://..."` references between bundled resources are
##   rewritten to the same cache locations, so a downloaded weapon still points
##   at the downloaded skill set and skills.
##
## Script paths and geometry stay `res://` because code and scenes are
## deploy-only. Validation after install runs through the same ContentRegistry
## path as a checked-in pack.

const ManifestReader = preload("res://scripts/content/content_manifest.gd")

## Base64 characters per chunk. The resulting JSON message stays well below
## NetProtocol.MAX_MESSAGE_BYTES even with the message envelope.
const CHUNK_CHARS := 6000
const CACHE_ROOT := "user://content_sync"


## Reads a manifest and every resource it references exactly as stored. The
## caller has normally validated the pack already; this is the transport view.
static func read_pack(manifest_path: String) -> Dictionary:
	var manifest_text := _read_text(manifest_path)
	if manifest_text.is_empty() and not FileAccess.file_exists(manifest_path):
		return {
			"ok": false,
			"error": "cannot read manifest %s" % manifest_path,
		}
	var source_root := _source_root(manifest_path)

	var parsed: Variant = JSON.parse_string(manifest_text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return {"ok": false, "error": "manifest %s is not a JSON object" % manifest_path}
	var data: Dictionary = parsed
	var resources: Variant = data.get("resources", [])
	if typeof(resources) != TYPE_ARRAY:
		return {"ok": false, "error": "manifest resources must be an array"}

	var files: Array[Dictionary] = []
	var seen: Dictionary = {}
	for entry in resources:
		if typeof(entry) != TYPE_DICTIONARY:
			continue
		var path := String((entry as Dictionary).get("path", ""))
		if path.is_empty() or seen.has(path):
			continue
		var source_path := _source_path(path, source_root)
		# A partial pack may override one resource (usually under user://) while
		# sharing the rest from its build. Prefer the pack root, then fall back.
		if not source_path.is_empty() and source_path != path \
				and not FileAccess.file_exists(source_path) \
				and FileAccess.file_exists(path):
			source_path = path
		var text := _read_text(source_path)
		if text.is_empty() and not FileAccess.file_exists(source_path):
			return {
				"ok": false,
				"error": "missing_dependency: %s (looked in %s)" % [path, source_path],
				"missing_path": path,
			}
		seen[path] = true
		files.append({"path": path, "text": text})

	var fingerprint := fingerprint(manifest_text, files)
	return {
		"ok": true,
		"manifest_text": manifest_text,
		"files": files,
		"fingerprint": fingerprint,
	}


## Stable SHA-256 over the manifest text and every resource text. Paths are
## included so a resource cannot be swapped for a different file silently.
static func fingerprint(manifest_text: String, files: Array) -> String:
	var context := HashingContext.new()
	context.start(HashingContext.HASH_SHA256)
	_update_length_prefixed(context, manifest_text)
	var ordered := files.duplicate()
	ordered.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return String(a.get("path", "")) < String(b.get("path", ""))
	)
	for entry in ordered:
		_update_length_prefixed(context, String(entry.get("path", "")))
		_update_length_prefixed(context, String(entry.get("text", "")))
	return context.finish().hex_encode()


static func fingerprint_manifest(manifest_path: String) -> String:
	var pack := read_pack(manifest_path)
	if not bool(pack.get("ok", false)):
		return ""
	return String(pack.get("fingerprint", ""))


## Encodes a pack as base64 chunks. Returns an empty array on an unreadable pack.
static func encode_chunks(manifest_text: String, files: Array) -> Array[String]:
	var payload := JSON.stringify({"manifest": manifest_text, "files": files})
	var encoded := Marshalls.utf8_to_base64(payload)
	var chunks: Array[String] = []
	var offset := 0
	while offset < encoded.length():
		chunks.append(encoded.substr(offset, CHUNK_CHARS))
		offset += CHUNK_CHARS
	if chunks.is_empty():
		chunks.append("")
	return chunks


static func decode_chunks(chunks: Array) -> Dictionary:
	var encoded := "".join(PackedStringArray(chunks))
	if encoded.is_empty():
		return {"ok": false, "error": "content pack is empty"}
	var payload := Marshalls.base64_to_utf8(encoded)
	var parsed: Variant = JSON.parse_string(payload)
	if typeof(parsed) != TYPE_DICTIONARY:
		return {"ok": false, "error": "content pack payload is not an object"}
	var data: Dictionary = parsed
	var manifest_text: Variant = data.get("manifest")
	var files: Variant = data.get("files")
	if typeof(manifest_text) != TYPE_STRING or typeof(files) != TYPE_ARRAY:
		return {"ok": false, "error": "content pack payload is missing manifest or files"}
	return {
		"ok": true,
		"manifest_text": String(manifest_text),
		"files": files,
	}


## Writes one received pack into the client cache and rewrites resource paths.
## The returned `manifest_path` can be passed straight to ContentPackStore.stage.
static func install(
	version: String,
	fingerprint_value: String,
	manifest_text: String,
	files: Array,
	cache_root: String = CACHE_ROOT
) -> Dictionary:
	var safe_version := _safe_name(version)
	var safe_fingerprint := fingerprint_value.substr(0, 16)
	if safe_version.is_empty() or safe_fingerprint.is_empty():
		return {"ok": false, "error": "content pack needs a version and fingerprint"}
	var root := cache_root if not cache_root.is_empty() else CACHE_ROOT
	var directory := "%s/%s_%s" % [root, safe_version, safe_fingerprint]
	_remove_tree(directory)

	var path_map: Dictionary = {}
	for entry in files:
		if typeof(entry) != TYPE_DICTIONARY:
			continue
		var original := String((entry as Dictionary).get("path", ""))
		if original.is_empty() or path_map.has(original):
			continue
		var relative := _relative_resource_path(original)
		if relative.is_empty():
			return {
				"ok": false,
				"error": "content pack path is not a res:// resource: %s" % original,
			}
		path_map[original] = "%s/files/%s" % [directory, relative]

	var errors := DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path("%s/files" % directory)
	)
	if errors != OK:
		return {"ok": false, "error": "cannot create content cache %s" % directory}

	# Resource files first: an ext_resource path must point at a file that is
	# already on disk when the registry loads the pack.
	for entry in files:
		if typeof(entry) != TYPE_DICTIONARY:
			continue
		var original := String((entry as Dictionary).get("path", ""))
		var local_path := String(path_map.get(original, ""))
		if local_path.is_empty():
			continue
		var text := String((entry as Dictionary).get("text", ""))
		for source_path in path_map:
			text = text.replace(
				'path="%s"' % String(source_path),
				'path="%s"' % String(path_map[source_path])
			)
		var write_error := _write_text(local_path, text)
		if write_error != OK:
			return {
				"ok": false,
				"error": "cannot write %s (%s)" % [local_path, error_string(write_error)],
			}

	var parsed: Variant = JSON.parse_string(manifest_text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return {"ok": false, "error": "content manifest is not a JSON object"}
	var manifest: Dictionary = parsed
	var resources: Variant = manifest.get("resources", [])
	if typeof(resources) == TYPE_ARRAY:
		for entry in resources:
			if typeof(entry) != TYPE_DICTIONARY:
				continue
			var resource_entry: Dictionary = entry
			var original := String(resource_entry.get("path", ""))
			if path_map.has(original):
				resource_entry["path"] = String(path_map[original])
	var manifest_path := "%s/manifest.json" % directory
	var manifest_error := _write_text(manifest_path, JSON.stringify(manifest, "\t"))
	if manifest_error != OK:
		return {
			"ok": false,
			"error": "cannot write %s (%s)" % [manifest_path, error_string(manifest_error)],
		}
	return {
		"ok": true,
		"manifest_path": manifest_path,
		"directory": directory,
		"files": path_map.size(),
	}


## A deployed pack mirrors the project root: its manifest lives at
## `<root>/content/manifest.json` and its resources keep `res://` paths under
## `<root>`. Deriving that root lets an exported server read the pack's files
## instead of the remapped/binary copies embedded in its PCK. For the
## checked-in pack the root is `res://` itself, so this is a no-op.
static func _source_root(manifest_path: String) -> String:
	var content_directory := manifest_path.get_base_dir()
	if content_directory.get_file() != "content":
		return ""
	return content_directory.get_base_dir()


static func _source_path(path: String, source_root: String) -> String:
	if source_root.is_empty() or not path.begins_with("res://"):
		return path
	var relative := _safe_relative(path.trim_prefix("res://"))
	if relative.is_empty():
		return ""
	return source_root.path_join(relative)


static func _read_text(path: String) -> String:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ""
	var text := file.get_as_text()
	file.close()
	return text


static func _write_text(path: String, text: String) -> Error:
	var parent := path.get_base_dir()
	if not parent.is_empty():
		DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(parent))
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return FileAccess.get_open_error()
	file.store_string(text)
	file.close()
	return OK


static func _relative_resource_path(path: String) -> String:
	if path.begins_with("res://"):
		return _safe_relative(path.trim_prefix("res://"))
	if path.begins_with("user://"):
		# A candidate staged by a local worker can live under user://; keep its
		# relative shape inside the receiving client's own cache.
		var relative := _safe_relative(path.trim_prefix("user://"))
		return "" if relative.is_empty() else "_user/%s" % relative
	return ""


## A pack must never reach outside the tree it was installed from. Normalize
## separators and reject absolute or escaping paths before a read or write.
static func _safe_relative(path: String) -> String:
	var normalized := path.replace("\\", "/")
	if normalized.begins_with("/"):
		return ""
	var simplified := normalized.simplify_path()
	if simplified.is_absolute_path() or simplified == ".." or simplified.begins_with("../"):
		return ""
	return simplified


static func _safe_name(value: String) -> String:
	var result := ""
	for index in value.length():
		var character := value.substr(index, 1)
		if character.to_lower() != character.to_upper():
			result += character.to_lower()
		elif character >= "0" and character <= "9":
			result += character
		elif character in ["-", "_", "."]:
			result += character
	return result.strip_edges().trim_prefix(".").trim_suffix(".")


static func _update_length_prefixed(context: HashingContext, value: String) -> void:
	var bytes := value.to_utf8_buffer()
	context.update(str(bytes.size()).to_utf8_buffer())
	context.update(PackedByteArray([0]))
	context.update(bytes)


static func _remove_tree(path: String) -> void:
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
