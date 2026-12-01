# Dedicated server and WSS harness

Issue #80 adds the network transport foundation for persistent online co-op:
a real headless server, a real client mode, version negotiation, connection
limits, and a process-level test harness. Gameplay replication, prediction, and
persistence arrive in follow-up tickets (#81, #82, and the account phase).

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

The client mode currently owns the transport, handshake, 30 Hz input, and
snapshot tracking. It does not yet spawn a predicted local character or render
remote actors; that is the #81/#82 work.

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
    "slot":0,"connection":7,
    "rates":{"simulation":60,"input":30,"snapshot":20}}
   ```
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

- **`reliable`** — handshake, welcome, rejection, and lifecycle events
  (`player_joined`, `player_left`). The receiver processes every message in
  order and never drops one.
- **`state`** — 20 Hz snapshots of players, the authoritative simulation tick,
  enemy count, and run outcome. Every snapshot carries a monotonically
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

The server starts with zero players, creates a player slot and body on an
accepted handshake, and removes that body when the connection closes or is
rejected. It never stops when the last player leaves: `GameServer` keeps ticking
the town with zero players until the process is terminated. The process harness
proves this by reconnecting after every client disconnects.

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
- four simultaneous characters,
- fifth connection receiving `server_full`,
- sustained 30 Hz input for five seconds,
- server survival after all clients disconnect and a successful rejoin,
- the real `--client --connect=wss://...` mode joining the server.

Every scenario prints named `PASS`/`FAIL` lines. The script prints
`WSS HARNESS: PASS` or `WSS HARNESS: FAIL (n)` and exits nonzero on failure.
Logs are kept in `build/wss-harness/` for CI uploads.

The protocol and channel policy also have a fast unit smoke:

```sh
godot --headless --path . res://tests/net_smoke.tscn
```

## Out of scope

- Character state replication, interpolation, and prediction (#81/#82).
- Authentication and session tokens (the launcher handoff stub remains).
- Persistence, reconnect grace, and the dead archive.
- Public Caddy configuration, VPS deployment, systemd, and monitoring.
