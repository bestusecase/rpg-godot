extends Node

## Dedicated-server bootstrap. The scene contains only the authoritative town
## simulation and the network server: no HUD, camera, local input, hitstop, or
## LocalPresentation. It starts with zero players and stays alive after every
## client disconnects.

@onready var town: LevelSimulation = $Town
@onready var game_server: GameServer = $GameServer

## Optional data-deploy pointer. When set, the server follows the worker's
## active pack and negotiates each new version with connected clients.
var content_watcher: ContentStateWatcher = null
var _last_content_error := ""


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
		StructuredLog.event("rpg-godot-server", "server_config_failed", {
			"reason": "--require-auth needs --auth-url",
		}, "error")
		get_tree().quit(2)
		return
	config["auth_url"] = auth_url
	config["require_auth"] = require_auth
	var error := game_server.start(config)
	if error != OK:
		printerr("SERVER START FAIL: ", error_string(error))
		StructuredLog.event("rpg-godot-server", "server_start_failed", {
			"error": error_string(error),
		}, "error")
		get_tree().quit(2)
		return
	if not str(config.get("content_state", "")).is_empty():
		content_watcher = ContentStateWatcher.new(
			str(config["content_state"]),
			int(config.get("content_poll_ms", 1000))
		)
	print(
		"SERVER WORLD ",
		JSON.stringify({
			"players": town.players.size(),
			"enemies": town.enemies_alive,
			"spawn_local_player": town.spawn_local_player,
			"content_state": str(config.get("content_state", "")),
		})
	)
	StructuredLog.event("rpg-godot-server", "server_world", {
		"players": town.players.size(),
		"enemies": town.enemies_alive,
		"spawn_local_player": town.spawn_local_player,
		"content_state": str(config.get("content_state", "")),
	})


func _process(_delta: float) -> void:
	if content_watcher == null:
		return
	var candidate := content_watcher.poll(Time.get_ticks_msec())
	if candidate.is_empty():
		return
	if not bool(candidate.get("ok", false)):
		var error := String(candidate.get("error", ""))
		if error != _last_content_error:
			_last_content_error = error
			printerr("SERVER CONTENT STAGED ", JSON.stringify({
				"outcome": "state_unreadable",
				"error": error,
			}))
		return
	_last_content_error = ""
	print("SERVER CONTENT CANDIDATE ", JSON.stringify({
		"version": candidate.get("version", ""),
		"commit": candidate.get("commit", ""),
		"path": candidate.get("path", ""),
	}))
	game_server.offer_content_update(String(candidate.get("manifest_path", "")))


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
		elif argument.begins_with("--content-state="):
			config["content_state"] = argument.substr("--content-state=".length())
		elif argument.begins_with("--content-poll-ms="):
			config["content_poll_ms"] = int(
				argument.substr("--content-poll-ms=".length())
			)
		elif argument == "--require-auth":
			config["require_auth"] = true
	return config
