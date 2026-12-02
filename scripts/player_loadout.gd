class_name PlayerLoadout
extends RefCounted

## Standalone save/load seam for the equipped weapon.
##
## The persisted form contains one stable content ID only:
## `{"equipped_weapon_id": "greatsword"}`. It never contains `res://` paths,
## Resource objects, instance IDs, display names, weapon lists, or derived
## skill-set IDs. The weapon list and its content order stay content-defined, so
## they are resolved from the active ContentRegistry rather than saved.
##
## Restoring is all-or-nothing. The equipped ID is resolved against the
## candidate weapon list before the player changes anything; unknown, padded,
## wrong-type, or path-like references leave the player exactly as it was.

const EQUIPPED_WEAPON_ID_KEY := "equipped_weapon_id"

## Stable ID of the weapon the player had equipped when captured.
var equipped_weapon_id := ""

## Human-readable reasons from the last validation. Empty when valid.
var errors: Array[String] = []

var _read_errors: Array[String] = []


## Serializes only the required stable string ID.
func to_dictionary() -> Dictionary:
	return {EQUIPPED_WEAPON_ID_KEY: String(equipped_weapon_id)}


## Rebuilds a loadout from saved data. Structural problems are recorded in
## `errors` and surface from `resolve()`; no registry is touched here.
static func from_dictionary(data: Dictionary) -> PlayerLoadout:
	var loadout := PlayerLoadout.new()
	var raw_equipped: Variant = data.get(EQUIPPED_WEAPON_ID_KEY)
	if _is_id_variant(raw_equipped):
		loadout.equipped_weapon_id = String(raw_equipped)
	else:
		loadout._read_errors.append(
			"saved loadout equipped_weapon_id must be a stable-ID string"
		)
	return loadout


## Resolves the saved equipped ID against `weapon_ids` through `registry`.
## Returns null unless validation succeeds, so callers cannot partially equip a
## corrupt save. This is the only place validation resolves references.
func resolve(
	registry: ContentRegistry, weapon_ids: Array
) -> ContentRegistry.WeaponLoadout:
	errors = _read_errors.duplicate()
	_validate_structure()
	if not errors.is_empty():
		return null
	if registry == null:
		errors.append("saved loadout needs a validated ContentRegistry")
		return null
	if weapon_ids.is_empty():
		errors.append("saved loadout needs at least one candidate weapon")
		return null

	var resolved := registry.resolve_weapon_loadout(weapon_ids, equipped_weapon_id)
	if not resolved.is_valid():
		errors.append_array(resolved.errors)
		return null
	return resolved


func validate(registry: ContentRegistry, weapon_ids: Array) -> bool:
	return resolve(registry, weapon_ids) != null


func is_valid(registry: ContentRegistry, weapon_ids: Array) -> bool:
	return validate(registry, weapon_ids)


func error_text() -> String:
	return "\n".join(PackedStringArray(errors))


func _validate_structure() -> void:
	if equipped_weapon_id.is_empty():
		errors.append("saved loadout equipped_weapon_id is empty")
		return
	if equipped_weapon_id != equipped_weapon_id.strip_edges():
		errors.append(
			"saved loadout equipped_weapon_id must not have leading or trailing whitespace"
		)
	if not ContentManifest.is_valid_stable_id(equipped_weapon_id):
		errors.append(
			(
				"saved loadout equipped_weapon_id '%s' is not a valid stable ID"
				% equipped_weapon_id
			)
		)


static func _is_id_variant(value: Variant) -> bool:
	return typeof(value) == TYPE_STRING or typeof(value) == TYPE_STRING_NAME
