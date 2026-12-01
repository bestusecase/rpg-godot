class_name ClientPresence
extends RefCounted

## Presence model for the online HUD (#82).
##
## The local character owns the health bar and skill UI. Teammates are a
## separate roster built from replicated player actors: name, health, living
## state, and actor/slot identity. The local actor is never listed as a
## teammate, so a stale snapshot cannot show the local player twice or bind a
## remote health value to the local HUD.

var local_actor_id := -1
var local_slot := -1
var local_name := ""


func bind_local(actor_id: int, slot: int, name: String) -> void:
	local_actor_id = actor_id
	local_slot = slot
	local_name = name


func clear_local() -> void:
	local_actor_id = -1
	local_slot = -1
	local_name = ""


## Player teammates, excluding the local actor. Sorted by actor ID for a
## stable HUD order.
func teammates(registry: ClientActorRegistry) -> Array:
	var entries: Array = []
	if registry == null:
		return entries
	for actor_id in registry.player_actor_ids():
		if actor_id == local_actor_id:
			continue
		var actor := registry.get_actor(actor_id)
		if actor == null:
			continue
		entries.append(_entry(actor))
	entries.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return int(a["actor_id"]) < int(b["actor_id"])
	)
	return entries


func local_entry(registry: ClientActorRegistry) -> Dictionary:
	if registry == null or local_actor_id < 0:
		return {}
	var actor := registry.get_actor(local_actor_id)
	if actor == null:
		return {}
	return _entry(actor)


func has_teammates(registry: ClientActorRegistry) -> bool:
	return not teammates(registry).is_empty()


func _entry(actor: ClientActorRegistry.Actor) -> Dictionary:
	var name := actor.player_name
	if name.is_empty():
		name = ("Player %d" % (actor.player_slot + 1)) if actor.player_slot >= 0 else "Player"
	return {
		"actor_id": actor.actor_id,
		"player_slot": actor.player_slot,
		"name": name,
		"health": actor.health,
		"max_health": actor.max_health,
		"alive": actor.alive,
		"content_id": actor.content_id,
	}
