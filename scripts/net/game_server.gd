class_name GameServer
extends Node

## Authoritative WSS server for the dedicated town simulation.
##
## One `WebSocketPeer` per client runs over a raw `TCPServer` (TLS when a
## certificate is configured). The server owns:
##
## - the handshake and build/protocol gate before any character exists,
## - the four-character capacity limit and explicit server-full rejection,
## - handshake deadlines, message-size bounds, and per-client input rate limits,
## - stable actor IDs for players, enemies, arrows, and storms,
## - the reliable world-state/lifecycle/actor-event channel and sequenced
##   20 Hz snapshot channel.
##
## There is deliberately no scene reload or quit path when the last client
## leaves: the simulation keeps ticking with zero players.

signal server_ready(info: Dictionary)
signal client_joined(info: Dictionary)
signal client_left(info: Dictionary)
signal client_rejected(connection_id: int, code: String)

const MAX_CHARACTERS := NetProtocol.MAX_PLAYERS
const STATE_HANDSHAKING := 0
const STATE_ACTIVE := 1
const STATE_CLOSING := 2

## Above this queued outbound size a snapshot is skipped. The client would drop
## it as stale anyway; skipping keeps the frequent-state channel fresh.
const MAX_SNAPSHOT_BACKLOG_BYTES := 32 * 1024
const MAX_ACCEPTS_PER_TICK := 8
const CLOSE_FALLBACK_MS := 1000


class Connection:
	extends RefCounted

	var id := 0
	var ws: WebSocketPeer
	var tls: StreamPeerTLS = null
	var accepted_ms := 0
	var state := STATE_HANDSHAKING
	var slot := -1
	var actor_id := -1
	var ready_for_state := false
	var limiter: NetProtocol.RateLimiter = null
	var input_state: PlayerInputState = null
	var last_input_seq := -1
	var input_duplicates := 0
	var input_commands_applied := 0
	var close_at_ms := 0
	var close_sent := false
	var close_reason := ""
	var name := ""


@export var bind_address := "127.0.0.1"
@export var port := NetProtocol.DEFAULT_PORT
@export var handshake_timeout := NetProtocol.DEFAULT_HANDSHAKE_TIMEOUT
@export var tls_cert_path := ""
@export var tls_key_path := ""

## The server ticks the existing LevelSimulation. A town server supplies the
## concrete level; a bare GameServer without a simulation rejects character
## entry instead of inventing a second world.
var simulation: LevelSimulation = null

## Stable identities for players, enemies, arrows, and storms. The registry
## lives for the server lifetime; actor IDs are never reused.
var actors := ActorRegistry.new()

var _tcp: TCPServer
var _tls_options: TLSOptions
var _tls_certificate: X509Certificate
var _tls_key: CryptoKey
var _tls_mode := "none"
var _connections: Dictionary = {}
var _sessions: Dictionary = {}
var _next_connection_id := 1
var _snapshot_accumulator := 0.0
var _snapshot_seq := 0
var _running := false
var _actual_port := 0
var _metrics := {
	"connections": 0,
	"joins": 0,
	"leaves": 0,
	"rejected": 0,
	"inputs": 0,
	"input_commands": 0,
	"input_duplicates": 0,
	"input_rejections": 0,
	"snapshots_sent": 0,
	"snapshots_dropped": 0,
	"actor_spawns": 0,
	"actor_deaths": 0,
	"actor_despawns": 0,
	"world_states_sent": 0,
}


func _ready() -> void:
	set_physics_process(true)


## Starts listening. Returns OK only after the socket is bound; callers print
## the ready line from `describe()` or wait for `server_ready`.
func start(config: Dictionary = {}) -> Error:
	if _running:
		return ERR_ALREADY_IN_USE
	if simulation == null:
		printerr("SERVER CONFIG FAIL: no authoritative simulation assigned")
		return ERR_UNCONFIGURED

	bind_address = str(config.get("bind", bind_address))
	port = int(config.get("port", port))
	handshake_timeout = maxf(
		0.1, float(config.get("handshake_timeout", handshake_timeout))
	)
	tls_cert_path = str(config.get("tls_cert", tls_cert_path))
	tls_key_path = str(config.get("tls_key", tls_key_path))

	var tls_error := _configure_tls()
	if not tls_error.is_empty():
		printerr("SERVER CONFIG FAIL: ", tls_error)
		return ERR_CANT_OPEN

	_tcp = TCPServer.new()
	var listen_error := _tcp.listen(port, bind_address)
	if listen_error != OK:
		printerr(
			"SERVER CONFIG FAIL: could not listen on %s:%d (%s)"
			% [bind_address, port, error_string(listen_error)]
		)
		return listen_error

	_actual_port = _tcp.get_local_port()
	_running = true
	_connect_simulation_signals()
	# Register the enemies that already occupy the world before the first
	# client can join, so its reliable world state is complete.
	_sync_actors()
	var ready_info := describe()
	print("SERVER READY ", JSON.stringify(ready_info))
	server_ready.emit(ready_info)
	return OK


## Stops accepting and closes every tracked peer. Used by tests and clean
## shutdown; normal operation never calls this when the last player leaves.
func stop() -> void:
	if not _running:
		return
	_running = false
	for connection_id in _connections.keys():
		if _connections.has(connection_id):
			_destroy_connection(_connections[connection_id], "shutdown")
	_connections.clear()
	_sessions.clear()
	_disconnect_simulation_signals()
	if _tcp != null:
		_tcp.stop()
		_tcp = null


func _physics_process(delta: float) -> void:
	if not _running:
		return
	_accept_connections()
	for connection_id in _connections.keys():
		if _connections.has(connection_id):
			_poll_connection(_connections[connection_id])
	# Pick up actors spawned by the simulation before building this tick's
	# snapshot, and announce every reliable spawn/death/despawn first.
	_sync_actors()
	if _sessions.is_empty():
		return
	_snapshot_accumulator += delta
	var interval := 1.0 / float(NetProtocol.SNAPSHOT_HZ)
	if _snapshot_accumulator < interval:
		return
	_snapshot_accumulator = maxf(_snapshot_accumulator - interval, 0.0)
	_broadcast_snapshot()


func _accept_connections() -> void:
	var accepted := 0
	while _tcp != null and _tcp.is_connection_available() and accepted < MAX_ACCEPTS_PER_TICK:
		var stream := _tcp.take_connection()
		accepted += 1
		if stream == null:
			continue
		stream.set_no_delay(true)

		var connection := Connection.new()
		connection.id = _next_connection_id
		_next_connection_id += 1
		connection.accepted_ms = Time.get_ticks_msec()
		connection.ws = WebSocketPeer.new()
		connection.ws.inbound_buffer_size = NetProtocol.MAX_MESSAGE_BYTES
		connection.ws.outbound_buffer_size = 64 * 1024
		connection.ws.max_queued_packets = 128
		connection.ws.heartbeat_interval = NetProtocol.HEARTBEAT_SECONDS

		var accept_error := OK
		if _tls_options != null:
			connection.tls = StreamPeerTLS.new()
			accept_error = connection.tls.accept_stream(stream, _tls_options)
			if accept_error == OK:
				accept_error = connection.ws.accept_stream(connection.tls)
		else:
			accept_error = connection.ws.accept_stream(stream)
		if accept_error != OK:
			printerr(
				"SERVER ACCEPT FAIL: connection %d (%s)"
				% [connection.id, error_string(accept_error)]
			)
			continue

		_connections[connection.id] = connection
		_metrics["connections"] = int(_metrics["connections"]) + 1


func _poll_connection(connection: Connection) -> void:
	var now := Time.get_ticks_msec()

	if connection.tls != null:
		connection.tls.poll()
		var tls_status := connection.tls.get_status()
		if (
			tls_status == StreamPeerTLS.STATUS_DISCONNECTED
			or tls_status == StreamPeerTLS.STATUS_ERROR
		):
			_destroy_connection(connection, "tls_disconnected")
			return

	connection.ws.poll()
	var ws_state := connection.ws.get_ready_state()

	if ws_state == WebSocketPeer.STATE_CLOSED:
		if connection.ws.get_close_code() == NetProtocol.CLOSE_TOO_BIG:
			_note_rejection(connection, "message_too_large")
		_destroy_connection(connection, "closed")
		return

	if (
		connection.state == STATE_HANDSHAKING
		and now - connection.accepted_ms >= int(handshake_timeout * 1000.0)
	):
		_reject(connection, "handshake_timeout", "handshake did not complete in time")
		return

	if connection.state == STATE_CLOSING:
		if connection.close_sent:
			if now >= connection.close_at_ms + CLOSE_FALLBACK_MS:
				_destroy_connection(connection, "close_timeout")
			return
		if now < connection.close_at_ms:
			return
		if ws_state == WebSocketPeer.STATE_OPEN:
			connection.ws.close(NetProtocol.CLOSE_POLICY, connection.close_reason)
			connection.close_sent = true
			connection.close_at_ms = now + CLOSE_FALLBACK_MS
		else:
			_destroy_connection(connection, "closed_before_open")
		return

	if ws_state != WebSocketPeer.STATE_OPEN:
		return

	while connection.ws.get_available_packet_count() > 0:
		if not _connections.has(connection.id):
			return
		var packet := connection.ws.get_packet()
		if packet.size() > NetProtocol.MAX_MESSAGE_BYTES:
			_reject(connection, "message_too_large", "message exceeded the byte cap")
			return
		var decoded := NetProtocol.decode(packet.get_string_from_utf8())
		if not bool(decoded.get("ok", false)):
			_reject(connection, "bad_message", str(decoded.get("error", "invalid message")))
			return
		_handle_message(connection, decoded["message"])
		if connection.state == STATE_CLOSING:
			return


func _handle_message(connection: Connection, message: Dictionary) -> void:
	if connection.state == STATE_HANDSHAKING:
		_handle_hello(connection, message)
		return
	if connection.state == STATE_ACTIVE:
		_handle_active_message(connection, message)


func _handle_hello(connection: Connection, message: Dictionary) -> void:
	var hello_error := NetProtocol.verify_hello(message)
	if not hello_error.is_empty():
		var extra := {
			"expected_protocol": NetProtocol.PROTOCOL_VERSION,
			"expected_build": NetProtocol.BUILD_VERSION,
			"client_protocol": message.get("protocol", null),
			"client_build": message.get("build", null),
		}
		_reject(connection, hello_error, "this client is not compatible with the server", extra)
		return
	if _sessions.size() >= MAX_CHARACTERS:
		_reject(
			connection,
			"server_full",
			"the server already has four active characters",
			{"max_players": MAX_CHARACTERS}
		)
		return
	_accept_session(connection, message)


func _accept_session(connection: Connection, message: Dictionary) -> void:
	var slot := _first_free_slot()
	if slot < 0:
		_reject(connection, "server_full", "the server is full", {"max_players": MAX_CHARACTERS})
		return

	connection.state = STATE_ACTIVE
	connection.slot = slot
	connection.name = _clean_name(message.get("name", ""))
	connection.limiter = NetProtocol.RateLimiter.new(
		NetProtocol.INPUT_HZ, NetProtocol.INPUT_BURST
	)
	_sessions[connection.id] = connection
	var body := simulation.spawn_player_slot(
		slot, simulation.get_player_spawn_position(slot), false
	)
	var binding: ActorRegistry.Binding = null
	if body != null:
		# Commands are intent only; this state object is the only path from the
		# client to the authoritative body's control verbs.
		connection.input_state = PlayerInputState.new()
		body.input_state = connection.input_state
		body.display_name = connection.name
		binding = actors.register(NetProtocol.ACTOR_KIND_PLAYER, body, slot)
		if binding != null:
			# The joining client learns this actor from world_state; existing
			# clients get the reliable spawn event below.
			binding.announced = true
			connection.actor_id = binding.actor_id

	# Make sure every actor that existed before this join has an ID, then send
	# the complete world before any frequent-state snapshot.
	_sync_actors()
	_send(connection, NetProtocol.welcome(slot, connection.id, connection.actor_id))
	_send(connection, _build_world_state())
	connection.ready_for_state = true
	_metrics["world_states_sent"] = int(_metrics["world_states_sent"]) + 1
	if binding != null:
		_broadcast_actor_event(
			"spawn",
			actors.record(binding),
			[connection.id]
		)

	var info := {
		"connection": connection.id,
		"slot": slot,
		"actor_id": connection.actor_id,
		"players": _sessions.size(),
		"name": connection.name,
	}
	print("SERVER JOIN ", JSON.stringify(info))
	client_joined.emit(info)
	_broadcast_lifecycle(
		"player_joined", connection.id, slot, _sessions.size(), connection.actor_id
	)
	_metrics["joins"] = int(_metrics["joins"]) + 1


func _handle_active_message(connection: Connection, message: Dictionary) -> void:
	var message_type := String(message.get("t", ""))
	if message_type != "input":
		_reject(connection, "bad_message", "unexpected message type '%s'" % message_type)
		return

	var extracted := NetProtocol.extract_input_commands(message)
	if not bool(extracted.get("ok", false)):
		_reject(connection, "bad_input", str(extracted.get("error", "invalid input")))
		return
	var commands: Array = extracted.get("commands", [])
	if commands.is_empty():
		_reject(connection, "bad_input", "input message carries no commands")
		return

	# A redundant retransmission contains no new sequence. It is cheap to
	# ignore, so it does not consume the sustained input budget; only messages
	# that advance the sequence are rate-limited. A client that spams new
	# sequences still gets the documented input_rate rejection.
	var has_new := false
	for command in commands:
		if int(command.get("seq", -1)) > connection.last_input_seq:
			has_new = true
			break
	if not has_new:
		for _command in commands:
			connection.input_duplicates += 1
			_metrics["input_duplicates"] = int(_metrics["input_duplicates"]) + 1
		return

	if not connection.limiter.allow(Time.get_ticks_msec()):
		_metrics["input_rejections"] = int(_metrics["input_rejections"]) + 1
		_reject(
			connection,
			"input_rate",
			"input exceeded the %d Hz allowance" % NetProtocol.INPUT_HZ
		)
		return

	_metrics["inputs"] = int(_metrics["inputs"]) + 1
	for command in commands:
		var sequence := int(command.get("seq", -1))
		# Duplicates, retransmissions, and commands reordered behind a newer
		# sequence are benign on a lossy link: apply each sequence at most once
		# and ignore the rest instead of disconnecting the client.
		if sequence <= connection.last_input_seq:
			connection.input_duplicates += 1
			_metrics["input_duplicates"] = int(_metrics["input_duplicates"]) + 1
			continue
		var error := NetProtocol.validate_input_command(
			command, connection.last_input_seq, simulation.simulation_ticks
		)
		if not error.is_empty():
			_metrics["input_rejections"] = int(_metrics["input_rejections"]) + 1
			_reject(connection, error, "input command rejected: %s" % error)
			return
		connection.last_input_seq = sequence
		connection.input_commands_applied += 1
		_metrics["input_commands"] = int(_metrics["input_commands"]) + 1
		if connection.input_state != null:
			connection.input_state.apply_command(command)


func _broadcast_snapshot() -> void:
	_snapshot_seq += 1
	var message := _build_snapshot(_input_acks())
	for connection_id in _sessions:
		var connection: Connection = _sessions[connection_id]
		if connection.ws.get_current_outbound_buffered_amount() > MAX_SNAPSHOT_BACKLOG_BYTES:
			_metrics["snapshots_dropped"] = int(_metrics["snapshots_dropped"]) + 1
			continue
		if _send(connection, message) == OK:
			_metrics["snapshots_sent"] = int(_metrics["snapshots_sent"]) + 1


## Per-actor acknowledgement of the newest input sequence the server applied.
## Clients predict only commands newer than their ack, so a correction never
## replays a command the server already simulated.
func _input_acks() -> Dictionary:
	var acks := {}
	for session_id in _sessions:
		var connection: Connection = _sessions[session_id]
		if connection.actor_id > 0:
			acks[connection.actor_id] = connection.last_input_seq
	return acks


func _build_snapshot(input_acks: Dictionary = {}) -> Dictionary:
	return NetProtocol.snapshot(
		_snapshot_seq,
		simulation.simulation_ticks,
		_build_player_records(),
		simulation.enemies_alive,
		simulation.ended,
		actors.records(),
		input_acks
	)


func _build_world_state() -> Dictionary:
	return NetProtocol.world_state(
		_snapshot_seq,
		simulation.simulation_ticks,
		_build_player_records(),
		actors.records(),
		simulation.enemies_alive,
		simulation.ended
	)


## Legacy `players` array kept for existing probes. It gains a stable actor_id
## while retaining slot, position, health, and alive fields.
func _build_player_records() -> Array:
	var players: Array = []
	for slot in range(MAX_CHARACTERS):
		if not simulation.player_slots.has(slot):
			continue
		var body: PlayerCharacter = simulation.player_slots[slot]
		if not is_instance_valid(body):
			continue
		var binding := actors.find_player_slot(slot)
		players.append({
			"slot": slot,
			"actor_id": binding.actor_id if binding != null else -1,
			"pos": [
				snappedf(body.global_position.x, 0.01),
				snappedf(body.global_position.y, 0.01),
				snappedf(body.global_position.z, 0.01),
			],
			"health": snappedf(body.health, 0.1),
			"alive": body.is_alive(),
		})
	return players


## Synchronizes the stable registry with the live simulation, then broadcasts
## reliable spawn/death/despawn events before the next snapshot is built.
func _sync_actors() -> void:
	if simulation == null:
		return
	_discover_actors()

	for binding in actors.bindings():
		var node := binding.node
		if not is_instance_valid(node) or not node.is_inside_tree():
			var despawn_record := actors.record(binding)
			actors.unregister(binding.actor_id)
			_broadcast_actor_event("despawn", despawn_record)
			continue

		if not binding.announced:
			binding.announced = true
			_broadcast_actor_event("spawn", actors.record(binding))

		# Death normally arrives through the simulation death signals. This
		# fallback only covers an actor that was already registered before a
		# signal connection existed; the announcement guard prevents doubles.
		if binding.kind in [
			NetProtocol.ACTOR_KIND_PLAYER,
			NetProtocol.ACTOR_KIND_ENEMY,
		]:
			if not binding.is_alive() and not binding.death_announced:
				binding.death_announced = true
				_broadcast_actor_event("death", actors.record(binding))


func _discover_actors() -> void:
	for slot in simulation.player_slots:
		_register_actor(NetProtocol.ACTOR_KIND_PLAYER, simulation.player_slots[slot], int(slot))
	for body in simulation.players:
		_register_actor(NetProtocol.ACTOR_KIND_PLAYER, body, int(body.player_slot))
	for enemy in simulation.enemies:
		_register_actor(NetProtocol.ACTOR_KIND_ENEMY, enemy)
	for node_name in simulation.enemy_slots:
		_register_actor(NetProtocol.ACTOR_KIND_ENEMY, simulation.enemy_slots[node_name])

	var tree := get_tree()
	if tree == null:
		return
	for node in tree.get_nodes_in_group("arrows"):
		if _is_simulation_actor(node):
			_register_actor(NetProtocol.ACTOR_KIND_ARROW, node)
	for node in tree.get_nodes_in_group("arrow_storms"):
		if _is_simulation_actor(node):
			_register_actor(NetProtocol.ACTOR_KIND_STORM, node)


func _register_actor(kind: String, node: Node, player_slot := -1) -> void:
	if node == null or not is_instance_valid(node) or actors.has_node(node):
		return
	actors.register(kind, node, player_slot)


func _is_simulation_actor(node: Node) -> bool:
	return node is Node \
		and is_instance_valid(node) \
		and node.is_inside_tree() \
		and simulation.is_ancestor_of(node)


func _connect_simulation_signals() -> void:
	if simulation == null:
		return
	if not simulation.player_died.is_connected(_on_simulation_player_died):
		simulation.player_died.connect(_on_simulation_player_died)
	if not simulation.enemy_died.is_connected(_on_simulation_enemy_died):
		simulation.enemy_died.connect(_on_simulation_enemy_died)


func _disconnect_simulation_signals() -> void:
	if simulation == null:
		return
	if simulation.player_died.is_connected(_on_simulation_player_died):
		simulation.player_died.disconnect(_on_simulation_player_died)
	if simulation.enemy_died.is_connected(_on_simulation_enemy_died):
		simulation.enemy_died.disconnect(_on_simulation_enemy_died)


func _on_simulation_player_died(player: PlayerCharacter) -> void:
	_announce_actor_death(
		NetProtocol.ACTOR_KIND_PLAYER, player, player.player_slot
	)


func _on_simulation_enemy_died(enemy: EnemyCharacter) -> void:
	_announce_actor_death(NetProtocol.ACTOR_KIND_ENEMY, enemy)


## Emits the reliable death event at signal time, before any later despawn.
func _announce_actor_death(kind: String, node: Node, player_slot := -1) -> void:
	var binding := actors.get_by_node(node)
	if binding == null:
		binding = actors.register(kind, node, player_slot)
		if binding == null:
			return
		# An actor killed before the next registry sync still needs a spawn
		# event so clients can apply the death that follows it.
		if not binding.announced:
			binding.announced = true
			_broadcast_actor_event("spawn", actors.record(binding))
	if binding.death_announced:
		return
	binding.death_announced = true
	_broadcast_actor_event("death", actors.record(binding))


func _broadcast_actor_event(
	event: String, record: Dictionary, skip_connections: Array = []
) -> void:
	if record.is_empty():
		return
	match event:
		"spawn":
			_metrics["actor_spawns"] = int(_metrics["actor_spawns"]) + 1
		"death":
			_metrics["actor_deaths"] = int(_metrics["actor_deaths"]) + 1
		"despawn":
			_metrics["actor_despawns"] = int(_metrics["actor_despawns"]) + 1
	var message := NetProtocol.actor_event(event, record)
	for session_id in _sessions:
		if session_id in skip_connections:
			continue
		var connection: Connection = _sessions[session_id]
		if not connection.ready_for_state:
			continue
		_send(connection, message)


func _broadcast_lifecycle(
	event: String, connection_id: int, slot: int, count: int, actor_id := -1
) -> void:
	var message := NetProtocol.lifecycle(event, connection_id, slot, count, actor_id)
	for session_id in _sessions:
		_send(_sessions[session_id], message)


func _first_free_slot() -> int:
	for slot in range(MAX_CHARACTERS):
		var used := false
		for session_id in _sessions:
			if int(_sessions[session_id].slot) == slot:
				used = true
				break
		if not used:
			return slot
	return -1


func _clean_name(value: Variant) -> String:
	if typeof(value) != TYPE_STRING:
		return ""
	var cleaned := String(value).strip_edges()
	if cleaned.length() > NetProtocol.MAX_NAME_LENGTH:
		cleaned = cleaned.substr(0, NetProtocol.MAX_NAME_LENGTH)
	return cleaned


func _send(connection: Connection, message: Dictionary) -> Error:
	if connection.ws == null:
		return ERR_UNCONFIGURED
	if connection.ws.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return ERR_UNCONFIGURED
	return connection.ws.send_text(NetProtocol.encode(message))


func _reject(
	connection: Connection, code: String, detail: String, extra: Dictionary = {}
) -> void:
	var message := NetProtocol.reject(code, detail, extra)
	if connection.ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
		connection.ws.send_text(NetProtocol.encode(message))
	_note_rejection(connection, code)
	connection.close_reason = code
	if connection.state == STATE_ACTIVE:
		_detach_character(connection)
	connection.state = STATE_CLOSING
	connection.close_at_ms = Time.get_ticks_msec() + NetProtocol.CLOSE_FLUSH_MS
	connection.close_sent = false


func _note_rejection(connection: Connection, code: String) -> void:
	_metrics["rejected"] = int(_metrics["rejected"]) + 1
	print(
		"SERVER REJECT ",
		JSON.stringify({
			"connection": connection.id,
			"code": code,
			"players": _sessions.size(),
		})
	)
	client_rejected.emit(connection.id, code)


func _detach_character(connection: Connection) -> void:
	if connection.slot < 0 and connection.actor_id < 0:
		return
	var slot := connection.slot
	var actor_id := connection.actor_id
	var binding := actors.get_binding(actor_id)
	var despawn_record := actors.record(binding) if binding != null else {}
	connection.slot = -1
	connection.actor_id = -1
	connection.ready_for_state = false
	_sessions.erase(connection.id)
	if simulation != null:
		if slot >= 0:
			simulation.despawn_player_slot(slot)
		# A dead player leaves the active slot but its corpse stays in the
		# scene. A disconnect removes that body too.
		if binding != null and is_instance_valid(binding.node) \
			and binding.node.get_parent() == simulation:
			simulation.remove_child(binding.node)
			binding.node.queue_free()
	if binding != null:
		actors.unregister(actor_id)
		_broadcast_actor_event("despawn", despawn_record)
	var info := {
		"connection": connection.id,
		"slot": slot,
		"actor_id": actor_id,
		"players": _sessions.size(),
	}
	print("SERVER LEAVE ", JSON.stringify(info))
	client_left.emit(info)
	_metrics["leaves"] = int(_metrics["leaves"]) + 1
	_broadcast_lifecycle(
		"player_left", connection.id, slot, _sessions.size(), actor_id
	)


func _destroy_connection(connection: Connection, reason: String) -> void:
	if not _connections.has(connection.id):
		return
	if connection.state == STATE_ACTIVE:
		_detach_character(connection)
	_connections.erase(connection.id)
	if connection.tls != null:
		var status := connection.tls.get_status()
		if (
			status == StreamPeerTLS.STATUS_HANDSHAKING
			or status == StreamPeerTLS.STATUS_CONNECTED
		):
			connection.tls.disconnect_from_stream()
	connection.ws = null
	if reason != "closed" and reason != "shutdown":
		print(
			"SERVER CLOSE ",
			JSON.stringify({"connection": connection.id, "reason": reason})
		)


func _configure_tls() -> String:
	_tls_options = null
	_tls_certificate = null
	_tls_key = null
	_tls_mode = "none"
	if tls_cert_path.is_empty() and tls_key_path.is_empty():
		return ""
	if tls_cert_path.is_empty() or tls_key_path.is_empty():
		return "both --tls-cert and --tls-key are required"

	var certificate := X509Certificate.new()
	var cert_error := certificate.load(tls_cert_path)
	if cert_error != OK:
		return "could not load TLS certificate '%s' (%s)" % [
			tls_cert_path, error_string(cert_error)
		]
	var key := CryptoKey.new()
	var key_error := key.load(tls_key_path)
	if key_error != OK:
		return "could not load TLS key '%s' (%s)" % [
			tls_key_path, error_string(key_error)
		]
	_tls_certificate = certificate
	_tls_key = key
	_tls_options = TLSOptions.server(key, certificate)
	_tls_mode = "file"
	return ""


## Stable diagnostics for the ready line and tests. Used by CI and operations.
func describe() -> Dictionary:
	return {
		"bind": bind_address,
		"port": _actual_port if _actual_port > 0 else port,
		"tls": _tls_options != null,
		"tls_mode": _tls_mode,
		"protocol": NetProtocol.PROTOCOL_VERSION,
		"build": NetProtocol.BUILD_VERSION,
		"rates": NetProtocol.rates(),
		"max_players": MAX_CHARACTERS,
		"players": _sessions.size(),
		"connections": _connections.size(),
		"actor_count": actors.count(),
		"last_actor_id": actors.last_issued_id(),
		"simulation_ticks": simulation.simulation_ticks if simulation != null else 0,
		"metrics": _metrics.duplicate(),
	}


func get_player_count() -> int:
	return _sessions.size()


func get_actual_port() -> int:
	return _actual_port


func is_running() -> bool:
	return _running
