class_name RespawnWaypointDef
extends Resource

## One live-content respawn waypoint.
##
## The stable ID is what the server and client exchange. The post ID resolves
## the world position through the deploy-only `TownPosts` anchor table, so a
## content update can never place a body over water, inside geometry, or off
## the navmesh. `halo_scene_path` is the shared in-world marker the client and
## local play instance at the same position.

@export var id: StringName = &""
@export var display_name: String = ""
@export var post_id: StringName = &""
@export_file("*.tscn") var halo_scene_path: String = ""
