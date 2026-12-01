extends Node

## Runs the launcher handoff before gameplay when `--handoff-file` is present.
##
## Editor runs, ./run.sh, and the headless smoke tests do not pass the flag, so
## this node is inert for normal development. A launcher start that cannot
## complete the one-shot handshake exits nonzero instead of entering the world
## without a validated session.

const HandoffClientScript = preload("res://scripts/net/handoff_client.gd")
const HANDOFF_ARG := "--handoff-file="
const MODE_ARG := "--launcher-mode="

var launcher_mode := ""
## Short-lived auth-service token exposed to the game handshake after a
## successful local HELLO. Empty for offline launches.
var game_token := ""


func _ready() -> void:
	var descriptor_path := _argument_value(HANDOFF_ARG)
	if descriptor_path.is_empty():
		return
	launcher_mode = _argument_value(MODE_ARG)

	# Keep gameplay from running before the launcher session is accepted. The
	# handshake uses process-always timers, so it still completes while paused.
	get_tree().paused = true
	var client: HandoffClient = HandoffClientScript.new()
	add_child(client)
	var ok: bool = await client.handshake(descriptor_path)
	if not ok:
		printerr("HANDOFF BOOTSTRAP: launcher handoff failed; refusing to start")
		get_tree().quit(1)
		return
	game_token = client.game_token
	get_tree().paused = false


func _argument_value(prefix: String) -> String:
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with(prefix):
			return argument.substr(prefix.length())
	return ""
