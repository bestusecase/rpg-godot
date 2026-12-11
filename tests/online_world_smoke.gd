extends Node

## Headless playable online-town acceptance test (#236).
##
## Starts the real authoritative town and GameServer, then attaches real
## NetworkClients to presentation-only copies of the same town scene. It proves
## that joining builds the local body and every replicated enemy, that local
## movement drives the visible body while the server stays authoritative, that a
## second client appears as a remote body, and that death/respawn returns the
## local body at the server-chosen waypoint.
##
## Run: godot --headless --path . res://tests/online_world_smoke.tscn

const TownScript = preload("res://scripts/town.gd")
const ONLINE_WORLD := preload("res://scenes/net/online_world.tscn")

const ACCOUNT_A := 1
const AYLA := 101
const ACCOUNT_B := 2
const BRAN := 201
const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 10.0

var store: MemoryCharacterStore
var server_town: LevelSimulation
var server: GameServer
var failures: Array[String] = []

var client_a: NetworkClient
var client_b: NetworkClient
var world_a: LevelSimulation
var world_b: LevelSimulation
var presentation_a: OnlineWorldPresentation
var presentation_b: OnlineWorldPresentation
var hud_a: Hud
var hud_b: Hud


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("ONLINE WORLD SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("ONLINE WORLD SMOKE FAIL: ", failure)
		print("ONLINE WORLD SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	store = MemoryCharacterStore.new()
	add_child(store)
	_seed()
	await _start_server()
	if server == null:
		return

	client_a = await _join("world-a", ACCOUNT_A, AYLA)
	client_b = await _join("world-b", ACCOUNT_B, BRAN)
	if client_a == null or client_b == null:
		await _shutdown()
		return
	await _wait(0.4)

	_test_world_loaded()
	await _test_local_prediction()
	await _test_remote_player()
	await _test_death_and_respawn()
	await _shutdown()


func _seed() -> void:
	store.seed_character(ACCOUNT_A, AYLA, "Ayla", "#aabbcc", {"health": 100.0})
	store.seed_character(ACCOUNT_B, BRAN, "Bran", "#112233", {"health": 100.0})
	store.select_character(ACCOUNT_A, AYLA)
	store.select_character(ACCOUNT_B, BRAN)


func _start_server() -> void:
	server_town = TownScript.new()
	server_town.spawn_local_player = false
	add_child(server_town)
	await _wait(0.8)
	for enemy in server_town.enemies:
		enemy.set_physics_process(false)
		enemy.global_position = Vector3(-200.0, 0.0, -200.0)
	server = GameServer.new()
	server.simulation = server_town
	server.character_store = store
	add_child(server)
	var error := server.start({"bind": "127.0.0.1", "port": 0, "server_id": "online-world-smoke"})
	_check(error == OK, "the authoritative server starts")
	await _wait(0.1)


func _join(label: String, account_id: int, character_id: int) -> NetworkClient:
	var world := ONLINE_WORLD.instantiate() as LevelSimulation
	add_child(world)
	var hud := Hud.new()
	add_child(hud)
	var client := NetworkClient.new()
	client.client_name = label
	add_child(client)
	var presentation := OnlineWorldPresentation.new()
	add_child(presentation)
	presentation.setup(world, client, hud)
	var error := client.connect_to(
		"ws://127.0.0.1:%d" % server.get_actual_port(),
		{
			"name": label,
			"auto_input": false,
			"game_token": store.issue_game_token(account_id),
			"character_id": character_id,
		}
	)
	_check(error == OK, "%s connection starts" % label)
	await _wait_until(
		func() -> bool:
			return client.state == NetworkClient.State.JOINED \
				or client.state == NetworkClient.State.CLOSED,
		DEFAULT_TIMEOUT
	)
	_check(client.state == NetworkClient.State.JOINED, "%s joins the real server" % label)
	if client.state != NetworkClient.State.JOINED:
		return null
	await _wait_until(func() -> bool: return not client.latest_world_state.is_empty(), DEFAULT_TIMEOUT)
	if label == "world-a":
		world_a = world
		hud_a = hud
		presentation_a = presentation
	else:
		world_b = world
		hud_b = hud
		presentation_b = presentation
	return client


func _test_world_loaded() -> void:
	_check(world_a.presentation_only, "the online world is presentation-only")
	_check(world_a.players.size() == 1, "the online world spawns exactly one local body")
	_check(presentation_a.local_body != null, "the presentation binds the local body")
	_check(
		presentation_a.local_body != null and presentation_a.local_body.get_viewport() != null,
		"the local body is in the rendered scene tree"
	)
	_check(
		presentation_a.local_body != null and presentation_a.local_body.camera != null,
		"the local body owns a camera"
	)
	_check(not world_a.has_node("Enemy0"), "presentation mode skips the authored local spawn")
	_check(world_a.enemies.is_empty(), "presentation mode skips the authored enemy roster")
	await _wait_until(func() -> bool: return presentation_a._enemies.size() > 0, DEFAULT_TIMEOUT)
	_check(presentation_a._enemies.size() == 15, "every replicated enemy has a presentation body")
	_check(
		world_a.town_rules != null and world_a.get_respawn_waypoints().size() == 1,
		"the online world resolves the shared waypoint content"
	)


func _test_local_prediction() -> void:
	var body := presentation_a.local_body
	if body == null:
		_check(false, "the local body exists for prediction")
		return
	client_a.auto_input = true
	client_a.set_command_source(func() -> Dictionary:
		return {"move": Vector2(0.0, 1.0), "look": Vector2.ZERO, "buttons": 0}
	)
	var start := body.global_position
	await _wait(0.6)
	client_a.set_command_source(Callable())
	client_a.auto_input = false
	var moved := body.global_position.distance_to(start)
	_check(moved > 0.2, "local input moves the visible body (%.2f m)" % moved)
	var slot := int(client_a.welcome.get("slot", -1))
	var authoritative: PlayerCharacter = server_town.player_slots.get(slot, null)
	_check(authoritative != null, "the server owns the matching body")
	if authoritative != null:
		_check(
			authoritative.global_position.distance_to(body.global_position) < 2.5,
			"prediction tracks the authoritative body"
		)


func _test_remote_player() -> void:
	await _wait_until(
		func() -> bool: return presentation_a._remote_players.size() >= 1,
		DEFAULT_TIMEOUT
	)
	_check(
		presentation_a._remote_players.size() == 1,
		"the second client appears as a remote body"
	)
	for actor_id in presentation_a._remote_players:
		var remote: PlayerCharacter = presentation_a._remote_players[actor_id]
		_check(is_instance_valid(remote), "the remote body is a live shared appearance node")
		_check(remote.has_node("Nameplate"), "the remote body carries a nameplate")
	_check(hud_a.presence_rows.size() == 1, "the HUD shows the teammate roster")
	_check(presentation_b.local_body != null, "the second client also has a local body")


func _test_death_and_respawn() -> void:
	var slot := int(client_a.welcome.get("slot", -1))
	var body: PlayerCharacter = server_town.player_slots.get(slot, null)
	if body == null:
		_check(false, "the server body exists before death")
		return
	body.take_damage(body.max_health + 1.0, body.global_position, "combat")
	await _wait_until(func() -> bool: return client_a.awaiting_respawn, DEFAULT_TIMEOUT)
	_check(client_a.awaiting_respawn, "the dying online client enters the respawn wait")
	_check(hud_a.is_death_visible(), "the online client shows the shared death screen")
	_check(hud_a.get_death_waypoints().size() == 1, "the online death screen carries the waypoint")
	_check(
		presentation_a.local_body != null and not presentation_a.local_body.visible,
		"the local body disappears while dead"
	)
	_check(client_a.request_respawn("town_spawn") == OK, "the online client asks for a waypoint")
	await _wait_until(
		func() -> bool: return not client_a.awaiting_respawn,
		DEFAULT_TIMEOUT
	)
	_check(not hud_a.is_death_visible(), "the respawn hides the online death screen")
	await _wait(0.2)
	_check(
		presentation_a.local_body != null and presentation_a.local_body.visible,
		"the local body returns after respawn"
	)
	if presentation_a.local_body != null:
		_check(
			presentation_a.local_body.global_position.distance_to(
				TownPosts.position("player_east_gate")
			) < 2.5,
			"the online body returns at the server waypoint"
		)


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
	for client in [client_a, client_b]:
		if client != null and is_instance_valid(client):
			client.queue_free()
	for world in [world_a, world_b]:
		if world != null and is_instance_valid(world):
			world.queue_free()
	if server != null:
		server.stop()
		server.queue_free()
		server = null
	if server_town != null:
		server_town.queue_free()
		server_town = null
	await _wait(0.1)
