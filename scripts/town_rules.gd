class_name TownRules
extends Resource

## Live-content town timeline and respawn rules.
##
## These are timing and safety values only. Geometry, navigation, collision,
## and the harbour kill plane remain deploy-only scene data.

@export var id: StringName = &""

## Milliseconds the town stays cleared after the last living enemy dies before
## the authored roster respawns. The server turns this into one absolute
## deadline shared by every client.
@export var clear_countdown_ms: int = 60_000

## Milliseconds after a completed roster respawn before a fresh clear may start
## its countdown. Zero allows an immediate second countdown.
@export var respawn_cooldown_ms: int = 0

## Minimum horizontal distance a respawning enemy keeps from a living player.
@export var respawn_min_player_distance_m: float = 6.0

## Available respawn waypoints. Exactly one exists initially, but the list is
## content so adding another waypoint later does not change code. Order is the
## stable order the server advertises and the client renders.
@export var waypoints: Array[RespawnWaypointDef] = []

## Invulnerability granted after a player respawns at a waypoint. Zero disables
## the guard; the death handler never hardcodes a duration.
@export var respawn_invulnerability_ms: int = 2000


## Returns the waypoint with the given stable ID, or null. Never guesses.
func get_waypoint(waypoint_id: String) -> RespawnWaypointDef:
	if waypoint_id.is_empty():
		return null
	for waypoint in waypoints:
		if waypoint != null and String(waypoint.id) == waypoint_id:
			return waypoint
	return null


## The default/current waypoint: the first authored waypoint. Returns null when
## the pack authored none, which content validation treats as invalid for a
## town with temporary death.
func get_default_waypoint() -> RespawnWaypointDef:
	for waypoint in waypoints:
		if waypoint != null:
			return waypoint
	return null


## Stable wire description of one waypoint. The client renders pins from this
## server-owned list and only ever echoes an ID back.
func describe_waypoint(waypoint: RespawnWaypointDef, position: Vector3) -> Dictionary:
	return {
		"id": String(waypoint.id),
		"name": String(waypoint.display_name),
		"position": [position.x, position.y, position.z],
	}
