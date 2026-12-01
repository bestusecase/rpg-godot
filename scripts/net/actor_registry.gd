class_name ActorRegistry
extends RefCounted

## Server-side stable identity registry for every replicated actor.
##
## A registry lives for the lifetime of one GameServer. It assigns a positive,
## monotonically increasing `actor_id` to each player, enemy, arrow, and arrow
## storm. IDs are never reused, even after the actor despawns or the world
## resets. Node names, node paths, and instance IDs stay local to the server
## and never enter an actor record.

class Binding:
	extends RefCounted

	var actor_id := 0
	var kind := ""
	var node: Node = null
	var content_id := ""
	var player_slot := -1
	var announced := false
	var death_announced := false
	var last_record: Dictionary = {}

	func is_alive() -> bool:
		if node == null or not is_instance_valid(node):
			return false
		if node is PlayerCharacter:
			return node.is_alive()
		if node is EnemyCharacter:
			return node.is_alive()
		return true


var _next_actor_id := 1
var _bindings: Dictionary = {}
var _node_ids: Dictionary = {}
## Actor IDs whose logical character is inside the disconnect grace window. The
## id is not active but is reserved for that same character and must never be
## handed to a different actor.
var _reconnect_ids: Dictionary = {}


## Registers a node and returns its binding. Registering the same node twice
## returns the existing binding; a new node always receives a fresh ID.
func register(kind: String, node: Node, player_slot := -1) -> Binding:
	if node == null or not is_instance_valid(node):
		return null
	if kind not in NetProtocol.ACTOR_KINDS:
		return null
	var existing := get_by_node(node)
	if existing != null:
		return existing

	var binding := Binding.new()
	binding.actor_id = _next_actor_id
	_next_actor_id += 1
	binding.kind = kind
	binding.node = node
	binding.player_slot = player_slot
	binding.content_id = _resolve_content_id(kind, node)
	_bindings[binding.actor_id] = binding
	_node_ids[node.get_instance_id()] = binding.actor_id
	return binding


## Removes an actor from the live registry. The issued ID is never reused.
func unregister(actor_id: int) -> Binding:
	var binding: Binding = _bindings.get(actor_id, null)
	if binding == null:
		return null
	_bindings.erase(actor_id)
	if binding.node != null and is_instance_valid(binding.node):
		if int(_node_ids.get(binding.node.get_instance_id(), -1)) == actor_id:
			_node_ids.erase(binding.node.get_instance_id())
	return binding


## Removes a disconnected actor while reserving its identity for the reconnect
## grace window. The id stays unavailable to every other actor and can only be
## restored for the same logical character through `reattach`.
func release_for_reconnect(actor_id: int) -> Binding:
	var binding := unregister(actor_id)
	if binding != null:
		_reconnect_ids[actor_id] = true
	return binding


## True while `actor_id` is inside a disconnect grace window.
func has_reconnect_reservation(actor_id: int) -> bool:
	return _reconnect_ids.has(actor_id)


## Restores a reserved actor identity for the reconnected character. Returns
## null when the id was never reserved, so ordinary registration can never
## resurrect a retired id.
func reattach(
	actor_id: int, kind: String, node: Node, player_slot := -1
) -> Binding:
	if not _reconnect_ids.has(actor_id):
		return null
	if node == null or not is_instance_valid(node):
		return null
	if kind not in NetProtocol.ACTOR_KINDS:
		return null
	if _bindings.has(actor_id):
		return null
	var binding := Binding.new()
	binding.actor_id = actor_id
	binding.kind = kind
	binding.node = node
	binding.player_slot = player_slot
	binding.content_id = _resolve_content_id(kind, node)
	_bindings[actor_id] = binding
	_node_ids[node.get_instance_id()] = actor_id
	_reconnect_ids.erase(actor_id)
	_next_actor_id = maxi(_next_actor_id, actor_id + 1)
	return binding


## Drops an expired reconnect reservation. The id remains retired forever.
func forget_reconnect_reservation(actor_id: int) -> void:
	_reconnect_ids.erase(actor_id)


func reconnect_reservation_count() -> int:
	return _reconnect_ids.size()


func get_binding(actor_id: int) -> Binding:
	return _bindings.get(actor_id, null)


func get_by_node(node: Node) -> Binding:
	if node == null or not is_instance_valid(node):
		return null
	return _bindings.get(int(_node_ids.get(node.get_instance_id(), -1)), null)


func has_actor(actor_id: int) -> bool:
	return _bindings.has(actor_id)


func has_node(node: Node) -> bool:
	return get_by_node(node) != null


func ids() -> Array[int]:
	var values: Array[int] = []
	for actor_id in _bindings:
		values.append(int(actor_id))
	values.sort()
	return values


## Bindings in deterministic (ascending actor ID) order.
func bindings() -> Array[Binding]:
	var values: Array[Binding] = []
	for actor_id in ids():
		values.append(_bindings[actor_id])
	return values


func count() -> int:
	return _bindings.size()


func count_kind(kind: String) -> int:
	var total := 0
	for actor_id in _bindings:
		if String(_bindings[actor_id].kind) == kind:
			total += 1
	return total


func last_issued_id() -> int:
	return _next_actor_id - 1


func find_player_slot(slot: int) -> Binding:
	for actor_id in _bindings:
		var binding: Binding = _bindings[actor_id]
		if binding.kind == NetProtocol.ACTOR_KIND_PLAYER and binding.player_slot == slot:
			return binding
	return null


## Builds the wire actor record. The record is cached so a despawn after the
## node has already been freed can still report its last observed transform.
func record(binding: Binding) -> Dictionary:
	if binding == null:
		return {}
	if not is_instance_valid(binding.node):
		return binding.last_record.duplicate(true)

	var node := binding.node
	var position := Vector3.ZERO
	var velocity := Vector3.ZERO
	var health := -1.0
	var max_health := -1.0
	var alive := true
	var state := "active"
	var extra := {}

	if node is Node3D:
		position = node.global_position if node.is_inside_tree() else node.position

	if binding.kind == NetProtocol.ACTOR_KIND_PLAYER and node is PlayerCharacter:
		velocity = node.velocity
		health = node.health
		max_health = node.max_health
		alive = node.is_alive()
		state = player_state_name(int(node.state))
		extra["player_slot"] = binding.player_slot
		var weapon: WeaponDef = node.get_active_weapon()
		if weapon != null:
			extra["weapon_id"] = String(weapon.id)
		if not node.display_name.is_empty():
			extra["player_name"] = node.display_name
		# Authoritative cooldown/charge snapshots. Clients mirror these values
		# and correct a local prediction; the server still validates every cast.
		var skills: Array = node.get_network_skill_state()
		if not skills.is_empty():
			extra["skills"] = skills
		var dodge: Dictionary = node.get_network_dodge_state()
		if not dodge.is_empty():
			extra["dodge"] = dodge
		var cast_state: Dictionary = node.get_network_cast_state()
		if not cast_state.is_empty():
			extra["cast"] = cast_state
	elif binding.kind == NetProtocol.ACTOR_KIND_ENEMY and node is EnemyCharacter:
		var enemy := node as EnemyCharacter
		velocity = enemy.velocity
		health = enemy.health
		max_health = enemy.max_health
		alive = enemy.is_alive()
		state = enemy_state_name(int(enemy.state))
		# Authoritative weakness, stun, knockback, and carry state (#85). The
		# client mirrors this record and never derives or submits it.
		var status: Dictionary = enemy.get_network_status_state()
		var carrier := enemy.get_carrier()
		if carrier != null:
			var carrier_binding := get_by_node(carrier)
			if carrier_binding != null:
				status["carrier"] = carrier_binding.actor_id
		extra["status"] = status
	elif binding.kind == NetProtocol.ACTOR_KIND_ARROW and node is ArrowProjectile:
		var direction: Vector3 = node.direction
		if direction.length_squared() > 0.0001:
			velocity = direction.normalized() * node.speed
		state = "flying"
	elif binding.kind == NetProtocol.ACTOR_KIND_STORM and node is ArrowStorm:
		var zone := node as ArrowStorm
		state = "active" if zone.get_remaining_ms() > 0 else "expired"
		# Zone geometry and cadence are authoritative. Every client renders the
		# same radius, caster, tick count, and remaining lifetime from this
		# record; falling arrows remain cosmetic and client-side.
		extra["radius"] = snappedf(zone.radius, 0.01)
		extra["caster"] = int(zone.attacker_actor_id)
		extra["duration_ms"] = int(round(maxf(zone.duration, 0.0) * 1000.0))
		extra["remaining_ms"] = zone.get_remaining_ms()
		extra["tick_interval_ms"] = int(round(maxf(zone.tick_interval, 0.0) * 1000.0))
		extra["tick_damage"] = snappedf(zone.tick_damage, 0.01)
		extra["ticks_total"] = zone.get_tick_count()
		extra["ticks_done"] = zone.get_ticks_done()

	var result := NetProtocol.actor(
		binding.actor_id,
		binding.kind,
		binding.content_id,
		position,
		velocity,
		alive,
		state,
		health,
		max_health,
		extra
	)
	binding.last_record = result
	return result


func records() -> Array:
	var result: Array = []
	for binding in bindings():
		result.append(record(binding))
	return result


static func _resolve_content_id(kind: String, node: Node) -> String:
	match kind:
		NetProtocol.ACTOR_KIND_PLAYER:
			if node is PlayerCharacter:
				return String(node.tunables_id)
		NetProtocol.ACTOR_KIND_ENEMY:
			if node is EnemyCharacter:
				return String(node.tunables_id)
		NetProtocol.ACTOR_KIND_ARROW:
			if node is ArrowProjectile:
				return String(node.content_id)
		NetProtocol.ACTOR_KIND_STORM:
			if node is ArrowStorm:
				return String(node.content_id)
	return ""


## Stable wire names, independent of enum ordinal values. Adding or reordering
## PlayerCharacter.State must not silently relabel existing snapshots.
static func player_state_name(state: int) -> String:
	match state:
		PlayerCharacter.State.NORMAL:
			return "normal"
		PlayerCharacter.State.DODGE:
			return "dodge"
		PlayerCharacter.State.SKILL:
			return "skill"
		PlayerCharacter.State.DEAD:
			return "dead"
	return "unknown"


## Stable wire names for EnemyCharacter.State.
static func enemy_state_name(state: int) -> String:
	match state:
		EnemyCharacter.State.CHASE:
			return "chase"
		EnemyCharacter.State.WINDUP:
			return "windup"
		EnemyCharacter.State.ACTIVE:
			return "active"
		EnemyCharacter.State.RECOVER:
			return "recover"
		EnemyCharacter.State.STUN:
			return "stun"
		EnemyCharacter.State.CARRIED:
			return "carried"
		EnemyCharacter.State.DEAD:
			return "dead"
		EnemyCharacter.State.IDLE:
			return "idle"
		EnemyCharacter.State.RETURN:
			return "return"
	return "unknown"
