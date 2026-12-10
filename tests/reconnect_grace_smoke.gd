extends Node

## Disconnect grace and ephemeral reconnect acceptance test (#89).
##
## Starts the real town simulation, GameServer, and MemoryCharacterStore, then
## drives two authenticated clients to prove:
## - a disconnect immediately removes the body from combat/targeting and the
##   offline character can never be targeted or damaged,
## - the admission slot and stable actor identity are reserved for exactly ten
##   seconds,
## - a single-use reconnect token reattaches the same actor within that window,
## - the token is rotated, never broadcast, and rejected after one use,
## - an unsafe saved position falls back to the authoritative town spawn,
## - after the grace expires the actor is removed, the lease released, and the
##   slot reusable only by a fresh entry with a new stable actor ID,
## - another client observes exactly one leave and one rejoin with no duplicate
##   actors, no stale snapshots, and no reuse violations.
##
## Run: godot --headless --path . res://tests/reconnect_grace_smoke.tscn

const TownScript = preload("res://scripts/town.gd")

const ACCOUNT_A := 1
const AYLA := 101
const ACCOUNT_B := 2
const BRAN := 201
const ACCOUNT_C := 3
const CIRA := 301
const ACCOUNT_D := 4
const DARA := 401

const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0
## The product grace is ten seconds; leave headroom for the expiry tick.
const GRACE_TIMEOUT := 16.0
const UNSAFE_POSITION := Vector3(0.0, 0.05, -60.0)

var store: MemoryCharacterStore
var town: LevelSimulation
var server: GameServer
var clients: Array[NetworkClient] = []
var failures: Array[String] = []
var client_events: Dictionary = {}

var observer: NetworkClient
var subject: NetworkClient
var _consumed_token := ""


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("RECONNECT GRACE SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("RECONNECT GRACE SMOKE FAIL: ", failure)
		print("RECONNECT GRACE SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	store = MemoryCharacterStore.new()
	store.name = "CharacterStore"
	add_child(store)
	_seed_roster()
	await _start_world()
	if server == null:
		return

	observer = await _connect_client("observer", ACCOUNT_B, BRAN)
	if observer == null:
		await _shutdown()
		return
	subject = await _connect_client("subject", ACCOUNT_A, AYLA)
	if subject == null:
		await _shutdown()
		return

	await _test_immediate_removal_and_resume()
	await _test_token_is_single_use()
	await _test_unsafe_position_falls_back()
	await _test_grace_expiry_releases_slot()
	await _test_offline_progression_within_grace()

	await _shutdown()


func _seed_roster() -> void:
	store.seed_character(ACCOUNT_A, AYLA, "Ayla", "#aabbcc", {
		"health": 72.5,
		"position": [44.0, 0.05, 11.0],
		"equipped_weapon_id": "greatsword",
		"deaths": 3,
		"played_seconds": 42.0,
	})
	store.seed_character(ACCOUNT_B, BRAN, "Bran", "#112233", {
		"health": 100.0,
		"position": [48.0, 0.05, 6.0],
		"equipped_weapon_id": "greatsword",
		"deaths": 0,
		"played_seconds": 10.0,
	})
	store.seed_character(ACCOUNT_C, CIRA, "Cira", "#445566", {
		"health": 55.0,
		"position": [46.0, 0.05, 8.0],
		"equipped_weapon_id": "bow",
		"deaths": 1,
		"played_seconds": 7.0,
	})
	store.select_character(ACCOUNT_A, AYLA)
	store.select_character(ACCOUNT_B, BRAN)
	store.select_character(ACCOUNT_C, CIRA)


func _start_world() -> void:
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	# Park the authored town enemies: this scenario owns the players and the
	# reconnect flow, not the district fight.
	for enemy in town.enemies:
		enemy.set_physics_process(false)
		enemy.global_position = Vector3(-200.0, 0.0, -200.0)

	# Direct invariant: a body flagged invulnerable (the server-latched state
	# before it leaves the tree) cannot lose health.
	var probe := town.spawn_player_slot(3, town.get_player_spawn_position(3), false)
	if probe != null:
		probe.invulnerable = true
		var before := probe.health
		probe.take_damage(25.0)
		_check(is_equal_approx(probe.health, before), "an invulnerable body cannot be damaged")
		probe.invulnerable = false
		probe.take_damage(10.0)
		_check(probe.health < before, "clearing invulnerability restores damage")
		town.despawn_player_slot(3)
		probe.queue_free()

	_check(
		NetProtocol.RECONNECT_GRACE_MS == 10_000,
		"the disconnect grace is exactly ten seconds"
	)
	server = GameServer.new()
	server.simulation = town
	server.character_store = store
	add_child(server)
	var error := server.start({
		"bind": "127.0.0.1",
		"port": 0,
		"handshake_timeout": 2.0,
		"server_id": "reconnect-grace-smoke",
	})
	_check(error == OK, "real GameServer starts with the character store (%s)" % error_string(error))
	_check(
		server.reconnect_grace_ms == 10_000,
		"the real server keeps the product grace default"
	)
	await _wait(0.1)


func _test_immediate_removal_and_resume() -> void:
	var body := _body_for(subject)
	var actor_id := int(subject.welcome.get("actor_id", -1))
	var slot := int(subject.welcome.get("slot", -1))
	_check(body != null, "the subject owns an authoritative body before the drop")
	if body == null:
		return
	var saved_position := body.global_position
	var token := subject.reconnect_token
	_consumed_token = token
	_check(not token.is_empty(), "welcome issues an ephemeral reconnect token")
	_check(token.length() == 64, "the reconnect token carries 256 bits of entropy")
	_check(
		not (token in JSON.stringify(observer.welcome)),
		"another client never receives the reconnect token"
	)
	_check(
		not (token in JSON.stringify(server.describe())),
		"server diagnostics never expose the reconnect token"
	)
	_check(
		observer.actor_registry.has_actor(actor_id),
		"the observer sees the subject actor before the drop"
	)
	var observer_actor_count := observer.actor_registry.count()
	var snapshots_before := observer.latest_snapshot_seq
	_clear_events(observer)

	subject.close()
	await _wait_until(
		func() -> bool:
			return subject.state == NetworkClient.State.CLOSED \
				and server.get_reconnect_reservation_count() == 1,
		DEFAULT_TIMEOUT
	)
	await _wait(0.15)

	# Immediate untargetability: the body left the simulation and tree before
	# any snapshot could advertise it, and the registry no longer has an actor.
	_check(
		not is_instance_valid(body) or not body.is_inside_tree(),
		"the disconnected body leaves the world immediately"
	)
	_check(
		not town.player_slots.has(slot),
		"the simulation slot is empty while the reconnect is pending"
	)
	_check(
		server.actors.get_binding(actor_id) == null,
		"the authoritative actor is unregistered immediately"
	)
	_check(
		server.is_slot_reserved_for_reconnect(slot),
		"the admission slot is reserved for the grace window"
	)
	_check(
		server.get_player_count() == 1 and server.describe()["characters"] == 2,
		"the reserved character still counts toward server capacity"
	)
	_check(
		store.is_online(ACCOUNT_A),
		"the online lease stays held while a reconnect is possible"
	)
	_check(
		_event_count(observer, "despawn", actor_id) == 1,
		"the observer receives exactly one despawn for the dropped actor"
	)
	_check(
		_lifecycle_count(observer, "player_left") == 1,
		"the observer receives exactly one leave event"
	)
	_check(
		not observer.actor_registry.has_actor(actor_id),
		"the offline actor disappears from the observer registry"
	)

	await _wait_until(
		func() -> bool: return observer.latest_snapshot_seq > snapshots_before,
		DEFAULT_TIMEOUT
	)
	_check(
		observer.latest_snapshot_seq > snapshots_before,
		"snapshots continue while the character is offline"
	)

	# While the lease is held for the grace window, the same account cannot
	# enter a second live character.
	var blocked := await _connect_client("same-account", ACCOUNT_A, AYLA)
	_check(blocked != null, "the same-account probe opens a connection")
	if blocked != null:
		_check(
			blocked.rejection_code == "character_online",
			"a second live character is rejected while the grace lease is held"
		)

	# Reattach within the grace window with the single-use token.
	_check(subject.can_reconnect(), "the closed client still holds its reconnect token")
	var reconnect_error := subject.reconnect()
	_check(
		reconnect_error == OK,
		"the client can reopen a connection with the reconnect token (%s)"
		% error_string(reconnect_error)
	)
	await _wait_until(
		func() -> bool:
			return subject.state == NetworkClient.State.JOINED \
				or subject.state == NetworkClient.State.CLOSED,
		DEFAULT_TIMEOUT
	)
	_check(subject.state == NetworkClient.State.JOINED, "the reconnect token reattaches the session")
	if subject.state != NetworkClient.State.JOINED:
		return
	await _wait_until(
		func() -> bool: return not subject.latest_world_state.is_empty(),
		DEFAULT_TIMEOUT
	)

	_check(int(subject.welcome.get("actor_id", -1)) == actor_id, "reconnect restores the same stable actor ID")
	_check(int(subject.welcome.get("slot", -1)) == slot, "reconnect restores the same reserved slot")
	var resumed_body := _body_for(subject)
	_check(resumed_body != null, "the reconnected character owns a body again")
	if resumed_body != null:
		_check(
			resumed_body.global_position.distance_to(saved_position) < 1.0,
			"the validated saved position is restored (%.2f, %.2f)"
			% [resumed_body.global_position.x, resumed_body.global_position.z]
		)
		_check(
			absf(resumed_body.health - 72.5) < 1.0,
			"durable health restores across the reconnect (%.1f)" % resumed_body.health
		)
	_check(
		subject.reconnect_token != token,
		"a successful reconnect rotates the single-use token"
	)
	_check(
		server.get_reconnect_reservation_count() == 0,
		"the reserved slot is consumed by the resume"
	)
	_check(
		_event_count(observer, "spawn", actor_id) == 1,
		"the observer receives exactly one rejoin spawn"
	)
	var rejoins := _rejoin_count(observer, actor_id)
	_check(rejoins == 1, "the rejoin spawn carries the reserved-identity marker")
	_check(
		_lifecycle_count(observer, "player_joined") == 1,
		"the observer receives exactly one rejoin event"
	)
	_check(
		observer.actor_registry.has_actor(actor_id),
		"the observer reacquires the same actor ID"
	)
	_check(
		observer.actor_registry.count() == observer_actor_count,
		"the observer actor set has no duplicate or missing actor"
	)
	for counter in [
		"duplicate_records",
		"duplicate_spawn_events",
		"unknown_actor_events",
		"missing_removals",
		"stale_snapshots",
		"reuse_violations",
		"invalid_records",
	]:
		_check(
			int(observer.actor_registry.get(counter)) == 0,
			"the observer reports no %s across leave and rejoin" % counter
		)
	_check(
		observer.actor_registry.rejoin_spawns == 1,
		"the observer classifies the resume as a legitimate rejoin, not an ID reuse"
	)
	_check(
		observer.snapshots_dropped == 0,
		"the observer never drops a snapshot sequence across the reconnect"
	)


func _test_token_is_single_use() -> void:
	# The subject consumed its original token above. A second connection must
	# not be able to replay it, even while a new token is active.
	var replay := await _connect_client_with(
		"replay",
		{
			"reconnect_token": _consumed_token,
			"character_id": AYLA,
		}
	)
	_check(replay != null, "the replay probe opens a connection")
	if replay == null:
		return
	_check(
		replay.state == NetworkClient.State.CLOSED,
		"a consumed reconnect token is refused"
	)
	_check(
		replay.rejection_code == "invalid_reconnect_token",
		"a replayed token reports the stable rejection code"
	)
	_check(
		server.get_reconnect_reservation_count() == 0 and server.get_player_count() == 2,
		"a rejected replay consumes no reservation or slot"
	)


func _test_unsafe_position_falls_back() -> void:
	var cira := await _connect_client("cira", ACCOUNT_C, CIRA)
	if cira == null:
		return
	var body := _body_for(cira)
	var actor_id := int(cira.welcome.get("actor_id", -1))
	var slot := int(cira.welcome.get("slot", -1))
	var token := cira.reconnect_token
	_check(body != null, "the fallback probe owns a body")
	if body == null:
		return
	# A live point over open water: finite and inside the world bounds, but with
	# no standable ground beneath it.
	body.global_position = UNSAFE_POSITION
	body.velocity = Vector3.ZERO
	await _wait(0.1)
	var fallbacks_before := int(server.describe()["metrics"]["reconnect_position_fallbacks"])
	_clear_events(observer)

	cira.close()
	await _wait_until(
		func() -> bool:
			return cira.state == NetworkClient.State.CLOSED \
				and server.get_reconnect_reservation_count() == 1,
		DEFAULT_TIMEOUT
	)
	await _wait_until(
		func() -> bool: return _event_count(observer, "despawn", actor_id) == 1,
		DEFAULT_TIMEOUT
	)

	var reconnected := await _connect_client_with(
		"cira-reconnect",
		{
			"reconnect_token": token,
			"character_id": CIRA,
		}
	)
	_check(reconnected != null, "the fallback probe reconnects with its token")
	if reconnected == null:
		return
	_check(
		reconnected.state == NetworkClient.State.JOINED,
		"an unsafe saved position does not block the reconnect"
	)
	_check(
		int(reconnected.welcome.get("actor_id", -1)) == actor_id,
		"the fallback reconnect keeps the same stable actor ID"
	)
	await _wait_until(
		func() -> bool:
			var slot_body := _body_for(reconnected)
			return slot_body != null,
		DEFAULT_TIMEOUT
	)
	var restored := _body_for(reconnected)
	var spawn := town.get_player_spawn_position(slot)
	_check(restored != null, "the fallback reconnect spawns a body")
	if restored != null:
		_check(
			restored.global_position.distance_to(spawn) < 1.5,
			"an unsafe saved position falls back to the town spawn (%.2f, %.2f)"
			% [restored.global_position.x, restored.global_position.z]
		)
		_check(
			restored.global_position.distance_to(UNSAFE_POSITION) > 10.0,
			"the unsafe saved position is never restored"
		)
	_check(
		int(server.describe()["metrics"]["reconnect_position_fallbacks"]) > fallbacks_before,
		"the server counts the rejected saved position"
	)
	_check(
		_event_count(observer, "spawn", actor_id) == 1,
		"the observer sees exactly one fallback rejoin spawn"
	)


func _test_grace_expiry_releases_slot() -> void:
	var actor_id := int(subject.welcome.get("actor_id", -1))
	var slot := int(subject.welcome.get("slot", -1))
	var token := subject.reconnect_token
	var body := _body_for(subject)
	_check(body != null, "the resumed character exists before the expiry probe")
	if body == null:
		return
	_clear_events(observer)

	# Measure from the close; the reservation is created on the next server tick.
	var expiry_started := Time.get_ticks_msec()
	subject.close()
	await _wait_until(
		func() -> bool:
			return subject.state == NetworkClient.State.CLOSED \
				and server.get_reconnect_reservation_count() == 1,
		DEFAULT_TIMEOUT
	)
	_check(
		server.is_slot_reserved_for_reconnect(slot),
		"the slot is reserved when the grace window starts"
	)

	await _wait_until(
		func() -> bool: return server.get_reconnect_reservation_count() == 0,
		GRACE_TIMEOUT
	)
	var elapsed := Time.get_ticks_msec() - expiry_started
	_check(
		server.get_reconnect_reservation_count() == 0,
		"the reservation expires without a reconnect"
	)
	_check(
		elapsed >= 9_000,
		"the reservation lasts the full ten-second grace (%.1f s)" % (elapsed / 1000.0)
	)
	_check(
		not server.is_slot_reserved_for_reconnect(slot),
		"the slot is released after the grace"
	)
	_check(
		not town.player_slots.has(slot),
		"the expired actor is removed from the world"
	)
	_check(
		server.actors.get_binding(actor_id) == null,
		"the expired actor can never be targeted or damaged"
	)
	_check(
		not observer.actor_registry.has_actor(actor_id),
		"the observer never sees the expired actor return"
	)
	_check(
		_event_count(observer, "despawn", actor_id) == 1,
		"the expired leave is still exactly one despawn event"
	)
	_check(
		_lifecycle_count(observer, "player_left") == 1,
		"the expired leave is still exactly one lifecycle event"
	)
	await _wait_until(
		func() -> bool: return not store.is_online(ACCOUNT_A),
		DEFAULT_TIMEOUT
	)
	_check(
		not store.is_online(ACCOUNT_A),
		"expiry saves the final state and releases the online lease"
	)

	var stale := await _connect_client_with(
		"expired-token",
		{"reconnect_token": token, "character_id": AYLA}
	)
	_check(stale != null, "the expired-token probe opens a connection")
	if stale != null:
		_check(
			stale.rejection_code == "invalid_reconnect_token",
			"a token is invalid after its grace window expires"
		)

	# The released slot accepts a fresh entry, and the retired actor ID is never
	# reused.
	var fresh := await _connect_client("fresh-entry", ACCOUNT_A, AYLA)
	_check(fresh != null, "the released slot accepts a fresh authenticated entry")
	if fresh != null:
		var fresh_actor := int(fresh.welcome.get("actor_id", -1))
		_check(
			fresh_actor > actor_id,
			"a fresh entry receives a new stable actor ID, never the retired one"
		)
		_check(
			_body_for(fresh) != null,
			"the fresh entry owns a live authoritative body"
		)


## A reconnect inside the ten-second grace still replays absolute offline
## progression: the reservation captured the state at disconnect, so a server
## clock jump between the drop and the resume must expire cooldowns, refill
## dodge charges, and regenerate health under the normal out-of-combat rules.
func _test_offline_progression_within_grace() -> void:
	var clock := server.clock
	var now := clock.now_ms()
	store.seed_character(ACCOUNT_D, DARA, "Dara", "#778899", {
		"health": 40.0,
		"position": [46.0, 0.05, 10.0],
		"equipped_weapon_id": "bow",
		"skill_cooldowns": {"evasive_shot": now + 2_000},
		"dodge_charges": 0,
		"dodge_recharge_at_ms": now + 1_000,
		"dodge_cooldown_at_ms": now + 500,
		"last_combat_at_ms": now,
		"deaths": 0,
		"played_seconds": 5.0,
	})
	var dara := await _connect_client("dara", ACCOUNT_D, DARA)
	if dara == null:
		return
	var body := _body_for(dara)
	_check(body != null, "the offline-progression probe owns a body")
	if body == null:
		return
	_check(
		absf(body.health - 40.0) < 1.0,
		"a fresh join does not invent offline regeneration (%.1f)" % body.health
	)
	var token := dara.reconnect_token
	dara.close()
	await _wait_until(
		func() -> bool:
			return dara.state == NetworkClient.State.CLOSED \
				and server.get_reconnect_reservation_count() == 1,
		DEFAULT_TIMEOUT
	)
	_clear_events(observer)

	# Simulate a thirteen-second jump inside the grace window. The grace itself
	# uses the monotonic tick clock and must be unaffected.
	clock.advance_ms(13_000)
	var reconnected := await _connect_client_with(
		"dara-reconnect",
		{"reconnect_token": token, "character_id": DARA}
	)
	_check(reconnected != null, "the clock-jump probe reconnects with its token")
	if reconnected == null:
		clock.set_offset_ms(0)
		return
	_check(
		reconnected.state == NetworkClient.State.JOINED,
		"a simulated offline gap does not block the in-grace reconnect"
	)
	var restored := _body_for(reconnected)
	_check(restored != null, "the resumed offline character owns a body")
	if restored != null:
		_check(
			restored.health >= 68.0 and restored.health <= restored.max_health,
			"health regenerates across the simulated offline gap (%.1f, at least 70 at the jump)"
			% restored.health
		)
		_check(
			_remaining_for(restored, "evasive_shot") <= 0.001,
			"a cooldown deadline that passed offline is already expired"
		)
		_check(
			restored.get_dodge_charges() == restored.dodge_max_charges,
			"dodge charges refill across the simulated offline gap"
		)
		_check(
			restored.get_dodge_recharge_ratio() >= 1.0,
			"refilled dodge charges report no pending recharge"
		)
	clock.set_offset_ms(0)


func _remaining_for(body: PlayerCharacter, skill_id: String) -> float:
	if body == null or body.skill_set == null:
		return -1.0
	var remaining := body.get_skill_remaining()
	for index in range(body.skill_set.skills.size()):
		var skill: SkillDef = body.skill_set.skills[index]
		if skill == null or String(skill.id) != skill_id:
			continue
		return float(remaining[index]) if index < remaining.size() else -1.0
	return -1.0


func _connect_client(
	label: String, account_id: int, character_id: int
) -> NetworkClient:
	return await _connect_client_with(label, {
		"game_token": store.issue_game_token(account_id),
		"character_id": character_id,
	})


func _connect_client_with(label: String, options: Dictionary) -> NetworkClient:
	var client := NetworkClient.new()
	client.client_name = label
	var client_id := client.get_instance_id()
	client_events[client_id] = {"lifecycle": [], "spawn": [], "despawn": []}
	clients.append(client)
	add_child(client)
	client.lifecycle_received.connect(func(message: Dictionary) -> void:
		client_events[client_id]["lifecycle"].append(message.duplicate(true))
	)
	client.actor_spawned.connect(func(message: Dictionary) -> void:
		client_events[client_id]["spawn"].append(message.duplicate(true))
	)
	client.actor_despawned.connect(func(message: Dictionary) -> void:
		client_events[client_id]["despawn"].append(message.duplicate(true))
	)

	var merged := {"name": label, "auto_input": false}
	for key in options:
		merged[key] = options[key]
	var error := client.connect_to(
		"ws://127.0.0.1:%d" % server.get_actual_port(),
		merged
	)
	_check(error == OK, "%s connection starts (%s)" % [label, error_string(error)])
	await _wait_until(
		func() -> bool:
			return client.state == NetworkClient.State.JOINED \
				or client.state == NetworkClient.State.CLOSED,
		DEFAULT_TIMEOUT
	)
	if client.state != NetworkClient.State.JOINED:
		await _wait_until(
			func() -> bool: return not client.rejection_code.is_empty(),
			DEFAULT_TIMEOUT
		)
		return client
	await _wait_until(
		func() -> bool: return not client.latest_world_state.is_empty(),
		DEFAULT_TIMEOUT
	)
	return client


func _body_for(client: NetworkClient) -> PlayerCharacter:
	if client == null or client.state != NetworkClient.State.JOINED:
		return null
	var slot := int(client.welcome.get("slot", -1))
	if not town.player_slots.has(slot):
		return null
	var body: PlayerCharacter = town.player_slots[slot]
	return body if is_instance_valid(body) else null


func _clear_events(client: NetworkClient) -> void:
	var id := client.get_instance_id()
	for kind in client_events.get(id, {}):
		client_events[id][kind].clear()


func _event_count(client: NetworkClient, kind: String, actor_id: int) -> int:
	var count := 0
	for message in client_events.get(client.get_instance_id(), {}).get(kind, []):
		if int(message.get("actor", {}).get("actor_id", -1)) == actor_id:
			count += 1
	return count


func _rejoin_count(client: NetworkClient, actor_id: int) -> int:
	var count := 0
	for message in client_events.get(client.get_instance_id(), {}).get("spawn", []):
		if int(message.get("actor", {}).get("actor_id", -1)) != actor_id:
			continue
		if bool(message.get("rejoin", false)):
			count += 1
	return count


func _lifecycle_count(client: NetworkClient, event_name: String) -> int:
	var count := 0
	for message in client_events.get(client.get_instance_id(), {}).get("lifecycle", []):
		if String(message.get("event", "")) == event_name:
			count += 1
	return count


func _shutdown() -> void:
	for client in clients.duplicate():
		if client != null and client.state != NetworkClient.State.CLOSED:
			client.close()
	await _wait(0.25)
	if server != null:
		server.stop()
		server.queue_free()
	if town != null:
		town.queue_free()
	if store != null:
		store.queue_free()
	await _wait(0.1)


func _wait_until(predicate: Callable, seconds: float) -> void:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if bool(predicate.call()):
			return
		await get_tree().create_timer(WAIT_STEP, true, false, true).timeout


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds, true, false, true).timeout


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
