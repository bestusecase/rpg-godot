extends Node

## Single-owner online death presentation acceptance test (#239).
##
## Boots the real online client shell (ClientApp) against a real GameServer and
## proves that exactly one component handles the player death and respawn
## signals, that each event is applied exactly once, and that a replayed event
## cannot show the screen or move the body a second time.
##
## Run: godot --headless --path . res://tests/online_death_owner_smoke.tscn

const TownScript = preload("res://scripts/town.gd")
const CLIENT_APP := preload("res://scenes/net/network_client.tscn")

const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 10.0

var server_town: LevelSimulation
var server: GameServer
var app: Node
var failures: Array[String] = []


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("ONLINE DEATH OWNER SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("ONLINE DEATH OWNER SMOKE FAIL: ", failure)
		print("ONLINE DEATH OWNER SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	server_town = TownScript.new()
	server_town.spawn_local_player = false
	add_child(server_town)
	await _wait(0.8)
	for enemy in server_town.enemies:
		enemy.set_physics_process(false)
		enemy.global_position = Vector3(-200.0, 0.0, -200.0)
	server = GameServer.new()
	server.simulation = server_town
	add_child(server)
	var error := server.start({"bind": "127.0.0.1", "port": 0, "server_id": "death-owner-smoke"})
	_check(error == OK, "the authoritative server starts")
	if error != OK:
		return

	app = CLIENT_APP.instantiate()
	app.connect_url = "ws://127.0.0.1:%d" % server.get_actual_port()
	add_child(app)
	await _wait_until(
		func() -> bool:
			return app.client != null and app.client.state == NetworkClient.State.JOINED,
		DEFAULT_TIMEOUT
	)
	var client: NetworkClient = app.client
	_check(client != null and client.state == NetworkClient.State.JOINED, "the client shell joins")
	if client == null or client.state != NetworkClient.State.JOINED:
		await _shutdown()
		return
	await _wait(0.4)

	_test_single_subscriber(client)
	await _test_death_applied_once(client)
	await _test_respawn_applied_once(client)
	await _test_second_death_is_not_suppressed(client)
	await _shutdown()


func _test_single_subscriber(client: NetworkClient) -> void:
	for signal_name in ["player_death_received", "player_respawned"]:
		var connections := client.get_signal_connection_list(signal_name)
		_check(
			connections.size() == 1,
			"%s has exactly one subscriber (found %d)" % [signal_name, connections.size()]
		)
		for connection in connections:
			var callable: Callable = connection["callable"]
			_check(
				callable.get_object() == app.world_presentation,
				"%s is handled by the world presentation, not the shell" % signal_name
			)


func _test_death_applied_once(client: NetworkClient) -> void:
	var presentation: OnlineWorldPresentation = app.world_presentation
	var hud: Hud = app.hud
	var body := _server_body(client)
	if body == null:
		_check(false, "the server body exists before death")
		return
	body.take_damage(body.max_health + 1.0, body.global_position, "combat")
	await _wait_until(func() -> bool: return client.awaiting_respawn, DEFAULT_TIMEOUT)
	await _wait(0.2)
	_check(client.awaiting_respawn, "the client enters the respawn wait")
	_check(presentation.death_events_applied == 1, "the death is applied exactly once")
	_check(hud.is_death_visible(), "the red death screen is shown")
	_check(
		presentation.local_body != null and not presentation.local_body.visible,
		"the local body is hidden while dead"
	)
	var replay: Dictionary = client.death_event.duplicate(true)
	client.player_death_received.emit(replay)
	client.player_death_received.emit(replay)
	_check(presentation.death_events_applied == 1, "a replayed death is not applied again")
	hud.show_death_map()
	client.player_death_received.emit(replay)
	_check(
		hud.is_death_map_visible(),
		"a replayed death does not reset the open waypoint map"
	)
	hud.hide_death_map()


func _test_respawn_applied_once(client: NetworkClient) -> void:
	var presentation: OnlineWorldPresentation = app.world_presentation
	var hud: Hud = app.hud
	var received: Array[Dictionary] = []
	client.player_respawned.connect(func(event: Dictionary) -> void: received.append(event))
	hud.respawn_requested.emit("town_spawn")
	await _wait_until(func() -> bool: return not client.awaiting_respawn, DEFAULT_TIMEOUT)
	await _wait(0.2)
	_check(received.size() == 1, "the server answered the respawn once")
	_check(presentation.respawn_events_applied == 1, "the respawn is applied exactly once")
	_check(not hud.is_death_visible(), "the respawn hides the death screen")
	_check(
		presentation.local_body != null and presentation.local_body.visible,
		"the local body is restored"
	)
	if presentation.local_body != null:
		presentation.local_body.health = 10.0
	if not received.is_empty():
		client.player_respawned.emit(received[0])
	_check(presentation.respawn_events_applied == 1, "a replayed respawn is not applied again")
	_check(
		presentation.local_body != null and is_equal_approx(presentation.local_body.health, 10.0),
		"a replayed respawn does not restore the body a second time"
	)
	if presentation.local_body != null:
		presentation.local_body.health = presentation.local_body.max_health


func _test_second_death_is_not_suppressed(client: NetworkClient) -> void:
	var presentation: OnlineWorldPresentation = app.world_presentation
	var body := _server_body(client)
	if body == null:
		_check(false, "the server body exists before the second death")
		return
	body.invulnerable = false
	body.take_damage(body.max_health + 1.0, body.global_position, "combat")
	await _wait_until(func() -> bool: return client.awaiting_respawn, DEFAULT_TIMEOUT)
	await _wait(0.2)
	_check(presentation.death_events_applied == 2, "a genuinely new death is applied")
	_check(app.hud.is_death_visible(), "the second death shows the screen")


func _server_body(client: NetworkClient) -> PlayerCharacter:
	var slot := int(client.welcome.get("slot", -1))
	return server_town.player_slots.get(slot, null)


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
	if app != null and is_instance_valid(app):
		app.queue_free()
	if server != null:
		server.stop()
		server.queue_free()
		server = null
	if server_town != null:
		server_town.queue_free()
		server_town = null
	await _wait(0.1)
