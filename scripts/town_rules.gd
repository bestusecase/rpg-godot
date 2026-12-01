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
