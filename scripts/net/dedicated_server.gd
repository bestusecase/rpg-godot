extends Node

## Dedicated-server bootstrap. The scene contains only the authoritative town
## simulation and the network server: no HUD, camera, local input, hitstop, or
## LocalPresentation. It starts with zero players and stays alive after every
## client disconnects.

@onready var town: LevelSimulation = $Town
@onready var game_server: GameServer = $GameServer


func _ready() -> void:
	game_server.simulation = town
	var config := _parse_args()
	var auth_url := str(config.get("auth_url", ""))
	var require_auth := bool(config.get("require_auth", false))
	if not auth_url.is_empty():
		# The auth service remains the only database writer. The game server
		# validates the single-use game token and persists durable state over
		# loopback HTTP; it never opens the auth database.
		var store := HTTPCharacterStore.new(auth_url, str(config.get("server_id", "")))
		game_server.character_store = store
		# The town timeline uses the same loopback seam. A restart therefore
		# resumes a cleared town and its absolute deadline in place.
		game_server.town_store = HTTPTownStore.new(
			auth_url, str(config.get("server_id", ""))
		)
	elif require_auth:
		printerr("SERVER CONFIG FAIL: --require-auth needs --auth-url")
		get_tree().quit(2)
		return
	var error := game_server.start(config)
	if error != OK:
		printerr("SERVER START FAIL: ", error_string(error))
		get_tree().quit(2)
		return
	print(
		"SERVER WORLD ",
		JSON.stringify({
			"players": town.players.size(),
			"enemies": town.enemies_alive,
			"spawn_local_player": town.spawn_local_player,
		})
	)


func _parse_args() -> Dictionary:
	var config := {}
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--bind="):
			config["bind"] = argument.substr("--bind=".length())
		elif argument.begins_with("--port="):
			config["port"] = int(argument.substr("--port=".length()))
		elif argument.begins_with("--tls-cert="):
			config["tls_cert"] = argument.substr("--tls-cert=".length())
		elif argument.begins_with("--tls-key="):
			config["tls_key"] = argument.substr("--tls-key=".length())
		elif argument.begins_with("--admin-port="):
			config["admin_port"] = int(argument.substr("--admin-port=".length()))
		elif argument.begins_with("--admin-bind="):
			config["admin_bind"] = argument.substr("--admin-bind=".length())
		elif argument.begins_with("--handshake-timeout="):
			config["handshake_timeout"] = float(
				argument.substr("--handshake-timeout=".length())
			)
		elif argument.begins_with("--reconnect-grace-ms="):
			config["reconnect_grace_ms"] = int(
				argument.substr("--reconnect-grace-ms=".length())
			)
		elif argument.begins_with("--auth-url="):
			config["auth_url"] = argument.substr("--auth-url=".length())
		elif argument.begins_with("--server-id="):
			config["server_id"] = argument.substr("--server-id=".length())
		elif argument == "--require-auth":
			config["require_auth"] = true
	return config
