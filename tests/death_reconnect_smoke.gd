extends Node

## Death across the reconnect grace window (#233).
##
## Proves a dying client that drops inside the grace window returns to the death
## screen instead of being given a waypoint, and that after the grace expires a
## fresh entry starts the same character alive at the default waypoint with full
## health. No dead durable state survives the session.
##
## Run: godot --headless --path . res://tests/death_reconnect_smoke.tscn

const TownScript = preload("res://scripts/town.gd")
const ACCOUNT := 1
const AYLA := 101
const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 8.0
const GRACE_MS := 400

var store: MemoryCharacterStore
var town: LevelSimulation
var server: GameServer
var client: NetworkClient
var failures: Array[String] = []
var death_events := 0


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("DEATH RECONNECT SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("DEATH RECONNECT SMOKE FAIL: ", failure)
		print("DEATH RECONNECT SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	store = MemoryCharacterStore.new()
	add_child(store)
	store.seed_character(ACCOUNT, AYLA, "Ayla", "#aabbcc", {"health": 100.0})
	store.select_character(ACCOUNT, AYLA)
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	for enemy in town.enemies:
		enemy.set_physics_process(false)
		enemy.global_position = Vector3(-200.0, 0.0, -200.0)
	server = GameServer.new()
	server.simulation = town
	server.character_store = store
	server.reconnect_grace_ms = GRACE_MS
	add_child(server)
	_check(server.start({"bind": "127.0.0.1", "port": 0}) == OK, "the server starts")

	client = await _connect(store.issue_game_token(ACCOUNT))
	if client == null:
		await _shutdown()
		return
	var slot := int(client.welcome.get("slot", -1))
	var body: PlayerCharacter = town.player_slots.get(slot, null)
	_check(body != null, "the character enters a body")
	if body == null:
		await _shutdown()
		return
	body.take_damage(body.max_health + 1.0, body.global_position, "combat")
	await _wait_until(func() -> bool: return client.awaiting_respawn, DEFAULT_TIMEOUT)
	_check(client.awaiting_respawn, "the first death opens the respawn wait")

	_check(client.reconnect_token != "", "the welcome issued a reconnect token")
	client.close()
	await _wait_until(func() -> bool: return client.can_reconnect(), DEFAULT_TIMEOUT)
	_check(client.can_reconnect(), "the dead client can reconnect within grace")
	_check(client.reconnect() == OK, "the reconnect starts")
	await _wait_until(
		func() -> bool: return client.state == NetworkClient.State.JOINED,
		DEFAULT_TIMEOUT
	)
	_check(client.state == NetworkClient.State.JOINED, "the dead client rejoins inside the grace window")
	await _wait_until(func() -> bool: return death_events >= 2, DEFAULT_TIMEOUT)
	_check(death_events >= 2, "reconnect restores the death screen")
	_check(client.awaiting_respawn, "reconnect keeps the respawn wait")
	_check(_body_for(client) == null, "reconnect does not choose a waypoint for the player")
	_check(client.request_respawn("town_spawn") == OK, "the reconnected player can respawn")
	await _wait_until(func() -> bool: return not client.awaiting_respawn, DEFAULT_TIMEOUT)
	_check(_body_for(client) != null, "respawn recreates the body after reconnect")

	# Die again and let the grace expire. A fresh entry must start alive at the
	# default waypoint, never stuck dead.
	var second_body := _body_for(client)
	if second_body == null:
		await _shutdown()
		return
	second_body.invulnerable = false
	second_body.take_damage(second_body.max_health + 1.0, second_body.global_position, "harbour")
	await _wait_until(func() -> bool: return client.awaiting_respawn, DEFAULT_TIMEOUT)
	client.close()
	await _wait_until(func() -> bool: return client.can_reconnect(), DEFAULT_TIMEOUT)
	await _wait(GRACE_MS / 1000.0 + 0.4)
	_check(not store.is_online(ACCOUNT), "the expired reservation releases the online lease")

	var fresh := await _connect(store.issue_game_token(ACCOUNT))
	_check(fresh != null, "a fresh entry succeeds after the grace expires")
	if fresh != null:
		var resumed := _body_for(fresh)
		_check(resumed != null, "the fresh entry has a living body")
		if resumed != null:
			_check(
				resumed.health > 0.0,
				"the character never relaunches dead"
			)
			_check(
				resumed.global_position.distance_to(TownPosts.position("player_east_gate")) < 0.5,
				"the fresh entry starts at the default waypoint"
			)
		_check(
			store.get_character(AYLA).get("state", {}).get("health", 0.0) > 0.0,
			"the durable state never records zero health"
		)

	await _shutdown()


func _connect(token: String) -> NetworkClient:
	var next := NetworkClient.new()
	next.client_name = "death-reconnect"
	add_child(next)
	next.player_death_received.connect(func(_event: Dictionary) -> void:
		death_events += 1
	)
	var error := next.connect_to("ws://127.0.0.1:%d" % server.get_actual_port(), {
		"name": "death-reconnect",
		"auto_input": false,
		"game_token": token,
		"character_id": AYLA,
	})
	_check(error == OK, "the client connection starts")
	await _wait_until(
		func() -> bool:
			return next.state == NetworkClient.State.JOINED \
				or next.state == NetworkClient.State.CLOSED,
		DEFAULT_TIMEOUT
	)
	if next.state != NetworkClient.State.JOINED:
		return null
	client = next
	return next


func _body_for(target: NetworkClient) -> PlayerCharacter:
	if target == null or target.state != NetworkClient.State.JOINED:
		return null
	var slot := int(target.welcome.get("slot", -1))
	return town.player_slots.get(slot, null)


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func _wait_until(predicate: Callable, timeout := DEFAULT_TIMEOUT) -> void:
	var elapsed := 0.0
	while elapsed < timeout:
		if predicate.call():
			return
		await get_tree().create_timer(WAIT_STEP).timeout
		elapsed += WAIT_STEP


func _check(condition: bool, message: String) -> void:
	if condition:
		print("ok - ", message)
	else:
		failures.append(message)
		printerr("FAIL - ", message)


func _shutdown() -> void:
	if client != null:
		client.queue_free()
	if server != null:
		server.stop()
		server.queue_free()
		server = null
	if town != null:
		town.queue_free()
		town = null
	await _wait(0.1)
