extends Node

## In-process acceptance scenario for synchronized content reload (#107).
##
## Starts the real GameServer and two real NetworkClients, then offers a
## compatible scalar pack through the production negotiation path. Both clients
## must receive the manifest and resources, stage them, and publish only after
## the server's activation. A protocol-2 pack must then remain staged while the
## server and both clients keep the previous compatible version.
##
## Run: godot --headless --path . res://tests/content_sync_smoke.tscn

const TownScript = preload("res://scripts/town.gd")
const BASE_MANIFEST := "res://content/manifest.json"
const PLAYER_SOURCE := "res://resources/tunables/player_default.tres"
const TEMP_ROOT := "user://content_sync_smoke"
const WAIT_STEP := 0.02
const TIMEOUT := 10.0

var town: LevelSimulation
var server: GameServer
var clients: Array[NetworkClient] = []
var failures: Array[String] = []

var valid_manifest := ""
var incompatible_manifest := ""
var updated_resource := ""


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("CONTENT SYNC SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("CONTENT SYNC SMOKE FAIL: ", failure)
		print("CONTENT SYNC SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	_remove_tree(TEMP_ROOT)
	_prepare_candidates()
	if valid_manifest.is_empty() or incompatible_manifest.is_empty():
		return
	await _start_world()
	if server == null:
		return
	var first := await _connect_client("sync-one")
	var second := await _connect_client("sync-two")
	if first == null or second == null:
		return
	await _wait(0.4)
	_check(server.content_sync != null, "server exposes synchronized content")
	_check(server.content_sync.active_version == "1.10.0", "server starts on the checked-in version")

	await _test_compatible_reload(first, second)
	await _test_late_join_catches_up()
	await _test_incompatible_stays_staged(first, second)
	await _shutdown()
	_remove_tree(TEMP_ROOT)


func _prepare_candidates() -> void:
	var resource_path := "%s/player_default.tres" % TEMP_ROOT
	var source: PlayerTunables = load(PLAYER_SOURCE)
	if source == null:
		_check(false, "player tunables load for the candidate pack")
		return
	var updated := source.duplicate(true)
	updated.max_health = 130.0
	updated.walk_speed = 6.25
	updated.sprint_speed = 9.5
	DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path(resource_path.get_base_dir())
	)
	var save_error := ResourceSaver.save(updated, resource_path)
	_check(save_error == OK, "candidate resource is written (%s)" % error_string(save_error))
	if save_error != OK:
		return
	updated_resource = resource_path

	var data := _read_json(BASE_MANIFEST)
	_check(not data.is_empty(), "base manifest loads")
	if data.is_empty():
		return
	var valid := data.duplicate(true)
	valid["content_version"] = "1.11.0"
	for entry in valid["resources"]:
		if String(entry.get("id", "")) == "player_default":
			entry["path"] = resource_path
	valid_manifest = "%s/valid/manifest.json" % TEMP_ROOT
	_check(_write_json(valid_manifest, valid), "compatible candidate manifest is written")

	var incompatible := data.duplicate(true)
	incompatible["content_version"] = "2.0.0"
	incompatible["compatibility"]["min_protocol_version"] = 2
	incompatible["compatibility"]["max_protocol_version"] = 2
	incompatible_manifest = "%s/incompatible/manifest.json" % TEMP_ROOT
	_check(
		_write_json(incompatible_manifest, incompatible),
		"incompatible candidate manifest is written"
	)


func _start_world() -> void:
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	server = GameServer.new()
	server.simulation = town
	server.reconnect_grace_ms = 250
	add_child(server)
	var error := server.start({
		"bind": "127.0.0.1",
		"port": 0,
		"handshake_timeout": 2.0,
	})
	_check(error == OK, "real GameServer starts for content sync (%s)" % error_string(error))


func _connect_client(label: String) -> NetworkClient:
	var client := NetworkClient.new()
	client.client_name = label
	add_child(client)
	var error := client.connect_to("ws://127.0.0.1:%d" % server.get_actual_port(), {
		"name": label,
		"sync_content": true,
		"handshake_timeout": 3.0,
	})
	_check(error == OK, "%s connection starts" % label)
	if error != OK:
		return null
	clients.append(client)
	await _wait_until(
		func() -> bool: return client.state == NetworkClient.State.JOINED,
		TIMEOUT
	)
	_check(client.state == NetworkClient.State.JOINED, "%s joins" % label)
	return client


func _test_compatible_reload(first: NetworkClient, second: NetworkClient) -> void:
	var result := server.offer_content_update(valid_manifest)
	_check(String(result.get("outcome", "")) == "staged", "compatible candidate stages")
	await _wait_until(
		func() -> bool:
			return first.content_version == "1.11.0" \
				and second.content_version == "1.11.0" \
				and server.content_sync.active_version == "1.11.0",
		TIMEOUT
	)
	_check(first.content_version == "1.11.0", "first client activates 1.11.0")
	_check(second.content_version == "1.11.0", "second client activates 1.11.0")
	_check(server.content_sync.active_version == "1.11.0", "server activates 1.11.0")
	_check(town.content != null and town.content.content_version == "1.11.0",
		"town simulation publishes 1.11.0")
	_check(first.content_offers_received >= 1, "first client receives the pack offer")
	_check(second.content_offers_received >= 1, "second client receives the pack offer")
	_check(first.content_manifest_bytes > 0, "first client receives manifest and resources")
	_check(first.content_ready_sent >= 1, "first client acknowledges staging")
	_check(second.content_ready_sent >= 1, "second client acknowledges staging")
	_check(first.content_activations >= 1, "first client publishes on activation")
	_check(second.content_activations >= 1, "second client publishes on activation")
	_check(
		is_equal_approx(first.prediction.walk_speed, 6.25),
		"client prediction uses the reloaded walk speed"
	)
	_check(
		is_equal_approx(second.prediction.sprint_speed, 9.5),
		"both clients use the same reloaded sprint speed"
	)
	_check(
		first.content_fingerprint == server.content_sync.active_fingerprint,
		"client and server agree on the manifest fingerprint"
	)
	_check(first.content_version == second.content_version, "clients agree on the version")


## A join after the reload advertises the old local pack in hello, so the
## server must send the now-active bundle rather than the process-start pack.
func _test_late_join_catches_up() -> void:
	var late := await _connect_client("sync-late")
	if late == null:
		return
	await _wait_until(
		func() -> bool: return late.content_version == "1.11.0",
		TIMEOUT
	)
	_check(late.content_version == "1.11.0", "late join receives the active 1.11.0 pack")
	_check(late.content_offers_received >= 1, "late join is offered the active pack")
	_check(late.content_activations >= 1, "late join activates without a reconnect")
	_check(
		is_equal_approx(late.prediction.walk_speed, 6.25),
		"late join prediction matches the active content"
	)
	late.close()
	await _wait(0.2)


func _test_incompatible_stays_staged(first: NetworkClient, second: NetworkClient) -> void:
	var result := server.offer_content_update(incompatible_manifest)
	_check(
		String(result.get("outcome", "")) == "incompatible",
		"protocol-2 candidate is classified incompatible"
	)
	_check(server.content_sync.active_version == "1.11.0", "server keeps the compatible version")
	_check(town.content.content_version == "1.11.0", "town keeps the compatible pack")
	await _wait(0.3)
	_check(first.content_version == "1.11.0", "first client keeps the compatible version")
	_check(second.content_version == "1.11.0", "second client keeps the compatible version")
	_check(
		first.state == NetworkClient.State.JOINED and second.state == NetworkClient.State.JOINED,
		"mismatch handling does not drop either client"
	)
	_check(server.get_player_count() == 2, "both clients remain active on the server")


func _shutdown() -> void:
	for client in clients:
		if client.state != NetworkClient.State.CLOSED:
			client.close()
	await _wait(0.2)
	if server != null:
		server.stop()
	if town != null:
		town.queue_free()
	await _wait(0.1)


func _read_json(path: String) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return {}
	var text := file.get_as_text()
	file.close()
	var parsed: Variant = JSON.parse_string(text)
	return parsed if typeof(parsed) == TYPE_DICTIONARY else {}


func _write_json(path: String, data: Dictionary) -> bool:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(path.get_base_dir()))
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return false
	file.store_string(JSON.stringify(data, "\t"))
	file.close()
	return true


func _remove_tree(path: String) -> void:
	var absolute := ProjectSettings.globalize_path(path)
	var directory := DirAccess.open(absolute)
	if directory == null:
		return
	directory.list_dir_begin()
	while true:
		var name := directory.get_next()
		if name.is_empty():
			break
		if name == "." or name == "..":
			continue
		var child := absolute.path_join(name)
		if directory.current_is_dir():
			_remove_tree(ProjectSettings.localize_path(child))
		else:
			DirAccess.remove_absolute(child)
	directory.list_dir_end()
	DirAccess.remove_absolute(absolute)


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func _wait_until(predicate: Callable, seconds: float) -> void:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if bool(predicate.call()):
			return
		await get_tree().create_timer(WAIT_STEP).timeout


func _check(condition: bool, message: String) -> void:
	if condition:
		print("PASS: ", message)
	else:
		failures.append(message)
		printerr("FAIL: ", message)
