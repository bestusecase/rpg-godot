class_name TownSpawnSlot
extends Resource

## One authored enemy posting: a stable slot identity, the enemy archetype that
## occupies it, and the named deploy-time post it stands on.
##
## The slot index is the wire and persistence identity (#90 snapshot, #98
## `town_timeline`); reordering or renumbering slots is a structural change.
## Changing which archetype or post a slot uses is a compatible content update.

@export var slot: int = 0
## Stable ID of the `enemy_tunables` entry to spawn.
@export var enemy_id: StringName = &""
## Named anchor in `TownPosts`. Content references it; geometry owns it.
@export var post_id: StringName = &""
