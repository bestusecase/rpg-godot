extends Node

## Online client shell. It connects to the WSS server, performs the version
## handshake, opens the character lobby for a launcher handoff, then drives the
## presentation-only town from replicated state: input at 30 Hz, snapshots,
## death and respawn screens, and pre-entry rejection screens.

var client: NetworkClient
var connect_url := ""
var rejected := false
var hud: Hud
var world: LevelSimulation
var world_presentation: OnlineWorldPresentation
var character_select: CharacterSelect
var projectile_presentation: ClientProjectilePresentation
var storm_presentation: ClientStormPresentation
## One automatic resume attempt per process, using the ephemeral token from the
## last welcome. A second drop ends the process instead of looping.
var reconnect_attempted := false
## Set once the character screen owns the exit (expired or revoked lobby). The
## connection closing afterwards must not quit or reconnect underneath it.
var lobby_closed := false
## A pre-entry screen is up; the connection closing must not quit under it.
var screen_open := false
## Seconds a session-ending screen waits before exiting by itself.
var exit_delay_seconds := PreEntryScreens.EXIT_DELAY_SECONDS

## The process exit and the Retry reconnect, as signals so a test can observe
## them. With no listener the shell quits or reloads the scene itself.
signal exit_requested(code: int)
signal retry_requested


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--connect="):
			connect_url = argument.substr("--connect=".length())
		elif argument.begins_with("--server-url="):
			connect_url = argument.substr("--server-url=".length())
	if connect_url.is_empty():
		printerr("CLIENT CONFIG FAIL: pass --connect=wss://host:port")
		get_tree().quit(2)
		return

	# The launcher handoff autoload may still be awaiting the loopback HELLO.
	# Connecting before it finishes would send a hello without the game token.
	var handoff := get_node_or_null("/root/HandoffBootstrap")
	if handoff != null and not bool(handoff.finished):
		var ok: bool = await handoff.handshake_finished
		if not ok:
			return

	hud = Hud.new()
	add_child(hud)
	if not hud.status_retry_requested.is_connected(_on_status_retry):
		hud.status_retry_requested.connect(_on_status_retry)
	if not hud.status_quit_requested.is_connected(_on_status_quit):
		hud.status_quit_requested.connect(_on_status_quit)

	# Reuse the town geometry and environment in presentation-only mode. Local
	# simulation, authored enemies, AI, damage, and progression never run.
	world = load("res://scenes/net/online_world.tscn").instantiate() as LevelSimulation
	if world != null:
		add_child(world)

	client = NetworkClient.new()
	client.client_name = _name_from_args()
	add_child(client)
	world_presentation = OnlineWorldPresentation.new()
	add_child(world_presentation)
	world_presentation.setup(world, client, hud)
	# Draw smooth server-owned arrow tracers. The node never resolves hits; it
	# only samples the authoritative interpolation and predicted launch model.
	projectile_presentation = ClientProjectilePresentation.new()
	projectile_presentation.client = client
	add_child(projectile_presentation)
	# Draw server-owned Arrow Storm zones plus client-side cosmetic falling
	# arrows and the local aiming marker.
	storm_presentation = ClientStormPresentation.new()
	storm_presentation.client = client
	add_child(storm_presentation)
	client.joined.connect(_on_joined)
	client.rejected.connect(_on_rejected)
	client.disconnected.connect(_on_disconnected)
	client.presence_changed.connect(_on_presence_changed)
	client.prediction_updated.connect(_on_prediction_updated)
	client.content_applied.connect(_on_content_applied)
	client.content_status_received.connect(_on_content_status)

	var game_token := ""
	var character_id := 0
	if handoff != null:
		game_token = str(handoff.game_token)
		character_id = int(handoff.requested_character_id())
	var use_lobby := not game_token.is_empty()
	character_select = CharacterSelect.new()
	add_child(character_select)
	character_select.setup(client)
	character_select.quit_requested.connect(_on_status_quit)
	character_select.closed.connect(_on_lobby_closed)
	character_select.visible = use_lobby
	var error := client.connect_to(connect_url, {
		"allow_unsafe_tls": _has_flag("--tls-unsafe"),
		"name": client.client_name,
		"game_token": game_token,
		"character_id": character_id,
		"lobby": use_lobby,
	})
	if error != OK:
		printerr("CLIENT CONFIG FAIL: ", error_string(error))
		_show_screen("unreachable", error_string(error))
		return
	print("CLIENT READY ", JSON.stringify({"url": connect_url}))


func _process(_delta: float) -> void:
	if client == null or hud == null:
		return
	hud.set_town_countdown(
		client.get_town_countdown_ms(), client.is_town_countdown()
	)


## Escape cancels the local storm marker immediately. The client also asks the
## server-side aim to cancel, so the two can never disagree about the next cast.
func _unhandled_input(event: InputEvent) -> void:
	if client != null and event.is_action_pressed("ui_cancel"):
		client.cancel_storm_aim()


func _on_joined(welcome: Dictionary) -> void:
	print(
		"CLIENT JOINED ",
		JSON.stringify({
			"slot": welcome.get("slot", -1),
			"protocol": welcome.get("protocol", -1),
			"build": welcome.get("build", ""),
			"rates": welcome.get("rates", {}),
		})
	)
	print("CLIENT ONLINE")
	_refresh_presence()


## The HUD health bar is bound only to the replicated local actor. Teammates go
## to the separate roster panel with their own names and health.
func _refresh_presence() -> void:
	if hud == null:
		return
	var local := client.get_local_presence()
	if not local.is_empty():
		hud.set_local_identity(String(local.get("name", client.client_name)))
		hud.set_health(
			float(local.get("health", 100.0)),
			float(local.get("max_health", 100.0))
		)
	hud.set_presence(client.get_teammates())


func _on_presence_changed(_teammates: Array) -> void:
	_refresh_presence()


## The server published the same validated pack this client staged. The next
## snapshots carry the rebounded actor records; presence and skills rebase from
## them, so the HUD and prediction stay on the server's version.
func _on_content_applied(version: String, fingerprint: String) -> void:
	print("CLIENT CONTENT ACTIVE ", JSON.stringify({
		"version": version,
		"fingerprint": fingerprint,
	}))
	_refresh_presence()


func _on_content_status(notice: Dictionary) -> void:
	if String(notice.get("state", "")) == "active":
		return
	print("CLIENT CONTENT STAGED ", JSON.stringify({
		"version": notice.get("version", ""),
		"state": notice.get("state", ""),
		"code": notice.get("code", ""),
	}))


func _on_prediction_updated(_state: Dictionary) -> void:
	# A real client draws its local avatar at the predicted render position here.
	# The headless client proves the data path without a 3D presentation.
	pass


## Scenario seam: deliver a server rejection as the network client would.
func receive_rejection(code: String, message: String) -> void:
	_on_rejected(code, message)


func _on_rejected(code: String, message: String) -> void:
	rejected = true
	# The launcher parses this one structured line to explain an update-required
	# mismatch and offer the signed self-update. `client.rejection` is already
	# whitelisted to version metadata, so no token or password can reach it.
	var details: Dictionary = {"code": code, "message": message}
	if client != null:
		for key in client.rejection:
			if key == "code":
				continue
			details[key] = client.rejection[key]
	printerr("CLIENT REJECTED ", JSON.stringify(details))
	if CharacterStore.is_lobby_refusal(code) and character_select != null:
		# The character screen shows the reason and owns the exit.
		lobby_closed = true
		return
	if PreEntryScreens.exits_immediately(code):
		# Incompatibility quits so the launcher can run a compatibility update.
		_exit(1)
		return
	_show_screen(code, message)


## Shows the recoverable pre-entry screen for `code` over everything else.
func _show_screen(code: String, message: String) -> void:
	screen_open = true
	if character_select != null:
		character_select.visible = false
	if hud == null:
		_exit(1)
		return
	PreEntryScreens.present(hud, code, message, exit_delay_seconds)


func _exit(code: int) -> void:
	if exit_requested.get_connections().is_empty():
		get_tree().quit(code)
	else:
		exit_requested.emit(code)


func _on_lobby_closed(code: String) -> void:
	lobby_closed = true
	printerr("CLIENT REJECTED ", JSON.stringify({"code": code, "message": "lobby closed"}))
	if client != null:
		client.close()


func _on_status_retry() -> void:
	if hud != null:
		hud.hide_status()
	if retry_requested.get_connections().is_empty():
		get_tree().reload_current_scene()
	else:
		retry_requested.emit()


func _on_status_quit() -> void:
	_exit(0)


func _on_disconnected(code: int, reason: String) -> void:
	print(
		"CLIENT DISCONNECTED ",
		JSON.stringify({"code": code, "reason": reason})
	)
	if lobby_closed or screen_open:
		return
	# A dropped connection can use the single-use reconnect token from the last
	# welcome while the server's ten-second grace window is open. The token is
	# never printed; a successful welcome rotates it.
	if (
		not rejected
		and not reconnect_attempted
		and client != null
		and client.can_reconnect()
	):
		reconnect_attempted = true
		print(
			"CLIENT RECONNECTING ",
			JSON.stringify({"grace_ms": client.reconnect_grace_ms})
		)
		if client.reconnect() == OK:
			return
	if rejected:
		_exit(1)
		return
	if client == null or client.welcome.is_empty():
		_show_screen("unreachable", "The server could not be reached.")
		return
	screen_open = true
	if character_select != null:
		character_select.visible = false
	if hud != null:
		hud.show_status(
			"DISCONNECTED FROM THE TOWN",
			"The connection dropped. Retry, or quit and relaunch from the launcher.",
			true
		)
	else:
		_exit(0)


func _name_from_args() -> String:
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--name="):
			return argument.substr("--name=".length())
	return "online-client"


func _has_flag(flag: String) -> bool:
	return flag in OS.get_cmdline_user_args()
