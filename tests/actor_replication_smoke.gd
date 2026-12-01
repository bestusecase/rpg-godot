extends Node

## Headless acceptance test for stable actor replication (#81).
##
## Starts the real dedicated GameServer on loopback with the real town
## simulation, joins two to four real NetworkClient instances, and proves:
## - presence and identity through stable actor IDs,
## - a late join receives the current world without resetting the town,
## - reliable spawn/death/despawn/join/leave update every client,
## - no duplicate or missing actors,
## - no node paths or instance IDs cross the wire.
##
## Run: godot --headless --path . res://tests/actor_replication_smoke.tscn

const TownScript = preload("res://scripts/town.gd")
const ArrowScript = preload("res://scripts/arrow.gd")
const ArrowStormScript = preload("res://scripts/arrow_storm.gd")

const WAIT_STEP := 0.02
const DEFAULT_TIMEOUT := 6.0

var town: LevelSimulation
var server: GameServer
var clients: Array[NetworkClient] = []
var client_events: Dictionary = {}
var failures: Array[String] = []
var max_seen_actor_id := 0


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	await _run()
	print("")
	if failures.is_empty():
		print("ACTOR REPLICATION SMOKE: PASS")
		get_tree().quit(0)
	else:
		for failure in failures:
			printerr("ACTOR REPLICATION SMOKE FAIL: ", failure)
		print("ACTOR REPLICATION SMOKE: FAIL (%d)" % failures.size())
		get_tree().quit(1)


func _run() -> void:
	await _start_world()
	if server == null:
		return

	var first := await _connect_client("actor-one")
	var second := await _connect_client("actor-two")
	if first == null or second == null:
		return
	await _test_presence_and_identity(first, second)

	var arrow := _spawn_test_arrow()
	var storm := _spawn_test_storm()
	await _test_spawn_events([first, second], arrow, storm)

	var third := await _connect_client("actor-late")
	if third == null:
		return
	await _test_late_join(third, arrow, storm)

	var fourth := await _connect_client("actor-four")
	if fourth == null:
		return
	await _test_four_clients([first, second, third, fourth])
	await _test_fifth_rejected()

	await _test_death_and_despawn([first, second, third, fourth], third)
	await _test_leave_and_reuse(third, [first, second, fourth], arrow, storm)
	await _test_wire_and_diagnostics([first, second, fourth])
	await _shutdown()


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


func _start_world() -> void:
	town = TownScript.new()
	town.spawn_local_player = false
	add_child(town)
	await _wait(0.8)
	_check(town.content != null, "town resolves validated content")
	server = GameServer.new()
	server.simulation = town
	# Keep the reconnect grace short so this replication scenario can prove the
	# reserved slot is released and refilled by a fresh actor.
	server.reconnect_grace_ms = 250
	add_child(server)
	var error := server.start({
		"bind": "127.0.0.1",
		"port": 0,
		"handshake_timeout": 2.0,
	})
	_check(error == OK, "real GameServer starts on loopback (%s)" % error_string(error))
	if error != OK:
		return
	await _wait(0.1)
	_check(server.actors.count() == 15, "server registry assigns IDs to all fifteen enemies")
	_check(server.actors.count_kind("enemy") == 15, "registry counts the occupying force")
	_check(server.actors.last_issued_id() >= 15, "enemy IDs are issued monotonically")
	_remember_max_actor_id()


func _connect_client(label: String) -> NetworkClient:
	var client := NetworkClient.new()
	client.client_name = label
	var client_id := client.get_instance_id()
	client_events[client_id] = {
		"spawn": [],
		"death": [],
		"despawn": [],
		"lifecycle": [],
		"world_state": [],
	}
	clients.append(client)
	add_child(client)
	client.joined.connect(_on_joined.bind(client_id))
	client.rejected.connect(_on_rejected.bind(client_id))
	client.disconnected.connect(_on_disconnected.bind(client_id))
	client.actor_spawned.connect(_on_actor_event.bind(client_id, "spawn"))
	client.actor_died.connect(_on_actor_event.bind(client_id, "death"))
	client.actor_despawned.connect(_on_actor_event.bind(client_id, "despawn"))
	client.lifecycle_received.connect(_on_lifecycle.bind(client_id))
	client.world_state_applied.connect(_on_world_state.bind(client_id))

	var error := client.connect_to(
		"ws://127.0.0.1:%d" % server.get_actual_port(),
		{"name": label, "auto_input": true}
	)
	_check(error == OK, "%s connection starts (%s)" % [label, error_string(error)])
	await _wait_until(
		func() -> bool:
			return client.state == NetworkClient.State.JOINED \
				or client.state == NetworkClient.State.CLOSED,
		DEFAULT_TIMEOUT
	)
	_check(client.state == NetworkClient.State.JOINED, "%s joins the real server" % label)
	_check(client.rejection_code.is_empty(), "%s is not rejected" % label)
	if client.state != NetworkClient.State.JOINED:
		return null

	var actor_id := int(client.welcome.get("actor_id", -1))
	_check(actor_id > 0, "%s receives a positive stable actor ID" % label)
	_check(actor_id > max_seen_actor_id, "%s actor ID is never reused" % label)
	max_seen_actor_id = maxi(max_seen_actor_id, actor_id)
	await _wait_until(
		func() -> bool: return not client.latest_world_state.is_empty(),
		DEFAULT_TIMEOUT
	)
	_check(not client.latest_world_state.is_empty(), "%s receives reliable world state" % label)
	_check(
		int(client.latest_world_state.get("seq", -1)) >= 0,
		"%s world state carries the snapshot sequence" % label
	)
	_check(
		client.actor_registry.world_states_applied == 1,
		"%s applies world state exactly once" % label
	)
	return client


func _test_presence_and_identity(first: NetworkClient, second: NetworkClient) -> void:
	await _wait_until(
		func() -> bool:
			return _has_actor_count(first, 17) and _has_actor_count(second, 17),
		DEFAULT_TIMEOUT
	)
	_check(first.actor_registry.count() == 17, "first client sees 15 enemies and 2 players")
	_check(second.actor_registry.count() == 17, "second client sees 15 enemies and 2 players")
	_check(first.get_actor_ids() == second.get_actor_ids(), "both clients see the same actor IDs")
	_check(
		first.actor_registry.count_kind("enemy") == 15
			and second.actor_registry.count_kind("enemy") == 15,
		"both clients see every enemy actor"
	)
	var first_actor := int(first.welcome.get("actor_id", -1))
	var second_actor := int(second.welcome.get("actor_id", -1))
	_check(
		_has_actor(first, first_actor) and _has_actor(first, second_actor),
		"first client sees both players by actor ID"
	)
	_check(
		_has_actor(second, first_actor) and _has_actor(second, second_actor),
		"second client sees both players by actor ID"
	)
	_check(
		first.get_actor(first_actor).content_id == "player_default",
		"player actors carry the stable player tunables ID"
	)
	_check(server.get_player_count() == 2, "server counts two active characters")
	_check(_dead_actor_ids(first).is_empty(), "no player is marked dead during presence check")


func _spawn_test_arrow() -> Node:
	var arrow = ArrowScript.new()
	arrow.content_id = &"bow"
	arrow.direction = Vector3(0.0, 0.0, -1.0)
	town.add_child(arrow)
	arrow.global_position = Vector3(4.0, 1.0, 4.0)
	arrow.set_physics_process(false)
	return arrow


func _spawn_test_storm() -> Node:
	var skill: SkillDef = town.content.get_skill("arrow_storm")
	var storm = ArrowStormScript.new()
	storm.configure(skill)
	town.add_child(storm)
	storm.global_position = Vector3(6.0, 0.0, 6.0)
	storm.set_physics_process(false)
	return storm


func _test_spawn_events(
	watchers: Array, arrow: Node, storm: Node
) -> void:
	await _wait_until(
		func() -> bool:
			return _has_kind(arrow) and _has_kind(storm) \
				and _all_have_kind(watchers, "arrow") \
				and _all_have_kind(watchers, "storm"),
		DEFAULT_TIMEOUT
	)
	var arrow_binding := server.actors.get_by_node(arrow)
	var storm_binding := server.actors.get_by_node(storm)
	_check(arrow_binding != null, "server assigns an actor ID to the spawned arrow")
	_check(storm_binding != null, "server assigns an actor ID to the spawned storm")
	if arrow_binding == null or storm_binding == null:
		return
	_check(
		arrow_binding.actor_id != storm_binding.actor_id,
		"projectile and storm receive distinct actor IDs"
	)
	_remember_max_actor_id()
	_check(
		_all_have_actor(watchers, arrow_binding.actor_id)
			and _all_have_actor(watchers, storm_binding.actor_id),
		"every client receives the arrow and storm spawn events"
	)
	_check(
		_all_have_event(watchers, "spawn", arrow_binding.actor_id),
		"arrow spawn uses the reliable actor event"
	)
	_check(
		_all_have_event(watchers, "spawn", storm_binding.actor_id),
		"storm spawn uses the reliable actor event"
	)
	var first: NetworkClient = watchers[0]
	_check(
		first.get_actor(arrow_binding.actor_id).content_id == "bow",
		"arrow actor carries the weapon content ID"
	)
	_check(
		first.get_actor(storm_binding.actor_id).content_id == "arrow_storm",
		"storm actor carries the skill content ID"
	)


func _test_late_join(late: NetworkClient, arrow: Node, storm: Node) -> void:
	var town_before := town
	var tick_before := town.simulation_ticks
	var enemies_before := town.enemies_alive
	var arrow_binding := server.actors.get_by_node(arrow)
	var storm_binding := server.actors.get_by_node(storm)
	var world: Dictionary = late.latest_world_state
	var world_actors: Array = world.get("actors", [])
	_check(
		world_actors.size() >= 18,
		"late join world state carries every current actor (%d)" % world_actors.size()
	)
	_check(
		_contains_actor_id(world_actors, arrow_binding.actor_id)
			and _contains_actor_id(world_actors, storm_binding.actor_id),
		"late join world state includes the live arrow and storm"
	)
	_check(
		_has_actor(late, arrow_binding.actor_id)
			and _has_actor(late, storm_binding.actor_id),
		"late join builds the actor set from world state"
	)
	_check(late.latest_world_state_seq >= 0, "late join world state seeds the snapshot tracker")
	await _wait_until(
		func() -> bool: return late.snapshots_applied >= 2,
		DEFAULT_TIMEOUT
	)
	_check(late.snapshots_applied >= 2, "regular snapshots follow the world state")
	_check(
		late.latest_snapshot_seq > late.latest_world_state_seq,
		"snapshots advance past the world-state sequence"
	)
	_check(town == town_before, "late join keeps the same town instance")
	_check(town.simulation_ticks >= tick_before, "late join does not reset the town tick")
	_check(town.enemies_alive == enemies_before, "late join does not respawn the occupying force")
	_check(
		late.actor_registry.missing_removals == 0,
		"late join converges without missing-actor removals"
	)


func _test_four_clients(active: Array) -> void:
	await _wait_until(
		func() -> bool:
			for client in active:
				if not _has_actor_count(client, 21):
					return false
			return true,
		DEFAULT_TIMEOUT
	)
	var expected: Array[int] = active[0].get_actor_ids()
	_check(expected.size() == 21, "four clients see 21 current actors")
	for index in range(1, active.size()):
		_check(
			active[index].get_actor_ids() == expected,
			"client %d sees the same actor set" % (index + 1)
		)
	_check(server.get_player_count() == 4, "server reaches four active characters")
	for client in active:
		_check(
			client.actor_registry.player_actor_ids().size() == 4,
			"each client sees all four player actors"
		)
		_check(_ids_are_unique(client.get_actor_ids()), "client actor IDs are unique")


func _test_fifth_rejected() -> void:
	var fifth := NetworkClient.new()
	fifth.client_name = "actor-five"
	add_child(fifth)
	var error := fifth.connect_to(
		"ws://127.0.0.1:%d" % server.get_actual_port(),
		{"name": fifth.client_name, "auto_input": false}
	)
	_check(error == OK, "fifth connection starts")
	await _wait_until(
		func() -> bool:
			return not fifth.rejection_code.is_empty() \
				or fifth.state == NetworkClient.State.CLOSED,
		DEFAULT_TIMEOUT
	)
	_check(fifth.rejection_code == "server_full", "fifth client is rejected as server_full")
	_check(fifth.welcome.is_empty(), "fifth client never receives a welcome")
	_check(server.get_player_count() == 4, "fifth rejection keeps the four active characters")
	fifth.queue_free()
	await _wait(0.1)


func _test_death_and_despawn(active: Array, player_client: NetworkClient) -> void:
	var enemy: EnemyCharacter = town.enemies[0]
	var binding := server.actors.get_by_node(enemy)
	_check(binding != null, "target enemy is in the actor registry")
	if binding == null:
		return
	var enemy_id := binding.actor_id
	enemy.apply_hit(enemy.max_health + 1.0, 0.0, Vector3.ZERO, "finisher")
	await _wait_until(
		func() -> bool: return _all_have_event(active, "death", enemy_id),
		DEFAULT_TIMEOUT
	)
	_check(_all_have_event(active, "death", enemy_id), "enemy death event reaches every client")
	_check(_all_dead(active, enemy_id), "every client marks the dead enemy actor")
	_check(
		_all_event_kind(active, "death", enemy_id, NetProtocol.ACTOR_KIND_ENEMY),
		"enemy death events report the enemy kind"
	)
	await _wait_until(
		func() -> bool: return _all_have_event(active, "despawn", enemy_id),
		DEFAULT_TIMEOUT
	)
	_check(_all_have_event(active, "despawn", enemy_id), "despawn follows the enemy death")
	_check(not _all_have_actor(active, enemy_id), "every client removes the despawned enemy")
	await _wait_until(
		func() -> bool: return _all_have_actor_count(active, 20),
		DEFAULT_TIMEOUT
	)
	_check(_all_have_actor_count(active, 20), "clients converge after the enemy despawn")
	_check(town.enemies_alive == 14, "dead enemy leaves the authoritative roster")

	# A temporary player death removes the dying actor from every client and
	# sends the death/menu event only to the dying connection. Other clients see
	# a despawn, not a death, and keep simulating.
	var player_slot := int(player_client.welcome.get("slot", -1))
	var player: PlayerCharacter = town.player_slots.get(player_slot)
	var player_actor := int(player_client.welcome.get("actor_id", -1))
	_check(player != null and player_actor > 0, "the dying player has a registered actor")
	if player == null or player_actor <= 0:
		return
	player.take_damage(player.max_health + 1.0, Vector3.ZERO)
	await _wait_until(
		func() -> bool:
			return player_client.death_events_applied == 1 \
				and _all_have_event(active, "despawn", player_actor),
		DEFAULT_TIMEOUT
	)
	_check(
		player_client.death_events_applied == 1,
		"the dying player receives exactly one death menu event"
	)
	_check(
		String(player_client.death_event.get("cause", "")) == "combat",
		"the death menu reports the combat cause"
	)
	var other_deaths := 0
	for client in active:
		if client != player_client:
			other_deaths += client.death_events_applied
	_check(other_deaths == 0, "no other client receives the death menu event")
	_check(
		_all_have_event(active, "despawn", player_actor),
		"every client removes the dead player's actor"
	)
	_check(
		not _all_have_actor(active, player_actor),
		"the dead player is no longer replicated"
	)
	_check(
		not _all_have_event(active, "death", player_actor),
		"a temporary player death does not broadcast an actor death event"
	)
	_check(
		_all_have_actor_count(active, 19),
		"clients converge after the player death despawn"
	)


func _test_leave_and_reuse(
	leaving: NetworkClient, remaining: Array, arrow: Node, storm: Node
) -> void:
	var leaving_actor := int(leaving.welcome.get("actor_id", -1))
	var leaving_id := leaving.get_instance_id()
	var arrow_binding := server.actors.get_by_node(arrow)
	var storm_binding := server.actors.get_by_node(storm)
	var arrow_actor := arrow_binding.actor_id if arrow_binding != null else -1
	var storm_actor := storm_binding.actor_id if storm_binding != null else -1
	arrow.queue_free()
	storm.queue_free()
	await _wait_until(
		func() -> bool:
			if arrow_actor >= 0 and server.actors.has_actor(arrow_actor):
				return false
			if storm_actor >= 0 and server.actors.has_actor(storm_actor):
				return false
			return true,
		DEFAULT_TIMEOUT
	)
	_check(
		arrow_binding != null and not server.actors.has_actor(arrow_actor),
		"freeing the arrow despawns its actor"
	)
	_check(
		storm_binding != null and not server.actors.has_actor(storm_actor),
		"freeing the storm despawns its actor"
	)
	await _wait_until(
		func() -> bool: return _all_have_actor_count(remaining, 17),
		DEFAULT_TIMEOUT
	)
	_check(
		_all_have_actor_count(remaining, 17),
		"clients converge after enemy, player, arrow, and storm despawns"
	)
	_check(
		_all_have_event(remaining, "despawn", arrow_actor),
		"every client receives the arrow despawn event"
	)
	_check(
		_all_have_event(remaining, "despawn", storm_actor),
		"every client receives the storm despawn event"
	)
	_check(
		not _all_have_actor(remaining, arrow_actor)
			and not _all_have_actor(remaining, storm_actor),
		"every client removes the despawned projectile and storm"
	)

	var before_leave_max := max_seen_actor_id
	leaving.close()
	await _wait_until(
		func() -> bool:
			return leaving.state == NetworkClient.State.CLOSED \
				and server.get_player_count() == 3,
		DEFAULT_TIMEOUT
	)
	_check(server.get_player_count() == 3, "leaving client ends its character session")
	# The slot and stable actor are reserved for the disconnect grace window.
	# A fresh client cannot take the slot until that window expires.
	await _wait_until(
		func() -> bool: return server.get_reconnect_reservation_count() == 0,
		DEFAULT_TIMEOUT
	)
	_check(
		server.get_reconnect_reservation_count() == 0,
		"the reserved character slot is released after the grace window"
	)
	_check(
		town.player_slots.size() == 3,
		"the disconnected body is gone immediately, before the grace expires"
	)
	await _wait_until(
		func() -> bool:
			if not _all_have_event(remaining, "despawn", leaving_actor):
				return false
			return _all_have_actor_count(remaining, 17),
		DEFAULT_TIMEOUT
	)
	_check(
		not _all_have_event(remaining, "death", leaving_actor),
		"a temporary player death never broadcasts a player death event"
	)
	_check(
		_all_have_event(remaining, "despawn", leaving_actor),
		"every remaining client receives the player despawn"
	)
	_check(
		not _all_have_actor(remaining, leaving_actor),
		"every remaining client removes the left player actor"
	)
	_check(
		_all_have_lifecycle(remaining, "player_left"),
		"the existing player_left lifecycle event still reaches every client"
	)
	_check(
		client_events[leaving_id]["lifecycle"].is_empty()
			or String(client_events[leaving_id]["lifecycle"][-1].get("event", "")) == "player_joined",
		"the leaving client does not receive its own leave"
	)

	var replacement := await _connect_client("actor-rejoin")
	if replacement == null:
		return
	_check(
		int(replacement.welcome.get("actor_id", -1)) > before_leave_max,
		"a rejoin receives a fresh actor ID, never a reused one"
	)
	await _wait_until(
		func() -> bool: return _has_actor_count(replacement, 18),
		DEFAULT_TIMEOUT
	)
	_check(
		replacement.actor_registry.player_actor_ids().size() == 4,
		"replacement client sees the three survivors and itself"
	)
	_check(
		replacement.actor_registry.count_kind("enemy") == 14,
		"replacement client sees the remaining fourteen enemies"
	)
	_check(server.get_player_count() == 4, "server refills the freed character slot")


func _test_wire_and_diagnostics(active: Array) -> void:
	var expected: Array[int] = active[0].get_actor_ids()
	for client in active:
		_check(
			client.get_actor_ids() == expected,
			"all clients agree on the final actor set"
		)
		_check(_ids_are_unique(client.get_actor_ids()), "final actor IDs are unique")
	for client in active:
		_check(
			client.actor_registry.duplicate_records == 0,
			"client reports no duplicate actor records"
		)
		_check(
			client.actor_registry.duplicate_spawn_events == 0,
			"client reports no duplicate spawn events"
		)
		_check(
			client.actor_registry.unknown_actor_events == 0,
			"client reports no lifecycle events for unknown actors"
		)
		_check(
			client.actor_registry.missing_removals == 0,
			"client reports no missing-actor snapshot removals"
		)
		_check(
			client.actor_registry.reuse_violations == 0,
			"no despawned actor ID reappears on the wire"
		)
		_check(
			client.actor_registry.stale_snapshots == 0,
			"no stale snapshot reaches the client registry"
		)
		_check(
			_wire_clean(client.latest_snapshot),
			"snapshot wire payload has no node paths or instance IDs"
		)
		_check(
			NetProtocol.encode(client.latest_snapshot).to_utf8_buffer().size()
				< NetProtocol.MAX_MESSAGE_BYTES,
			"snapshot stays below the 16 KiB wire cap"
		)
		_check(
			_wire_clean(client.latest_world_state),
			"world-state wire payload has no node paths or instance IDs"
		)
		var events: Dictionary = client_events[client.get_instance_id()]
		for event_name in ["spawn", "death", "despawn"]:
			for message in events[event_name]:
				_check(
					_wire_clean(message),
					"%s event has no node paths or instance IDs" % event_name
				)
	_check(server.actors.count() == 18, "server registry matches the converged world")
	_check(
		server.actors.count_kind("player") == 4,
		"server registry owns four player actors"
	)
	_check(
		server.actors.count_kind("enemy") == 14,
		"server registry owns the remaining fourteen enemies"
	)
	_check(
		server.actors.count_kind("arrow") == 0 and server.actors.count_kind("storm") == 0,
		"server registry drops despawned projectiles and storms"
	)


func _has_actor(client: NetworkClient, actor_id: int) -> bool:
	return client.actor_registry.has_actor(actor_id)


func _has_actor_count(client: NetworkClient, count: int) -> bool:
	return client.actor_registry.count() == count


func _has_kind(node: Node) -> bool:
	return server.actors.has_node(node)


func _all_have_kind(clients: Array, kind: String) -> bool:
	for client in clients:
		if client.actor_registry.count_kind(kind) < 1:
			return false
	return true


func _all_have_actor(clients: Array, actor_id: int) -> bool:
	for client in clients:
		if not _has_actor(client, actor_id):
			return false
	return true


func _all_have_actor_count(clients: Array, count: int) -> bool:
	for client in clients:
		if client.actor_registry.count() != count:
			return false
	return true


func _all_have_event(clients: Array, event_name: String, actor_id: int) -> bool:
	for client in clients:
		if not _has_event(client, event_name, actor_id):
			return false
	return true


func _all_event_kind(
	clients: Array, event_name: String, actor_id: int, kind: String
) -> bool:
	for client in clients:
		var events: Dictionary = client_events.get(client.get_instance_id(), {})
		var found := false
		for message in events.get(event_name, []):
			var actor: Dictionary = message.get("actor", {})
			if int(actor.get("actor_id", -1)) == actor_id:
				found = String(actor.get("kind", "")) == kind
				break
		if not found:
			return false
	return true


func _has_event(client: NetworkClient, event_name: String, actor_id: int) -> bool:
	var events: Dictionary = client_events.get(client.get_instance_id(), {})
	for message in events.get(event_name, []):
		if int(message.get("actor", {}).get("actor_id", -1)) == actor_id:
			return true
	return false


func _all_have_lifecycle(clients: Array, event_name: String) -> bool:
	for client in clients:
		var found := false
		var events: Dictionary = client_events.get(client.get_instance_id(), {})
		for message in events.get("lifecycle", []):
			if String(message.get("event", "")) == event_name:
				found = true
				break
		if not found:
			return false
	return true


func _all_dead(clients: Array, actor_id: int) -> bool:
	for client in clients:
		var actor: ClientActorRegistry.Actor = client.actor_registry.get_actor(actor_id)
		if actor == null or actor.alive:
			return false
	return true


func _dead_actor_ids(client: NetworkClient) -> Array[int]:
	var dead: Array[int] = []
	for actor_id in client.actor_registry.ids():
		if not client.actor_registry.get_actor(actor_id).alive:
			dead.append(actor_id)
	return dead


func _ids_are_unique(ids: Array[int]) -> bool:
	var seen := {}
	for actor_id in ids:
		if seen.has(actor_id):
			return false
		seen[actor_id] = true
	return true


func _contains_actor_id(records: Array, actor_id: int) -> bool:
	for record in records:
		if typeof(record) == TYPE_DICTIONARY and int(record.get("actor_id", -1)) == actor_id:
			return true
	return false


func _wire_clean(message: Dictionary) -> bool:
	var encoded := NetProtocol.encode(message)
	if "res://" in encoded or "NodePath" in encoded or "instance_id" in encoded:
		return false
	for key in ["\"name\":", "\"node\":", "\"path\":"]:
		if key in encoded:
			return false
	if message.has("actor") and typeof(message["actor"]) == TYPE_DICTIONARY:
		if not _actor_record_keys_ok(message["actor"]):
			return false
	if message.has("actors") and typeof(message["actors"]) == TYPE_ARRAY:
		for record in message["actors"]:
			if typeof(record) != TYPE_DICTIONARY or not _actor_record_keys_ok(record):
				return false
	if message.has("players") and typeof(message["players"]) == TYPE_ARRAY:
		for record in message["players"]:
			if typeof(record) != TYPE_DICTIONARY:
				return false
			for key in record:
				if key not in ["slot", "actor_id", "pos", "health", "alive"]:
					return false
	return true


func _actor_record_keys_ok(record: Dictionary) -> bool:
	for key in record:
		if key not in NetProtocol.ACTOR_RECORD_KEYS:
			return false
	for key in [
		"actor_id", "kind", "content_id", "pos", "vel", "target", "alive", "state"
	]:
		if not record.has(key):
			return false
	return true


func _remember_max_actor_id() -> void:
	max_seen_actor_id = maxi(max_seen_actor_id, server.actors.last_issued_id())


func _on_joined(message: Dictionary, client_id: int) -> void:
	client_events[client_id]["world_state"] = []


func _on_rejected(_code: String, _message: String, _client_id: int) -> void:
	pass


func _on_disconnected(_code: int, _reason: String, _client_id: int) -> void:
	pass


func _on_actor_event(message: Dictionary, client_id: int, event_name: String) -> void:
	client_events[client_id][event_name].append(message)


func _on_lifecycle(message: Dictionary, client_id: int) -> void:
	client_events[client_id]["lifecycle"].append(message)


func _on_world_state(message: Dictionary, client_id: int) -> void:
	client_events[client_id]["world_state"].append(message)


func _wait_until(predicate: Callable, seconds: float) -> void:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if bool(predicate.call()):
			return
		await get_tree().create_timer(WAIT_STEP).timeout


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds, true, false, true).timeout


func _check(condition: bool, label: String) -> void:
	if condition:
		print("ok - ", label)
	else:
		failures.append(label)
		printerr("FAIL - ", label)
