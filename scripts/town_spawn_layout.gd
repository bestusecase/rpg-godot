class_name TownSpawnLayout
extends Resource

## Live-content player and enemy spawn roster for one level.
##
## Geometry, collision, and the navmesh stay deploy-only. A layout only selects
## named posts from `TownPosts` and enemy archetypes from `enemy_tunables`, so a
## content pack can re-post the occupying force or re-shuffle co-op entries
## without reshaping the town.

@export var id: StringName = &""
## Co-op player entry posts in slot order. Slot N uses entry N modulo the list
## length, so a reconnect or a late join always resolves the same anchor.
@export var player_post_ids: Array[StringName] = []
## Enemy postings in stable slot order.
@export var slots: Array[TownSpawnSlot] = []
