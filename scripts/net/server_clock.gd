class_name ServerClock
extends RefCounted

## Absolute server-time source for durable gameplay deadlines.
##
## Durable fields such as `skill_cooldowns`, `dodge_recharge_at_ms`,
## `dodge_cooldown_at_ms`, and `last_combat_at_ms` are Unix-epoch millisecond
## timestamps. They must stay meaningful across a process restart, so the server
## must never build them from `Time.get_ticks_msec()`, which restarts at zero
## with the process.
##
## Everything that only runs inside one process (connection deadlines, the
## reconnect grace, autosave cadence, lifetime playtime) keeps using the
## monotonic tick clock. Only durable deadlines and offline progression use this
## object.
##
## Tests inject an instance and advance `_offset_ms` to simulate a time jump
## without sleeping. The production default is the system clock.
var _offset_ms := 0


## Current absolute Unix-epoch time in milliseconds.
func now_ms() -> int:
	return int(Time.get_unix_time_from_system() * 1000.0) + _offset_ms


## Moves this clock forward by `milliseconds`.
func advance_ms(milliseconds: int) -> void:
	_offset_ms += milliseconds


## Replaces the simulated offset. Production leaves this at zero.
func set_offset_ms(offset_ms: int) -> void:
	_offset_ms = offset_ms
