extends Node

## Dedicated-server bootstrap. The scene contains only the authoritative town
## simulation and the network server: no HUD, camera, local input, hitstop, or
## LocalPresentation. It starts with zero players and stays alive after every
## client disconnects.

@onready var town: LevelSimulation = $Town
@onready var game_server: GameServer = $GameServer


func _ready() -> void:
	game_server.simulation = town
	var error := game_server.start(_parse_args())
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
		elif argument.begins_with("--handshake-timeout="):
			config["handshake_timeout"] = float(
				argument.substr("--handshake-timeout=".length())
			)
	return config
