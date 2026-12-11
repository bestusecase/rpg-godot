class_name NetworkClient
extends Node

## Scripted or playable client for the WSS server.
##
## It performs the build/protocol handshake before accepting any snapshot,
## sends input at 30 Hz, and applies only newer frequent-state snapshots. The
## stable actor registry is built from the reliable world state, updated by
## reliable spawn/death/despawn events, and converged by snapshots. The client
## never trusts its own position as authoritative: local prediction is
## reconciled against the acknowledged server state on every snapshot.

signal joined(welcome: Dictionary)
signal rejected(code: String, message: String)
signal disconnected(code: int, reason: String)
signal snapshot_applied(snapshot: Dictionary)
signal lifecycle_received(message: Dictionary)
signal world_state_applied(world_state: Dictionary)
signal actor_event_received(message: Dictionary)
signal actor_spawned(message: Dictionary)
signal actor_died(message: Dictionary)
signal actor_despawned(message: Dictionary)
signal presence_changed(teammates: Array)
signal prediction_updated(state: Dictionary)
signal character_saved(result: Dictionary)
signal character_switched(result: Dictionary)
signal combat_event_received(message: Dictionary)
signal combat_swing_received(event: Dictionary)
signal combat_damage_received(event: Dictionary)
signal combat_death_received(event: Dictionary)
## Reliable server-owned projectile launch, including the stable actor id.
signal projectile_event_received(event: Dictionary)
## The local predicted hit feedback moved between predicted/confirmed/corrected.
signal projectile_feedback_changed(feedback: Dictionary)
## Reliable server-owned Arrow Storm placement, including its stable actor id.
signal storm_event_received(event: Dictionary)
## One reliable authoritative Arrow Storm tick.
signal storm_tick_received(event: Dictionary)
## Reliable temporary-death menu, sent only to the dying player.
signal player_death_received(event: Dictionary)
signal player_respawned(event: Dictionary)
signal lobby_state_received(state: Dictionary)
## Versioned shared town state from a transition message, world state, or
## snapshot: clear phase, absolute respawn deadline, and authored enemy slots.
signal town_state_received(state: Dictionary)
## Synchronized content reload (#107). `content_offer_received` fires for each
## candidate header, `content_staged` records the local validation verdict, and
## `content_applied` fires only when the server publishes the same version.
signal content_offer_received(offer: Dictionary)
signal content_staged(version: String, ok: bool, code: String)
signal content_applied(version: String, fingerprint: String)
signal content_status_received(notice: Dictionary)

enum State { IDLE, CONNECTING, HANDSHAKING, JOINED, CLOSED }

const DEFAULT_HANDSHAKE_TIMEOUT := 5.0

## Fields a launcher or presentation may see from a reject message. Unknown
## fields are dropped so a malformed or hostile server cannot smuggle a token,
## password, or other capability into launcher output and diagnostics.
const REJECTION_DETAIL_KEYS := [
	"code",
	"message",
	"reason",
	"reason_code",
	"update_required",
	"required_protocol",
	"allowed_protocol",
	"server_protocol",
	"client_protocol",
	"required_build",
	"server_build",
	"client_build",
	"required_content_schema",
	"allowed_content_schema",
	"server_content_schema",
	"client_content_schema",
	"server_content_version",
	"client_content_version",
]

var state := State.IDLE
var url := ""
var welcome: Dictionary = {}
var latest_snapshot: Dictionary = {}
var latest_snapshot_seq := -1
var latest_world_state: Dictionary = {}
var latest_world_state_seq := -1
## Latest versioned town snapshot. It retains the absolute server deadline so
## a reconnect never restarts the countdown on the client.
var latest_town_state: Dictionary = {}
var town_states_applied := 0
## Registry of replicated actors keyed by stable actor ID.
var actor_registry := ClientActorRegistry.new()
## Local HUD presence: the local actor plus teammate roster.
var presence := ClientPresence.new()
## Client-side prediction for the local actor. It is only authoritative when
## the caller opts in with `predict_local_movement`; the server remains the
## source of truth either way.
var prediction := MovementPrediction.new()
## Local swing presentation and the mirror of authoritative combat events.
var combat := ClientCombat.new()
## Authoritative arrow tracers and predicted-hit reconciliation.
var projectiles := ClientProjectiles.new()
## Authoritative skill cooldown/charge mirror plus local prediction.
var skills := ClientSkills.new()
## Client-local storm aiming and predicted placement.
var storm_aim := ClientStormAim.new()
var storm_events_applied := 0
var storm_tick_events_applied := 0
var last_storm_event: Dictionary = {}
var last_storm_tick: Dictionary = {}
## Configurable interpolation delay used to smooth previous/current positions.
var interpolation_delay_ms := NetProtocol.INTERPOLATION_DELAY_MS
var snapshots_applied := 0
var snapshots_dropped := 0
var inputs_sent := 0
var inputs_queued := 0
var input_seq := 0
var prediction_enabled := true
## Test-only transport shaping: delay, duplicate, and reorder input messages so
## the server's redundancy and sequence handling can be exercised end to end.
var input_delay_ms := 0
var duplicate_inputs := false
var reorder_inputs := false
var rejection_code := ""
var rejection_message := ""
## Whitelisted machine-readable rejection metadata. It carries the stable
## update-required reason and the required/allowed version matrix, never a
## game token, session token, password, or reconnect capability.
var rejection: Dictionary = {}
var close_code := -1
var close_reason := ""

## Optional connection overrides for the version-matrix tests. Production keeps
## these at the build defaults and reads the checked-in pack identity.
var content_sync_override := -1
var content_schema_override := -1
var content_version_override := ""
var content_fingerprint_override := ""
var _has_content_version_override := false
var _has_content_fingerprint_override := false

## Test and launcher overrides. Production callers leave these at the build
## defaults so the server can reject a mismatched binary.
var protocol_override := NetProtocol.PROTOCOL_VERSION
var build_override := NetProtocol.BUILD_VERSION
var send_hello := true
var auto_input := true
var client_name := "scripted-client"
## Single-use auth-service game handoff token for authenticated entry. Empty for
## offline/dev servers that do not require one. It is sent only in the hello,
## never in a URL, argv, or log line.
var game_token := ""
## Selected character. Zero asks the auth service to use the account's saved
## selection.
var character_id := 0
## True when the caller wants the two-phase character lobby instead of direct
## entry. The game token is exchanged for a server-side lobby token.
var lobby_requested := false
## Latest roster snapshot, if the lobby is open.
var lobby_state: Dictionary = {}
## Ephemeral, single-use reconnect capability. It is received in `welcome` and
## sent only in a reconnect hello, never in a URL, argv, or log line. A fresh
## `welcome` rotates it.
var reconnect_token := ""
## Grace advertised by the server for the current token, in milliseconds.
var reconnect_grace_ms := 0
## Identity returned by the server after a successful authenticated entry.
var character: Dictionary = {}
## Temporary per-player death state. `death_event` is the last reliable menu
## event; `awaiting_respawn` stays true until a respawn or switch succeeds.
var death_event: Dictionary = {}
var death_events_applied := 0
var respawn_events_applied := 0
var awaiting_respawn := false

## Synchronized content reload (#107). The client stages the server's
## fingerprinted pack in an isolated ContentPackStore and publishes it only on
## the server's `content_activate` message, before the next snapshot. It never
## trusts a version string without validating the received manifest and files.
var sync_content := true
var content_manifest_path := "res://content/manifest.json"
var content_store := ContentPackStore.new()
var content: ContentRegistry = null
## Each client process (and each scripted client in one process) installs its
## downloaded pack under its own cache root, so concurrent clients never rewrite
## files another client is validating.
var content_cache_root := ""
var content_version := ""
var content_fingerprint := ""
var content_offers_received := 0
var content_ready_sent := 0
var content_activations := 0
var content_versions: Array[String] = []
var content_manifest_bytes := 0
var content_last_error := ""
var _local_content_version := ""
var _local_content_fingerprint := ""
var _content_offer: Dictionary = {}
var _content_chunks: Array = []
var _content_chunks_received := 0
var _pending_content: Dictionary = {}
var _content_request_sent := false

var _peer: WebSocketPeer
var _handshake_timeout := DEFAULT_HANDSHAKE_TIMEOUT
var _deadline_ms := 0
var _input_accumulator := 0.0
var _tracker := NetProtocol.SnapshotTracker.new()
var _closing := false
var _closed_emitted := false
var _recent_commands: Array[Dictionary] = []
var _outbox: Array[Dictionary] = []
var _held_message := ""
var _command_source: Callable = Callable()
var _synthetic_move := Vector2.ZERO
var _synthetic_sprint := false
var _synthetic_look := Vector2.ZERO
var _synthetic_buttons := 0
var _last_buttons := 0
var _pending_storm_cancel_slot := -1
var _client_tick := 0
var _town_state_received_ms := 0
var _last_url := ""
var _last_options: Dictionary = {}


func _ready() -> void:
	set_physics_process(true)


## Starts a connection. `options` may carry `allow_unsafe_tls` (test only),
## `protocol`, `build`, `send_hello`, `auto_input`, `name`,
## `handshake_timeout`, `interpolation_delay_ms`, `predict_local_movement`,
## `input_delay_ms`, `duplicate_inputs`, `reorder_inputs`, `command_source`
## (a Callable returning `{move, look, buttons}`), `reconnect_token` for a
## single-use resume, and the scripted
## `synthetic_move`/`synthetic_look`/`synthetic_sprint` helpers.
func connect_to(target_url: String, options: Dictionary = {}) -> Error:
	if _peer != null:
		return ERR_ALREADY_IN_USE
	url = target_url
	_last_url = target_url
	_last_options = options.duplicate(true)
	protocol_override = int(options.get("protocol", NetProtocol.PROTOCOL_VERSION))
	build_override = str(options.get("build", NetProtocol.BUILD_VERSION))
	send_hello = bool(options.get("send_hello", true))
	auto_input = bool(options.get("auto_input", true))
	client_name = str(options.get("name", client_name))
	game_token = str(options.get("game_token", game_token))
	reconnect_token = str(options.get("reconnect_token", ""))
	reconnect_grace_ms = int(options.get("reconnect_grace_ms", 0))
	character_id = int(options.get("character_id", character_id))
	lobby_requested = bool(options.get("lobby", false))
	lobby_state = {}
	character = {}
	rejection_code = ""
	rejection_message = ""
	rejection = {}
	content_sync_override = int(options.get("content_sync", -1))
	content_schema_override = int(options.get("content_schema", -1))
	content_version_override = str(options.get("content_version", ""))
	content_fingerprint_override = str(options.get("content_fingerprint", ""))
	_has_content_version_override = options.has("content_version")
	_has_content_fingerprint_override = options.has("content_fingerprint")
	death_event = {}
	death_events_applied = 0
	respawn_events_applied = 0
	awaiting_respawn = false
	_handshake_timeout = float(
		options.get("handshake_timeout", DEFAULT_HANDSHAKE_TIMEOUT)
	)
	prediction_enabled = bool(options.get("predict_local_movement", true))
	input_delay_ms = maxi(int(options.get("input_delay_ms", 0)), 0)
	duplicate_inputs = bool(options.get("duplicate_inputs", false))
	reorder_inputs = bool(options.get("reorder_inputs", false))
	_command_source = options.get("command_source", Callable())
	if typeof(_command_source) != TYPE_CALLABLE or not _command_source.is_valid():
		_command_source = Callable()
	_synthetic_move = options.get("synthetic_move", Vector2.ZERO)
	_synthetic_look = options.get("synthetic_look", Vector2.ZERO)
	_synthetic_sprint = bool(options.get("synthetic_sprint", false))
	_synthetic_buttons = int(options.get("synthetic_buttons", 0))
	# Start from zero and sync to the server tick in world_state. Wall-clock
	# uptime differs per process and must never look like a forged future tick.
	_client_tick = 0
	_recent_commands.clear()
	_outbox.clear()
	_held_message = ""
	# A new connection always starts from the documented default unless the
	# caller explicitly overrides it for this connection.
	interpolation_delay_ms = int(
		options.get("interpolation_delay_ms", NetProtocol.INTERPOLATION_DELAY_MS)
	)
	actor_registry.set_interpolation_delay_ms(interpolation_delay_ms)
	actor_registry.clear()
	presence.clear_local()
	prediction.reset(Vector3.ZERO)
	combat.reset()
	projectiles.reset()
	projectiles.set_registry(actor_registry)
	skills.reset()
	storm_aim.reset()
	storm_events_applied = 0
	storm_tick_events_applied = 0
	last_storm_event = {}
	last_storm_tick = {}
	_last_buttons = 0
	_pending_storm_cancel_slot = -1
	_tracker = NetProtocol.SnapshotTracker.new()
	latest_snapshot = {}
	latest_snapshot_seq = -1
	snapshots_applied = 0
	snapshots_dropped = 0
	latest_world_state = {}
	latest_world_state_seq = -1
	latest_town_state = {}
	town_states_applied = 0
	_town_state_received_ms = 0
	sync_content = bool(options.get("sync_content", true))
	if content_sync_override >= 0:
		sync_content = content_sync_override != 0
	content_manifest_path = str(
		options.get("content_manifest_path", "res://content/manifest.json")
	)
	content_cache_root = str(options.get(
		"content_cache_root",
		"user://content_sync/client_%d_%d" % [OS.get_process_id(), get_instance_id()]
	))
	content_store = ContentPackStore.new()
	content = null
	content_version = ""
	content_fingerprint = ""
	content_offers_received = 0
	content_ready_sent = 0
	content_activations = 0
	content_versions.clear()
	content_manifest_bytes = 0
	content_last_error = ""
	_content_offer = {}
	_content_chunks = []
	_content_chunks_received = 0
	_pending_content = {}
	_content_request_sent = false
	# Always advertise the local pack identity. A syncing client uses it as a
	# negotiation hint; a non-syncing client must already match the server's
	# active version or the pre-entry gate rejects it.
	_read_local_content_identity()

	_peer = WebSocketPeer.new()
	_peer.inbound_buffer_size = NetProtocol.MAX_MESSAGE_BYTES
	_peer.outbound_buffer_size = 64 * 1024
	_peer.max_queued_packets = 128
	_peer.heartbeat_interval = NetProtocol.HEARTBEAT_SECONDS

	# The unsafe option exists only for the self-signed local harness. A public
	# wss:// connection uses the platform trust store.
	var tls_options := TLSOptions.client()
	if bool(options.get("allow_unsafe_tls", false)):
		tls_options = TLSOptions.client_unsafe()
	var error := _peer.connect_to_url(url, tls_options)
	if error != OK:
		_peer = null
		state = State.IDLE
		return error
	state = State.CONNECTING
	_deadline_ms = Time.get_ticks_msec() + int(_handshake_timeout * 1000.0)
	_closing = false
	_closed_emitted = false
	return OK


## Requests a normal close. The connection finishes its close handshake on the
## next poll so the server can detach the character cleanly.
func close(code: int = NetProtocol.CLOSE_NORMAL, reason: String = "client closed") -> void:
	if _peer == null:
		return
	_closing = true
	if _peer.get_ready_state() == WebSocketPeer.STATE_OPEN:
		_peer.close(code, reason)


## True while the client holds an unused token from a closed session.
func can_reconnect() -> bool:
	return state == State.CLOSED and not reconnect_token.is_empty() and _peer == null


## Reopens the last URL with the single-use reconnect token. The server
## reattaches the same actor if the disconnect grace window is still open.
## The token is never logged; a successful welcome rotates it.
func reconnect() -> Error:
	if not can_reconnect():
		return ERR_UNAVAILABLE
	var options := _last_options.duplicate(true)
	options.erase("game_token")
	options["reconnect_token"] = reconnect_token
	options["send_hello"] = true
	game_token = ""
	return connect_to(_last_url, options)


## Sends one input immediately, bypassing the 30 Hz accumulator. Scripted
## probes use this to exercise the server's rate limiter.
func send_input_now() -> Error:
	if state != State.JOINED or _peer == null or _closing:
		return ERR_UNCONFIGURED
	return _send_input()


## Installs a per-tick command provider. It returns
## `{move: Vector2, look: Vector2, buttons: int}`; missing keys mean zero.
func set_command_source(source: Callable) -> void:
	_command_source = source if source.is_valid() else Callable()


## Current HUD presence rows: teammate players only, never the local actor.
func get_teammates() -> Array:
	return presence.teammates(actor_registry)


## The local actor's replicated record formatted for the local HUD. The local
## health bar must use this, not any teammate record.
func get_local_presence() -> Dictionary:
	return presence.local_entry(actor_registry)


func get_prediction_state() -> Dictionary:
	return prediction.get_state(Time.get_ticks_msec())


## Escape hatch for the message-size probe. Normal callers never use it.
func send_raw_text(text: String) -> Error:
	if _peer == null or _peer.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return ERR_UNCONFIGURED
	return _peer.send_text(text)


func _physics_process(delta: float) -> void:
	if _peer == null:
		return
	if state == State.JOINED:
		var now := Time.get_ticks_msec()
		projectiles.prune(now)
		skills.prune(now)
		storm_aim.prune(now)
	_peer.poll()
	var ws_state := _peer.get_ready_state()

	if ws_state == WebSocketPeer.STATE_CLOSED:
		_finish_closed()
		return

	if ws_state == WebSocketPeer.STATE_OPEN and state == State.CONNECTING:
		if send_hello:
			_send_hello()
		state = State.HANDSHAKING

	if ws_state == WebSocketPeer.STATE_OPEN or ws_state == WebSocketPeer.STATE_CLOSING:
		# Drain queued messages while the close handshake finishes so a final
		# rejection is not lost.
		while _peer.get_available_packet_count() > 0:
			_handle_packet(_peer.get_packet())
			if _peer == null:
				return
		if state == State.JOINED and not _closing and ws_state == WebSocketPeer.STATE_OPEN:
			_tick_input(delta)
			_flush_outbox(Time.get_ticks_msec())
			return
		if (
			(state == State.CONNECTING or state == State.HANDSHAKING)
			and not _closing
			and Time.get_ticks_msec() >= _deadline_ms
		):
			_fail_handshake("handshake_timeout", "server did not complete the handshake")
		return

	if state == State.CONNECTING or state == State.HANDSHAKING:
		if not _closing and Time.get_ticks_msec() >= _deadline_ms:
			_fail_handshake("handshake_timeout", "server did not complete the handshake")


## Reads the checked-in pack that ships with this client build. Its version and
## fingerprint are a negotiation hint: when they match the server's welcome the
## client is already in agreement and needs no transfer. A mismatch asks for
## the server's active pack.
func _read_local_content_identity() -> void:
	_local_content_version = ""
	_local_content_fingerprint = ""
	var pack := ContentPackBundle.read_pack(content_manifest_path)
	if not bool(pack.get("ok", false)):
		return
	_local_content_fingerprint = String(pack.get("fingerprint", ""))
	var parsed: Variant = JSON.parse_string(String(pack.get("manifest_text", "")))
	if typeof(parsed) == TYPE_DICTIONARY:
		_local_content_version = String((parsed as Dictionary).get("content_version", ""))


## The schema this build can validate. It comes from the compiled content
## contract, not a pack a stale client happens to have installed, so a server
## can tell a recoverable old pack from a build that cannot speak the schema.
func _client_content_schema() -> int:
	if content_schema_override >= 0:
		return content_schema_override
	return ContentRegistry.CURRENT_CONTENT_SCHEMA_VERSION


func _send_hello() -> void:
	var hello := {
		"t": "hello",
		"protocol": protocol_override,
		"build": build_override,
		"name": client_name,
	}
	# Content identity is always advertised so the server's pre-entry gate can
	# reject an incompatible schema or a non-syncing client that reports a
	# different active version. Older servers ignore the additive fields.
	var hello_version := _local_content_version
	var hello_fingerprint := _local_content_fingerprint
	if _has_content_version_override:
		hello_version = content_version_override
	if _has_content_fingerprint_override:
		hello_fingerprint = content_fingerprint_override
	hello["content_sync"] = sync_content
	hello["content_version"] = hello_version
	hello["content_fingerprint"] = hello_fingerprint
	hello["content_schema"] = _client_content_schema()
	# Authenticated entry is additive within protocol 1: servers that do not
	# require a token ignore these fields, and offline clients omit them.
	if not game_token.is_empty():
		hello["game_token"] = game_token
	# A reconnect token supersedes game-token entry on the server. It is a
	# short-lived single-use capability bound to the dropped session.
	if not reconnect_token.is_empty():
		hello["reconnect_token"] = reconnect_token
	if character_id > 0:
		hello["character_id"] = character_id
	if lobby_requested:
		hello["lobby"] = true
	_peer.send_text(NetProtocol.encode(hello))


func _handle_packet(packet: PackedByteArray) -> void:
	if packet.size() > NetProtocol.MAX_MESSAGE_BYTES:
		_fail_handshake("message_too_large", "server message exceeded the byte cap")
		return
	var decoded := NetProtocol.decode(packet.get_string_from_utf8())
	if not bool(decoded.get("ok", false)):
		_fail_handshake("bad_message", str(decoded.get("error", "invalid message")))
		return
	var message: Dictionary = decoded["message"]
	match String(message.get("t", "")):
		"welcome":
			_handle_welcome(message)
		"reject":
			_handle_rejection(message)
		"snapshot":
			_handle_snapshot(message)
		"world_state":
			_handle_world_state(message)
		"town_state":
			_handle_town_state(message)
		"actor_event":
			_handle_actor_event(message)
		"combat_event":
			_handle_combat_event(message)
		"player_death":
			_handle_player_death(message)
		"player_respawned":
			_handle_player_respawned(message)
		"lobby_state":
			_handle_lobby_state(message)
		"lifecycle":
			lifecycle_received.emit(message)
		"character_saved":
			character_saved.emit(message)
		"character_switch_result":
			_handle_character_switch_result(message)
		"content_state":
			_handle_content_state(message)
		"content_offer":
			_handle_content_offer(message)
		"content_chunk":
			_handle_content_chunk(message)
		"content_activate":
			_handle_content_activate(message)
		_:
			pass


func _handle_welcome(message: Dictionary) -> void:
	if state != State.HANDSHAKING and state != State.JOINED:
		return
	if int(message.get("protocol", -1)) != NetProtocol.PROTOCOL_VERSION:
		_fail_handshake("incompatible_protocol", "server welcome has a different protocol")
		return
	if String(message.get("build", "")) != NetProtocol.BUILD_VERSION:
		_fail_handshake("incompatible_build", "server welcome has a different build")
		return
	welcome = message
	# Rotate the ephemeral capability on every welcome. The old token is
	# consumed by the server and can never be replayed.
	reconnect_token = str(message.get("reconnect_token", ""))
	reconnect_grace_ms = int(message.get("reconnect_grace_ms", 0))
	var identity: Variant = message.get("character", {})
	if typeof(identity) == TYPE_DICTIONARY:
		character = (identity as Dictionary).duplicate(true)
		character_id = int(character.get("id", character_id))
		var authenticated_name := str(character.get("name", ""))
		if not authenticated_name.is_empty():
			client_name = authenticated_name
	state = State.JOINED
	_input_accumulator = 0.0
	presence.bind_local(
		int(message.get("actor_id", -1)),
		int(message.get("slot", -1)),
		client_name
	)
	combat.set_local_actor(int(message.get("actor_id", -1)))
	projectiles.set_local_actor(int(message.get("actor_id", -1)))
	skills.set_local_actor(int(message.get("actor_id", -1)))
	storm_aim.set_local_actor(int(message.get("actor_id", -1)))
	var advertised: Variant = message.get("content", {})
	if typeof(advertised) == TYPE_DICTIONARY and not (advertised as Dictionary).is_empty():
		var advert: Dictionary = advertised
		var server_version := String(advert.get("version", ""))
		var server_fingerprint := String(advert.get("fingerprint", ""))
		if sync_content and server_version == _local_content_version \
				and server_fingerprint == _local_content_fingerprint:
			content_version = server_version
			content_fingerprint = server_fingerprint
		elif sync_content:
			content_version = ""
			content_fingerprint = ""
		else:
			content_version = server_version
			content_fingerprint = server_fingerprint
	joined.emit(message)
	# The lobby welcome has no actor yet. The server only accepts content
	# requests once a character is in the world, and pushes content itself on
	# entry, so ask after the entry welcome instead.
	if sync_content and content_version.is_empty() and int(message.get("actor_id", -1)) >= 0:
		_request_content()


func _record_rejection(message: Dictionary) -> void:
	rejection = {}
	for key in REJECTION_DETAIL_KEYS:
		if message.has(key):
			rejection[key] = message[key]


func _handle_rejection(message: Dictionary) -> void:
	_record_rejection(message)
	rejection_code = String(message.get("code", "rejected"))
	rejection_message = String(message.get("message", "server rejected the client"))
	rejected.emit(rejection_code, rejection_message)
	close(NetProtocol.CLOSE_NORMAL, "rejected")


func _handle_snapshot(message: Dictionary) -> void:
	if state != State.JOINED:
		return
	var sequence_value: Variant = message.get("seq")
	if typeof(sequence_value) != TYPE_INT and typeof(sequence_value) != TYPE_FLOAT:
		return
	var sequence := int(sequence_value)
	if not _tracker.accept(sequence):
		snapshots_dropped = _tracker.stale
		return
	snapshots_applied = _tracker.applied
	snapshots_dropped = _tracker.stale
	latest_snapshot_seq = _tracker.latest_seq
	latest_snapshot = message
	actor_registry.apply_snapshot(message)
	_apply_town_state(message.get("town", {}))
	_apply_local_authority(message)
	_sync_local_skills()
	snapshot_applied.emit(message)
	presence_changed.emit(presence.teammates(actor_registry))


## Reliable full-world state arrives once after the welcome and before regular
## snapshots. It replaces the client actor set without reloading or resetting
## any local scene.
func _handle_world_state(message: Dictionary) -> void:
	if state != State.JOINED:
		return
	latest_world_state = message
	latest_world_state_seq = int(message.get("seq", -1))
	_client_tick = maxi(_client_tick, int(message.get("tick", _client_tick)))
	actor_registry.apply_world_state(message)
	_apply_town_state(message.get("town", {}))
	_seed_local_authority()
	_sync_local_skills()
	# Every snapshot generated after this world state has a newer sequence.
	_tracker.seed(latest_world_state_seq)
	world_state_applied.emit(message)
	presence_changed.emit(presence.teammates(actor_registry))


## Reliable town timeline transition. The same versioned body also rides in
## `world_state` and every snapshot, so a late join or reconnect never has to
## wait for the next clear event.
func _handle_town_state(message: Dictionary) -> void:
	if state != State.JOINED:
		return
	var payload := message.duplicate(true)
	payload.erase("t")
	payload.erase("ch")
	_apply_town_state(payload)


func _apply_town_state(value: Variant) -> void:
	if typeof(value) != TYPE_DICTIONARY:
		return
	var state_body: Dictionary = value
	if state_body.is_empty():
		return
	if int(state_body.get("version", -1)) != NetProtocol.TOWN_STATE_VERSION:
		return
	var phase := String(state_body.get("phase", ""))
	if phase not in NetProtocol.TOWN_PHASES:
		return
	if typeof(state_body.get("enemies")) != TYPE_ARRAY:
		return
	latest_town_state = state_body.duplicate(true)
	_town_state_received_ms = Time.get_ticks_msec()
	town_states_applied += 1
	town_state_received.emit(latest_town_state.duplicate(true))


func get_town_state() -> Dictionary:
	return latest_town_state.duplicate(true)


func is_town_countdown() -> bool:
	return String(latest_town_state.get("phase", "")) == NetProtocol.TOWN_PHASE_COUNTDOWN


## Remaining countdown derived from the absolute deadline in the newest town
## snapshot plus local time elapsed since it arrived. A reconnect reads the same
## deadline, so this never restarts at sixty.
func get_town_countdown_ms() -> int:
	if not is_town_countdown():
		return 0
	var remaining_at_arrival := (
		int(latest_town_state.get("respawn_at_ms", 0))
		- int(latest_town_state.get("server_now_ms", 0))
	)
	var elapsed := maxi(0, Time.get_ticks_msec() - _town_state_received_ms)
	return maxi(0, remaining_at_arrival - elapsed)


func _handle_content_state(message: Dictionary) -> void:
	var notice := message.duplicate(true)
	notice.erase("t")
	notice.erase("ch")
	var state := String(notice.get("state", ""))
	if state != "active":
		content_last_error = String(notice.get("code", state))
	content_status_received.emit(notice)


func _handle_content_offer(message: Dictionary) -> void:
	if state != State.JOINED:
		return
	var version := String(message.get("version", ""))
	if version.is_empty():
		return
	content_offers_received += 1
	var chunk_count := maxi(0, int(message.get("chunks", 0)))
	_content_offer = {
		"version": version,
		"fingerprint": String(message.get("fingerprint", "")),
		"chunks": chunk_count,
		"total_bytes": int(message.get("total_bytes", 0)),
		"reason": String(message.get("reason", "")),
	}
	_content_chunks = []
	_content_chunks.resize(chunk_count)
	_content_chunks_received = 0
	content_offer_received.emit(_content_offer.duplicate(true))
	if chunk_count == 0:
		_stage_offered_content()


func _handle_content_chunk(message: Dictionary) -> void:
	if state != State.JOINED or _content_offer.is_empty():
		return
	if String(message.get("version", "")) != String(_content_offer.get("version", "")):
		return
	var index := int(message.get("index", -1))
	var chunk_count := int(_content_offer.get("chunks", 0))
	if index < 0 or index >= chunk_count:
		return
	if _content_chunks[index] == null or String(_content_chunks[index]).is_empty():
		_content_chunks_received += 1
	_content_chunks[index] = String(message.get("data", ""))
	if _content_chunks_received >= chunk_count:
		_stage_offered_content()


## Validates the received bytes, installs them in the client cache, and stages
## the resulting pack. Nothing becomes live until `content_activate` arrives.
func _stage_offered_content() -> void:
	var offer := _content_offer.duplicate(true)
	_content_offer = {}
	var version := String(offer.get("version", ""))
	var fingerprint := String(offer.get("fingerprint", ""))
	var chunks := _content_chunks.duplicate()
	_content_chunks = []
	_content_chunks_received = 0

	var decoded := ContentPackBundle.decode_chunks(chunks)
	if not bool(decoded.get("ok", false)):
		_content_failed(version, fingerprint, "content_invalid", String(decoded.get("error", "")))
		return
	var manifest_text := String(decoded.get("manifest_text", ""))
	var files: Array = decoded.get("files", [])
	var actual := ContentPackBundle.fingerprint(manifest_text, files)
	if actual != fingerprint:
		_content_failed(
			version, fingerprint, "content_fingerprint_mismatch",
			"received pack fingerprint does not match the server advertisement"
		)
		return
	content_manifest_bytes = manifest_text.to_utf8_buffer().size()
	var installed := ContentPackBundle.install(
		version, fingerprint, manifest_text, files, content_cache_root
	)
	if not bool(installed.get("ok", false)):
		_content_failed(version, fingerprint, "content_install_failed", String(installed.get("error", "")))
		return
	var staged := content_store.stage(
		String(installed.get("manifest_path", "")),
		NetProtocol.PROTOCOL_VERSION,
		ContentRegistry.CURRENT_CONTENT_SCHEMA_VERSION,
		ResourceLoader.CACHE_MODE_IGNORE
	)
	if staged == null:
		_content_failed(version, fingerprint, "content_invalid", "staging returned no result")
		return
	if not staged.is_staged() or staged.registry == null:
		var code := "content_incompatible" if staged.is_incompatible() else "content_invalid"
		_content_failed(version, fingerprint, code, staged.error_text())
		return
	if String(staged.registry.content_version) != version:
		_content_failed(
			version, fingerprint, "content_version_mismatch",
			"installed pack reports '%s'" % String(staged.registry.content_version)
		)
		return
	_pending_content = {
		"version": version,
		"fingerprint": fingerprint,
		"staged": staged,
	}
	content_last_error = ""
	_send_content_ready(version, fingerprint, true)
	content_staged.emit(version, true, "")


func _content_failed(version: String, fingerprint: String, code: String, message: String) -> void:
	_pending_content = {}
	content_last_error = code
	_send_content_ready(version, fingerprint, false, code, message)
	content_staged.emit(version, false, code)


func _send_content_ready(
	version: String, fingerprint: String, ok: bool, code: String = "", message: String = ""
) -> void:
	content_ready_sent += 1
	_send_content_message(NetProtocol.content_ready(version, fingerprint, ok, code, message))


## Publishes the staged pack at the shared boundary. The server sends this
## reliable instruction before its next snapshot, so the client's HUD mirror and
## prediction use the same rules as the actor records that follow.
func _handle_content_activate(message: Dictionary) -> void:
	if state != State.JOINED:
		return
	var version := String(message.get("version", ""))
	var fingerprint := String(message.get("fingerprint", ""))
	if version == content_version and fingerprint == content_fingerprint:
		_send_content_message(NetProtocol.content_ack(version, fingerprint))
		return
	if _pending_content.is_empty() \
			or String(_pending_content.get("version", "")) != version \
			or String(_pending_content.get("fingerprint", "")) != fingerprint:
		content_last_error = "content_activate_without_staged_pack"
		_request_content()
		return
	var staged: Variant = _pending_content.get("staged")
	_pending_content = {}
	if staged == null or not content_store.activate(staged):
		content_last_error = "content_activate_failed"
		_request_content()
		return
	content = content_store.active
	content_version = version
	content_fingerprint = fingerprint
	content_activations += 1
	content_versions.append(version)
	content_last_error = ""
	_apply_client_content(content)
	_send_content_message(NetProtocol.content_ack(version, fingerprint))
	content_applied.emit(version, fingerprint)


## Reuses the same live player tunables the server just rebound. Prediction
## integrates with the new walk/sprint/acceleration values immediately; the next
## authoritative snapshot corrects any in-flight command exactly as before.
func _apply_client_content(registry: ContentRegistry) -> void:
	if registry == null:
		return
	var tunables: PlayerTunables = registry.get_player_tunables("player_default")
	if tunables == null:
		return
	prediction.walk_speed = tunables.walk_speed
	prediction.sprint_speed = tunables.sprint_speed
	prediction.acceleration = tunables.acceleration


func _request_content() -> void:
	if not sync_content or _peer == null or _closing:
		return
	_content_request_sent = true
	_send_content_message(NetProtocol.content_request())


func _send_content_message(message: Dictionary) -> void:
	if _peer == null or _peer.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return
	_peer.send_text(NetProtocol.encode(message))


func _handle_actor_event(message: Dictionary) -> void:
	if state != State.JOINED:
		return
	actor_registry.apply_event(message)
	projectiles.apply_actor_event(message, Time.get_ticks_msec())
	actor_event_received.emit(message)
	match String(message.get("event", "")):
		"spawn":
			actor_spawned.emit(message)
		"death":
			actor_died.emit(message)
		"despawn":
			actor_despawned.emit(message)
	presence_changed.emit(presence.teammates(actor_registry))


## Reliable authoritative swing/damage/death event. The combat model applies
## each event at most once; repeated state is counted, never re-applied.
func _handle_combat_event(message: Dictionary) -> void:
	if state != State.JOINED:
		return
	var event := String(message.get("event", ""))
	if event == "storm":
		if storm_aim.apply_storm_event(message, Time.get_ticks_msec()):
			storm_events_applied += 1
			last_storm_event = message.duplicate(true)
			combat_event_received.emit(message)
			storm_event_received.emit(message)
		return
	if event == "storm_tick":
		storm_tick_events_applied += 1
		last_storm_tick = message.duplicate(true)
		combat_event_received.emit(message)
		storm_tick_received.emit(message)
		return
	# Projectile launches are tracked by the tracer model, not the melee combat
	# mirror. They are still reliable combat events within protocol 1.
	if event == "projectile":
		var previous_feedback := projectiles.last_hit_feedback.duplicate(true)
		var applied := projectiles.apply_projectile_event(
			message, Time.get_ticks_msec()
		)
		if not applied:
			return
		combat_event_received.emit(message)
		projectile_event_received.emit(message)
		if projectiles.last_hit_feedback != previous_feedback:
			projectile_feedback_changed.emit(projectiles.last_hit_feedback.duplicate(true))
		return
	var previous_feedback := projectiles.last_hit_feedback.duplicate(true)
	projectiles.observe_combat_event(message, Time.get_ticks_msec())
	if projectiles.last_hit_feedback != previous_feedback:
		projectile_feedback_changed.emit(projectiles.last_hit_feedback.duplicate(true))
	var applied := combat.apply_event(message, Time.get_ticks_msec())
	if not applied:
		return
	combat_event_received.emit(message)
	match event:
		"swing":
			combat_swing_received.emit(message)
		"damage":
			combat_damage_received.emit(message)
		"death":
			combat_death_received.emit(message)


## Reliable temporary-death menu. Only the dying connection receives this; the
## local actor has already been removed by the reliable despawn that precedes it.
func _handle_player_death(message: Dictionary) -> void:
	if state != State.JOINED:
		return
	var death_id := int(message.get("death_id", 0))
	if death_id > 0 and death_id <= int(death_event.get("death_id", 0)):
		return
	death_events_applied += 1
	death_event = message.duplicate(true)
	awaiting_respawn = bool(message.get("can_respawn", true))
	prediction.reset(Vector3.ZERO)
	player_death_received.emit(message)


## Reliable result of a temporary respawn. The server chooses placement and a
## fresh stable actor, then sends a full world state so the actor set rebuilds.
func _handle_player_respawned(message: Dictionary) -> void:
	if state != State.JOINED:
		return
	if bool(message.get("ok", false)):
		respawn_events_applied += 1
		awaiting_respawn = false
		death_event = {}
		var actor_id := int(message.get("actor_id", -1))
		var slot := int(message.get("slot", -1))
		var identity: Variant = message.get("character", {})
		if typeof(identity) == TYPE_DICTIONARY and not (identity as Dictionary).is_empty():
			character = (identity as Dictionary).duplicate(true)
		var name := str(character.get("name", client_name))
		if name.is_empty():
			name = client_name
		welcome["actor_id"] = actor_id
		welcome["slot"] = slot
		presence.bind_local(actor_id, slot, name)
		prediction.reset(_vector_from_array(message.get("position", [])))
		combat.reset(actor_id)
		projectiles.reset(actor_id)
		projectiles.set_registry(actor_registry)
		skills.reset(actor_id)
		storm_aim.reset(actor_id)
		storm_events_applied = 0
		storm_tick_events_applied = 0
		last_storm_event = {}
		last_storm_tick = {}
	player_respawned.emit(message)


## Reliable lobby roster snapshot. A failed operation carries a stable code and
## leaves the previous roster visible.
func _handle_lobby_state(message: Dictionary) -> void:
	if state != State.JOINED:
		return
	lobby_state = message.duplicate(true)
	lobby_state_received.emit(lobby_state)


## Sends one lobby command. The caller only ever names stable character IDs.
func request_lobby(command: String, payload: Dictionary = {}) -> Error:
	if _peer == null or state != State.JOINED or _closing:
		return ERR_UNCONFIGURED
	var message := {
		"t": command,
		"ch": NetProtocol.CHANNEL_RELIABLE,
	}
	for key in payload:
		message[key] = payload[key]
	return _peer.send_text(NetProtocol.encode(message))


func request_lobby_create(name: String, body_color: String) -> Error:
	return request_lobby("lobby_create", {"name": name, "body_color": body_color})


func request_lobby_select(character_id: int) -> Error:
	return request_lobby("lobby_select", {"character_id": character_id})


func request_lobby_delete(character_id: int, name: String) -> Error:
	return request_lobby("lobby_delete", {"character_id": character_id, "name": name})


func request_lobby_enter(character_id: int) -> Error:
	return request_lobby("lobby_enter", {"character_id": character_id})


## Requests the server-owned temporary respawn after a death menu. The chosen
## waypoint ID is validated by the server against its live content; an empty ID
## asks for the default/current waypoint.
func request_respawn(waypoint_id: String = "") -> Error:
	if _peer == null or state != State.JOINED or _closing:
		return ERR_UNCONFIGURED
	var message := {
		"t": "respawn",
		"ch": NetProtocol.CHANNEL_RELIABLE,
	}
	if not waypoint_id.is_empty():
		message["waypoint_id"] = waypoint_id
	return _peer.send_text(NetProtocol.encode(message))


func _vector_from_array(value: Variant) -> Vector3:
	if typeof(value) != TYPE_ARRAY or (value as Array).size() != 3:
		return Vector3.ZERO
	var values: Array = value
	return Vector3(float(values[0]), float(values[1]), float(values[2]))


## Asks the server to persist the local character now. The reply arrives on the
## `character_saved` signal.
func request_character_save() -> Error:
	if _peer == null or state != State.JOINED or _closing:
		return ERR_UNCONFIGURED
	return _peer.send_text(NetProtocol.encode({
		"t": "character_save",
		"ch": NetProtocol.CHANNEL_RELIABLE,
	}))


## Asks the server to save the outgoing character and attach `target_id`. The
## reply arrives on the `character_switched` signal, followed by a fresh world
## state when the switch succeeds.
func request_character_switch(target_id: int) -> Error:
	if _peer == null or state != State.JOINED or _closing:
		return ERR_UNCONFIGURED
	return _peer.send_text(NetProtocol.encode({
		"t": "character_switch",
		"ch": NetProtocol.CHANNEL_RELIABLE,
		"character_id": int(target_id),
	}))


func _handle_character_switch_result(message: Dictionary) -> void:
	if bool(message.get("ok", false)):
		var identity: Variant = message.get("character", {})
		if typeof(identity) == TYPE_DICTIONARY:
			character = (identity as Dictionary).duplicate(true)
			character_id = int(character.get("id", character_id))
			client_name = str(character.get("name", client_name))
		welcome["actor_id"] = int(message.get("actor_id", -1))
		welcome["slot"] = int(message.get("slot", -1))
		presence.bind_local(
			int(message.get("actor_id", -1)),
			int(message.get("slot", -1)),
			client_name
		)
		prediction.reset(Vector3.ZERO)
		combat.reset(int(message.get("actor_id", -1)))
		projectiles.reset(int(message.get("actor_id", -1)))
		projectiles.set_registry(actor_registry)
		skills.reset(int(message.get("actor_id", -1)))
		storm_aim.reset(int(message.get("actor_id", -1)))
		awaiting_respawn = false
		death_event = {}
	character_switched.emit(message)


func get_actor_ids() -> Array[int]:
	return actor_registry.ids()


func get_actor_count() -> int:
	return actor_registry.count()


func get_actor(actor_id: int) -> ClientActorRegistry.Actor:
	return actor_registry.get_actor(actor_id)


func get_interpolation(actor_id: int, now_ms: int = -1) -> Dictionary:
	return actor_registry.get_interpolation(actor_id, now_ms)


## Smooth tracer state for one authoritative arrow actor.
func get_projectile_tracer(actor_id: int, now_ms: int = -1) -> Dictionary:
	return projectiles.get_tracer_state(actor_id, now_ms)


## Unresolved local launches, rendered as short-lived presentation tracers until
## the reliable server launch confirms or replaces them.
func get_predicted_tracers(now_ms: int = -1) -> Array[Dictionary]:
	return projectiles.predicted_tracer_states(now_ms)


func _tick_input(delta: float) -> void:
	if not auto_input:
		return
	var interval := 1.0 / float(NetProtocol.INPUT_HZ)
	_input_accumulator += delta
	if _input_accumulator < interval:
		return
	# One input per physics tick is plenty; the accumulator carries the rest
	# instead of bursting after a stall.
	_input_accumulator = minf(_input_accumulator - interval, interval)
	_send_input()


## Builds one sequenced command from the installed command source or the
## scripted synthetic axes, predicts it locally, and transmits the newest
## redundant window.
func _send_input() -> Error:
	input_seq += 1
	_client_tick += maxi(1, NetProtocol.SIMULATION_HZ / NetProtocol.INPUT_HZ)
	var sampled := _sample_command()
	var buttons := int(sampled["buttons"])
	# Escape/UI cancellation asks the server-side storm aim to cancel through
	# the same skill edge the server already understands. The client cancels
	# its local marker immediately; this one-shot bit keeps both sides aligned.
	if _pending_storm_cancel_slot >= 0:
		buttons |= NetProtocol.INPUT_BUTTON_SKILL_1 << _pending_storm_cancel_slot
		_pending_storm_cancel_slot = -1
	var pressed := buttons & ~_last_buttons
	_last_buttons = buttons
	var command := NetProtocol.input_command(
		input_seq,
		_client_tick,
		sampled["move"],
		sampled["look"],
		buttons
	)
	# Local presentation reacts to the button edge immediately. The server
	# still owns the swing, hit, damage, cooldown, and death; this only keeps
	# the local animation from waiting for a round trip.
	var now := Time.get_ticks_msec()
	var local_actor := actor_registry.get_actor(presence.local_actor_id)
	if storm_aim.is_aiming():
		storm_aim.update(local_actor, sampled.get("look", Vector2.ZERO), now)
		if pressed & (NetProtocol.INPUT_BUTTON_JUMP | NetProtocol.INPUT_BUTTON_DODGE):
			storm_aim.cancel()
	var skill_slot := _pressed_skill_slot(pressed)
	if skill_slot >= 0:
		_handle_local_skill_press(skill_slot, sampled.get("look", Vector2.ZERO), local_actor, now)
	elif pressed & NetProtocol.INPUT_BUTTON_ATTACK:
		if storm_aim.is_aiming():
			var placed := storm_aim.predict_place(now)
			if not placed.is_empty():
				skills.predict_skill(storm_aim.slot, now)
				combat.begin_local_swing("skill", storm_aim.slot, now)
			storm_aim.cancel()
		else:
			combat.begin_local_swing("light")
			_predict_local_projectile(sampled.get("look", Vector2.ZERO))
	_recent_commands.push_front(command)
	while _recent_commands.size() > NetProtocol.INPUT_REDUNDANCY:
		_recent_commands.pop_back()

	if prediction_enabled and presence.local_actor_id > 0:
		prediction.push_command(
			command,
			1.0 / float(NetProtocol.INPUT_HZ),
			Time.get_ticks_msec()
		)

	_queue_or_send(NetProtocol.input_message(_recent_commands))
	return OK


func _pressed_skill_slot(pressed: int) -> int:
	for slot in range(5):
		if pressed & (NetProtocol.INPUT_BUTTON_SKILL_1 << slot):
			return slot
	return -1


## One skill edge. Storm aiming starts locally and stays responsive; every other
## skill records a presentation cooldown that the authoritative record corrects.
## The server still decides whether anything is cast.
func _handle_local_skill_press(
	slot: int, look: Vector2, actor: ClientActorRegistry.Actor, now_ms: int
) -> void:
	if storm_aim.is_aiming() and storm_aim.slot != slot and skills.is_ready(slot, now_ms):
		# The authoritative skill flow cancels storm aim when another ready
		# skill starts. Mirror that immediately so the local marker does not
		# linger for a round trip.
		storm_aim.cancel()
	var entry := skills.skill(slot)
	if entry.is_empty():
		skills.predict_skill(slot, now_ms)
		combat.begin_local_swing("skill", slot, now_ms)
		return
	if int(entry.get("behavior", -1)) == ClientSkills.BEHAVIOR_STORM:
		if storm_aim.is_aiming() and storm_aim.slot == slot:
			storm_aim.cancel()
			return
		if not skills.is_ready(slot, now_ms):
			skills.predict_skill(slot, now_ms)
			return
		storm_aim.start(slot, entry)
		storm_aim.update(actor, look, now_ms)
		combat.begin_local_swing("skill", slot, now_ms)
		return
	if not skills.is_ready(slot, now_ms):
		skills.predict_skill(slot, now_ms)
		return
	skills.predict_skill(slot, now_ms)
	combat.begin_local_swing("skill", slot, now_ms)


## Mirrors the authoritative cooldown/charge record and cancels a local storm
## aim that the server says can no longer be cast.
func _sync_local_skills() -> void:
	var actor := actor_registry.get_actor(presence.local_actor_id)
	if actor != null:
		skills.apply_actor(actor, Time.get_ticks_msec())
	var now := Time.get_ticks_msec()
	if storm_aim.is_aiming() and not skills.is_ready(storm_aim.slot, now):
		storm_aim.cancel()
		return
	# If the server never entered storm aiming (for example a cooldown gate that
	# the local mirror had not yet observed), drop the local marker instead of
	# leaving a prediction on screen forever.
	if storm_aim.is_aiming() and actor != null and actor.cast.is_empty() \
		and now - storm_aim.started_ms > 600:
		storm_aim.cancel()


## Local aiming marker and predicted zones for presentation.
func get_storm_aim_state() -> Dictionary:
	var state := storm_aim.get_state()
	state["predicted"] = storm_aim.predicted_zones(Time.get_ticks_msec())
	return state


func get_predicted_storms(now_ms: int = -1) -> Array[Dictionary]:
	return storm_aim.predicted_zones(now_ms)


## Cancels storm aiming locally and asks the server to cancel through one skill
## edge on the next command. Without this, a client-side Escape would leave the
## authoritative aim active.
func cancel_storm_aim() -> void:
	if not storm_aim.is_aiming():
		return
	_pending_storm_cancel_slot = storm_aim.slot
	storm_aim.cancel()


## Presentation-only local arrow prediction. It starts a tracer and a best-effort
## reticle hit the same frame the attack edge is sampled; the reliable server
## launch and damage/despawn events confirm or correct both. No hit or damage is
## ever sent: the command stream remains pure intent.
func _predict_local_projectile(look: Vector2) -> void:
	if presence.local_actor_id <= 0:
		return
	var actor := actor_registry.get_actor(presence.local_actor_id)
	if actor == null or actor.weapon_id != "bow":
		return
	var yaw := float(look.x)
	var pitch := float(look.y)
	var direction := Vector3(
		-sin(yaw) * cos(pitch),
		sin(pitch),
		-cos(yaw) * cos(pitch)
	).normalized()
	var origin := actor.position + Vector3.UP * 1.1
	var target := projectiles.predict_local_target(
		origin, direction, presence.local_actor_id
	)
	projectiles.begin_local_shot(
		origin,
		direction,
		"bow",
		ClientProjectiles.DEFAULT_ARROW_SPEED,
		Time.get_ticks_msec(),
		target
	)


func _sample_command() -> Dictionary:
	var move := Vector2.ZERO
	var look := Vector2.ZERO
	var buttons := 0
	if _command_source.is_valid():
		var sampled: Variant = _command_source.call()
		if typeof(sampled) == TYPE_DICTIONARY:
			move = sampled.get("move", Vector2.ZERO)
			look = sampled.get("look", Vector2.ZERO)
			buttons = int(sampled.get("buttons", 0))
	else:
		move = _synthetic_move
		look = _synthetic_look
		buttons = _synthetic_buttons
	if _synthetic_sprint:
		buttons |= NetProtocol.INPUT_BUTTON_SPRINT
	return {
		"move": Vector2(move).limit_length(1.0),
		"look": Vector2(look),
		"buttons": buttons,
	}


## Normal clients send immediately. The test options delay, duplicate, and
## reorder messages on purpose so the server's redundancy and sequence guards
## are exercised by a real client process.
func _queue_or_send(message: Dictionary) -> void:
	var text := NetProtocol.encode(message)
	if input_delay_ms <= 0 and not duplicate_inputs and not reorder_inputs:
		_send_text(text)
		return
	var now := Time.get_ticks_msec()
	var copies := 2 if duplicate_inputs else 1
	for index in copies:
		_outbox.append({
			"text": text,
			"due_ms": now + input_delay_ms + index,
		})
		inputs_queued += 1


func _flush_outbox(now_ms: int) -> void:
	if _outbox.is_empty():
		return
	var due: Array[String] = []
	var pending: Array[Dictionary] = []
	for entry in _outbox:
		if int(entry["due_ms"]) <= now_ms:
			due.append(String(entry["text"]))
		else:
			pending.append(entry)
	_outbox = pending
	if not reorder_inputs:
		for text in due:
			_send_text(text)
		return
	# Swap adjacent messages: send the newer one first, then the held older
	# one. TCP preserves this send order, so the server sees out-of-order
	# sequences and must fall back on the redundant command window.
	if _held_message.is_empty():
		if not due.is_empty():
			_held_message = due.pop_back()
		for text in due:
			_send_text(text)
		return
	for text in due:
		_send_text(text)
	_send_text(_held_message)
	_held_message = ""


func _send_text(text: String) -> void:
	if _peer == null or _closing:
		return
	if _peer.send_text(text) == OK:
		inputs_sent += 1


func _seed_local_authority() -> void:
	var actor := actor_registry.get_actor(presence.local_actor_id)
	if actor == null:
		return
	prediction.reset(actor.position)


## Rewinds the local prediction to this snapshot's authoritative position and
## replays commands newer than the server's acknowledgement. Smoothing happens
## in MovementPrediction, so a correction never appears as a visible snap.
func _apply_local_authority(snapshot: Dictionary) -> void:
	if not prediction_enabled or presence.local_actor_id < 0:
		return
	var actor := actor_registry.get_actor(presence.local_actor_id)
	if actor == null:
		return
	var ack := prediction.last_acked_seq
	var acks: Variant = snapshot.get("input_acks", {})
	if typeof(acks) == TYPE_DICTIONARY:
		if acks.has(presence.local_actor_id):
			ack = int(acks[presence.local_actor_id])
		elif acks.has(str(presence.local_actor_id)):
			ack = int(acks[str(presence.local_actor_id)])
	prediction.apply_authoritative(
		{"pos": [actor.position.x, actor.position.y, actor.position.z]},
		ack,
		Time.get_ticks_msec()
	)
	prediction_updated.emit(prediction.get_state(Time.get_ticks_msec()))


func _fail_handshake(code: String, message: String) -> void:
	if _closing:
		return
	rejection_code = code
	rejection_message = message
	rejection = {"code": code, "message": message}
	rejected.emit(code, message)
	close(NetProtocol.CLOSE_POLICY, code)


func _finish_closed() -> void:
	close_code = _peer.get_close_code()
	close_reason = _peer.get_close_reason()
	state = State.CLOSED
	_peer = null
	if _closed_emitted:
		return
	_closed_emitted = true
	disconnected.emit(close_code, close_reason)


func describe() -> Dictionary:
	return {
		"state": state,
		"url": url,
		"slot": welcome.get("slot", -1),
		"protocol": NetProtocol.PROTOCOL_VERSION,
		"build": NetProtocol.BUILD_VERSION,
		"snapshots_applied": snapshots_applied,
		"snapshots_dropped": snapshots_dropped,
		"latest_snapshot_seq": latest_snapshot_seq,
		"world_states_applied": actor_registry.world_states_applied,
		"latest_world_state_seq": latest_world_state_seq,
		"town_phase": str(latest_town_state.get("phase", "")),
		"town_respawn_at_ms": int(latest_town_state.get("respawn_at_ms", 0)),
		"town_countdown_ms": get_town_countdown_ms(),
		"town_states_applied": town_states_applied,
		"actor_id": int(welcome.get("actor_id", -1)),
		"actors": actor_registry.count(),
		"duplicate_records": actor_registry.duplicate_records,
		"missing_removals": actor_registry.missing_removals,
		"stale_snapshots": actor_registry.stale_snapshots,
		"reuse_violations": actor_registry.reuse_violations,
		"rejoin_spawns": actor_registry.rejoin_spawns,
		"inputs_sent": inputs_sent,
		"inputs_queued": inputs_queued,
		"teammates": presence.teammates(actor_registry).size(),
		"prediction": prediction.get_state(Time.get_ticks_msec()),
		"combat": combat.describe(),
		"projectiles": projectiles.describe(),
		"skills": skills.describe(),
		"storm_aim": storm_aim.describe(),
		"storm_events_applied": storm_events_applied,
		"storm_tick_events_applied": storm_tick_events_applied,
		"death_events_applied": death_events_applied,
		"respawn_events_applied": respawn_events_applied,
		"awaiting_respawn": awaiting_respawn,
		"death_cause": str(death_event.get("cause", "")),
		"rejection": rejection_code,
		"character_id": character_id,
		"character_name": str(character.get("name", "")),
		"has_reconnect_token": not reconnect_token.is_empty(),
		"reconnect_grace_ms": reconnect_grace_ms,
	}
