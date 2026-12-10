extends Node

## Authenticated character entry and persistence acceptance test (#95).
##
## Starts the real town simulation and GameServer with an injected
## MemoryCharacterStore that implements the auth-service character contract:
## single-use game tokens, one online character per account, durable state, and
## atomic switching. Proves:
## - an incompatible protocol is rejected before the store is consulted,
## - invalid, missing, and expired game tokens attach no character,
## - one account cannot have two characters online,
## - health, position, equipped weapon, cooldown deadlines, dodge timing, and
##   lifetime metadata restore on rejoin and after a server restart,
## - switching saves the outgoing character before attaching the selected one,
## - transient presentation state is never persisted.
##
## Run: godot --headless --path . res://tests/character_persistence_smoke.tscn

const TownScript = preload("res://scripts/town.gd")

const ACCOUNT := 1
const AYLA := 101
const BRAN := 102

const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0

var store: MemoryCharacterStore
var town: LevelSimulation
var server: GameServer
var clients: Array[NetworkClient] = []
var failures: Array[String] = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("CHARACTER PERSISTENCE SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("CHARACTER PERSISTENCE SMOKE FAIL: ", failure)
		print("CHARACTER PERSISTENCE SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	store = MemoryCharacterStore.new()
	store.name = "CharacterStore"
	add_child(store)
	_seed_roster()
	await _start_world()

	await _test_entry_rejections()
	await _test_join_restores_durable_state()
	await _test_save_rejoin_and_restart()
	await _test_offline_progression_across_restart()
	await _test_switch_saves_outgoing_first()
	await _test_transient_state_is_not_persisted()
	await _shutdown()


func _seed_roster() -> void:
	store.seed_character(ACCOUNT, AYLA, "Ayla", "#aabbcc", {
		"health": 63.5,
		"position": [44.0, 0.05, 11.0],
		"equipped_weapon_id": "bow",
		"skill_cooldowns": {"evasive_shot": _now_ms() + 60_000},
		"dodge_charges": 1,
		"dodge_recharge_at_ms": _now_ms() + 60_000,
		"dodge_cooldown_at_ms": _now_ms() + 60_000,
		"deaths": 4,
		"played_seconds": 321.5,
	})
	store.seed_character(ACCOUNT, BRAN, "Bran", "#112233", {
		"health": 91.0,
		"position": [46.0, 0.05, 8.0],
		"equipped_weapon_id": "greatsword",
		"dodge_charges": 2,
		"deaths": 0,
		"played_seconds": 12.0,
	})
	store.select_character(ACCOUNT, AYLA)


func _start_world() -> void:
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	for enemy in town.enemies:
		enemy.set_physics_process(false)
	server = GameServer.new()
	server.simulation = town
	server.character_store = store
	# Persistence is the subject of this scenario. Keep the disconnect grace
	# short so lease-release assertions do not wait the product ten seconds.
	server.reconnect_grace_ms = 250
	add_child(server)
	var error := server.start({
		"bind": "127.0.0.1",
		"port": 0,
		"handshake_timeout": 2.0,
		"server_id": "character-smoke",
	})
	_check(error == OK, "real GameServer starts with the character store (%s)" % error_string(error))
	await _wait(0.1)


func _test_entry_rejections() -> void:
	# Compatibility wins over everything: the store must not even be asked, so
	# no token is burned and no character exists. This is the server half of the
	# current/too-old/too-new/incompatible-content version matrix.
	var calls_before := store.enter_calls
	var too_old := await _connect_client("too-old-protocol", {
		"game_token": store.issue_game_token(ACCOUNT),
		"character_id": AYLA,
		"protocol": 0,
	})
	_check(
		too_old != null and too_old.rejection_code == "incompatible_protocol",
		"a too-old protocol is rejected before character entry"
	)
	_check(
		String(too_old.rejection.get("reason", "")) == "client_too_old"
			and bool(too_old.rejection.get("update_required", false)),
		"a too-old client receives the update-required reason matrix"
	)
	_check(
		int(too_old.rejection.get("required_protocol", 0)) == NetProtocol.PROTOCOL_VERSION,
		"the too-old rejection carries the required protocol"
	)
	_check(store.enter_calls == calls_before, "the character store is never asked for a too-old protocol")
	_check(town.player_slots.is_empty(), "a too-old protocol attaches no character")
	_drop_client(too_old)

	var too_new := await _connect_client("too-new-protocol", {
		"game_token": store.issue_game_token(ACCOUNT),
		"character_id": AYLA,
		"protocol": NetProtocol.PROTOCOL_VERSION + 1,
	})
	_check(
		too_new != null and too_new.rejection_code == "incompatible_protocol",
		"a too-new protocol is rejected before character entry"
	)
	_check(
		String(too_new.rejection.get("reason", "")) == "client_too_new"
			and bool(too_new.rejection.get("update_required", false)),
		"a too-new client receives the update-required reason matrix"
	)
	_check(store.enter_calls == calls_before, "the character store is never asked for a too-new protocol")
	_check(town.player_slots.is_empty(), "a too-new protocol attaches no character")
	_drop_client(too_new)

	var bad_content := await _connect_client("bad-content", {
		"game_token": store.issue_game_token(ACCOUNT),
		"character_id": AYLA,
		"content_sync": true,
		"content_schema": 2,
	})
	_check(
		bad_content != null and bad_content.rejection_code == "incompatible_content",
		"an incompatible content schema is rejected before character entry"
	)
	_check(
		String(bad_content.rejection.get("reason", "")) == "content_schema_mismatch"
			and bool(bad_content.rejection.get("update_required", false)),
		"an incompatible content client receives the update-required reason matrix"
	)
	_check(
		int(bad_content.rejection.get("required_content_schema", 0)) == 1,
		"the content rejection carries the required schema"
	)
	_check(store.enter_calls == calls_before, "the character store is never asked for incompatible content")
	_check(town.player_slots.is_empty(), "incompatible content attaches no character")
	_drop_client(bad_content)

	var stale_content := await _connect_client("stale-content", {
		"game_token": store.issue_game_token(ACCOUNT),
		"character_id": AYLA,
		"content_sync": false,
		"content_version": "0.0.0",
	})
	_check(
		stale_content != null and stale_content.rejection_code == "incompatible_content"
			and String(stale_content.rejection.get("reason", "")) == "content_version_mismatch",
		"a non-syncing stale content version is rejected before character entry"
	)
	_check(store.enter_calls == calls_before, "the character store is never asked for stale content")
	_check(town.player_slots.is_empty(), "stale content attaches no character")
	_drop_client(stale_content)

	var missing := await _connect_client("missing-token", {"character_id": AYLA})
	_check(
		missing != null and missing.rejection_code == "missing_game_token",
		"a missing game token is rejected"
	)
	_check(town.player_slots.is_empty(), "a missing game token attaches no character")
	_drop_client(missing)

	var invalid := await _connect_client("invalid-token", {
		"game_token": "definitely-not-a-game-token",
		"character_id": AYLA,
	})
	_check(
		invalid != null and invalid.rejection_code == "invalid_game_token",
		"an unknown game token is rejected"
	)
	_check(town.player_slots.is_empty(), "an invalid game token attaches no character")
	_drop_client(invalid)

	var expired := await _connect_client("expired-token", {
		"game_token": store.issue_game_token(ACCOUNT, _now_ms() - 1000),
		"character_id": AYLA,
	})
	_check(
		expired != null and expired.rejection_code == "invalid_game_token",
		"an expired game token is rejected"
	)
	_check(town.player_slots.is_empty(), "an expired game token attaches no character")
	_drop_client(expired)

	# One online character per account: the same account cannot attach another
	# character even with a fresh single-use token.
	var first := await _connect_client("online-first", {
		"game_token": store.issue_game_token(ACCOUNT),
		"character_id": AYLA,
	})
	_check(
		first != null and first.state == NetworkClient.State.JOINED
			and first.character_id == AYLA,
		"a compatible current client proceeds to character selection normally"
	)
	var second := await _connect_client("online-second", {
		"game_token": store.issue_game_token(ACCOUNT),
		"character_id": BRAN,
	})
	_check(
		second != null and second.rejection_code == "character_online",
		"a second character for the same account is rejected while one is online"
	)
	_check(server.get_player_count() == 1, "the rejected second character owns no slot")
	_drop_client(second)
	_drop_client(first)
	await _wait_until(func() -> bool: return not store.is_online(ACCOUNT), DEFAULT_TIMEOUT)
	_check(not store.is_online(ACCOUNT), "closing the connection releases the online lease")


func _test_join_restores_durable_state() -> void:
	# The one-online probe above persisted Ayla's live state when it closed.
	# Reset the fixture so this scenario starts from the known durable values.
	_seed_roster()
	var client := await _connect_client("restore", {
		"game_token": store.issue_game_token(ACCOUNT),
		"character_id": AYLA,
	})
	if client == null:
		return
	_check(client.state == NetworkClient.State.JOINED, "the authenticated character joins")
	_check(client.character_id == AYLA, "welcome identifies the authenticated character")
	_check(str(client.character.get("name", "")) == "Ayla", "welcome carries the account character name")

	var body := _body_for(client)
	_check(body != null, "the server owns the restored character body")
	if body == null:
		_drop_client(client)
		return

	_check(
		absf(body.health - 63.5) < 1.0,
		"health is restored from durable state (%.1f)" % body.health
	)
	_check(String(body.get_active_weapon_id()) == "bow", "the equipped weapon stable ID is restored")
	_check(body.get_dodge_charges() == 1, "stored dodge charges are restored")
	var remaining := body.get_skill_remaining()
	_check(
		not remaining.is_empty() and float(remaining[0]) > 1.0,
		"absolute cooldown deadlines become live timers"
	)
	var position := body.global_position
	_check(
		absf(position.x - 44.0) < 0.6 and absf(position.z - 11.0) < 0.6,
		"the saved position is restored (%.2f, %.2f)" % [position.x, position.z]
	)
	_check(
		body.appearance.get_body_color() == Color.from_string("#aabbcc", Color.BLACK),
		"the account body colour is applied"
	)
	_check(body.display_name == "Ayla", "the account character name is replicated")

	_drop_client(client)
	await _wait_until(func() -> bool: return not store.is_online(ACCOUNT), DEFAULT_TIMEOUT)


func _test_save_rejoin_and_restart() -> void:
	var client := await _connect_client("save", {
		"game_token": store.issue_game_token(ACCOUNT),
		"character_id": AYLA,
	})
	if client == null:
		return
	var body := _body_for(client)
	if body == null:
		_drop_client(client)
		return

	body.take_damage(18.0)
	body.global_position = Vector3(47.5, 0.05, 8.5)
	var saved_health := body.health
	var saved_position := body.global_position

	var replies: Array = []
	client.character_saved.connect(func(result: Dictionary) -> void: replies.append(result))
	_check(client.request_character_save() == OK, "the client can request an explicit save")
	await _wait_until(func() -> bool: return not replies.is_empty(), DEFAULT_TIMEOUT)
	_check(not replies.is_empty() and bool(replies[0].get("ok", false)), "the server acknowledges the save")

	var stored: Dictionary = store.get_character(AYLA)
	var stored_state: Dictionary = stored.get("state", {})
	_check(
		absf(float(stored_state.get("health", -1.0)) - saved_health) < 1.0,
		"a save persists the current health"
	)
	var saved_pos: Array = stored_state.get("position", [])
	_check(
		saved_pos.size() == 3
			and absf(float(saved_pos[0]) - saved_position.x) < 0.5
			and absf(float(saved_pos[2]) - saved_position.z) < 0.5,
		"a save persists the authoritative position"
	)
	_check(String(stored_state.get("equipped_weapon_id", "")) == "bow", "a save persists the weapon ID")
	_check(int(stored_state.get("deaths", -1)) >= 4, "a save keeps lifetime death metadata")
	_check(float(stored_state.get("played_seconds", -1.0)) >= 321.5, "a save accumulates played seconds")

	_drop_client(client)
	await _wait_until(func() -> bool: return not store.is_online(ACCOUNT), DEFAULT_TIMEOUT)

	# Rejoin on the same server.
	var rejoined := await _connect_client("rejoin", {
		"game_token": store.issue_game_token(ACCOUNT),
		"character_id": AYLA,
	})
	var rejoined_body := _body_for(rejoined) if rejoined != null else null
	_check(rejoined_body != null, "the character rejoins the same server")
	if rejoined_body != null:
		_check(
			absf(rejoined_body.health - saved_health) < 1.5,
			"health survives rejoin (%.1f)" % rejoined_body.health
		)
		_check(
			absf(rejoined_body.global_position.x - saved_position.x) < 0.6,
			"position survives rejoin"
		)
	_drop_client(rejoined)
	await _wait_until(func() -> bool: return not store.is_online(ACCOUNT), DEFAULT_TIMEOUT)

	# Restart the world and server against the same character store. The lease
	# was released by the clean disconnect, so the same character can re-enter.
	server.stop()
	server.queue_free()
	town.queue_free()
	await _wait(0.3)
	await _start_world()
	var restarted := await _connect_client("restart", {
		"game_token": store.issue_game_token(ACCOUNT),
		"character_id": AYLA,
	})
	var restarted_body := _body_for(restarted) if restarted != null else null
	_check(restarted_body != null, "the character joins a restarted server")
	if restarted_body != null:
		_check(
			absf(restarted_body.health - saved_health) < 1.5,
			"health survives a server restart (%.1f)" % restarted_body.health
		)
		_check(
			absf(restarted_body.global_position.x - saved_position.x) < 0.6,
			"position survives a server restart"
		)
		_check(String(restarted_body.get_active_weapon_id()) == "bow", "the weapon survives a server restart")
	_drop_client(restarted)
	await _wait_until(func() -> bool: return not store.is_online(ACCOUNT), DEFAULT_TIMEOUT)


## Offline progression uses absolute server time. Restart the server, seed
## deadlines relative to a controlled clock, jump that clock forward, and verify
## that expired skill cooldowns stay expired, every elapsed dodge interval
## refills a charge, and health regenerates at the same out-of-combat delay and
## rate as live play.
func _test_offline_progression_across_restart() -> void:
	const OFFLINE_SECONDS := 15
	server.stop()
	server.queue_free()
	town.queue_free()
	await _wait(0.3)

	var clock := ServerClock.new()
	var now := clock.now_ms()
	store.seed_character(ACCOUNT, AYLA, "Ayla", "#aabbcc", {
		"health": 40.0,
		"position": [44.0, 0.05, 11.0],
		"equipped_weapon_id": "bow",
		"skill_cooldowns": {
			"evasive_shot": now - 1_000,
			"triple_volley": now + 60_000,
		},
		"dodge_charges": 0,
		# The next charge completes one second after the save. The offline gap
		# then contains several full charge intervals, so the restored character
		# must refill more than one charge.
		"dodge_recharge_at_ms": now + 1_000,
		"dodge_cooldown_at_ms": now + 500,
		"last_combat_at_ms": now,
		"deaths": 4,
		"played_seconds": 321.5,
	})
	await _start_world()
	server.clock = clock
	clock.advance_ms(OFFLINE_SECONDS * 1000)

	# Exact rule check on a probe body frozen before any live tick: the same
	# 10 s delay and 10 health/s rate used by `_tick_regen` apply to the gap.
	var probe := town.spawn_player_slot(3, town.get_player_spawn_position(3), false)
	if probe != null:
		probe.set_physics_process(false)
		probe.apply_persistent_state({
			"health": 40.0,
			"position": [44.0, 0.05, 11.0],
			"equipped_weapon_id": "bow",
			"last_combat_at_ms": now,
		}, town.content, now + 13_000)
		_check(
			absf(probe.health - 70.0) < 0.01,
			"offline regeneration uses the live delay and rate (%.1f, want 70.0)"
			% probe.health
		)
		town.despawn_player_slot(3)
		if is_instance_valid(probe):
			probe.queue_free()

	var client := await _connect_client("offline", {
		"game_token": store.issue_game_token(ACCOUNT),
		"character_id": AYLA,
	})
	if client == null:
		return
	var body := _body_for(client)
	_check(body != null, "the offline character joins the restarted server")
	if body == null:
		_drop_client(client)
		return

	var expected_health := 40.0 + maxf(
		0.0, float(OFFLINE_SECONDS) - body.regen_delay
	) * body.regen_per_second
	_check(
		body.health >= expected_health - 1.0 and body.health <= body.max_health,
		"offline health regenerates across the restart (%.1f, at least %.1f)"
		% [body.health, expected_health]
	)
	_check(
		_remaining_for(body, "evasive_shot") <= 0.001,
		"a skill cooldown that expired offline stays expired after a restart"
	)
	var future := _remaining_for(body, "triple_volley")
	_check(
		future > 40.0 and future < 50.0,
		"a still-running absolute cooldown subtracts the offline gap (%.1f s)" % future
	)
	_check(
		body.get_dodge_charges() == body.dodge_max_charges,
		"every dodge charge interval that elapsed offline refills a charge"
	)
	_check(
		body.get_dodge_recharge_ratio() >= 1.0,
		"full dodge charges report no pending recharge"
	)
	_drop_client(client)
	await _wait_until(func() -> bool: return not store.is_online(ACCOUNT), DEFAULT_TIMEOUT)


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


func _test_switch_saves_outgoing_first() -> void:
	var client := await _connect_client("switch", {
		"game_token": store.issue_game_token(ACCOUNT),
		"character_id": AYLA,
	})
	if client == null:
		return
	var body := _body_for(client)
	if body == null:
		_drop_client(client)
		return

	body.global_position = Vector3(45.0, 0.05, 10.0)
	body.take_damage(7.0)
	var outgoing_health := body.health
	var outgoing_position := body.global_position

	var results: Array = []
	client.character_switched.connect(func(result: Dictionary) -> void: results.append(result))
	_check(client.request_character_switch(BRAN) == OK, "the client can request a character switch")
	await _wait_until(func() -> bool: return not results.is_empty(), DEFAULT_TIMEOUT)
	_check(not results.is_empty() and bool(results[0].get("ok", false)), "the switch succeeds")
	if results.is_empty() or not bool(results[0].get("ok", false)):
		_drop_client(client)
		return
	_check(int(results[0].get("character", {}).get("id", 0)) == BRAN, "the switch reports the selected character")
	await _wait(0.2)

	var switched := _body_for(client)
	_check(switched != null, "the server owns the selected character body")
	if switched == null:
		_drop_client(client)
		return
	_check(absf(switched.health - 91.0) < 1.5, "the selected character's health is restored")
	_check(String(switched.get_active_weapon_id()) == "greatsword", "the selected character's weapon is restored")
	_check(switched.display_name == "Bran", "the selected character's name is replicated")

	var outgoing: Dictionary = store.get_character(AYLA)
	var outgoing_state: Dictionary = outgoing.get("state", {})
	_check(
		absf(float(outgoing_state.get("health", -1.0)) - outgoing_health) < 1.0,
		"the outgoing character is saved before the switch attaches the selected one"
	)
	var outgoing_saved_pos: Array = outgoing_state.get("position", [])
	_check(
		outgoing_saved_pos.size() == 3
			and absf(float(outgoing_saved_pos[0]) - outgoing_position.x) < 0.5,
		"the outgoing character's position is saved by the switch"
	)
	_check(store.is_online(ACCOUNT), "the account stays online across a character switch")
	_check(server.get_player_count() == 1, "a switch reuses the connection's single slot")

	# Switch back: Bran's live state is saved and Ayla's saved state returns.
	switched.take_damage(11.0)
	var bran_health := switched.health
	results.clear()
	_check(client.request_character_switch(AYLA) == OK, "the client can switch back")
	await _wait_until(func() -> bool: return not results.is_empty(), DEFAULT_TIMEOUT)
	_check(not results.is_empty() and bool(results[0].get("ok", false)), "the switch back succeeds")
	var bran_state: Dictionary = store.get_character(BRAN).get("state", {})
	_check(
		absf(float(bran_state.get("health", -1.0)) - bran_health) < 1.0,
		"switching back saves the outgoing second character"
	)
	await _wait(0.2)
	var ayla_again := _body_for(client)
	_check(ayla_again != null, "the original character is attached again")
	if ayla_again != null:
		_check(absf(ayla_again.health - outgoing_health) < 1.5, "the original character's saved health returns")

	_drop_client(client)
	await _wait_until(func() -> bool: return not store.is_online(ACCOUNT), DEFAULT_TIMEOUT)


func _test_transient_state_is_not_persisted() -> void:
	# Direct store call with extra presentation keys. Only the durable subset may
	# reach the stored character.
	var token := store.issue_game_token(ACCOUNT)
	var entered: Dictionary = await store.enter({
		"game_token": token, "character_id": AYLA, "protocol": 1, "server_id": "transient",
	})
	_check(bool(entered.get("ok", false)), "the store accepts a transient-state probe entry")
	if not bool(entered.get("ok", false)):
		return
	var run_token := str(entered.get("token", ""))
	await store.save(run_token, {
		"health": 77.0,
		"position": [1.0, 2.0, 3.0],
		"equipped_weapon_id": "bow",
		"combo_index": 4,
		"combo_grace": 0.2,
		"animation": "attack_3",
		"animation_phase": "windup",
		"input_buffer": [1, 2, 3],
		"velocity": [9.0, 9.0, 9.0],
	})
	var stored: Dictionary = store.get_character(AYLA).get("state", {})
	for transient in [
		"combo_index", "combo_grace", "animation", "animation_phase",
		"input_buffer", "velocity",
	]:
		_check(not stored.has(transient), "transient state '%s' is not persisted" % transient)
	_check(float(stored.get("health", -1.0)) == 77.0, "durable state still persists beside ignored keys")
	await store.leave(run_token, stored)
	await _wait_until(func() -> bool: return not store.is_online(ACCOUNT), DEFAULT_TIMEOUT)


func _connect_client(label: String, options: Dictionary) -> NetworkClient:
	var client := NetworkClient.new()
	client.client_name = label
	clients.append(client)
	add_child(client)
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
		# Rejections close the socket; wait for the reason code to arrive.
		await _wait_until(
			func() -> bool: return not client.rejection_code.is_empty(),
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


func _drop_client(client: NetworkClient) -> void:
	if client == null:
		return
	if client.state != NetworkClient.State.CLOSED:
		client.close()
	# The node stays in the tree until the close handshake finishes and the
	# server releases the character lease. The process exits after the test.
	clients.erase(client)


func _shutdown() -> void:
	for client in clients.duplicate():
		_drop_client(client)
	await _wait(0.2)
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
		await get_tree().create_timer(WAIT_STEP).timeout


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds, true, false, true).timeout


func _now_ms() -> int:
	return int(Time.get_unix_time_from_system() * 1000.0)


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
