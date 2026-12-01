# Dedicated server and WSS harness

Issue #80 adds the network transport foundation for persistent online co-op:
a real headless server, a real client mode, version negotiation, connection
limits, and a process-level test harness. Issue #81 adds the stable actor
registry, reliable lifecycle events, full world state on join, and
interpolated snapshots. Client prediction, movement authority, HUD presence UI,
authentication, persistence, and reconnect grace remain follow-up work
(#82/#95 and later).

## Modes

`scenes/bootstrap.tscn` is the new main scene. It selects one of three modes:

| Mode | Selected by | Scene |
| --- | --- | --- |
| Local play | no flags | `scenes/town.tscn` |
| Dedicated server | `dedicated_server` export feature, `--server`, or `--host` | `scenes/net/dedicated_server.tscn` |
| Online client | `--client`, `--connect=wss://...`, or `--server-url=wss://...` | `scenes/net/network_client.tscn` |

The `Linux Dedicated Server` export preset carries `dedicated_server`, so the
exported binary starts the server with no extra flags beyond its network and TLS
configuration. The server scene contains only the authoritative `town.gd`
simulation (`spawn_local_player = false`) and `GameServer`; it has no HUD,
camera, input rig, hitstop, or `LocalPresentation`.

```sh
# Source checkout, local TLS test certificate (see below).
godot --headless --path . -- \
  --server --bind=127.0.0.1 --port=9443 \
  --tls-cert=/tmp/rpg-wss/test-cert.pem \
  --tls-key=/tmp/rpg-wss/test-key.pem

# Plain WebSocket for a loopback backend behind Caddy (no cert flags).
godot --headless --path . -- --server --bind=127.0.0.1 --port=9443

# Online client shell.
godot --headless --path . -- \
  --client --connect=wss://game.example.com --tls-unsafe
```

The client mode currently owns the transport, handshake, 30 Hz input,
snapshot/world-state tracking, and the actor registry. It exposes actor IDs,
counts, and interpolation targets to a future presentation layer. It does not
yet spawn a predicted local character, apply movement authority, or render
remote actors; that is the #82/#95 work.

### Server arguments

| Argument | Default | Meaning |
| --- | --- | --- |
| `--bind=ADDR` | `127.0.0.1` | Listen address. Keep loopback for a reverse proxy. |
| `--port=N` | `9443` | Listen port; `0` chooses an ephemeral port and prints it. |
| `--tls-cert=PATH` | none | PEM certificate. Requires `--tls-key`. |
| `--tls-key=PATH` | none | PEM private key. Requires `--tls-cert`. |
| `--handshake-timeout=SECONDS` | `5.0` | Deadline for TLS, WebSocket upgrade, and hello together. |

With no certificate pair the server speaks plain `ws://`; that is the intended
loopback-backend layout when Caddy terminates public TLS. With a pair it speaks
`wss://` directly. There is no "skip verification" server setting.

## Handshake

1. Client connects with a WebSocket upgrade (TLS when the URL is `wss://`).
2. Client sends one `hello` immediately:
   ```json
   {"t":"hello","protocol":1,"build":"0.1.0","name":"player"}
   ```
3. Server validates the protocol and build **before** allocating a character
   slot or applying any gameplay state.
4. A compatible client receives:
   ```json
   {"t":"welcome","ch":"reliable","protocol":1,"build":"0.1.0",
    "slot":0,"connection":7,"actor_id":14,
    "rates":{"simulation":60,"input":30,"snapshot":20}}
   ```
   `slot` and `connection` remain routing/UI metadata. `actor_id` is the
   stable replicated identity; it is never reused for the server lifetime.
5. An incompatible client receives a `reject` with `code` one of
   `incompatible_protocol`, `incompatible_build`, `bad_hello`,
   `handshake_required`, or `handshake_timeout`, then the server closes.
6. A compatible client arriving when four characters are active receives a
   `reject` with `code: "server_full"` and `max_players: 4`. There is no queue
   and no spectator slot.

The client is closed if the full TLS/WebSocket/hello handshake exceeds the
server deadline. The harness sets a one-second deadline for the timeout probe;
the product default is five seconds.

## Channels

WebSocket runs on TCP, so every frame is ordered and reliable at the transport
layer. Channels are an application contract:

- **`reliable`** — handshake, welcome, rejection, full `world_state` on join,
  join/leave `lifecycle` events (`player_joined`, `player_left`), and
  `actor_event` spawn/death/despawn events. The receiver processes every
  message in order and never drops one.
- **`state`** — 20 Hz snapshots of all actors, the authoritative simulation
  tick, enemy count, and run outcome. Every snapshot carries a monotonically
  increasing `seq`.

The frequent-state channel behaves like an unreliable latest-state channel even
though the transport is ordered:

- The client applies a snapshot only when `seq` is newer than the last applied
  snapshot; duplicates and out-of-order state are dropped.
- The server skips snapshot generation while a peer has more than 32 KiB queued
  for outbound delivery. The next snapshot supersedes it.
- A client therefore converges on the newest world state without replaying old
  snapshots.

If Godot later provides unreliable datagrams (for example WebTransport), the
`state` channel can move there without changing message types or sequence
semantics.

## Actor identity

`GameServer` owns an `ActorRegistry` for its whole lifetime. Every replicated
player, enemy, arrow projectile, and arrow storm receives a positive integer
`actor_id`. IDs are assigned monotonically and are never reused, including
after despawn, world reset, disconnect, or a later rejoin. The only identity on
the wire is `actor_id`; node paths, node names, and instance IDs stay
server-local. `slot` and `connection` remain routing/UI metadata for players.

An actor record carries:

```json
{"actor_id":14,"kind":"player","content_id":"player_default",
 "pos":[44.0,0.05,14.0],"vel":[0.0,0.0,0.0],
 "target":[44.0,0.05,15.0],"alive":true,"state":"normal",
 "health":100.0,"max_health":100.0,
 "player_slot":0,"weapon_id":"greatsword"}
```

| Field | Meaning |
| --- | --- |
| `actor_id` | Stable registry identity. Never a node path or instance ID. |
| `kind` | `player`, `enemy`, `arrow`, or `storm`. |
| `content_id` | Stable validated content ID: player/enemy tunables (`player_default`, `grunt`, `brute`, `dagger`, `archer`, `summoner`), or the firing weapon/skill/attack ID for projectiles and storms (`archer_arrow` for enemy arrows, `summoner_orb` for summoner orbs). |
| `pos`, `vel` | Authoritative position and velocity, rounded to 0.01. |
| `target` | Server interpolation target: `pos + vel * 0.1 s`. |
| `alive`, `state` | Lowercase runtime state (`normal`, `dodge`, `skill`, `dead`, `idle`, `chase`, `windup`, `active`, `recover`, `stun`, `carried`, `return`, `flying`). |
| `health`, `max_health` | Present for players and enemies. |
| `player_slot`, `weapon_id` | Optional player metadata; never used as identity. |

## World state and late join

Immediately after `welcome`, and before any `snapshot`, the server sends one
reliable full-world message to the joining client:

```json
{"t":"world_state","ch":"reliable","seq":42,"tick":3000,
 "players":[{"slot":2,"actor_id":18,"pos":[...],"health":100.0,"alive":true}],
 "actors":[...],"enemies_alive":15,"ended":false}
```

`seq` is the current snapshot sequence. The client replaces its actor set from
`actors` (it never merges with an older world) and seeds its snapshot tracker
with `seq`, so the next regular snapshot must be newer. The town simulation
keeps ticking; a late join never resets, reloads, or respawns the town. Enemies,
existing players, live arrows, and live storms are all present in this first
message.

## Reliable actor events

Spawn, death, and despawn are reliable `actor_event` messages:

```json
{"t":"actor_event","ch":"reliable","event":"spawn","actor":{...}}
{"t":"actor_event","ch":"reliable","event":"death","actor":{...}}
{"t":"actor_event","ch":"reliable","event":"despawn","actor":{...}}
```

- `spawn` is sent once after an actor enters the registry. The joining player
  learns its own actor from `world_state`; existing clients receive the spawn
  event.
- `death` is sent once when a player or enemy transitions from alive to dead.
  The server listens to the simulation's `player_died`/`enemy_died` signals,
  so the event is emitted at death time rather than waiting for a later
  registry poll. The actor remains in snapshots (with `alive:false`) until
  despawn so late state cannot resurrect it.
- `despawn` is sent when an actor leaves the world: an arrow hits or expires, a
  storm ends, an enemy corpse is freed, or a player disconnects.

The existing `lifecycle` `player_joined`/`player_left` messages remain for
compatibility and now also carry the player's `actor_id`. Join/leave remain the
session-level events; `actor_event` is the replicated-actor-level event.

## Snapshots

Every 20 Hz snapshot keeps the legacy `players`, `enemies_alive`, `ended`,
`seq`, and `tick` fields and adds an `actors` array with one record per live
replicated actor. `players` entries also carry `actor_id` alongside `slot`,
`pos`, `health`, and `alive`.

Snapshots are the frequent-state channel. Reliable actor events are always sent
before the snapshot that reflects them. A client applies a snapshot only when
`seq` is newer, updates each actor by `actor_id`, and removes any known actor
missing from a valid snapshot so it converges without replaying old state.

## Client registry and interpolation

`NetworkClient.actor_registry` is a `ClientActorRegistry` keyed by `actor_id`.
It exposes `ids()`, `count()`, `count_kind()`, `player_actor_ids()`,
`get_actor()`, `get_interpolation()`, and `sample_position()`. It counts
protocol-age anomalies instead of trusting malformed data:

| Counter | Meaning |
| --- | --- |
| `duplicate_records` | The same `actor_id` appeared twice in one snapshot/world state. |
| `duplicate_spawn_events` | A spawn event named an already-known actor. |
| `unknown_actor_events` | A death/despawn named an actor the client does not know. |
| `missing_removals` | A snapshot removed an actor without a despawn event. |
| `stale_snapshots` | A snapshot at or below the last applied sequence was ignored. |
| `reuse_violations` | An ID at or below the monotonic high-water mark appeared outside the active set. Never-reuse detection never forgets old IDs. |
| `invalid_records` | A malformed actor record or event was ignored. |

`ClientActorRegistry.apply_snapshot()` also enforces the sequence guard itself,
so direct callers cannot apply duplicate or stale state even if they bypass
`NetworkClient`.

Each actor keeps `previous_position` and `position` (the last two authoritative
samples), the server `target`, and the current interpolation segment. The
server's `target` is the position the actor should reach one delay horizon
after the sample (`pos + vel * 0.1 s`). `sample_position()` advances from the
current sampled point toward that target over the configured delay, and the
segment only restarts once the delay horizon has elapsed. This means the target
is actually consumed: alpha reaches 1.0 at the horizon instead of resetting at
every 20 Hz snapshot. The delay defaults to 100 ms
(`NetProtocol.INTERPOLATION_DELAY_MS`) and is configurable per connection with
the `interpolation_delay_ms` option. `get_interpolation()` returns
`previous`, `current`, `target`, segment `from`/`to`, sampled `position`, and
`alpha`. This ticket only exposes those targets; rendering remote actors and
predicting the local body are #82/#95.

## Limits

| Limit | Value | Enforcement |
| --- | --- | --- |
| Active characters | 4 | Session counted before spawn; fifth gets `server_full`. |
| Message size | 16 KiB | WebSocket inbound buffer closes with code 1009; the parser also checks. |
| Handshake deadline | 5 s default | Pending connection is rejected and closed. |
| Input rate | 30 Hz | Token bucket (45-message burst, 30/s refill); excess gets `input_rate`. |
| Snapshot rate | 20 Hz | Server accumulator; clients ignore stale sequences. |
| Simulation | 60 Hz | The existing `LevelSimulation` physics tick. |

Input messages currently carry only a sequence number and a placeholder
intent payload. The server validates the rate and monotonic sequence; movement
authority and gameplay application are #82.

## Lifecycle

The server starts with zero players, creates a player slot, body, and stable
`actor_id` on an accepted handshake, and removes that body when the connection
closes or is rejected. Removal is a reliable `actor_event` despawn plus the
legacy `player_left` lifecycle event. It never stops when the last player
leaves: `GameServer` keeps ticking the town with zero players until the process
is terminated. The process harness proves this by reconnecting after every
client disconnects. A disconnected player's `actor_id` is retired forever.

There is no reconnect grace or persistence yet; those require the account and
character work later in #73. A disconnect frees its slot immediately.

## Local TLS certificate

The harness generates a throwaway self-signed certificate with Godot's own
crypto API:

```sh
mkdir -p /tmp/rpg-wss
godot --headless --path . -s res://scripts/net/generate_test_tls.gd \
  -- --out-dir=/tmp/rpg-wss
```

The certificate and key are written to the given directory. They are test
fixtures only and are never committed. The harness client uses
`TLSOptions.client_unsafe()` **only** for this path. Production `wss://`
connections use the platform trust store; public Caddy and VPS certificate
management remain operational work outside this ticket.

## Process harness

```sh
GODOT_BIN=/path/to/godot ./scripts/net/wss_harness.sh
```

The harness starts the real Godot server process with a temporary certificate,
then runs real client processes for each scenario:

- incompatible protocol rejection before character entry,
- WSS join and version handshake,
- handshake timeout,
- maximum message size,
- input-rate rejection,
- reliable world state and actor records on join,
- a late join receiving the already-connected player alongside the enemies,
- four simultaneous characters,
- fifth connection receiving `server_full`,
- sustained 30 Hz input for five seconds,
- server survival after all clients disconnect and a successful rejoin,
- the real `--client --connect=wss://...` mode joining the server.

Every scenario prints named `PASS`/`FAIL` lines. The script prints
`WSS HARNESS: PASS` or `WSS HARNESS: FAIL (n)` and exits nonzero on failure.
Logs are kept in `build/wss-harness/` for CI uploads.

The protocol, registry, and channel policy also have a fast unit smoke:

```sh
godot --headless --path . res://tests/net_smoke.tscn
```

The in-process acceptance test starts the real server and two to four real
clients, proves a late join builds the same actor set without resetting the
town, and checks reliable spawn/death/despawn and leave behavior:

```sh
godot --headless --path . res://tests/actor_replication_smoke.tscn
```

## Out of scope

- Client prediction, movement authority, and remote actor rendering (#82).
- HUD presence UI and party/social features (#95 and later).
- Authentication and session tokens (the launcher handoff stub remains).
- Persistence, reconnect grace, and the dead archive.
- Public Caddy configuration, VPS deployment, systemd, and monitoring.
