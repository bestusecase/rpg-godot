class_name RuntimeContentApplier
extends RefCounted

## Runtime half of the content seam: it binds live actors, HUDs, and world
## effects to stable content IDs and applies a validated candidate pack at a
## safe simulation tick boundary.
##
## The applier never keeps a node path or an engine instance ID as identity.
## Every binding is named by a stable runtime key (`player_slot:0`,
## `enemy_slot:3`, `hud:player_slot:0`, `effect:arrow_storm:7`) and resolves its
## resources by stable content ID through ContentRegistry.
##
## Update rules:
## - A compatible scalar update rebinds every live actor/HUD to the same stable
##   IDs in the candidate pack. Health ratios, skill-cooldown progress, dodge
##   recharge/gate progress, and the current state machine phase are preserved.
## - Structural additions are visible only to new spawns. Existing bindings are
##   not rewritten just because a new ID appeared.
## - A removed or type-changed ID referenced by a live binding is quarantined,
##   not half-applied. The binding keeps its previous validated resource and
##   the candidate registry is published for everything else. New spawns never
##   resolve the removed ID. `commit_quarantine()` releases the retained
##   resource once no live binding depends on it.
## - An in-flight attack, skill cast, storm aim, or enemy action defers the
##   whole update to a later tick boundary. Effects (arrows and storms) copy
##   their values when they spawn, so they finish with old values while new
##   effects use the candidate pack.
##
## The applier is intentionally presentation-free and has no scene-tree
## dependency. LevelSimulation owns one instance and calls
## `apply_at_tick_boundary()` at the start of its physics step.

const Registry = preload("res://scripts/content/content_registry.gd")
const Store = preload("res://scripts/content/content_pack_store.gd")

const KIND_PLAYER := "player"
const KIND_ENEMY := "enemy"
const KIND_HUD := "hud"
const KIND_EFFECT := "effect"

## Enemy action states that must finish before their body is rebound. The
## canonical order lives in CombatEnums so this module never duplicates it.
const QUIESCENT_ENEMY_STATES: Array[int] = [
	CombatEnums.EnemyState.IDLE,
	CombatEnums.EnemyState.CHASE,
	CombatEnums.EnemyState.RETURN,
	CombatEnums.EnemyState.DEAD,
]


class UpdateResult:
	extends RefCounted

	## "none", "staged", "deferred", "applied", "applied_with_quarantine",
	## "invalid", or "incompatible".
	var outcome := "none"
	## True only when the candidate registry became active.
	var applied := false
	var from_version := ""
	var to_version := ""
	var added: Array[String] = []
	var removed: Array[String] = []
	var changed: Array[String] = []
	var type_changed: Array[String] = []
	var rebound: Array[String] = []
	var quarantined: Array[String] = []
	var errors: Array[String] = []
	var reason := ""

	func is_applied() -> bool:
		return applied

	func is_deferred() -> bool:
		return outcome == "deferred"

	func error_text() -> String:
		return "\n".join(PackedStringArray(errors))


var store: ContentPackStore
var active: ContentRegistry = null
var pending: ContentPackStore.StagingResult = null
var pending_plan: Dictionary = {}
var last_result: UpdateResult = null
var last_errors: Array[String] = []

## Stable IDs held back for live bindings after a removal or type change.
var _quarantined_ids: Dictionary = {}
## Old validated resources retained for quarantined bindings.
var _retained_resources: Dictionary = {}
## Stable runtime key -> binding dictionary. Never keyed by node path/id.
var _bindings: Dictionary = {}
var _effect_serial := 0


func _init(initial: ContentRegistry = null) -> void:
	store = Store.new()
	if initial != null:
		store.active = initial
		active = initial


## Replaces the active registry without touching bindings or quarantine. Used
## when a fresh simulation adopts an already validated pack.
func reset_active(registry: ContentRegistry) -> void:
	store.active = registry
	active = registry
	pending = null
	pending_plan = {}
	last_result = null
	last_errors.clear()


func has_pending_update() -> bool:
	return pending != null and pending.is_staged()


func pending_version() -> String:
	return pending.registry.content_version if has_pending_update() else ""


## Abandons a staged candidate without touching the live registry. The server
## uses this when a connected client reports the candidate incompatible: the
## previous pack stays active and a later offer can stage a fresh candidate.
func discard_pending() -> void:
	pending = null
	pending_plan = {}


## Validates a candidate pack in isolation. The live registry and every live
## binding stay untouched until `apply_at_tick_boundary()`.
func stage(
	manifest_path: String,
	local_protocol_version: int = Registry.CURRENT_PROTOCOL_VERSION,
	cache_mode: ResourceLoader.CacheMode = ResourceLoader.CACHE_MODE_IGNORE
) -> UpdateResult:
	var result := UpdateResult.new()
	var staged := store.stage(manifest_path, local_protocol_version, Registry.CURRENT_CONTENT_SCHEMA_VERSION, cache_mode)
	if not staged.is_staged():
		pending = null
		pending_plan = {}
		result.outcome = "invalid" if staged.is_invalid() else "incompatible"
		result.errors.assign(staged.errors)
		last_result = result
		last_errors.assign(staged.errors)
		return result

	pending = staged
	pending_plan = _build_plan(active, staged.registry)
	result.outcome = "staged"
	result.from_version = active.content_version if active != null else ""
	result.to_version = staged.registry.content_version
	_copy_plan_to_result(pending_plan, result)
	last_result = result
	last_errors.clear()
	return result


## Applies the staged pack if every affected binding is quiescent. Returns an
## UpdateResult with outcome "deferred" when an actor is in flight; the caller
## retries at the next tick boundary. The registry swap and every rebind happen
## synchronously after the quiescence check, so no tick observes a half-applied
## pack.
func apply_at_tick_boundary() -> UpdateResult:
	var result := UpdateResult.new()
	if not has_pending_update():
		result.outcome = "none"
		last_result = result
		return result

	var plan := pending_plan
	result.from_version = active.content_version if active != null else ""
	result.to_version = pending.registry.content_version
	_copy_plan_to_result(plan, result)

	var affected := _affected_binding_keys(plan)
	for key in affected:
		var binding := _binding_for(key)
		if binding.is_empty():
			continue
		if not _binding_quiescent(binding):
			result.outcome = "deferred"
			result.reason = "in-flight action on %s" % key
			last_result = result
			last_errors.clear()
			return result

	# Player bodies rebind first so a HUD sees the new resources, then enemies,
	# then HUDs. Effects are intentionally not rebound.
	var ordered := _sort_binding_keys(affected)
	var quarantined: Array[String] = []
	for key in ordered:
		var binding := _binding_for(key)
		if binding.is_empty():
			continue
		var kind := String(binding.get("kind", ""))
		if kind == KIND_EFFECT:
			continue
		var conflict := _binding_conflict(binding, plan, pending.registry)
		if not conflict.is_empty():
			_quarantine_binding(binding, conflict, plan)
			quarantined.append(key)
			continue
		if _binding_needs_rebind(binding, plan):
			if _rebind_binding(binding, pending.registry):
				result.rebound.append(key)
			else:
				_quarantine_binding(
					binding, "runtime rebind could not resolve stable IDs", plan
				)
				quarantined.append(key)

	# The candidate is fully validated and every live binding either rebinds
	# synchronously or is explicitly quarantined. Publish it in one assignment.
	store.activate(pending)
	active = store.active
	pending = null
	pending_plan = {}

	result.applied = true
	result.quarantined = quarantined
	result.outcome = "applied_with_quarantine" if not quarantined.is_empty() else "applied"
	last_result = result
	last_errors.clear()
	return result


## Backwards-friendly alias for callers that do not distinguish tick wording.
func apply_at_safe_boundary() -> UpdateResult:
	return apply_at_tick_boundary()


func is_quarantined(content_id: String) -> bool:
	return _quarantined_ids.has(content_id)


func quarantined_ids() -> Array[String]:
	var ids: Array[String] = []
	for id in _quarantined_ids:
		ids.append(String(id))
	ids.sort()
	return ids


func get_retained_resource(content_id: String) -> Resource:
	return _retained_resources.get(content_id) as Resource


## Releases retained resources once no live binding depends on the removed ID.
## Returns true when the quarantine is empty afterwards. A still-live actor
## keeps its old resource, so a removal is never half-applied.
func commit_quarantine() -> bool:
	_drop_dead_bindings()
	var still_used: Dictionary = {}
	for key in _bindings:
		var binding := _binding_for(key)
		for id in _binding_dependencies(binding):
			if _quarantined_ids.has(id):
				still_used[id] = true
	for id in _quarantined_ids.keys():
		if still_used.has(id):
			continue
		_quarantined_ids.erase(id)
		_retained_resources.erase(id)
	return _quarantined_ids.is_empty()


## Number of live world effects currently finishing on the pack they spawned
## with. Effects are never rebound mid-flight.
func effect_count() -> int:
	_drop_dead_bindings()
	var count := 0
	for key in _bindings:
		var binding := _binding_for(key)
		if String(binding.get("kind", "")) == KIND_EFFECT:
			count += 1
	return count


func effect_bindings() -> Array[Dictionary]:
	_drop_dead_bindings()
	var result: Array[Dictionary] = []
	for key in _bindings:
		var binding := _binding_for(key)
		if String(binding.get("kind", "")) != KIND_EFFECT:
			continue
		result.append({
			"key": String(binding.get("key", "")),
			"content_id": String(binding.get("content_id", "")),
		})
	return result


func bind_player(key: String, player: PlayerCharacter) -> void:
	if player == null:
		return
	player.content_binding_key = key
	_bind(key, KIND_PLAYER, player, String(player.tunables_id), "")


func bind_enemy(key: String, enemy: EnemyCharacter) -> void:
	if enemy == null:
		return
	enemy.content_binding_key = key
	_bind(key, KIND_ENEMY, enemy, String(enemy.tunables_id), "")


func bind_hud(key: String, hud: Hud, player: PlayerCharacter) -> void:
	if hud == null or player == null:
		return
	_bind(key, KIND_HUD, hud, String(player.get_active_skill_set_id()), player.content_binding_key)


func bind_effect(effect: Node, content_id: StringName) -> String:
	if effect == null:
		return ""
	_effect_serial += 1
	var key := "effect:%s:%d" % [String(content_id), _effect_serial]
	_bind(key, KIND_EFFECT, effect, String(content_id), "")
	# Effects leave the world under their own lifecycle; forget the binding so a
	# later update never waits for an already-freed arrow or storm.
	if effect.has_signal("tree_exiting"):
		effect.tree_exiting.connect(_on_effect_exiting.bind(key), CONNECT_ONE_SHOT)
	return key


func unbind(key: String) -> void:
	_bindings.erase(key)


func unbind_actor(actor: Node) -> void:
	if actor == null:
		return
	var key := String(actor.get("content_binding_key"))
	if not key.is_empty():
		_bindings.erase(key)


func clear_bindings() -> void:
	_bindings.clear()
	_quarantined_ids.clear()
	_retained_resources.clear()


func binding_keys() -> Array[String]:
	_drop_dead_bindings()
	var keys: Array[String] = []
	for key in _bindings:
		keys.append(String(key))
	keys.sort()
	return keys


func get_binding(key: String) -> Dictionary:
	return _binding_for(key).duplicate(true)


func _bind(
	key: String, kind: String, target: Object, content_id: String, owner_key: String
) -> void:
	_bindings[key] = {
		"key": key,
		"kind": kind,
		"target": weakref(target),
		"content_id": content_id,
		"owner_key": owner_key,
		"quarantined": false,
		"reason": "",
	}


func _on_effect_exiting(key: String) -> void:
	_bindings.erase(key)


func _binding_for(key: String) -> Dictionary:
	if not _bindings.has(key):
		return {}
	var binding: Dictionary = _bindings[key]
	var ref: WeakRef = binding.get("target", null)
	if ref == null or ref.get_ref() == null:
		_bindings.erase(key)
		return {}
	return binding


func _drop_dead_bindings() -> void:
	for key in _bindings.keys():
		_binding_for(String(key))


func _target_for(binding: Dictionary) -> Object:
	var ref: WeakRef = binding.get("target", null)
	return ref.get_ref() if ref != null else null


func _binding_dependencies(binding: Dictionary) -> Array[String]:
	var dependencies: Array[String] = []
	var kind := String(binding.get("kind", ""))
	match kind:
		KIND_PLAYER:
			var player := _target_for(binding) as PlayerCharacter
			if player == null:
				return dependencies
			if not String(player.tunables_id).is_empty():
				dependencies.append(String(player.tunables_id))
			for weapon in player.weapons:
				if weapon == null:
					continue
				dependencies.append(String(weapon.id))
				if weapon.skills != null:
					dependencies.append(String(weapon.skills.id))
					for skill in weapon.skills.skills:
						if skill != null:
							dependencies.append(String(skill.id))
		KIND_ENEMY:
			var enemy := _target_for(binding) as EnemyCharacter
			if enemy == null:
				return dependencies
			dependencies.append(String(enemy.tunables_id))
			if enemy.is_summoner():
				var registry := active
				var tunables: EnemyTunables = (
					registry.get_enemy_tunables(String(enemy.tunables_id))
					if registry != null else null
				)
				if tunables != null and not String(tunables.summon_enemy_id).is_empty():
					dependencies.append(String(tunables.summon_enemy_id))
		KIND_HUD:
			var owner_key := String(binding.get("owner_key", ""))
			var player_binding := _binding_for(owner_key)
			if not player_binding.is_empty():
				dependencies.append_array(_binding_dependencies(player_binding))
		KIND_EFFECT:
			var content_id := String(binding.get("content_id", ""))
			if not content_id.is_empty():
				dependencies.append(content_id)
	return dependencies


func _binding_quiescent(binding: Dictionary) -> bool:
	var target := _target_for(binding)
	var kind := String(binding.get("kind", ""))
	if target == null:
		return true
	match kind:
		KIND_PLAYER:
			var player := target as PlayerCharacter
			return not _player_in_flight(player)
		KIND_ENEMY:
			var enemy := target as EnemyCharacter
			return _enemy_quiescent(enemy)
		KIND_HUD:
			var owner_key := String(binding.get("owner_key", ""))
			var owner := _binding_for(owner_key)
			if owner.is_empty():
				return true
			return _binding_quiescent(owner)
	return true


func _player_in_flight(player: PlayerCharacter) -> bool:
	if player == null or not is_instance_valid(player):
		return false
	if player.state == PlayerCharacter.State.SKILL:
		return true
	if player.is_attacking() or player.is_storm_aiming() or player.is_carrying_enemies():
		return true
	return false


func _enemy_quiescent(enemy: EnemyCharacter) -> bool:
	if enemy == null or not is_instance_valid(enemy):
		return true
	var snapshot := enemy.get_enemy_snapshot()
	return QUIESCENT_ENEMY_STATES.has(int(snapshot.state))


func _build_plan(from_registry: ContentRegistry, to_registry: ContentRegistry) -> Dictionary:
	var plan := {
		"added": [],
		"removed": [],
		"changed": [],
		"type_changed": [],
	}
	if from_registry == null or to_registry == null:
		return plan
	var from_ids := from_registry.get_ids()
	var to_ids := to_registry.get_ids()
	var from_set := {}
	for id in from_ids:
		from_set[id] = true
	for id in to_ids:
		if not from_set.has(id):
			plan["added"].append(String(id))
		else:
			var from_type := from_registry.get_id_type(String(id))
			var to_type := to_registry.get_id_type(String(id))
			if from_type != to_type:
				plan["type_changed"].append(String(id))
			elif _resource_fingerprint(from_registry.get_resource(String(id))) \
					!= _resource_fingerprint(to_registry.get_resource(String(id))):
				plan["changed"].append(String(id))
	var to_set := {}
	for id in to_ids:
		to_set[id] = true
	for id in from_ids:
		if not to_set.has(id):
			plan["removed"].append(String(id))
	for key in ["added", "removed", "changed", "type_changed"]:
		(plan[key] as Array).sort()
	return plan


func _affected_binding_keys(plan: Dictionary) -> Array[String]:
	var affected: Array[String] = []
	var changed: Dictionary = {}
	for key in ["removed", "changed", "type_changed"]:
		for id in plan.get(key, []):
			changed[String(id)] = true
	for key in _bindings.keys():
		var binding := _binding_for(String(key))
		if binding.is_empty():
			continue
		if String(binding.get("kind", "")) == KIND_EFFECT:
			continue
		for id in _binding_dependencies(binding):
			if changed.has(id):
				affected.append(String(key))
				break
	return affected


func _sort_binding_keys(keys: Array[String]) -> Array[String]:
	var players: Array[String] = []
	var others: Array[String] = []
	var huds: Array[String] = []
	for key in keys:
		var binding := _binding_for(key)
		match String(binding.get("kind", "")):
			KIND_PLAYER:
				players.append(key)
			KIND_HUD:
				huds.append(key)
			_:
				others.append(key)
	players.sort()
	others.sort()
	huds.sort()
	var ordered: Array[String] = []
	ordered.append_array(players)
	ordered.append_array(others)
	ordered.append_array(huds)
	return ordered


func _binding_conflict(
	binding: Dictionary, plan: Dictionary, registry: ContentRegistry
) -> String:
	var kind := String(binding.get("kind", ""))
	var target := _target_for(binding)
	if target == null:
		return ""
	var removed: Dictionary = {}
	for id in plan.get("removed", []):
		removed[String(id)] = true
	var type_changed: Dictionary = {}
	for id in plan.get("type_changed", []):
		type_changed[String(id)] = true
	for id in _binding_dependencies(binding):
		if removed.has(id):
			return "content ID '%s' was removed" % id
		if type_changed.has(id):
			return "content ID '%s' changed type" % id

	match kind:
		KIND_PLAYER:
			var player := target as PlayerCharacter
			if player == null:
				return "player binding target is invalid"
			var ids: Array = []
			for id in player.get_weapon_ids():
				ids.append(id)
			var resolved := registry.resolve_weapon_loadout(ids, String(player.get_active_weapon_id()))
			if not resolved.is_valid():
				return "player loadout no longer resolves: %s" % resolved.error_text()
			var tunables := registry.get_player_tunables(String(player.tunables_id))
			if tunables == null:
				return "player tunables '%s' are missing" % String(player.tunables_id)
		KIND_ENEMY:
			var enemy := target as EnemyCharacter
			if enemy == null:
				return "enemy binding target is invalid"
			var old_tunables: EnemyTunables = active.get_enemy_tunables(String(enemy.tunables_id))
			var new_tunables := registry.get_enemy_tunables(String(enemy.tunables_id))
			if new_tunables == null:
				return "enemy tunables '%s' are missing" % String(enemy.tunables_id)
			if old_tunables != null and old_tunables.behavior != new_tunables.behavior:
				return "enemy behavior changed from '%s' to '%s'" % [
					old_tunables.behavior, new_tunables.behavior
				]
			if old_tunables != null and old_tunables.weapon_kind != new_tunables.weapon_kind:
				return "enemy weapon_kind changed from '%s' to '%s'" % [
					old_tunables.weapon_kind, new_tunables.weapon_kind
				]
		KIND_HUD:
			var owner_key := String(binding.get("owner_key", ""))
			var owner := _binding_for(owner_key)
			if not owner.is_empty() and bool(owner.get("quarantined", false)):
				return "bound player is quarantined"
			var player: PlayerCharacter = null
			if not owner.is_empty():
				player = _target_for(owner) as PlayerCharacter
			if player == null:
				return "HUD owner player is missing"
			var skill_set_id := String(player.get_active_skill_set_id())
			if registry.get_weapon_skill_set(skill_set_id) == null:
				return "skill set '%s' is missing" % skill_set_id
	return ""


func _binding_needs_rebind(binding: Dictionary, plan: Dictionary) -> bool:
	var kind := String(binding.get("kind", ""))
	if kind == KIND_EFFECT:
		return false
	if kind == KIND_HUD:
		# A HUD always follows its owner player after a content update.
		return true
	var changed: Dictionary = {}
	for key in ["changed", "added"]:
		for id in plan.get(key, []):
			changed[String(id)] = true
	for id in _binding_dependencies(binding):
		if changed.has(id):
			return true
	return false


func _rebind_binding(binding: Dictionary, registry: ContentRegistry) -> bool:
	var target := _target_for(binding)
	if target == null:
		return false
	match String(binding.get("kind", "")):
		KIND_PLAYER:
			var player := target as PlayerCharacter
			if player != null:
				return player.rebind_content(registry)
		KIND_ENEMY:
			var enemy := target as EnemyCharacter
			if enemy != null:
				var tunables := registry.get_enemy_tunables(String(enemy.tunables_id))
				if tunables != null:
					return enemy.rebind_content(tunables)
		KIND_HUD:
			var hud := target as Hud
			var owner_key := String(binding.get("owner_key", ""))
			var owner := _binding_for(owner_key)
			var player: PlayerCharacter = null
			if not owner.is_empty():
				player = _target_for(owner) as PlayerCharacter
			if hud != null and player != null:
				hud.rebind_skills(
					player.skill_set,
					player.get_skill_ratios(),
					player.get_skill_remaining()
				)
				return true
	return false


func _quarantine_binding(binding: Dictionary, reason: String, plan: Dictionary) -> void:
	binding["quarantined"] = true
	binding["reason"] = reason
	var key := String(binding.get("key", ""))
	_bindings[key] = binding

	var structural: Dictionary = {}
	for id in plan.get("removed", []):
		structural[String(id)] = true
	for id in plan.get("type_changed", []):
		structural[String(id)] = true
	var retained: Array[String] = []
	for id in _binding_dependencies(binding):
		if structural.has(id):
			retained.append(id)
	if retained.is_empty():
		var primary := String(binding.get("content_id", ""))
		if not primary.is_empty():
			retained.append(primary)
	for id in retained:
		_quarantined_ids[id] = true
		if active != null and not _retained_resources.has(id):
			_retained_resources[id] = active.get_resource(id)


func _copy_plan_to_result(plan: Dictionary, result: UpdateResult) -> void:
	result.added.assign(plan.get("added", []))
	result.removed.assign(plan.get("removed", []))
	result.changed.assign(plan.get("changed", []))
	result.type_changed.assign(plan.get("type_changed", []))


# --- Resource fingerprint --------------------------------------------------

## Stable, deterministic value fingerprint used to tell an unchanged resource
## from a scalar candidate update. Resources are reloaded with CACHE_MODE_IGNORE
## during staging, so object identity cannot be used as equality.
func _resource_fingerprint(resource: Resource) -> String:
	return _fingerprint_value(resource, 0)


func _fingerprint_value(value: Variant, depth: int) -> String:
	if depth > 8:
		return "..."
	match typeof(value):
		TYPE_NIL, TYPE_BOOL, TYPE_INT, TYPE_FLOAT, TYPE_STRING, TYPE_STRING_NAME, \
		TYPE_VECTOR2, TYPE_VECTOR2I, TYPE_VECTOR3, TYPE_VECTOR3I, TYPE_VECTOR4, \
		TYPE_VECTOR4I, TYPE_RECT2, TYPE_RECT2I, TYPE_COLOR, TYPE_NODE_PATH, \
		TYPE_RID, TYPE_CALLABLE, TYPE_SIGNAL:
			return var_to_str(value)
		TYPE_ARRAY:
			var parts := PackedStringArray()
			for entry in value:
				parts.append(_fingerprint_value(entry, depth + 1))
			return "[%s]" % ",".join(parts)
		TYPE_DICTIONARY:
			var keys: Array = value.keys()
			keys.sort()
			var parts := PackedStringArray()
			for key in keys:
				parts.append("%s:%s" % [
					String(key), _fingerprint_value(value[key], depth + 1)
				])
			return "{%s}" % ",".join(parts)
		TYPE_OBJECT:
			var object := value as Object
			if object == null:
				return "null"
			if object is Resource:
				var resource := object as Resource
				var props: Array = []
				for property in resource.get_property_list():
					var usage := int(property.get("usage", 0))
					if not (usage & PROPERTY_USAGE_STORAGE):
						continue
					var name := String(property.get("name", ""))
					if name.is_empty() or name.begins_with("_") \
							or name in ["script", "resource_path", "resource_name", "resource_local_to_scene"]:
						continue
					props.append([name, _fingerprint_value(resource.get(name), depth + 1)])
				props.sort_custom(func(a, b): return String(a[0]) < String(b[0]))
				var parts := PackedStringArray()
				for entry in props:
					parts.append("%s=%s" % [String(entry[0]), String(entry[1])])
				return "%s(%s)" % [resource.get_class(), ",".join(parts)]
			return "object"
	return "?"
