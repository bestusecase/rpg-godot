class_name PlayerLoadout
extends RefCounted

## Standalone save/load seam for equipped weapon references.
##
## The serialized form contains stable content IDs only: no `res://` paths,
## Resource objects, instance IDs, or display names. A later persistence ticket
## can store `to_dictionary()` and rebuild the equipment through
## `PlayerCharacter.restore_loadout(loadout, registry)`.
##
## Restoring is all-or-nothing. Every weapon ID, the equipped selection, and the
## optional skill-set ID are resolved through one validated ContentRegistry
## before the player changes its weapons. Unknown or wrong-type references leave
## the player exactly as it was.

const EQUIPPED_WEAPON_ID_KEY := "equipped_weapon_id"
const WEAPON_IDS_KEY := "weapon_ids"
const SKILL_SET_ID_KEY := "skill_set_id"

## Ordered stable weapon IDs. Index order matches the player's swap order.
var weapon_ids: Array[String] = []
## Stable ID of the weapon the player had equipped when captured.
var equipped_weapon_id := ""
## Stable ID of the active weapon skill set. This is implied by the equipped
## weapon but is captured so a saved reference can be validated for type and
## consistency.
var skill_set_id := ""

## Human-readable reasons from the last validation. Empty when valid.
var errors: Array[String] = []

var _read_errors: Array[String] = []


## Serializes only stable string IDs. The returned dictionary is safe for JSON
## and contains no resource paths, object references, or engine instance IDs.
func to_dictionary() -> Dictionary:
	var ids: Array[String] = []
	for id in weapon_ids:
		ids.append(String(id))
	return {
		EQUIPPED_WEAPON_ID_KEY: String(equipped_weapon_id),
		WEAPON_IDS_KEY: ids,
		SKILL_SET_ID_KEY: String(skill_set_id),
	}


## Rebuilds a loadout from saved data. Structural problems are recorded in
## `errors` and surface from `validate()`; no registry is touched here.
static func from_dictionary(data: Dictionary) -> PlayerLoadout:
	var loadout := PlayerLoadout.new()

	var raw_equipped: Variant = data.get(EQUIPPED_WEAPON_ID_KEY)
	if _is_id_variant(raw_equipped):
		loadout.equipped_weapon_id = String(raw_equipped)
	else:
		loadout._read_errors.append(
			"saved loadout equipped_weapon_id must be a stable-ID string"
		)

	var raw_ids: Variant = data.get(WEAPON_IDS_KEY)
	if typeof(raw_ids) == TYPE_ARRAY:
		var saved_ids: Array = raw_ids
		for index in saved_ids.size():
			var value: Variant = saved_ids[index]
			if _is_id_variant(value):
				loadout.weapon_ids.append(String(value))
			else:
				loadout._read_errors.append(
					"saved loadout weapon_ids[%d] must be a stable-ID string" % index
				)
	else:
		loadout._read_errors.append("saved loadout weapon_ids must be an array")

	var raw_skill_set: Variant = data.get(SKILL_SET_ID_KEY, "")
	if _is_id_variant(raw_skill_set):
		loadout.skill_set_id = String(raw_skill_set)
	elif raw_skill_set != null:
		loadout._read_errors.append(
			"saved loadout skill_set_id must be a stable-ID string"
		)

	return loadout


## Validates structure and every reference through `registry`. Safe to call
## repeatedly; `errors` describes the current result.
func validate(registry: ContentRegistry) -> bool:
	errors = _read_errors.duplicate()
	_validate_structure()
	if errors.is_empty():
		_validate_references(registry)
	return errors.is_empty()


func is_valid(registry: ContentRegistry) -> bool:
	return validate(registry)


func error_text() -> String:
	return "\n".join(PackedStringArray(errors))


## Resolves the loadout into concrete WeaponDefs. Returns null unless validation
## succeeds, so callers cannot partially equip a corrupt save.
func resolve(registry: ContentRegistry) -> ContentRegistry.WeaponLoadout:
	if not validate(registry):
		return null
	var resolved := registry.resolve_weapon_loadout(weapon_ids, equipped_weapon_id)
	if not resolved.is_valid():
		errors.append_array(resolved.errors)
		return null
	return resolved


func _validate_structure() -> void:
	if weapon_ids.is_empty():
		errors.append("saved loadout must contain at least one weapon")

	var seen: Dictionary = {}
	for index in weapon_ids.size():
		var raw_id := String(weapon_ids[index])
		var id := raw_id.strip_edges()
		if id.is_empty():
			errors.append("saved loadout weapon_ids[%d] is empty" % index)
			continue
		if not _is_valid_stable_id(id):
			errors.append(
				"saved loadout weapon_ids[%d] '%s' is not a valid stable ID"
				% [index, raw_id]
			)
			continue
		if seen.has(id):
			errors.append("saved loadout weapon '%s' is duplicated" % id)
		seen[id] = true

	var equipped := equipped_weapon_id.strip_edges()
	if equipped.is_empty():
		errors.append("saved loadout equipped_weapon_id is empty")
	elif not _is_valid_stable_id(equipped):
		errors.append(
			"saved loadout equipped_weapon_id '%s' is not a valid stable ID" % equipped
		)
	elif not seen.has(equipped):
		errors.append(
			"saved loadout equipped weapon '%s' is not in weapon_ids" % equipped
		)


func _validate_references(registry: ContentRegistry) -> void:
	if registry == null:
		errors.append("saved loadout needs a validated ContentRegistry")
		return

	var resolved := registry.resolve_weapon_loadout(weapon_ids, equipped_weapon_id)
	if not resolved.is_valid():
		errors.append_array(resolved.errors)
		return

	var saved_set_id := skill_set_id.strip_edges()
	if saved_set_id.is_empty():
		return
	if not _is_valid_stable_id(saved_set_id):
		errors.append(
			"saved loadout skill_set_id '%s' is not a valid stable ID" % saved_set_id
		)
		return

	var set_type := registry.get_id_type(saved_set_id)
	if set_type.is_empty():
		errors.append("saved loadout skill_set_id '%s' is not registered" % saved_set_id)
		return
	if set_type != "weapon_skill_set":
		errors.append(
			(
				"saved loadout skill_set_id '%s' is a %s, expected 'weapon_skill_set'"
				% [saved_set_id, set_type]
			)
		)
		return

	var active_weapon := resolved.weapons[resolved.active_index]
	var weapon_set_id := ""
	if active_weapon.skills != null:
		weapon_set_id = String(active_weapon.skills.id)
	if weapon_set_id != saved_set_id:
		errors.append(
			(
				"saved loadout skill_set_id '%s' does not match equipped weapon '%s' skill set '%s'"
				% [
					saved_set_id,
					resolved.weapon_ids[resolved.active_index],
					weapon_set_id,
				]
			)
		)


static func _is_id_variant(value: Variant) -> bool:
	return typeof(value) == TYPE_STRING or typeof(value) == TYPE_STRING_NAME


## Saved references follow the manifest's stable-ID grammar. This rejects
## resource paths, display names, and other accidental save formats before any
## registry lookup can treat them as ordinary unknown IDs.
static func _is_valid_stable_id(id: String) -> bool:
	if id.is_empty() or id.length() > 64:
		return false
	for index in id.length():
		var code := id.unicode_at(index)
		var is_lower := code >= 97 and code <= 122
		var is_digit := code >= 48 and code <= 57
		var is_underscore := code == 95
		if index == 0:
			if not is_lower:
				return false
		elif not (is_lower or is_digit or is_underscore):
			return false
	return true
