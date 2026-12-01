class_name MemoryTownStore
extends TownStore

## In-process town-timeline store for tests and offline development.
##
## The stored document survives new GameServer and LevelSimulation instances
## that share this store, which is how the Godot smoke test models a server
## restart without opening SQLite.

var stored: Dictionary = {}
var load_calls := 0
var save_calls := 0
var fail_loads := false
var fail_saves := false


func load_state() -> Dictionary:
	load_calls += 1
	if fail_loads:
		return {
			"ok": false,
			"code": "town_store_unavailable",
			"message": "the test town store is unavailable",
		}
	return {
		"ok": true,
		"found": not stored.is_empty(),
		"state": stored.duplicate(true),
	}


func save_state(state: Dictionary) -> Dictionary:
	save_calls += 1
	if fail_saves:
		return {
			"ok": false,
			"code": "town_store_unavailable",
			"message": "the test town store rejected the save",
		}
	stored = state.duplicate(true)
	return {"ok": true}


func clear() -> void:
	stored.clear()


func describe() -> Dictionary:
	return {
		"kind": "memory",
		"found": not stored.is_empty(),
		"load_calls": load_calls,
		"save_calls": save_calls,
	}
