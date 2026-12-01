extends Node

## Runs the launcher handoff before gameplay when `--handoff-file` is present.
##
## Editor runs, ./run.sh, and the headless smoke tests do not pass the flag, so
## this node is inert for normal development. A launcher start that cannot
## complete the one-shot handshake, or an online launch without a live game
## token, exits nonzero instead of entering the world without a validated
## session.

const HandoffClientScript = preload("res://scripts/net/handoff_client.gd")
const HANDOFF_ARG := "--handoff-file="
const MODE_ARG := "--launcher-mode="
const CHARACTER_ARG := "--character-id="
const ONLINE_MODE := "online"

## Emitted once the optional launcher handshake has finished. The online client
## scene waits for this before connecting so it never sends a hello before the
## autoload has the game token.
signal handshake_finished(ok: bool)

var launcher_mode := ""
## Short-lived auth-service token exposed to the game handshake after a
## successful local HELLO. Empty for offline launches.
var game_token := ""
var game_token_expires_at := 0
## True once _ready has completed (or skipped) the handshake.
var finished := false


func _ready() -> void:
	var descriptor_path := _argument_value(HANDOFF_ARG)
	if descriptor_path.is_empty():
		finished = true
		return
	launcher_mode = _argument_value(MODE_ARG)

	# Keep gameplay from running before the launcher session is accepted. The
	# handshake uses process-always timers, so it still completes while paused.
	get_tree().paused = true
	var error := await perform(descriptor_path, launcher_mode)
	if not error.is_empty():
		finished = true
		printerr("HANDOFF BOOTSTRAP: %s; refusing to start" % error)
		handshake_finished.emit(false)
		get_tree().quit(1)
		return
	get_tree().paused = false
	finished = true
	handshake_finished.emit(true)


## Explicit character selection from the launcher. Zero asks the auth service to
## use the account's saved selection.
func requested_character_id() -> int:
	var value := _argument_value(CHARACTER_ARG)
	return int(value) if not value.is_empty() else 0


## Performs the local handshake and validates the optional game token. Returns
## an empty string on success or a token-free error message. The headless smoke
## test calls this directly so online rejection can be exercised without
## quitting the test tree.
func perform(descriptor_path: String, mode: String) -> String:
	launcher_mode = mode
	game_token = ""
	game_token_expires_at = 0

	var client: HandoffClient = HandoffClientScript.new()
	add_child(client)
	var ok: bool = await client.handshake(descriptor_path)
	if not ok:
		return "launcher handoff failed"

	if mode == ONLINE_MODE:
		if client.game_token.is_empty():
			return "online launch is missing the game token"
		if int(client.game_token_expires_at) <= int(Time.get_unix_time_from_system()):
			return "online launch game token is expired"

	game_token = client.game_token
	game_token_expires_at = client.game_token_expires_at
	return ""


func _argument_value(prefix: String) -> String:
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with(prefix):
			return argument.substr(prefix.length())
	return ""
