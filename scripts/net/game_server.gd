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
## A connection waiting for the character store to attach a character. It owns
## no slot and no body until the store accepts the game token.
const STATE_ENTERING := 3
## An authenticated character lobby. The game token was already exchanged for a
## server-side lobby token; no body or admission slot exists yet.
const STATE_LOBBY := 4

## Periodic durable save. An idle character still renews its online lease.
const AUTOSAVE_MS := 10_000

## Periodic durable town save. Enemy health changes are frequent and not worth
## an HTTP write per hit, so the server converges the persisted timeline on this
## cadence in addition to every phase transition and enemy death.
const TOWN_AUTOSAVE_MS := 5_000
## A failed town write is retried after this delay instead of every tick.
const TOWN_SAVE_RETRY_MS := 5_000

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
	# Content version the client advertises in its hello. It is a negotiation
	# hint, never an authority: the server always offers its own validated pack.
	var content_version := ""
	var content_fingerprint := ""
	var content_sync_enabled := false
	var content_activated_version := ""
	# Authenticated character entry. A connection without a run token is an
	# offline/dev session and is never persisted.
	var account_id := -1
	var character_id := -1
	var run_token := ""
	var character: Dictionary = {}
	var body: PlayerCharacter = null
	var entry_started_ms := 0
	var entered_ms := 0
	var last_save_ms := 0
	var save_pending := false
	var switch_pending := false
	var session_deaths := 0
	# Server-brokered lobby. The token is held only by this process and never
	# sent to the client; the client exchanges roster operations over WSS.
	var lobby_token := ""
	# Temporary per-player death. The character row, lease, and roster slot all
	# survive; only the body is detached while the dying client alone sees the
	# respawn screen. Saves during this window use the pre-death durable state.
	var awaiting_respawn := false
	var death_state: Dictionary = {}
	var death_equipment: Array[String] = []
	var death_captured_ms := 0
	# Only the hash of the ephemeral reconnect capability is kept. The plaintext
	# token is sent once in `welcome` and never logged or stored.
	var reconnect_token_hash := ""


## A disconnected character whose slot, stable actor identity, and durable state
## stay reserved for the reconnect grace window. Only the token hash is kept;
## the plaintext capability lives solely with the client.
class ReconnectReservation:
	extends RefCounted

	var token_hash := ""
	var reserved_ms := 0
	var expires_ms := 0
	var connection_id := 0
	var slot := -1
	var actor_id := -1
	var account_id := -1
	var character_id := -1
	var run_token := ""
	var character: Dictionary = {}
	var state: Dictionary = {}
	var death_equipment: Array[String] = []
	var name := ""
	var awaiting_respawn := false


@export var bind_address := "127.0.0.1"
@export var port := NetProtocol.DEFAULT_PORT
@export var handshake_timeout := NetProtocol.DEFAULT_HANDSHAKE_TIMEOUT
@export var tls_cert_path := ""
@export var tls_key_path := ""

## Loopback-only diagnostics listener. Disabled at `-1`; `0` asks the operating
## system for an ephemeral port. It answers a read-only JSON `status` command
## and never exposes a gameplay or control RPC.
@export var admin_bind_address := "127.0.0.1"
@export var admin_port := -1

## Disconnect grace. A dropped character keeps its admission slot and stable
## actor ID for exactly this long. The product default is ten seconds; tests may
## shorten it to keep persistence scenarios fast.
@export var reconnect_grace_ms := NetProtocol.RECONNECT_GRACE_MS

## Shared clear deadline. The town stays empty for this long after the last
## living enemy dies, then the authored roster respawns in place. The deadline
## is absolute server time, so a client reconnect never restarts it.
## Milliseconds the town stays cleared before the roster respawns. The live
## TownRules is the only default; start() fills this from content unless an
## operator or test explicitly overrides it.
var town_clear_respawn_ms := 0

## The server ticks the existing LevelSimulation. A town server supplies the
## concrete level; a bare GameServer without a simulation rejects character
## entry instead of inventing a second world.
var simulation: LevelSimulation = null

## Synchronized content reload (#107). The server stages a candidate, offers the
## fingerprinted pack to every connected client, and publishes only after every
## client acknowledged the same version. Null until start().
var content_sync: ContentSyncServer = null

## Character entry and durable-state seam. When assigned, the hello must carry a
## valid single-use game token and the selected character is restored from the
## store before any slot or body exists. A null store keeps the offline/dev
## behaviour where existing harness clients join without an account.
var character_store: CharacterStore = null

## Absolute server-time source for durable deadlines and offline progression.
## Durable timestamps are Unix-epoch milliseconds so they survive a restart;
## connection cadence and the reconnect grace keep using the monotonic tick
## clock. Tests inject their own instance and advance it to simulate a time
## jump without sleeping.
var clock := ServerClock.new()

## Stable identity for this game server process. Stored with the online lease
## for operator diagnostics; it is not a security boundary.
var server_id := ""

## Stable identities for players, enemies, arrows, and storms. The registry
## lives for the server lifetime; actor IDs are never reused.
var actors := ActorRegistry.new()

## Authoritative swing/hit/death identity and duplicate suppression. The body
## still decides what a swing hits; this object only labels and de-duplicates
## the resulting reliable events.
var combat := CombatAuthority.new()

var _tcp: TCPServer
var _admin := GameAdminSocket.new()
var _started_at_ms := 0
## Wall-clock completion of the most recent successful durable write. Autosave
## telemetry is advisory diagnostics; durable state remains the database.
var _last_character_save_at_ms := 0
var _last_town_save_at_ms := 0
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
var _auth_configured := false
var _require_auth := false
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
	"character_saves": 0,
	"character_switches": 0,
	"character_entries": 0,
	"combat_swings": 0,
	"combat_damage": 0,
	"combat_deaths": 0,
	"combat_duplicates": 0,
	"projectile_shots": 0,
	"projectile_despawns": 0,
	"storm_spawns": 0,
	"storm_despawns": 0,
	"storm_ticks": 0,
	"player_deaths": 0,
	"character_deaths": 0,
	"player_respawns": 0,
	"reconnect_reservations": 0,
	"reconnect_resumes": 0,
	"reconnect_expiries": 0,
	"reconnect_rejections": 0,
	"reconnect_position_fallbacks": 0,
	"reconnect_identity_fallbacks": 0,
	"town_clear_countdowns": 0,
	"town_clear_respawns": 0,
	"town_enemies_respawned": 0,
	"town_restores": 0,
	"town_elapsed_respawns": 0,
	"town_saves": 0,
	"town_save_failures": 0,
	"town_load_failures": 0,
}

## Disconnect grace reservations keyed by reconnect-token hash, plus a slot
## index so the reserved admission slot is never handed to a different player.
var _reservations: Dictionary = {}
var _reservation_by_slot: Dictionary = {}

## Last swing ID assigned to each authoritative player body, keyed by instance
## id. Damage reported by an enemy uses it to join the hit to its swing.
var _swing_ids: Dictionary = {}

## Damage-source identity for one in-flight storm tick, keyed by the caster's
## instance id. It is separate from `_swing_ids` so a storm tick can never
## steal the identity of the player's melee or arrow swing.
var _storm_tick_ids: Dictionary = {}

## Monotonic ID for the reliable per-player death menu event. Damage/death
## bookkeeping uses `combat`; this labels the temporary-death flow and lets a
## client reject a replayed menu event.
var _player_death_seq := 0

## Shared town timeline. The deadline is absolute Unix-epoch milliseconds from
## `clock`; there is deliberately no per-connection timer.
var _town_phase := NetProtocol.TOWN_PHASE_ACTIVE
var _town_respawn_at_ms := 0
var _town_clear_count := 0
## Absolute time before which a fresh clear may start its countdown. Content
## owns this respawn cooldown; zero allows an immediate second countdown.
var _town_next_clear_at_ms := 0

## Durable town timeline seam. When assigned, the server restores the roster,
## health/alive state, and absolute deadline at startup and writes the complete
## timeline back on each phase transition, enemy death, and autosave.
var town_store: TownStore = null
var _town_loaded := false
var _town_save_pending := false
var _town_save_in_flight := false
var _town_last_save_ms := 0
var _town_save_retry_at_ms := 0


func _ready() -> void:
	set_physics_process(true)


## Starts listening. Returns OK only after the socket is bound; callers print
## the ready line from `describe()` or wait for `server_ready`.
func start(config: Dictionary = {}) -> Error:
	if _running:
		return ERR_ALREADY_IN_USE
	if simulation == null:
		printerr("SERVER CONFIG FAIL: no authoritative simulation assigned")
		StructuredLog.event("rpg-godot-server", "server_config_failed", {
			"reason": "no authoritative simulation assigned",
		}, "error")
		return ERR_UNCONFIGURED

	# A dedicated server treats every player death as temporary: the town and
	# the other players keep simulating even when no player body is alive.

	bind_address = str(config.get("bind", bind_address))
	port = int(config.get("port", port))
	handshake_timeout = maxf(
		0.1, float(config.get("handshake_timeout", handshake_timeout))
	)
	tls_cert_path = str(config.get("tls_cert", tls_cert_path))
	tls_key_path = str(config.get("tls_key", tls_key_path))
	admin_bind_address = str(config.get("admin_bind", admin_bind_address))
	admin_port = int(config.get("admin_port", admin_port))
	_auth_configured = not str(config.get("auth_url", "")).is_empty()
	_require_auth = bool(config.get("require_auth", false))
	reconnect_grace_ms = maxi(
		0, int(config.get("reconnect_grace_ms", reconnect_grace_ms))
	)
	# The live town rules own the default clear countdown. A test or operator
	# config value still overrides it for scenario control.
	var default_respawn_ms := 0
	if simulation.town_rules != null:
		default_respawn_ms = simulation.town_rules.clear_countdown_ms
	town_clear_respawn_ms = maxi(
		0, int(config.get("town_clear_respawn_ms", default_respawn_ms))
	)
	if config.has("server_id"):
		server_id = str(config["server_id"])
	if character_store != null and not character_store.is_inside_tree():
		add_child(character_store)
	if town_store != null and not town_store.is_inside_tree():
		add_child(town_store)

	var tls_error := _configure_tls()
	if not tls_error.is_empty():
		printerr("SERVER CONFIG FAIL: ", tls_error)
		StructuredLog.event("rpg-godot-server", "server_config_failed", {
			"reason": tls_error,
		}, "error")
		return ERR_CANT_OPEN

	_tcp = TCPServer.new()
	var listen_error := _tcp.listen(port, bind_address)
	if listen_error != OK:
		printerr(
			"SERVER CONFIG FAIL: could not listen on %s:%d (%s)"
			% [bind_address, port, error_string(listen_error)]
		)
		StructuredLog.event("rpg-godot-server", "server_config_failed", {
			"reason": "listen failed",
			"bind": bind_address,
			"port": port,
			"error": error_string(listen_error),
		}, "error")
		return listen_error

	_actual_port = _tcp.get_local_port()
	if admin_port >= 0:
		if not GameAdminSocket.is_loopback_bind(admin_bind_address):
			printerr(
				"SERVER CONFIG FAIL: admin listener %q must be loopback"
				% admin_bind_address
			)
			StructuredLog.event("rpg-godot-server", "server_config_failed", {
				"reason": "admin listener is not loopback",
				"bind": admin_bind_address,
			}, "error")
			_tcp.stop()
			_tcp = null
			return ERR_INVALID_PARAMETER
		var admin_error := _admin.start(admin_bind_address, admin_port)
		if admin_error != OK:
			printerr(
				"SERVER CONFIG FAIL: could not listen on admin %s:%d (%s)"
				% [admin_bind_address, admin_port, error_string(admin_error)]
			)
			StructuredLog.event("rpg-godot-server", "server_config_failed", {
				"reason": "admin listen failed",
				"bind": admin_bind_address,
				"port": admin_port,
				"error": error_string(admin_error),
			}, "error")
			_tcp.stop()
			_tcp = null
			return admin_error
	_started_at_ms = _now_ms()
	if server_id.is_empty():
		server_id = "godot:%d" % _actual_port
	_running = true
	_connect_simulation_signals()
	# Restore the durable town timeline before the first client can join. The
	# memory store resolves synchronously; the HTTP store resumes on a later
	# tick, before snapshots exist. A server without a store keeps the fresh
	# level state.
	if town_store != null:
		_restore_town_state()
	else:
		_town_loaded = true
	# Register the enemies that already occupy the world before the first
	# client can join, so its reliable world state is complete.
	_sync_actors()
	# The server owns the synchronized activation boundary. A candidate is not
	# published by the simulation's local auto-apply path; it becomes live only
	# after every connected client staged the same version.
	simulation.auto_apply_content_updates = false
	content_sync = ContentSyncServer.new()
	content_sync.configure(simulation.content_applier, simulation.content_manifest_path)
	if content_sync.active_version.is_empty():
		printerr("SERVER CONTENT FAIL: no active content pack")
		StructuredLog.event("rpg-godot-server", "content_failed", {
			"reason": "no active content pack",
		}, "error")
	else:
		print("SERVER CONTENT ACTIVE ", JSON.stringify(content_sync.advertisement()))
		StructuredLog.event("rpg-godot-server", "content_active", content_sync.advertisement())
	var ready_info := describe()
	print("SERVER READY ", JSON.stringify(ready_info))
	StructuredLog.event("rpg-godot-server", "server_ready", ready_info)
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
	# A server shutdown is not a droppable session: persist and release every
	# pending reconnect reservation instead of leaving a lease behind.
	for token_hash in _reservations.keys():
		if _reservations.has(token_hash):
			_expire_reservation(token_hash)
	_reservations.clear()
	_reservation_by_slot.clear()
	_disconnect_simulation_signals()
	_admin.stop()
	if _tcp != null:
		_tcp.stop()
		_tcp = null


func _physics_process(delta: float) -> void:
	if not _running:
		return
	# Hold new connections until a configured town store has restored the
	# timeline, so no client can observe the fresh level just before a cleared
	# town is applied.
	if town_store == null or _town_loaded:
		_accept_connections()
	for connection_id in _connections.keys():
		if _connections.has(connection_id):
			_poll_connection(_connections[connection_id])
	# Persist live characters on a bounded cadence. The save also renews the
	# online lease, so an idle character stays online without any input.
	_autosave_characters()
	# Converge the durable town timeline without writing on every hit.
	_autosave_town()
	# A reservation that reaches its deadline is removed before snapshots are
	# built, so the retired actor can never leak back into world state.
	_expire_reconnect_reservations(Time.get_ticks_msec())
	# Respawn the cleared town in place before actor discovery, so the new
	# roster spawns are announced in the same tick.
	_tick_town_clear()
	# Publish a negotiated content pack between simulation ticks, before this
	# tick's actor discovery and snapshot. Every client already staged it, so
	# the next snapshot is built entirely from the new pack.
	_tick_content_sync()
	# Pick up actors spawned by the simulation before building this tick's
	# snapshot, and announce every reliable spawn/death/despawn first.
	_sync_actors()
	# Answer loopback diagnostics independently of gameplay. The socket is
	# disabled unless the operator asked for it.
	_admin.poll(Time.get_ticks_msec(), Callable(self, "_admin_status"))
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

	if connection.state == STATE_HANDSHAKING \
		and now - connection.accepted_ms >= int(handshake_timeout * 1000.0):
		_reject(connection, "handshake_timeout", "handshake did not complete in time")
		return
	if connection.state == STATE_ENTERING \
		and now - connection.entry_started_ms >= int(handshake_timeout * 1000.0):
		_reject(connection, "handshake_timeout", "character entry did not complete in time")
		return
	if connection.state == STATE_LOBBY \
		and now - connection.entry_started_ms >= lobby_timeout_ms():
		_reject(connection, "lobby_expired", "the character lobby timed out")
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
	if connection.state == STATE_LOBBY:
		_handle_lobby_message(connection, message)
		return
	if connection.state == STATE_ACTIVE:
		_handle_active_message(connection, message)


func _handle_hello(connection: Connection, message: Dictionary) -> void:
	# Protocol, build, and content compatibility are always checked first. A
	# client that cannot speak this protocol or the active content schema never
	# reaches the character store, so it cannot create or attach a character,
	# burn a single-use game token, or receive state.
	var content := _active_content_advertisement()
	var compatibility := NetProtocol.evaluate_hello(
		message,
		NetProtocol.PROTOCOL_VERSION,
		NetProtocol.BUILD_VERSION,
		int(content.get("schema_version", 0)),
		String(content.get("version", ""))
	)
	if not bool(compatibility.get("ok", false)):
		var code := String(compatibility.get("code", "bad_hello"))
		_reject(
			connection,
			code,
			_client_compatibility_message(code),
			compatibility.get("extra", {})
		)
		return
	# Content advertisement is a negotiation hint for a compatible client. A
	# matching schema that is behind the active version is brought up to date
	# before the next activation; an incompatible schema was rejected above.
	connection.content_sync_enabled = bool(message.get("content_sync", false))
	connection.content_version = str(message.get("content_version", ""))
	connection.content_fingerprint = str(message.get("content_fingerprint", ""))
	# A reconnect token is validated before the capacity gate: its reservation is
	# already counted against the four-character cap and owns the reserved slot.
	var reconnect_token := str(message.get("reconnect_token", "")).strip_edges()
	if not reconnect_token.is_empty():
		_resume_character(connection, message, reconnect_token)
		return
	# A full server refuses before the lobby spends the single-use game token, so
	# the client's Retry can present the same token again.
	var wants_lobby := character_store != null and character_store.requires_token() \
		and bool(message.get("lobby", false))
	if wants_lobby and _character_count_total() >= MAX_CHARACTERS:
		_reject(
			connection,
			"server_full",
			"the server already has four active characters",
			{"max_players": MAX_CHARACTERS}
		)
		return
	# The new two-phase entry opens an authenticated lobby instead of attaching
	# a character. No admission slot is consumed until `lobby_enter`.
	if character_store != null and character_store.requires_token() \
		and bool(message.get("lobby", false)):
		var lobby_game_token := str(message.get("game_token", "")).strip_edges()
		if lobby_game_token.is_empty():
			_reject(
				connection,
				"missing_game_token",
				"this server requires an authenticated game handoff token"
			)
			return
		connection.state = STATE_LOBBY
		connection.entry_started_ms = Time.get_ticks_msec()
		_begin_lobby(connection, lobby_game_token)
		return
	if _character_count_total() >= MAX_CHARACTERS:
		_reject(
			connection,
			"server_full",
			"the server already has four active characters",
			{"max_players": MAX_CHARACTERS}
		)
		return

	if character_store != null and character_store.requires_token():
		var game_token := str(message.get("game_token", "")).strip_edges()
		if game_token.is_empty():
			_reject(
				connection,
				"missing_game_token",
				"this server requires an authenticated game handoff token"
			)
			return
		connection.state = STATE_ENTERING
		connection.entry_started_ms = Time.get_ticks_msec()
		_begin_character_entry(connection, message, game_token)
		return

	_accept_session(connection, message)


## Exchanges the game token for a server-side lobby token and opens the roster
## screen. The client receives the roster and stable errors, never the token.
func _begin_lobby(connection: Connection, game_token: String) -> void:
	var result: Dictionary = await character_store.begin_lobby({
		"game_token": game_token,
		"protocol": NetProtocol.PROTOCOL_VERSION,
		"server_id": server_id,
	})
	if not _connections.has(connection.id) or connection.state != STATE_LOBBY:
		return
	if not bool(result.get("ok", false)):
		_reject(
			connection,
			str(result.get("code", "lobby_open_failed")),
			str(result.get("message", "the character lobby could not be opened"))
		)
		return
	connection.lobby_token = str(result.get("lobby_token", ""))
	connection.account_id = int(result.get("account_id", 0))
	_send(connection, NetProtocol.welcome(
		-1,
		connection.id,
		-1,
		{},
		"",
		0,
		_active_content_advertisement()
	))
	_send_lobby_state(connection, result)


func _handle_lobby_message(connection: Connection, message: Dictionary) -> void:
	if connection.lobby_token.is_empty():
		_reject(connection, "lobby_not_open", "the character lobby is not open")
		return
	var message_type := String(message.get("t", ""))
	if message_type == "lobby_enter":
		await _enter_from_lobby(connection, int(message.get("character_id", 0)))
		return
	if message_type == "lobby_list":
		_send_lobby_state(connection, await character_store.lobby_list(connection.lobby_token))
		return
	if message_type == "lobby_create":
		_send_lobby_state(connection, await character_store.lobby_create(
			connection.lobby_token,
			str(message.get("name", "")),
			str(message.get("body_color", ""))
		))
		return
	if message_type == "lobby_select":
		_send_lobby_state(connection, await character_store.lobby_select(
			connection.lobby_token, int(message.get("character_id", 0))
		))
		return
	if message_type == "lobby_delete":
		_send_lobby_state(connection, await character_store.lobby_delete(
			connection.lobby_token,
			int(message.get("character_id", 0)),
			str(message.get("name", ""))
		))
		return
	_reject(connection, "bad_message", "unexpected lobby message type '%s'" % message_type)


func _send_lobby_state(connection: Connection, result: Dictionary) -> void:
	if not _connections.has(connection.id) or connection.state != STATE_LOBBY:
		return
	_send(connection, NetProtocol.lobby_state(
		bool(result.get("ok", false)),
		result.get("characters", []),
		int(result.get("limit", 0)),
		int(result.get("selected_id", 0)),
		str(result.get("code", "")),
		str(result.get("message", ""))
	))


## Consumes the lobby token and attaches the chosen character. The normal
## admission, welcome, world-state, and persistence path follows.
func _enter_from_lobby(connection: Connection, character_id: int) -> void:
	var result: Dictionary = await character_store.lobby_enter(
		connection.lobby_token, character_id
	)
	if not _connections.has(connection.id) or connection.state != STATE_LOBBY:
		return
	if not bool(result.get("ok", false)):
		# A stale token ends the lobby; a character-specific validation failure
		# stays on the screen so the player can choose again.
		var code := str(result.get("code", "lobby_enter_failed"))
		if CharacterStore.is_lobby_refusal(code):
			_reject(connection, code, str(result.get("message", "the character lobby is closed")))
			return
		_send_lobby_state(connection, {
			"ok": false,
			"code": code,
			"message": str(result.get("message", "lobby entry was rejected")),
			"characters": [],
			"limit": 0,
			"selected_id": 0,
		})
		return
	var character: Variant = result.get("character", {})
	if typeof(character) != TYPE_DICTIONARY or (character as Dictionary).is_empty():
		_reject(connection, "invalid_character_state", "the lobby returned no character")
		return
	connection.lobby_token = ""
	connection.account_id = int(result.get("account_id", connection.account_id))
	connection.character_id = int((character as Dictionary).get("id", character_id))
	connection.run_token = str(result.get("token", ""))
	connection.character = (character as Dictionary).duplicate(true)
	connection.state = STATE_ENTERING
	_accept_session(connection, {}, connection.character)


## How long a connection may sit in the lobby. It is the store's lobby-token
## lifetime, so the server never outlives a token it cannot refresh.
func lobby_timeout_ms() -> int:
	if character_store != null:
		return character_store.lobby_ttl_ms()
	return CharacterStore.LOBBY_TTL_MS


## Asks the character store to validate the game token, enforce one online
## character per account, and load the selected character. Nothing is spawned
## until the store accepts. The coroutine may complete synchronously for the
## in-memory store or after an HTTP round trip for the auth-backed store.
func _begin_character_entry(
	connection: Connection, message: Dictionary, game_token: String
) -> void:
	var result: Dictionary = await character_store.enter({
		"game_token": game_token,
		"character_id": int(message.get("character_id", 0)),
		"protocol": NetProtocol.PROTOCOL_VERSION,
		"server_id": server_id,
	})
	if not _connections.has(connection.id) or connection.state != STATE_ENTERING:
		return
	if not bool(result.get("ok", false)):
		_reject(
			connection,
			str(result.get("code", "character_entry_failed")),
			str(result.get("message", "character entry was rejected"))
		)
		return
	var character: Variant = result.get("character", {})
	if typeof(character) != TYPE_DICTIONARY or (character as Dictionary).is_empty():
		_reject(connection, "invalid_character_state", "the character store returned no character")
		return
	connection.account_id = int(result.get("account_id", 0))
	connection.character_id = int((character as Dictionary).get("id", 0))
	connection.run_token = str(result.get("token", ""))
	connection.character = (character as Dictionary).duplicate(true)
	_accept_session(connection, message, connection.character)


## Reattaches a reserved character for a valid single-use reconnect token. The
## token is bound to the dropped account, character, and session; only its hash
## is stored. The stable actor ID and admission slot are restored, and the saved
## position is validated before the body is spawned.
func _resume_character(
	connection: Connection, message: Dictionary, reconnect_token: String
) -> void:
	var now := Time.get_ticks_msec()
	var token_hash := NetProtocol.hash_reconnect_token(reconnect_token)
	var reservation: ReconnectReservation = _reservations.get(token_hash, null)
	if reservation == null:
		_metrics["reconnect_rejections"] = int(_metrics["reconnect_rejections"]) + 1
		_reject(
			connection,
			"invalid_reconnect_token",
			"reconnect token is invalid, expired, or already used"
		)
		return
	if now >= reservation.expires_ms:
		_expire_reservation(token_hash)
		_metrics["reconnect_rejections"] = int(_metrics["reconnect_rejections"]) + 1
		_reject(connection, "invalid_reconnect_token", "reconnect grace has expired")
		return
	var requested_character := int(message.get("character_id", 0))
	if (
		requested_character > 0
		and reservation.character_id > 0
		and requested_character != reservation.character_id
	):
		_metrics["reconnect_rejections"] = int(_metrics["reconnect_rejections"]) + 1
		_reject(
			connection,
			"invalid_reconnect_token",
			"reconnect token is bound to a different character"
		)
		return

	var state := CharacterStore.whitelist_state(reservation.state)
	var position := _validated_reconnect_position(state, reservation.slot)
	state["position"] = [
		snappedf(position.x, 0.01),
		snappedf(position.y, 0.01),
		snappedf(position.z, 0.01),
	]
	var identity := reservation.character.duplicate(true)
	if not identity.is_empty():
		identity["state"] = state.duplicate(true)

	connection.state = STATE_ACTIVE
	connection.slot = reservation.slot
	connection.account_id = reservation.account_id
	connection.character_id = reservation.character_id
	connection.run_token = reservation.run_token
	connection.name = reservation.name
	connection.character = identity
	connection.limiter = NetProtocol.RateLimiter.new(
		NetProtocol.INPUT_HZ, NetProtocol.INPUT_BURST
	)
	# A reconnecting client starts a fresh input stream. Keeping the old
	# sequence would make every new command look like a duplicate.
	connection.last_input_seq = -1
	connection.session_deaths = 0
	connection.entered_ms = now
	connection.last_save_ms = now
	connection.awaiting_respawn = reservation.awaiting_respawn
	connection.death_state = (
		reservation.state.duplicate(true) if reservation.awaiting_respawn else {}
	)
	connection.death_equipment = []
	if reservation.awaiting_respawn:
		connection.death_equipment = reservation.death_equipment.duplicate()
	connection.death_captured_ms = now
	connection.input_state = null

	var binding: ActorRegistry.Binding = null
	if connection.awaiting_respawn:
		# Reconnect inside the grace window restores the awaiting-respawn state
		# and the death screen instead of choosing a waypoint for the player.
		# The reserved body identity is retired; the next respawn issues a new
		# stable actor through the normal spawn path.
		connection.body = null
		connection.actor_id = reservation.actor_id
		if reservation.actor_id > 0:
			actors.forget_reconnect_reservation(reservation.actor_id)
	else:
		binding = _spawn_character_body(
			connection,
			identity,
			position,
			state,
			reservation.actor_id
		)
		if binding == null:
			if connection.body != null and is_instance_valid(connection.body):
				simulation.despawn_player_slot(connection.slot)
				if connection.body.get_parent() == simulation:
					simulation.remove_child(connection.body)
				connection.body.queue_free()
				connection.body = null
			connection.state = STATE_ENTERING
			connection.slot = -1
			connection.run_token = ""
			connection.character = {}
			_reject(
				connection, "invalid_character_state", "the reserved character could not be restored"
			)
			return

	_sessions[connection.id] = connection
	# Single use: the old capability is consumed before the new one is issued.
	_reservations.erase(token_hash)
	_reservation_by_slot.erase(reservation.slot)
	_sync_actors()
	var new_token := _issue_reconnect_token(connection)
	_send(
		connection,
		NetProtocol.welcome(
			connection.slot,
			connection.id,
			connection.actor_id,
			identity,
			new_token,
			reconnect_grace_ms,
			_active_content_advertisement()
		)
	)
	_send(connection, _build_world_state())
	connection.ready_for_state = true
	_content_after_join(connection)
	_metrics["world_states_sent"] = int(_metrics["world_states_sent"]) + 1
	if connection.awaiting_respawn:
		_player_death_seq += 1
		_send(connection, NetProtocol.player_death(
			_player_death_seq,
			connection.actor_id,
			connection.slot,
			"combat",
			_character_identity(connection),
			true,
			false,
			simulation.get_respawn_waypoints() if simulation != null else []
		))
	else:
		_broadcast_actor_event("spawn", actors.record(binding), [connection.id], true)

	var info := {
		"connection": connection.id,
		"slot": connection.slot,
		"actor_id": connection.actor_id,
		"players": _sessions.size(),
		"name": connection.name,
		"account_id": connection.account_id,
		"character_id": connection.character_id,
	}
	print("SERVER RECONNECT ", JSON.stringify(info))
	StructuredLog.event("rpg-godot-server", "player_reconnect", info)
	_metrics["reconnect_resumes"] = int(_metrics["reconnect_resumes"]) + 1
	client_joined.emit(info)
	_broadcast_lifecycle(
		"player_joined", connection.id, connection.slot, _sessions.size(), connection.actor_id
	)


## Returns the saved position when it is still safe and free; otherwise the
## authoritative slot spawn. Never trusts the client for either value: the
## stored state was captured by the server at disconnect.
func _validated_reconnect_position(
	state: Dictionary, slot: int, count_fallback := true
) -> Vector3:
	var fallback := simulation.get_player_spawn_position(slot)
	var raw: Variant = state.get("position", [])
	if typeof(raw) != TYPE_ARRAY or (raw as Array).size() != 3:
		return fallback
	var values: Array = raw
	var desired := Vector3(float(values[0]), float(values[1]), float(values[2]))
	if desired.is_finite() and simulation.is_safe_reconnect_position(desired, slot):
		return desired
	if not count_fallback:
		return fallback
	_metrics["reconnect_position_fallbacks"] = (
		int(_metrics["reconnect_position_fallbacks"]) + 1
	)
	print("SERVER RECONNECT FALLBACK ", JSON.stringify({
		"slot": slot,
		"reason": "unsafe_saved_position",
	}))
	return fallback


## Builds the grace reservation at disconnect. The online lease is deliberately
## kept alive so another session cannot claim the account or slot; it is
## released by `_expire_reservation` if no reconnect arrives.
func _reserve_reconnect(connection: Connection, final_state: Dictionary) -> void:
	if reconnect_grace_ms <= 0 or connection.reconnect_token_hash.is_empty():
		return
	var now := Time.get_ticks_msec()
	var reservation := ReconnectReservation.new()
	reservation.token_hash = connection.reconnect_token_hash
	reservation.reserved_ms = now
	reservation.expires_ms = now + reconnect_grace_ms
	reservation.connection_id = connection.id
	reservation.slot = connection.slot
	reservation.actor_id = connection.actor_id
	reservation.account_id = connection.account_id
	reservation.character_id = connection.character_id
	reservation.run_token = connection.run_token
	reservation.state = final_state.duplicate(true)
	reservation.character = connection.character.duplicate(true)
	if not reservation.character.is_empty():
		reservation.character["state"] = final_state.duplicate(true)
	reservation.name = connection.name
	reservation.awaiting_respawn = connection.awaiting_respawn
	reservation.death_equipment = connection.death_equipment.duplicate()
	_reservations[reservation.token_hash] = reservation
	if reservation.slot >= 0:
		_reservation_by_slot[reservation.slot] = reservation.token_hash
	_metrics["reconnect_reservations"] = int(_metrics["reconnect_reservations"]) + 1
	print("SERVER RECONNECT RESERVED ", JSON.stringify({
		"connection": connection.id,
		"slot": reservation.slot,
		"actor_id": reservation.actor_id,
		"expires_in_ms": reconnect_grace_ms,
		"character_id": reservation.character_id,
	}))
	# Persist the final state now, but keep the lease. A server crash during the
	# grace window therefore loses at most the reconnect, never the state.
	_persist_reconnect_state(reservation)


func _persist_reconnect_state(reservation: ReconnectReservation) -> void:
	if character_store == null or reservation.run_token.is_empty():
		return
	await character_store.save(reservation.run_token, reservation.state)


func _expire_reconnect_reservations(now_ms: int) -> void:
	for token_hash in _reservations.keys():
		if not _reservations.has(token_hash):
			continue
		var reservation: ReconnectReservation = _reservations[token_hash]
		if now_ms >= reservation.expires_ms:
			_expire_reservation(String(token_hash))


## Removes an expired reservation, retires its actor identity, and releases the
## online lease with the final saved state.
func _expire_reservation(token_hash: String) -> void:
	var reservation: ReconnectReservation = _reservations.get(token_hash, null)
	if reservation == null:
		return
	_reservations.erase(token_hash)
	if reservation.slot >= 0:
		_reservation_by_slot.erase(reservation.slot)
	if reservation.actor_id > 0:
		actors.forget_reconnect_reservation(reservation.actor_id)
	_metrics["reconnect_expiries"] = int(_metrics["reconnect_expiries"]) + 1
	print("SERVER RECONNECT EXPIRE ", JSON.stringify({
		"connection": reservation.connection_id,
		"slot": reservation.slot,
		"actor_id": reservation.actor_id,
		"character_id": reservation.character_id,
	}))
	if character_store != null and not reservation.run_token.is_empty():
		# A dead reservation that outlives the grace window is treated as
		# respawned at the default/current waypoint with full health. No dead
		# durable state may survive a session.
		var final_state := reservation.state.duplicate(true)
		if reservation.awaiting_respawn:
			final_state["health"] = simulation.get_player_max_health()
			var waypoint_position := (
				simulation.get_respawn_waypoint_position(
					simulation.get_default_respawn_waypoint_id()
				)
			)
			if waypoint_position.is_finite():
				final_state["position"] = [
					snappedf(waypoint_position.x, 0.01),
					snappedf(waypoint_position.y, 0.01),
					snappedf(waypoint_position.z, 0.01),
				]
		# Persist a safe final position so a later fresh entry never restores a
		# spot the reconnect validator would reject.
		if reservation.slot >= 0:
			var safe_position := _validated_reconnect_position(
				final_state, reservation.slot, false
			)
			final_state["position"] = [
				snappedf(safe_position.x, 0.01),
				snappedf(safe_position.y, 0.01),
				snappedf(safe_position.z, 0.01),
			]
		await character_store.leave(reservation.run_token, final_state)
	reservation.run_token = ""


func _accept_session(
	connection: Connection, message: Dictionary, character: Dictionary = {}
) -> void:
	var slot := _first_free_slot()
	if slot < 0:
		_reject(connection, "server_full", "the server is full", {"max_players": MAX_CHARACTERS})
		return

	connection.state = STATE_ACTIVE
	connection.slot = slot
	var character_name := str(character.get("name", ""))
	if character_name.is_empty():
		character_name = _clean_name(message.get("name", ""))
	connection.name = character_name
	connection.limiter = NetProtocol.RateLimiter.new(
		NetProtocol.INPUT_HZ, NetProtocol.INPUT_BURST
	)
	_sessions[connection.id] = connection
	var binding := _spawn_character_body(connection, character)
	if binding == null:
		_reject(connection, "invalid_character_state", "the character could not be spawned")
		return

	# Make sure every actor that existed before this join has an ID, then send
	# the complete world before any frequent-state snapshot.
	_sync_actors()
	var reconnect_token := _issue_reconnect_token(connection)
	_send(
		connection,
		NetProtocol.welcome(
			slot, connection.id, connection.actor_id, character, reconnect_token,
			reconnect_grace_ms, _active_content_advertisement()
		)
	)
	_send(connection, _build_world_state())
	connection.ready_for_state = true
	_content_after_join(connection)
	_metrics["world_states_sent"] = int(_metrics["world_states_sent"]) + 1
	_broadcast_actor_event("spawn", actors.record(binding), [connection.id])

	var info := {
		"connection": connection.id,
		"slot": slot,
		"actor_id": connection.actor_id,
		"players": _sessions.size(),
		"name": connection.name,
		"account_id": connection.account_id,
		"character_id": connection.character_id,
	}
	print("SERVER JOIN ", JSON.stringify(info))
	StructuredLog.event("rpg-godot-server", "player_join", info)
	client_joined.emit(info)
	_broadcast_lifecycle(
		"player_joined", connection.id, slot, _sessions.size(), connection.actor_id
	)
	_metrics["joins"] = int(_metrics["joins"]) + 1
	if not connection.run_token.is_empty():
		_metrics["character_entries"] = int(_metrics["character_entries"]) + 1


## Creates the authoritative body for one slot and restores the stored durable
## state. Shared by first entry, character switching, and reconnect. A
## `resume_actor_id` restores a reserved identity instead of issuing a new one.
func _spawn_character_body(
	connection: Connection,
	character: Dictionary,
	spawn_position := Vector3.INF,
	restore_state: Dictionary = {},
	resume_actor_id := -1
) -> ActorRegistry.Binding:
	var slot := connection.slot
	var origin := (
		spawn_position if spawn_position.is_finite()
		else simulation.get_player_spawn_position(slot)
	)
	var body := simulation.spawn_player_slot(slot, origin, false)
	if body == null:
		return null
	connection.body = body
	# Commands are intent only; this state object is the only path from the
	# client to the authoritative body's control verbs.
	connection.input_state = PlayerInputState.new()
	body.input_state = connection.input_state
	body.display_name = connection.name
	body.targetable = true
	body.invulnerable = false
	_connect_player_combat_signals(body)

	if not character.is_empty():
		connection.character = character.duplicate(true)
		connection.character_id = int(character.get("id", connection.character_id))
		if connection.account_id < 0 and character.has("account_id"):
			connection.account_id = int(character["account_id"])
		var colour := Color.from_string(
			str(character.get("body_color", "")), Color(0.30, 0.45, 0.72)
		)
		body.set_body_color(colour)

	# Reconnect restores the state captured at disconnect; first entry and a
	# switch restore the store's durable state.
	var stored: Variant = restore_state
	if typeof(stored) != TYPE_DICTIONARY or (stored as Dictionary).is_empty():
		stored = character.get("state", {})
	if typeof(stored) == TYPE_DICTIONARY and not (stored as Dictionary).is_empty():
		body.apply_persistent_state(
			CharacterStore.whitelist_state(stored),
			simulation.content,
			clock.now_ms()
		)
		connection.entered_ms = Time.get_ticks_msec()
		connection.last_save_ms = connection.entered_ms

	var binding: ActorRegistry.Binding = null
	if resume_actor_id > 0:
		binding = actors.reattach(
			resume_actor_id, NetProtocol.ACTOR_KIND_PLAYER, body, slot
		)
		if binding == null:
			# Defensive: the server only passes an ID it reserved. A fallback
			# still yields a playable body but is visible in diagnostics.
			_metrics["reconnect_identity_fallbacks"] = (
				int(_metrics["reconnect_identity_fallbacks"]) + 1
			)
			print("SERVER RECONNECT IDENTITY FALLBACK ", JSON.stringify({
				"reserved_actor_id": resume_actor_id,
				"slot": slot,
			}))
	if binding == null:
		binding = actors.register(NetProtocol.ACTOR_KIND_PLAYER, body, slot)
	if binding != null:
		# The joining client learns this actor from world_state; existing
		# clients get the reliable spawn event from the caller.
		binding.announced = true
		connection.actor_id = binding.actor_id
	return binding


func _issue_reconnect_token(connection: Connection) -> String:
	if reconnect_grace_ms <= 0:
		connection.reconnect_token_hash = ""
		return ""
	var token := NetProtocol.generate_reconnect_token()
	connection.reconnect_token_hash = NetProtocol.hash_reconnect_token(token)
	return token


## Validates, distributes, and (after every client acknowledges) activates one
## candidate pack. Public so the dedicated-server state watcher, tests, and an
## operator tool share the exact production path.
func offer_content_update(manifest_path: String) -> Dictionary:
	if content_sync == null:
		return {"outcome": "invalid", "errors": ["content sync is not configured"]}
	var result := content_sync.offer(manifest_path)
	if String(result.get("outcome", "")) == "staged":
		print("SERVER CONTENT OFFER ", JSON.stringify({
			"version": result.get("version", ""),
			"fingerprint": result.get("fingerprint", ""),
			"clients": _sessions.size(),
			"chunks": result.get("chunks", 0),
		}))
		_broadcast_content_offer()
	elif String(result.get("outcome", "")) == "up_to_date":
		print("SERVER CONTENT UPTODATE ", JSON.stringify({
			"version": result.get("version", ""),
		}))
	else:
		print("SERVER CONTENT STAGED ", JSON.stringify({
			"version": result.get("version", ""),
			"outcome": result.get("outcome", ""),
			"errors": result.get("errors", []),
		}))
		_broadcast_content_state(
			String(result.get("version", "")),
			String(result.get("fingerprint", "")),
			"staged",
			String(result.get("outcome", "")),
			"; ".join(PackedStringArray(result.get("errors", [])))
		)
	return result


func _active_content_advertisement() -> Dictionary:
	return content_sync.advertisement() if content_sync != null else {}


## Player-facing rejection text for the pre-entry compatibility gate. The
## machine-readable reason matrix travels beside it in the reject message; this
## text never includes a token, password, or other credential.
func _client_compatibility_message(code: String) -> String:
	match code:
		"incompatible_protocol":
			return "this game client uses a different network protocol; update the launcher and game client"
		"incompatible_build":
			return "this game client build is not the one the server runs; update the launcher and game client"
		"incompatible_content":
			return "this game client cannot use the server's active content pack; update the launcher and game client"
		_:
			return "this client is not compatible with the server"


## A late join either receives the candidate the group is already negotiating
## or the active pack when its advertised version differs.
func _content_after_join(connection: Connection) -> void:
	if content_sync == null:
		return
	if content_sync.has_pending():
		_send_pending_content(connection)
		return
	if not connection.content_sync_enabled:
		return
	if connection.content_version == content_sync.active_version \
			and connection.content_fingerprint == content_sync.active_fingerprint:
		return
	_send_current_content(connection)


func _send_current_content(connection: Connection) -> void:
	if content_sync == null:
		return
	if content_sync.has_pending():
		_send_pending_content(connection)
		return
	var bundle := content_sync.active_bundle()
	if not bool(bundle.get("ok", false)):
		var detail := String(bundle.get("error", "active content is unavailable"))
		print("SERVER CONTENT UNAVAILABLE ", JSON.stringify({
			"version": content_sync.active_version,
			"manifest": content_sync.active_manifest_path,
			"error": detail,
		}))
		StructuredLog.event("rpg-godot-server", "content_unavailable", {
			"version": content_sync.active_version,
			"manifest": content_sync.active_manifest_path,
			"error": detail,
		}, "error")
		_send(connection, NetProtocol.content_state(
			content_sync.active_version,
			content_sync.active_fingerprint,
			"rejected",
			"content_unavailable",
			detail
		))
		return
	_send_content_bundle(connection, bundle, "active")


func _send_pending_content(connection: Connection) -> void:
	_send_content_bundle(connection, {
		"version": content_sync.pending_version(),
		"fingerprint": content_sync.pending_fingerprint(),
		"chunks": content_sync.pending_chunks(),
		"total_bytes": content_sync.pending_total_bytes(),
		"reason": "update",
	}, "update")


func _send_content_bundle(connection: Connection, bundle: Dictionary, reason: String) -> void:
	var version := String(bundle.get("version", ""))
	if version.is_empty():
		return
	var chunks: Array = bundle.get("chunks", [])
	var fingerprint := String(bundle.get("fingerprint", ""))
	_send(connection, NetProtocol.content_offer(
		version,
		fingerprint,
		chunks.size(),
		int(bundle.get("total_bytes", 0)),
		reason
	))
	for index in chunks.size():
		_send(connection, NetProtocol.content_chunk(
			version, index, String(chunks[index])
		))


func _broadcast_content_offer() -> void:
	for session_id in _sessions.keys():
		var connection: Connection = _sessions[session_id]
		_send_pending_content(connection)


func _broadcast_content_state(
	version: String, fingerprint: String, state: String, code: String, message: String
) -> void:
	var notice := NetProtocol.content_state(version, fingerprint, state, code, message)
	for session_id in _sessions.keys():
		_send(_sessions[session_id], notice)


func _handle_content_ready(connection: Connection, message: Dictionary) -> void:
	var offered_fingerprint := content_sync.pending_fingerprint()
	var result := content_sync.ready(
		connection.id,
		String(message.get("version", "")),
		String(message.get("fingerprint", "")),
		bool(message.get("ok", false)),
		String(message.get("code", ""))
	)
	var outcome := String(result.get("outcome", ""))
	if outcome == "ignored" and bool(message.get("ok", false)) \
			and String(message.get("version", "")) == content_sync.active_version:
		# A client caught up to the already-active pack (late join after a
		# transfer). The server is already at this boundary, so acknowledge the
		# activation directly instead of waiting for a new negotiation.
		_send(connection, NetProtocol.content_activate(
			content_sync.active_version,
			content_sync.active_fingerprint,
			simulation.simulation_ticks
		))
		return
	match outcome:
		"acked":
			print("SERVER CONTENT READY ", JSON.stringify({
				"connection": connection.id,
				"version": result.get("version", ""),
			}))
		"denied":
			print("SERVER CONTENT STAGED ", JSON.stringify({
				"version": result.get("version", ""),
				"connection": connection.id,
				"outcome": "client_rejected",
				"code": result.get("code", ""),
			}))
			_broadcast_content_state(
				String(result.get("version", "")),
				offered_fingerprint,
				"staged",
				String(result.get("code", "content_incompatible")),
				"a connected client rejected the candidate"
			)


func _handle_content_ack(connection: Connection, message: Dictionary) -> void:
	var version := String(message.get("version", ""))
	if content_sync == null or version != content_sync.active_version:
		return
	connection.content_activated_version = version


## Shared safe boundary. The server publishes only after every still-connected
## client staged the same version. A client that never acknowledged keeps the
## previous version until the offer expires; it is never disconnected.
func _tick_content_sync() -> void:
	if content_sync == null:
		return
	var expired := content_sync.expire(Time.get_ticks_msec())
	if not expired.is_empty():
		print("SERVER CONTENT STAGED ", JSON.stringify({
			"version": expired.get("version", ""),
			"outcome": expired.get("outcome", ""),
			"code": expired.get("code", ""),
		}))
		_broadcast_content_state(
			String(expired.get("version", "")),
			String(expired.get("fingerprint", "")),
			"staged",
			String(expired.get("code", "content_ack_timeout")),
			"not every client acknowledged before the offer timeout"
		)
		return
	if not content_sync.has_pending():
		return
	var session_ids: Array = _sessions.keys()
	if not content_sync.activation_ready(session_ids):
		return
	var version := content_sync.pending_version()
	var fingerprint := content_sync.pending_fingerprint()
	var result := simulation.apply_content_update()
	if result == null:
		return
	if result.is_applied():
		content_sync.note_activated(version, fingerprint)
		for session_id in _sessions.keys():
			_send(_sessions[session_id], NetProtocol.content_activate(
				version, fingerprint, simulation.simulation_ticks
			))
		print("SERVER CONTENT ACTIVE ", JSON.stringify({
			"version": version,
			"fingerprint": fingerprint,
			"source_commit": content_sync.active_source_commit,
			"tick": simulation.simulation_ticks,
		}))
	elif result.outcome == "invalid" or result.outcome == "incompatible":
		content_sync.abandon(result.outcome)
		print("SERVER CONTENT STAGED ", JSON.stringify({
			"version": version,
			"outcome": result.outcome,
			"errors": result.errors,
		}))
		_broadcast_content_state(
			version, fingerprint, "staged", result.outcome, result.error_text()
		)
	# "deferred" means an actor is mid-action. The acked candidate stays staged
	# and the server retries at the next tick boundary.


func _handle_active_message(connection: Connection, message: Dictionary) -> void:
	var message_type := String(message.get("t", ""))
	match message_type:
		"character_save":
			_save_character(connection, true)
			return
		"character_switch":
			_switch_character(connection, int(message.get("character_id", 0)))
			return
		"respawn":
			_respawn_character(connection, str(message.get("waypoint_id", "")))
			return
		"content_request":
			_send_current_content(connection)
			return
		"content_ready":
			_handle_content_ready(connection, message)
			return
		"content_ack":
			_handle_content_ack(connection, message)
			return
		"input":
			pass
		_:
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


## Captures the durable state of the connection's authoritative body. Lifetime
## metadata accumulates from the last saved baseline, so repeated saves never
## double-count playtime or deaths.
func _capture_character_state(connection: Connection) -> Dictionary:
	var base: Dictionary = CharacterStore.whitelist_state(
		(connection.character.get("state", {}) as Dictionary)
	)
	# Lifetime playtime is a process-local delta and keeps the monotonic clock.
	var now := Time.get_ticks_msec()
	var state := base
	var body: PlayerCharacter = connection.body
	if body != null and is_instance_valid(body):
		# Durable deadlines are absolute server time, never process uptime.
		state = body.capture_persistent_state(clock.now_ms())
		state["deaths"] = int(base.get("deaths", 0)) + connection.session_deaths
		state["played_seconds"] = (
			float(base.get("played_seconds", 0.0))
			+ maxf(0.0, float(now - connection.entered_ms) / 1000.0)
		)
	elif connection.awaiting_respawn and not connection.death_state.is_empty():
		# The dead body is gone. Continue from the state captured at the moment
		# of death so a save, lease release, or character switch neither loses
		# the death nor re-counts the lifetime baseline.
		state = connection.death_state.duplicate(true)
		state["played_seconds"] = (
			float(connection.death_state.get("played_seconds", 0.0))
			+ maxf(0.0, float(now - connection.death_captured_ms) / 1000.0)
		)
	return CharacterStore.whitelist_state(state)


func _autosave_characters() -> void:
	if character_store == null:
		return
	var now := Time.get_ticks_msec()
	for connection_id in _sessions.keys():
		var connection: Connection = _sessions[connection_id]
		if connection.run_token.is_empty() or connection.save_pending:
			continue
		if now - connection.last_save_ms < AUTOSAVE_MS:
			continue
		_save_character(connection, false)


## Saves and optionally acknowledges. The store call may be synchronous (memory)
## or suspended on HTTP (auth service); both paths keep the server ticking.
func _save_character(connection: Connection, explicit: bool) -> void:
	if character_store == null or connection.run_token.is_empty():
		if explicit:
			_send(connection, NetProtocol.character_saved(
				false, {}, "character_persistence_unavailable",
				"this server does not persist characters"
			))
		return
	if connection.save_pending:
		if explicit:
			_send(connection, NetProtocol.character_saved(
				false, {}, "save_in_progress", "a character save is already in progress"
			))
		return
	connection.save_pending = true
	var deaths_at_capture := connection.session_deaths
	var state := _capture_character_state(connection)
	var result: Dictionary = await character_store.save(connection.run_token, state)
	connection.save_pending = false
	if not _sessions.has(connection.id) or connection.state != STATE_ACTIVE:
		return
	if not bool(result.get("ok", false)):
		if explicit:
			_send(connection, NetProtocol.character_saved(
				false, {}, str(result.get("code", "save_failed")),
				str(result.get("message", "character save failed"))
			))
		return
	var character: Variant = result.get("character", {})
	if typeof(character) == TYPE_DICTIONARY and not (character as Dictionary).is_empty():
		connection.character = (character as Dictionary).duplicate(true)
		# The saved baseline now includes the deaths captured above. Anything
		# that happened while the store call was outstanding stays pending for
		# the next save instead of being counted twice.
		connection.session_deaths = maxi(0, connection.session_deaths - deaths_at_capture)
		connection.entered_ms = Time.get_ticks_msec()
		connection.last_save_ms = connection.entered_ms
		if connection.awaiting_respawn:
			# Rebase the cached death state so a repeated save while the menu is
			# open does not double-count playtime or lifetime deaths.
			connection.death_state = state.duplicate(true)
			connection.death_captured_ms = connection.entered_ms
	_metrics["character_saves"] = int(_metrics["character_saves"]) + 1
	_last_character_save_at_ms = _now_ms()
	if explicit:
		_send(connection, NetProtocol.character_saved(true, _character_identity(connection)))


## Saves the outgoing body and attaches the selected character atomically in the
## store. The local body is replaced only after the store reports success.
func _switch_character(connection: Connection, character_id: int) -> void:
	if connection.awaiting_respawn:
		_send(connection, NetProtocol.character_switched(
			false, {}, -1, -1, "not_available_while_dead",
			"respawn before switching characters"
		))
		return
	if character_store == null or connection.run_token.is_empty():
		_send(connection, NetProtocol.character_switched(
			false, {}, -1, -1, "character_persistence_unavailable",
			"this server does not persist characters"
		))
		return
	if connection.switch_pending:
		_send(connection, NetProtocol.character_switched(
			false, {}, -1, -1, "switch_in_progress", "a character switch is already in progress"
		))
		return
	if character_id <= 0:
		_send(connection, NetProtocol.character_switched(
			false, {}, -1, -1, "character_not_found", "a valid character id is required"
		))
		return

	connection.switch_pending = true
	var outgoing := _capture_character_state(connection)
	var result: Dictionary = await character_store.switch_character(
		connection.run_token, character_id, outgoing
	)
	connection.switch_pending = false
	if not _sessions.has(connection.id) or connection.state != STATE_ACTIVE:
		return
	if not bool(result.get("ok", false)):
		_send(connection, NetProtocol.character_switched(
			false, {}, -1, -1, str(result.get("code", "character_switch_failed")),
			str(result.get("message", "character switch failed"))
		))
		return
	var character: Variant = result.get("character", {})
	if typeof(character) != TYPE_DICTIONARY or (character as Dictionary).is_empty():
		_send(connection, NetProtocol.character_switched(
			false, {}, -1, -1, "invalid_character_state",
			"the character store returned no character"
		))
		return

	# The store transaction committed the outgoing save and the new attachment.
	# Only now is the local body replaced. The slot and input sequence belong to
	# the connection, not the character, so they survive the swap.
	var slot := connection.slot
	_despawn_character_body(connection, true)
	connection.slot = slot
	connection.character = (character as Dictionary).duplicate(true)
	connection.character_id = int(connection.character.get("id", character_id))
	connection.name = str(connection.character.get("name", connection.name))
	connection.session_deaths = 0
	connection.awaiting_respawn = false
	connection.death_state = {}
	connection.death_equipment = []
	connection.death_captured_ms = 0
	var binding := _spawn_character_body(connection, connection.character)
	if binding == null:
		_reject(connection, "invalid_character_state", "the selected character could not be spawned")
		return
	_sync_actors()
	_send(connection, NetProtocol.character_switched(
		true,
		_character_identity(connection),
		connection.actor_id,
		connection.slot
	))
	_send(connection, _build_world_state())
	connection.ready_for_state = true
	_broadcast_actor_event("spawn", actors.record(binding), [connection.id])
	_metrics["character_switches"] = int(_metrics["character_switches"]) + 1
	print("SERVER CHARACTER SWITCH ", JSON.stringify({
		"connection": connection.id,
		"slot": connection.slot,
		"actor_id": connection.actor_id,
		"character_id": connection.character_id,
	}))


func _character_identity(connection: Connection) -> Dictionary:
	return {
		"id": connection.character_id,
		"name": str(connection.character.get("name", connection.name)),
		"body_color": str(connection.character.get("body_color", "")),
	}


func _character_count_total() -> int:
	var count := _reservations.size()
	for connection_id in _connections:
		var state: int = int(_connections[connection_id].state)
		if state == STATE_ACTIVE or state == STATE_ENTERING:
			count += 1
	return count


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
		input_acks,
		_build_town_snapshot()
	)


func _build_world_state() -> Dictionary:
	return NetProtocol.world_state(
		_snapshot_seq,
		simulation.simulation_ticks,
		_build_player_records(),
		actors.records(),
		simulation.enemies_alive,
		simulation.ended,
		_build_town_snapshot()
	)


## Versioned shared town state: the current clear phase, the absolute respawn
## deadline, and one entry per authored roster slot. Enemy node names stay
## server-local; the wire uses the stable slot index and content ID.
func _build_town_snapshot() -> Dictionary:
	var slots: Array = []
	for spec in simulation.get_enemy_roster():
		var slot_index := int(spec.get("slot", slots.size()))
		var content_id := str(spec.get("content_id", ""))
		var post: Vector3 = spec.get("post", Vector3.ZERO)
		var node_name := str(spec.get("name", ""))
		var enemy: EnemyCharacter = simulation.enemy_slots.get(node_name, null)
		var alive := false
		var actor_id := -1
		var position := Vector3.INF
		var health := 0.0
		if enemy != null and is_instance_valid(enemy) and enemy.is_alive():
			alive = true
			position = enemy.global_position
			health = enemy.health
			var binding := actors.get_by_node(enemy)
			if binding != null:
				actor_id = binding.actor_id
		slots.append(NetProtocol.town_enemy_slot(
			slot_index, content_id, post, alive, actor_id, position, health
		))
	return NetProtocol.town_snapshot(
		_town_phase, _town_respawn_at_ms, clock.now_ms(), slots
	)


## Starts exactly one shared countdown for the clear. `run_ended` is emitted
## once per clear, and the phase guard makes a duplicate simulation signal
## harmless.
func _start_town_clear_countdown() -> void:
	if not _town_loaded:
		return
	if _town_phase == NetProtocol.TOWN_PHASE_COUNTDOWN:
		return
	# Content may hold a cooldown after a respawn. A clear inside it is not
	# lost: _tick_town_clear starts the countdown once the cooldown expires.
	if clock.now_ms() < _town_next_clear_at_ms:
		return
	_town_phase = NetProtocol.TOWN_PHASE_COUNTDOWN
	_town_respawn_at_ms = clock.now_ms() + town_clear_respawn_ms
	_metrics["town_clear_countdowns"] = int(_metrics["town_clear_countdowns"]) + 1
	print("SERVER TOWN CLEAR ", JSON.stringify({
		"respawn_at_ms": _town_respawn_at_ms,
		"respawn_in_ms": town_clear_respawn_ms,
		"enemies_alive": simulation.enemies_alive,
	}))
	_broadcast_town_state()
	_request_town_save()


## Called every server tick. Expiry is evaluated from absolute server time, so
## a client that was disconnected for part of the countdown observes the same
## remaining time when it rejoins.
func _tick_town_clear() -> void:
	if not _town_loaded:
		return
	if _town_phase == NetProtocol.TOWN_PHASE_ACTIVE:
		# A clear that arrived inside the content respawn cooldown starts its
		# countdown as soon as the cooldown expires.
		if simulation.is_cleared() and clock.now_ms() >= _town_next_clear_at_ms:
			_start_town_clear_countdown()
		return
	if _town_phase != NetProtocol.TOWN_PHASE_COUNTDOWN:
		return
	if clock.now_ms() < _town_respawn_at_ms:
		return
	var count := simulation.respawn_cleared_enemies(
		simulation.get_respawn_min_player_distance()
	)
	_town_phase = NetProtocol.TOWN_PHASE_ACTIVE
	_town_respawn_at_ms = 0
	_town_next_clear_at_ms = clock.now_ms() + _town_respawn_cooldown_ms()
	_town_clear_count = count
	_metrics["town_clear_respawns"] = int(_metrics["town_clear_respawns"]) + 1
	_metrics["town_enemies_respawned"] = (
		int(_metrics["town_enemies_respawned"]) + count
	)
	print("SERVER TOWN RESPAWN ", JSON.stringify({
		"enemies": count,
		"tick": simulation.simulation_ticks,
	}))
	_broadcast_town_state()
	_request_town_save()


## Live content owns the post-respawn cooldown. A server without town content
## (a bare simulation or arena harness) keeps an immediate countdown.
func _town_respawn_cooldown_ms() -> int:
	if simulation != null and simulation.town_rules != null:
		return maxi(0, simulation.town_rules.respawn_cooldown_ms)
	return 0


func _on_simulation_run_ended(outcome: String, _title: String, _color: Color) -> void:
	if outcome == "clear":
		_start_town_clear_countdown()
	else:
		_cancel_town_clear_countdown()


func _on_simulation_run_reset() -> void:
	_town_next_clear_at_ms = 0
	_cancel_town_clear_countdown()


func _cancel_town_clear_countdown() -> void:
	if _town_phase == NetProtocol.TOWN_PHASE_ACTIVE and _town_respawn_at_ms == 0:
		return
	_town_phase = NetProtocol.TOWN_PHASE_ACTIVE
	_town_respawn_at_ms = 0
	_broadcast_town_state()
	_request_town_save()


func _broadcast_town_state() -> void:
	if _sessions.is_empty():
		return
	var message := NetProtocol.town_state(_build_town_snapshot())
	for session_id in _sessions:
		var connection: Connection = _sessions[session_id]
		if connection.ready_for_state:
			_send(connection, message)


## Public diagnostics/test seam. The dictionary is the exact versioned state
## embedded in snapshots and world state.
func get_town_state() -> Dictionary:
	return _build_town_snapshot()


## True once a configured town store has finished its startup load (or there is
## no store). Tests wait on this before asserting restored state.
func is_town_restored() -> bool:
	return _town_loaded


## Persists the current timeline immediately. Awaitable test/operator seam; the
## live server normally converges through phase transitions, enemy deaths, and
## the bounded autosave.
func flush_town_state() -> Dictionary:
	if town_store == null:
		return {
			"ok": false,
			"code": "town_persistence_unavailable",
			"message": "this server does not persist town state",
		}
	if not _town_loaded:
		return {
			"ok": false,
			"code": "town_restore_pending",
			"message": "the town timeline has not finished loading",
		}
	while _town_save_in_flight:
		await get_tree().process_frame
	return await _save_town_state()


## Loads and applies the durable timeline before the town starts advancing.
## A missing row is a normal first run; a failed read leaves the fresh level
## running and is retried through the normal save path.
func _restore_town_state() -> void:
	var result: Dictionary = await town_store.load_state()
	if not bool(result.get("ok", false)):
		_metrics["town_load_failures"] = int(_metrics["town_load_failures"]) + 1
		printerr(
			"SERVER TOWN LOAD FAIL: ",
			str(result.get("code", "town_load_failed")),
			" ",
			str(result.get("message", "town timeline could not be read"))
		)
		_town_loaded = true
		_request_town_save()
		return
	if bool(result.get("found", false)):
		var state: Variant = result.get("state", {})
		if typeof(state) == TYPE_DICTIONARY:
			_apply_persisted_town_state(state as Dictionary)
	_town_loaded = true
	_broadcast_town_state()
	if not bool(result.get("found", false)):
		_request_town_save()


## Applies one versioned saved timeline without reloading the scene. The roster
## is restored in place, and if the absolute deadline elapsed while the server
## was down the roster respawns immediately at safe posts instead of restarting
## the timer.
func _apply_persisted_town_state(state: Dictionary) -> void:
	var version := int(state.get("version", 0))
	if version != NetProtocol.TOWN_STATE_VERSION:
		printerr("SERVER TOWN RESTORE SKIP: unsupported version ", version)
		return
	var phase := String(state.get("phase", NetProtocol.TOWN_PHASE_ACTIVE))
	var deadline := maxi(0, int(state.get("respawn_at_ms", 0)))
	var now := clock.now_ms()
	var elapsed := (
		phase == NetProtocol.TOWN_PHASE_COUNTDOWN
		and (deadline <= 0 or now >= deadline)
	)
	var entries: Variant = state.get("enemies", [])
	var enemies: Array = entries if typeof(entries) == TYPE_ARRAY else []
	var alive_count := simulation.restore_town_state(
		enemies, elapsed, simulation.get_respawn_min_player_distance()
	)

	if elapsed:
		_town_phase = NetProtocol.TOWN_PHASE_ACTIVE
		_town_respawn_at_ms = 0
		_town_next_clear_at_ms = clock.now_ms() + _town_respawn_cooldown_ms()
		_town_clear_count = alive_count
		_metrics["town_elapsed_respawns"] = int(_metrics["town_elapsed_respawns"]) + 1
		_metrics["town_clear_respawns"] = int(_metrics["town_clear_respawns"]) + 1
		_metrics["town_enemies_respawned"] = (
			int(_metrics["town_enemies_respawned"]) + alive_count
		)
		print("SERVER TOWN RESTORE RESPAWN ", JSON.stringify({
			"enemies": alive_count,
			"elapsed_ms": now - deadline,
		}))
	elif phase == NetProtocol.TOWN_PHASE_COUNTDOWN and deadline > 0:
		_town_phase = NetProtocol.TOWN_PHASE_COUNTDOWN
		_town_respawn_at_ms = deadline
		print("SERVER TOWN RESTORE COUNTDOWN ", JSON.stringify({
			"respawn_at_ms": deadline,
			"remaining_ms": deadline - now,
			"enemies_alive": alive_count,
		}))
	else:
		_town_phase = NetProtocol.TOWN_PHASE_ACTIVE
		_town_respawn_at_ms = 0
	_metrics["town_restores"] = int(_metrics["town_restores"]) + 1
	_town_save_pending = true


## Marks the timeline dirty. The next tick or autosave writes the whole document.
func _request_town_save() -> void:
	if town_store == null or not _town_loaded:
		return
	_town_save_pending = true


func _autosave_town() -> void:
	if town_store == null or not _town_loaded or _town_save_in_flight:
		return
	var now := Time.get_ticks_msec()
	if now < _town_save_retry_at_ms:
		return
	if not _town_save_pending and now - _town_last_save_ms < TOWN_AUTOSAVE_MS:
		return
	_save_town_state()


## Persists the complete roster, health/alive state, phase, and absolute
## deadline in one store transaction. A change that lands while the write is
## outstanding leaves the dirty flag set for the next pass.
func _save_town_state() -> Dictionary:
	if town_store == null or not _town_loaded:
		return {"ok": false, "code": "town_persistence_unavailable"}
	_town_save_pending = false
	_town_save_in_flight = true
	var state := _build_persisted_town_state()
	var result: Dictionary = await town_store.save_state(state)
	_town_save_in_flight = false
	if not bool(result.get("ok", false)):
		_metrics["town_save_failures"] = int(_metrics["town_save_failures"]) + 1
		_town_save_pending = true
		_town_save_retry_at_ms = Time.get_ticks_msec() + TOWN_SAVE_RETRY_MS
		printerr(
			"SERVER TOWN SAVE FAIL: ",
			str(result.get("code", "town_save_failed")),
			" ",
			str(result.get("message", "town timeline could not be written"))
		)
		return result
	_town_last_save_ms = Time.get_ticks_msec()
	_town_save_retry_at_ms = 0
	_metrics["town_saves"] = int(_metrics["town_saves"]) + 1
	_last_town_save_at_ms = _now_ms()
	return result


## Durable subset of the town snapshot: the authored roster, alive/health, and
## the absolute deadline. Actor IDs, live positions, and server_now_ms are
## runtime values and are intentionally omitted.
func _build_persisted_town_state() -> Dictionary:
	var slots: Array = []
	for spec in simulation.get_enemy_roster():
		var slot_index := int(spec.get("slot", slots.size()))
		var content_id := str(spec.get("content_id", ""))
		var post: Vector3 = spec.get("post", Vector3.ZERO)
		var node_name := str(spec.get("name", ""))
		var enemy: EnemyCharacter = simulation.enemy_slots.get(node_name, null)
		var alive := false
		var health := 0.0
		if enemy != null and is_instance_valid(enemy) and enemy.is_alive():
			alive = true
			health = enemy.health
		slots.append({
			"slot": slot_index,
			"content_id": content_id,
			"post": [post.x, post.y, post.z],
			"alive": alive,
			"health": snappedf(health, 0.1),
		})
	return {
		"version": NetProtocol.TOWN_STATE_VERSION,
		"phase": _town_phase,
		"respawn_at_ms": _town_respawn_at_ms,
		"enemies": slots,
	}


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
			if binding.kind == NetProtocol.ACTOR_KIND_ARROW:
				_metrics["projectile_despawns"] = int(_metrics["projectile_despawns"]) + 1
			elif binding.kind == NetProtocol.ACTOR_KIND_STORM:
				_metrics["storm_despawns"] = int(_metrics["storm_despawns"]) + 1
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
		var body = simulation.player_slots[slot]
		if is_instance_valid(body):
			_register_actor(NetProtocol.ACTOR_KIND_PLAYER, body, int(slot))
	for body in simulation.players:
		if is_instance_valid(body):
			_register_actor(NetProtocol.ACTOR_KIND_PLAYER, body, int(body.player_slot))
	for enemy in simulation.enemies:
		if is_instance_valid(enemy):
			_register_actor(NetProtocol.ACTOR_KIND_ENEMY, enemy)
	for node_name in simulation.enemy_slots:
		var enemy = simulation.enemy_slots[node_name]
		if is_instance_valid(enemy):
			_register_actor(NetProtocol.ACTOR_KIND_ENEMY, enemy)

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
	if kind == NetProtocol.ACTOR_KIND_ENEMY and node is EnemyCharacter:
		var enemy := node as EnemyCharacter
		if not enemy.damaged.is_connected(_on_enemy_damaged):
			enemy.damaged.connect(_on_enemy_damaged.bind(enemy))
	elif kind == NetProtocol.ACTOR_KIND_STORM and node is ArrowStorm:
		_watch_storm(node as ArrowStorm)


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
	if not simulation.enemy_spawned.is_connected(_on_simulation_enemy_spawned):
		simulation.enemy_spawned.connect(_on_simulation_enemy_spawned)
	if not simulation.run_ended.is_connected(_on_simulation_run_ended):
		simulation.run_ended.connect(_on_simulation_run_ended)
	if not simulation.run_reset.is_connected(_on_simulation_run_reset):
		simulation.run_reset.connect(_on_simulation_run_reset)


func _disconnect_simulation_signals() -> void:
	if simulation == null:
		return
	if simulation.player_died.is_connected(_on_simulation_player_died):
		simulation.player_died.disconnect(_on_simulation_player_died)
	if simulation.enemy_died.is_connected(_on_simulation_enemy_died):
		simulation.enemy_died.disconnect(_on_simulation_enemy_died)
	if simulation.enemy_spawned.is_connected(_on_simulation_enemy_spawned):
		simulation.enemy_spawned.disconnect(_on_simulation_enemy_spawned)
	if simulation.run_ended.is_connected(_on_simulation_run_ended):
		simulation.run_ended.disconnect(_on_simulation_run_ended)
	if simulation.run_reset.is_connected(_on_simulation_run_reset):
		simulation.run_reset.disconnect(_on_simulation_run_reset)


## Registers a newly spawned enemy immediately so its damage signal is already
## attached before the next registry sync can miss a same-frame hit.
func _on_simulation_enemy_spawned(enemy: EnemyCharacter) -> void:
	_register_actor(NetProtocol.ACTOR_KIND_ENEMY, enemy)


## The authoritative body emits a swing when its state machine starts one and
## the enemy emits damage when a hit actually applies. Both become reliable
## combat events for every client, including the attacker's own confirmation.
func _connect_player_combat_signals(body: PlayerCharacter) -> void:
	if body == null:
		return
	if not body.attack_started.is_connected(_on_player_attack_started):
		body.attack_started.connect(_on_player_attack_started.bind(body))
	if not body.skill_started.is_connected(_on_player_skill_started):
		body.skill_started.connect(_on_player_skill_started.bind(body))
	if not body.projectile_spawned.is_connected(_on_player_projectile_spawned):
		body.projectile_spawned.connect(_on_player_projectile_spawned.bind(body))
	if not body.storm_spawned.is_connected(_on_player_storm_spawned):
		body.storm_spawned.connect(_on_player_storm_spawned.bind(body))


func _on_player_attack_started(
	attack_index: int, kind: String, body: PlayerCharacter
) -> void:
	_broadcast_swing(body, kind, attack_index)


func _on_player_skill_started(
	skill_id: String, _behavior: int, body: PlayerCharacter
) -> void:
	_broadcast_swing(body, "skill", -1, skill_id)


## The authoritative body launched a bow arrow (or a skill projectile). Assign
## its stable actor identity immediately, announce the spawn, and send one
## reliable `projectile` event so every client can start the same smooth tracer
## without waiting for the next snapshot. The event carries no damage value and
## no hit: the server alone resolves the swept path, cover, first hit, and the
## resulting damage/death events.
func _on_player_projectile_spawned(
	projectile: Node, body: PlayerCharacter
) -> void:
	if projectile == null or not is_instance_valid(projectile):
		return
	if not (projectile is ArrowProjectile):
		return
	var arrow := projectile as ArrowProjectile
	var binding := actors.register(NetProtocol.ACTOR_KIND_ARROW, arrow)
	if binding == null:
		return
	var connection := _connection_for_slot(body.player_slot)
	arrow.owner_connection_id = connection.id if connection != null else -1
	if not binding.announced:
		binding.announced = true
		_broadcast_actor_event("spawn", actors.record(binding))
	var attacker_binding := actors.get_by_node(body)
	var record := actors.record(binding)
	_broadcast_combat("projectile", {
		"actor_id": binding.actor_id,
		"attacker": attacker_binding.actor_id if attacker_binding != null else -1,
		"content_id": String(arrow.content_id),
		"pos": record.get("pos", []),
		"vel": record.get("vel", []),
		"tick": simulation.simulation_ticks,
	})
	_metrics["projectile_shots"] = int(_metrics["projectile_shots"]) + 1


## The authoritative body placed an Arrow Storm. Assign the zone its stable
## identity, absolute lifetime, and owner, then announce the spawn and one
## reliable storm event. Ticks and damage remain server-owned; clients receive
## the same geometry and cadence for presentation.
func _on_player_storm_spawned(storm: Node, body: PlayerCharacter) -> void:
	if storm == null or not is_instance_valid(storm) or not (storm is ArrowStorm):
		return
	var zone := storm as ArrowStorm
	var attacker_binding := actors.get_by_node(body)
	if attacker_binding == null:
		attacker_binding = actors.register(
			NetProtocol.ACTOR_KIND_PLAYER, body, body.player_slot
		)
	zone.attacker_actor_id = attacker_binding.actor_id if attacker_binding != null else -1
	var connection := _connection_for_slot(body.player_slot)
	zone.owner_connection_id = connection.id if connection != null else -1
	# Absolute server-clock lifetime. The zone's own fixed-step countdown
	# drives the authoritative end; these fields only make the remaining time
	# identical for every client and for a late join.
	zone.started_at_ms = clock.now_ms()
	zone.ends_at_ms = zone.started_at_ms + int(round(maxf(zone.duration, 0.0) * 1000.0))
	_watch_storm(zone)
	var binding := actors.register(NetProtocol.ACTOR_KIND_STORM, zone)
	if binding == null:
		return
	if not binding.announced:
		binding.announced = true
		_broadcast_actor_event("spawn", actors.record(binding))
	var record := actors.record(binding)
	_broadcast_combat("storm", {
		"actor_id": binding.actor_id,
		"attacker": zone.attacker_actor_id,
		"content_id": String(zone.content_id),
		"pos": record.get("pos", []),
		"radius": snappedf(zone.radius, 0.01),
		"duration_ms": int(round(maxf(zone.duration, 0.0) * 1000.0)),
		"tick_interval_ms": int(round(maxf(zone.tick_interval, 0.0) * 1000.0)),
		"tick_damage": snappedf(zone.tick_damage, 0.01),
		"ticks_total": zone.get_tick_count(),
		"tick": simulation.simulation_ticks,
	})
	_metrics["storm_spawns"] = int(_metrics["storm_spawns"]) + 1


func _watch_storm(zone: ArrowStorm) -> void:
	if zone == null or not is_instance_valid(zone):
		return
	if not zone.tick_started.is_connected(_on_storm_tick_started):
		zone.tick_started.connect(_on_storm_tick_started)
	if not zone.tick_applied.is_connected(_on_storm_tick_applied):
		zone.tick_applied.connect(_on_storm_tick_applied)
	if not zone.finished.is_connected(_on_storm_finished):
		zone.finished.connect(_on_storm_finished)


## Allocates the tick's stable damage-source identity before the zone applies
## its hits, so a duplicated report cannot apply the same tick twice and two
## overlapping storms never share a dedupe key.
func _on_storm_tick_started(zone: Node, _tick_index: int) -> void:
	if not (zone is ArrowStorm):
		return
	var attacker: Node = (zone as ArrowStorm).attacker
	if attacker == null or not is_instance_valid(attacker):
		return
	var binding := actors.get_by_node(attacker)
	if binding == null:
		return
	var effect := combat.begin_effect(
		binding.actor_id, "storm_tick", simulation.simulation_ticks
	)
	_storm_tick_ids[attacker.get_instance_id()] = int(effect.get("swing_id", 0))


## One applied storm tick. The per-target damage events already went out during
## the hit loop; this reliable event labels the tick itself so every client can
## render the same cadence, including the last tick before the zone expires.
func _on_storm_tick_applied(zone: Node, tick_index: int, targets: Array) -> void:
	if not (zone is ArrowStorm) or not is_instance_valid(zone):
		return
	var storm := zone as ArrowStorm
	var attacker: Node = storm.attacker
	var swing_id := 0
	if attacker != null and is_instance_valid(attacker):
		swing_id = int(_storm_tick_ids.get(attacker.get_instance_id(), 0))
		_storm_tick_ids.erase(attacker.get_instance_id())
	var binding := actors.get_by_node(storm)
	if binding == null:
		return
	var hit_records: Array = []
	for target in targets:
		if target == null or not is_instance_valid(target):
			continue
		var target_binding := actors.get_by_node(target)
		if target_binding == null:
			_register_actor(NetProtocol.ACTOR_KIND_ENEMY, target)
			target_binding = actors.get_by_node(target)
		if target_binding == null:
			continue
		hit_records.append({
			"actor_id": target_binding.actor_id,
			"health": snappedf(float(target.health), 0.1),
		})
	_broadcast_combat("storm_tick", {
		"actor_id": binding.actor_id,
		"attacker": storm.attacker_actor_id,
		"swing_id": swing_id,
		"tick_index": int(tick_index),
		"ticks_total": storm.get_tick_count(),
		"hits": hit_records,
		"tick": simulation.simulation_ticks,
	})
	_metrics["storm_ticks"] = int(_metrics["storm_ticks"]) + 1


func _on_storm_finished(zone: Node) -> void:
	if zone is ArrowStorm:
		_despawn_storm(zone as ArrowStorm, false)


## Removes a storm from the registry with the same reliable despawn every other
## actor uses. Lifetime expiry, disconnect cleanup, and explicit removal share
## this path so no client keeps a ghost zone.
func _despawn_storm(zone: ArrowStorm, free_node := true) -> void:
	if zone == null or not is_instance_valid(zone):
		return
	var binding := actors.get_by_node(zone)
	if binding != null:
		var record := actors.record(binding)
		actors.unregister(binding.actor_id)
		_metrics["storm_despawns"] = int(_metrics["storm_despawns"]) + 1
		_broadcast_actor_event("despawn", record)
	if free_node and not zone.is_queued_for_deletion():
		zone.queue_free()


## A disconnecting or switching caster loses its still-active zones immediately.
## A storm placed just before the drop therefore cannot outlive the session that
## owns it.
func _cleanup_storms_for_connection(connection_id: int) -> void:
	if connection_id <= 0:
		return
	var tree := get_tree()
	if tree == null:
		return
	for node in tree.get_nodes_in_group("arrow_storms"):
		if not is_instance_valid(node) or not (node is ArrowStorm):
			continue
		var zone := node as ArrowStorm
		if int(zone.owner_connection_id) == connection_id:
			_despawn_storm(zone)


func _broadcast_swing(
	body: PlayerCharacter, attack: String, attack_index: int, skill_id := ""
) -> void:
	var binding := actors.get_by_node(body)
	if binding == null:
		binding = actors.register(
			NetProtocol.ACTOR_KIND_PLAYER, body, body.player_slot
		)
	if binding == null:
		return
	if not binding.announced:
		binding.announced = true
		_broadcast_actor_event("spawn", actors.record(binding))
	var fields := combat.begin_swing(
		binding.actor_id,
		attack,
		String(body.get_active_weapon_id()),
		simulation.simulation_ticks
	)
	fields["attack_index"] = int(attack_index)
	if not skill_id.is_empty():
		fields["skill_id"] = skill_id
	_swing_ids[body.get_instance_id()] = int(fields["swing_id"])
	_broadcast_combat("swing", fields)


## One applied hit. The body has already resolved HitZone, line of sight, the
## weakness multiplier, knockback, and death; this only labels the result and
## guarantees one damage event per swing/target pair.
func _on_enemy_damaged(
	amount: float, attacker: Node, kind: String, enemy: EnemyCharacter
) -> void:
	var target_binding := actors.get_by_node(enemy)
	if target_binding == null:
		_register_actor(NetProtocol.ACTOR_KIND_ENEMY, enemy)
		target_binding = actors.get_by_node(enemy)
	if target_binding == null:
		return
	if not target_binding.announced:
		target_binding.announced = true
		_broadcast_actor_event("spawn", actors.record(target_binding))

	var attacker_actor := -1
	var swing_id := 0
	if attacker != null and is_instance_valid(attacker):
		var attacker_binding := actors.get_by_node(attacker)
		if attacker_binding != null:
			attacker_actor = attacker_binding.actor_id
			swing_id = int(_swing_ids.get(attacker.get_instance_id(), 0))
		elif attacker is PlayerCharacter:
			var player := attacker as PlayerCharacter
			attacker_binding = actors.register(
				NetProtocol.ACTOR_KIND_PLAYER, player, player.player_slot
			)
			if attacker_binding != null:
				attacker_actor = attacker_binding.actor_id
				swing_id = int(_swing_ids.get(attacker.get_instance_id(), 0))
		if kind == "storm":
			swing_id = int(
				_storm_tick_ids.get(attacker.get_instance_id(), swing_id)
			)

	var fields := combat.record_damage(
		swing_id,
		attacker_actor,
		target_binding.actor_id,
		amount,
		enemy.health,
		enemy.max_health,
		simulation.simulation_ticks
	)
	if fields.is_empty():
		_metrics["combat_duplicates"] = int(_metrics["combat_duplicates"]) + 1
		return
	fields["kind"] = kind
	fields["killed"] = enemy.health <= 0.0
	_broadcast_combat("damage", fields)
	_metrics["combat_damage"] = int(_metrics["combat_damage"]) + 1
	if not bool(fields["killed"]):
		return

	var death := combat.record_death(
		int(fields["hit_id"]), attacker_actor, target_binding.actor_id, simulation.simulation_ticks
	)
	if death.is_empty():
		_metrics["combat_duplicates"] = int(_metrics["combat_duplicates"]) + 1
		return
	death["kind"] = kind
	_broadcast_combat("death", death)
	_metrics["combat_deaths"] = int(_metrics["combat_deaths"]) + 1


func _broadcast_combat(event: String, fields: Dictionary) -> void:
	if event == "swing":
		_metrics["combat_swings"] = int(_metrics["combat_swings"]) + 1
	var message := NetProtocol.combat_event(event, fields)
	for session_id in _sessions:
		var connection: Connection = _sessions[session_id]
		if connection.ready_for_state:
			_send(connection, message)


func _on_simulation_player_died(player: PlayerCharacter) -> void:
	var connection := _connection_for_slot(player.player_slot)
	if connection == null:
		# A simulation-only body with no session (local/tool fixture) keeps the
		# original reliable world bookkeeping.
		_announce_actor_death(
			NetProtocol.ACTOR_KIND_PLAYER, player, player.player_slot
		)
		return
	if connection.awaiting_respawn:
		return

	connection.session_deaths += 1
	# Capture the durable pre-death baseline before the body disappears. The
	# dead body's zero health and death position must never become the saved
	# state, so this reads the last saved character state and adds lifetime
	# counters only.
	connection.death_state = _capture_death_state(connection)
	connection.death_equipment = player.capture_equipment_ids()
	connection.death_captured_ms = Time.get_ticks_msec()
	connection.awaiting_respawn = true
	var dying_actor := connection.actor_id
	var cause := String(player.death_cause)
	var character_id := connection.character_id

	var binding := actors.get_by_node(player)
	var despawn_record := actors.record(binding) if binding != null else {}
	_remove_dead_player_body(connection)
	if binding != null:
		actors.unregister(dying_actor)
	# Every client removes the dead player's actor. Only the dying client gets
	# the death/respawn screen, so nobody else is interrupted or shown a menu.
	_broadcast_actor_event("despawn", despawn_record)

	# The character, its lease, and its roster slot survive. Saves during the
	# respawn window use death_state above instead of the detached body.
	connection.last_save_ms = Time.get_ticks_msec()
	connection.save_pending = false

	if not _connections.has(connection.id):
		return
	_player_death_seq += 1
	var waypoints := simulation.get_respawn_waypoints() if simulation != null else []
	_send(connection, NetProtocol.player_death(
		_player_death_seq,
		dying_actor,
		connection.slot,
		cause,
		_character_identity(connection),
		not waypoints.is_empty(),
		false,
		waypoints
	))
	_metrics["player_deaths"] = int(_metrics["player_deaths"]) + 1
	_metrics["character_deaths"] = int(_metrics["character_deaths"]) + 1
	print("SERVER PLAYER DEATH ", JSON.stringify({
		"connection": connection.id,
		"slot": connection.slot,
		"actor_id": dying_actor,
		"cause": cause,
		"death_id": _player_death_seq,
		"character_id": character_id,
		"waypoints": waypoints.size(),
	}))


## Durable state captured at the moment of death. Cooldown and dodge deadlines
## come from the dying body so the dead time counts toward them; health and
## position keep the last living save, and lifetime counters advance. A save,
## lease release, or character switch while dead therefore never persists a dead
## body or the death position.
func _capture_death_state(connection: Connection) -> Dictionary:
	var base := CharacterStore.whitelist_state(
		(connection.character.get("state", {}) as Dictionary)
	)
	var state := base
	var body: PlayerCharacter = connection.body
	if body != null and is_instance_valid(body):
		state = body.capture_death_state(clock.now_ms(), base)
	var now := Time.get_ticks_msec()
	state["deaths"] = int(base.get("deaths", 0)) + connection.session_deaths
	state["played_seconds"] = (
		float(base.get("played_seconds", 0.0))
		+ maxf(0.0, float(now - connection.entered_ms) / 1000.0)
	)
	return CharacterStore.whitelist_state(state)


## Frees the authoritative body while the character, lease, and admission slot
## remain reserved for the respawn screen.
func _remove_dead_player_body(connection: Connection) -> void:
	var body: PlayerCharacter = connection.body
	if body != null and is_instance_valid(body):
		body.targetable = false
		body.invulnerable = true
		_swing_ids.erase(body.get_instance_id())
		_storm_tick_ids.erase(body.get_instance_id())
		# LevelSimulation already removed the body from its active slot arrays on
		# death; detach it so a respawn can reuse the canonical node name.
		if body.get_parent() == simulation:
			simulation.remove_child(body)
		body.queue_free()
	connection.body = null
	connection.input_state = null
	connection.actor_id = -1


## Respawns the attached character at a server-validated waypoint. An empty ID
## asks for the default/current waypoint; every other ID must resolve through
## live content. The client only chooses the ID, never health or placement.
func _respawn_character(connection: Connection, waypoint_id := "") -> void:
	if not connection.awaiting_respawn:
		_send(connection, NetProtocol.player_respawned(
			false, -1, -1, Vector3.ZERO, {},
			"not_dead", "this character is not waiting to respawn"
		))
		return
	var chosen := waypoint_id
	if chosen.is_empty() and simulation != null:
		chosen = simulation.get_default_respawn_waypoint_id()
	var spawn_position := (
		simulation.get_respawn_waypoint_position(chosen) if simulation != null
		else Vector3.INF
	)
	if not spawn_position.is_finite():
		_send(connection, NetProtocol.player_respawned(
			false, -1, -1, Vector3.ZERO, {},
			"unknown_waypoint", "the requested respawn waypoint is not available"
		))
		return

	var slot := connection.slot
	if slot < 0:
		slot = _first_free_slot()
	if slot < 0:
		_send(connection, NetProtocol.player_respawned(
			false, -1, -1, Vector3.ZERO, {},
			"server_full", "no player slot is available for respawn"
		))
		return

	# The dead body is already gone; respawn the same attached character through
	# the normal authoritative spawn path, then place it at the waypoint.
	connection.slot = slot
	# Make the death-time state the new baseline: it carries the pre-death
	# cooldowns and dodge deadlines (so the dead time has already counted), the
	# lifetime deaths, and the playtime including the dead time.
	var respawn_state := _capture_character_state(connection)
	connection.character["state"] = respawn_state
	connection.session_deaths = 0
	var binding := _spawn_character_body(
		connection, connection.character, Vector3.INF, respawn_state
	)
	if binding == null:
		_send(connection, NetProtocol.player_respawned(
			false, -1, -1, Vector3.ZERO, {},
			"invalid_character_state", "the character could not be respawned"
		))
		return
	var body: PlayerCharacter = connection.body
	if body != null and is_instance_valid(body):
		# Placement and health are server-owned: never restore the death
		# position or a dead health value.
		body.global_position = spawn_position
		body.velocity = Vector3.ZERO
		body.health = body.max_health
		body.health_changed.emit(body.health, body.max_health)
		body.restore_equipment_ids(connection.death_equipment)
		if simulation != null:
			simulation.grant_spawn_protection(body)
	connection.awaiting_respawn = false
	connection.death_state = {}
	connection.death_equipment = []
	connection.death_captured_ms = 0

	_sync_actors()
	_send(connection, NetProtocol.player_respawned(
		true,
		connection.actor_id,
		slot,
		spawn_position,
		_character_identity(connection)
	))
	_send(connection, _build_world_state())
	connection.ready_for_state = true
	_broadcast_actor_event("spawn", actors.record(binding), [connection.id])
	# Persist full health at the chosen waypoint immediately, so a crash right
	# after respawning cannot restore the pre-death body position.
	_save_character(connection, false)
	_metrics["player_respawns"] = int(_metrics["player_respawns"]) + 1
	print("SERVER PLAYER RESPAWN ", JSON.stringify({
		"connection": connection.id,
		"slot": slot,
		"actor_id": connection.actor_id,
		"character_id": connection.character_id,
		"waypoint": chosen,
	}))


func _connection_for_slot(slot: int) -> Connection:
	for connection_id in _sessions:
		var connection: Connection = _sessions[connection_id]
		if connection.slot == slot:
			return connection
	return null


func _on_simulation_enemy_died(enemy: EnemyCharacter) -> void:
	_announce_actor_death(NetProtocol.ACTOR_KIND_ENEMY, enemy)
	_request_town_save()
	# Environmental or otherwise unattributed deaths still need exactly one
	# combat death event; a melee kill has already recorded it.
	var binding := actors.get_by_node(enemy)
	if binding == null or combat.is_dead(binding.actor_id):
		return
	var death := combat.record_death(0, -1, binding.actor_id, simulation.simulation_ticks)
	if death.is_empty():
		return
	death["kind"] = "unknown"
	_broadcast_combat("death", death)
	_metrics["combat_deaths"] = int(_metrics["combat_deaths"]) + 1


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
	event: String, record: Dictionary, skip_connections: Array = [], rejoin := false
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
	var message := NetProtocol.actor_event(event, record, rejoin)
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
		if _reservation_by_slot.has(slot):
			continue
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
		# A policy rejection is not a droppable session: free the slot now
		# instead of offering a reconnect token the client never receives.
		_detach_character(connection, false)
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


func _detach_character(connection: Connection, allow_grace := true) -> void:
	if connection.slot < 0 and connection.actor_id < 0:
		_release_character_lease(connection)
		return
	var slot := connection.slot
	var actor_id := connection.actor_id
	# Capture the final durable state before the body leaves the tree. A dead
	# body that left the active slot array is still reachable through the
	# connection's body or death state.
	var final_state := _capture_character_state(connection)
	# A temporarily dead character still has a living roster row and lease, so
	# its slot and state are reserved for the reconnect grace window.
	var reserved := (
		allow_grace
		and reconnect_grace_ms > 0
		and not connection.reconnect_token_hash.is_empty()
	)
	if reserved:
		_reserve_reconnect(connection, final_state)
	# Drop the connection from the session set before the reliable despawn, so
	# a dying TLS peer is never a broadcast target and cannot receive its own
	# leave event.
	connection.ready_for_state = false
	_sessions.erase(connection.id)
	# The body leaves combat/targeting immediately and the slot stays reserved.
	_despawn_character_body(connection, true, reserved)
	if not reserved:
		_release_character_lease(connection, final_state)
	var info := {
		"connection": connection.id,
		"slot": slot,
		"actor_id": actor_id,
		"players": _sessions.size(),
		"character_id": connection.character_id,
		"reserved": reserved,
	}
	print("SERVER LEAVE ", JSON.stringify(info))
	StructuredLog.event("rpg-godot-server", "player_leave", info)
	client_left.emit(info)
	_metrics["leaves"] = int(_metrics["leaves"]) + 1
	_broadcast_lifecycle(
		"player_left", connection.id, slot, _sessions.size(), actor_id
	)
	connection.character = {}
	connection.run_token = ""
	connection.awaiting_respawn = false
	connection.death_state = {}
	connection.death_captured_ms = 0
	connection.reconnect_token_hash = ""


## Retires every still-flying projectile owned by this connection. Each arrow
## gets the same reliable despawn event as a hit or expiry, so clients remove
## the tracer and the registry converges even though the owner is gone.
func _cleanup_projectiles_for_connection(connection_id: int) -> void:
	if connection_id <= 0:
		return
	var tree := get_tree()
	if tree == null:
		return
	for node in tree.get_nodes_in_group("arrows"):
		if not is_instance_valid(node) or not (node is ArrowProjectile):
			continue
		var arrow := node as ArrowProjectile
		if int(arrow.owner_connection_id) == connection_id:
			_despawn_projectile(arrow)


func _despawn_projectile(arrow: ArrowProjectile) -> void:
	if arrow == null or not is_instance_valid(arrow):
		return
	var binding := actors.get_by_node(arrow)
	if binding != null:
		var record := actors.record(binding)
		actors.unregister(binding.actor_id)
		_metrics["projectile_despawns"] = int(_metrics["projectile_despawns"]) + 1
		_broadcast_actor_event("despawn", record)
	arrow.queue_free()


## Removes the connection's authoritative body and registry binding. The session
## survives a character switch; a disconnect uses the same helper. A resolved
## disconnect reserves the stable actor identity for the grace window.
func _despawn_character_body(
	connection: Connection, announce: bool, reserve_for_reconnect := false
) -> void:
	# A disconnecting or switching session must not leave live projectiles that
	# reference a body which no longer exists. Temporary death deliberately
	# skips this path so a dying player's arrows finish their flight.
	_cleanup_projectiles_for_connection(connection.id)
	_cleanup_storms_for_connection(connection.id)
	var slot := connection.slot
	var actor_id := connection.actor_id
	var binding := actors.get_binding(actor_id)
	var despawn_record := actors.record(binding) if binding != null else {}
	var body: PlayerCharacter = connection.body
	if body != null and is_instance_valid(body):
		# Remove it from targeting and damage before it leaves the tree, so a
		# same-frame enemy query or stale hit can never touch an offline body.
		body.targetable = false
		body.invulnerable = true
		_swing_ids.erase(body.get_instance_id())
		_storm_tick_ids.erase(body.get_instance_id())
	if simulation != null and slot >= 0:
		simulation.despawn_player_slot(slot)
	if body != null and is_instance_valid(body) and body.get_parent() == simulation:
		simulation.remove_child(body)
		body.queue_free()
	connection.body = null
	connection.input_state = null
	connection.slot = -1
	connection.actor_id = -1
	if binding != null:
		if reserve_for_reconnect:
			actors.release_for_reconnect(actor_id)
		else:
			actors.unregister(actor_id)
		if announce:
			_broadcast_actor_event("despawn", despawn_record)


## Saves the final state and releases the one-online-character lease. The store
## call runs after the body is gone but with state captured beforehand.
func _release_character_lease(
	connection: Connection, state: Dictionary = {}
) -> void:
	if character_store == null or connection.run_token.is_empty():
		connection.run_token = ""
		return
	var run_token := connection.run_token
	connection.run_token = ""
	var final_state := state
	if final_state.is_empty():
		final_state = CharacterStore.whitelist_state(
			(connection.character.get("state", {}) as Dictionary)
		)
	await character_store.leave(run_token, final_state)


func _destroy_connection(connection: Connection, reason: String) -> void:
	if not _connections.has(connection.id):
		return
	if connection.state == STATE_ACTIVE:
		_detach_character(connection, reason != "shutdown")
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


## Unix-epoch milliseconds from the system clock. Durable telemetry uses wall
## time so an external operator can compare it with its own clock.
func _now_ms() -> int:
	return int(Time.get_unix_time_from_system() * 1000.0)


## Payload served by the loopback admin socket. It is the same document the
## SERVER READY line prints, so there is one status contract.
func _admin_status() -> Dictionary:
	return describe()


func _content_description() -> Dictionary:
	if simulation == null or simulation.content == null:
		return {
			"status": "unavailable",
			"version": "",
			"schema_version": 0,
			"source_commit": "",
			"error": simulation.content_error if simulation != null else "no simulation",
		}
	return {
		"status": "ok",
		"version": simulation.content.content_version,
		"schema_version": simulation.content.content_schema_version,
		"source_commit": simulation.content.source_commit,
		"error": simulation.content_error,
	}


## Autosave cadences and the newest successful write. The absence of a write
## is reported as zero rather than invented as healthy; the ops CLI combines
## this with the connected-player count and the live lease rows.
func _autosave_description() -> Dictionary:
	return {
		"character_interval_ms": AUTOSAVE_MS,
		"town_interval_ms": TOWN_AUTOSAVE_MS,
		"last_character_save_at_ms": _last_character_save_at_ms,
		"last_town_save_at_ms": _last_town_save_at_ms,
		"character_saves": int(_metrics.get("character_saves", 0)),
		"town_saves": int(_metrics.get("town_saves", 0)),
		"town_pending": _town_save_pending,
		"town_in_flight": _town_save_in_flight,
	}


## Internal liveness/readiness. Liveness only says the process is ticking.
## Readiness fails closed when the simulation, durable town timeline, content,
## or required auth dependency is not usable.
func _health_description() -> Dictionary:
	var checks := {
		"simulation": "ok" if simulation != null else "error",
		"town_restored": "ok" if _town_loaded else "pending",
		"content": str(_content_description().get("status", "unavailable")),
		"auth": (
			"ok" if _auth_configured
			else ("not_configured" if not _require_auth else "error")
		),
	}
	var readiness := "ok"
	if not _running:
		readiness = "failed"
	else:
		for value in checks.values():
			if value != "ok" and value != "not_configured":
				readiness = "degraded"
	return {
		"liveness": "ok" if _running else "error",
		"readiness": readiness,
		"checks": checks,
	}


## Stable diagnostics for the ready line and tests. Used by CI and operations.
func describe() -> Dictionary:
	return {
		"bind": bind_address,
		"port": _actual_port if _actual_port > 0 else port,
		"pid": OS.get_process_id(),
		"started_at_ms": _started_at_ms,
		"uptime_ms": maxi(0, _now_ms() - _started_at_ms) if _started_at_ms > 0 else 0,
		"admin": _admin.describe(),
		"health": _health_description(),
		"content": _content_description(),
		"autosave": _autosave_description(),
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
		"server_id": server_id,
		"characters": _character_count_total(),
		"reconnect_grace_ms": reconnect_grace_ms,
		"reconnect_reservations": _reservations.size(),
		"character_store": character_store.describe() if character_store != null else {},
		"town_store": town_store.describe() if town_store != null else {},
		"town_restored": _town_loaded,
		"simulation_ticks": simulation.simulation_ticks if simulation != null else 0,
		"town": get_town_state() if simulation != null else {},
		"town_clear_respawn_ms": town_clear_respawn_ms,
		"town_respawn_cooldown_ms": _town_respawn_cooldown_ms(),
		"town_clear_count": _town_clear_count,
		"metrics": _metrics.duplicate(),
		"combat": combat.describe(),
	}


func get_player_count() -> int:
	return _sessions.size()


## Number of disconnected characters inside their reconnect grace window.
func get_reconnect_reservation_count() -> int:
	return _reservations.size()


## True while an admission slot is being held for a token-authenticated resume.
func is_slot_reserved_for_reconnect(slot: int) -> bool:
	return _reservation_by_slot.has(slot)


func get_actual_port() -> int:
	return _actual_port


func is_running() -> bool:
	return _running
