extends Node

## Minimal playable online-client shell. It connects to the WSS server, performs
## the version handshake, sends 30 Hz input, and tracks snapshots. Gameplay
## replication and prediction are follow-up tickets; this mode proves the real
## client process can join a real headless server.

var client: NetworkClient
var connect_url := ""
var rejected := false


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

	client = NetworkClient.new()
	client.client_name = _name_from_args()
	add_child(client)
	client.joined.connect(_on_joined)
	client.rejected.connect(_on_rejected)
	client.disconnected.connect(_on_disconnected)

	var error := client.connect_to(connect_url, {
		"allow_unsafe_tls": _has_flag("--tls-unsafe"),
		"name": client.client_name,
	})
	if error != OK:
		printerr("CLIENT CONFIG FAIL: ", error_string(error))
		get_tree().quit(2)
		return
	print("CLIENT READY ", JSON.stringify({"url": connect_url}))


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


func _on_rejected(code: String, message: String) -> void:
	rejected = true
	printerr(
		"CLIENT REJECTED ",
		JSON.stringify({"code": code, "message": message})
	)
	get_tree().quit(1)


func _on_disconnected(code: int, reason: String) -> void:
	print(
		"CLIENT DISCONNECTED ",
		JSON.stringify({"code": code, "reason": reason})
	)
	get_tree().quit(1 if rejected else 0)


func _name_from_args() -> String:
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--name="):
			return argument.substr("--name=".length())
	return "online-client"


func _has_flag(flag: String) -> bool:
	return flag in OS.get_cmdline_user_args()
