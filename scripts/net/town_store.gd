class_name TownStore
extends Node

## Durable town-timeline seam for the authoritative game server.
##
## The server owns the live town state, but persistence is deliberately behind a
## small seam so production can use the auth service (the only SQLite writer)
## while tests can keep the same document across a simulated process restart.
## Only the versioned timeline below crosses this seam:
##
##   {version, phase, respawn_at_ms, enemies:[
##     {slot, content_id, post, alive, health}
##   ]}
##
## Actor IDs and live positions are runtime values and are never persisted.

## Returns `{ok, found, state}`. A missing row is a normal first run:
## `{ok:true, found:false, state:{}}`.
func load_state() -> Dictionary:
	return {"ok": true, "found": false, "state": {}}


## Writes the complete timeline in one durable transaction.
func save_state(_state: Dictionary) -> Dictionary:
	return {
		"ok": false,
		"code": "town_store_unimplemented",
		"message": "town persistence is not configured",
	}


## Stable diagnostics for tests and the ready line.
func describe() -> Dictionary:
	return {"kind": "unsupported"}
