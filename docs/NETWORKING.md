# Dedicated server and WSS harness

Issue #80 adds the network transport foundation for persistent online co-op:
a real headless server, a real client mode, version negotiation, connection
limits, and a process-level test harness. Issue #81 adds the stable actor
registry, reliable lifecycle events, full world state on join, and
interpolated snapshots. Issue #82 adds sequenced movement/look/button
commands, server movement authority, client prediction with smooth
reconciliation, and HUD presence for the local character and teammates.
Issue #83 makes melee swings, damage, and death server-authoritative. Issue #84
extends the same authority to basic bow arrows: the server owns the projectile
actor, travel, cover, first hit, damage, and per-weapon cooldowns, while clients
render smooth tracers and reconcile presentation-only hit feedback. Issue #86
extends that contract to every bow skill and to Arrow Storm: shared cooldowns and
charges, status effects, server-owned storm ticks/lifetime/cleanup, local aiming
with server validation, and client-side cosmetic storm arrows. Issue #85 makes
the full greatsword kit authoritative too: dash, radial, overhead weakness,
jump slam, charged sweep, and the resulting knockback, stun, weakness, and enemy
carry are server-decided and replicated to every client.
Authenticated character entry and durable state persistence land in issue #95;
issue #89 adds the disconnect grace window and single-use ephemeral reconnect;
issue #96 replays offline progression from absolute server-time timestamps.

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

The client mode owns the transport, handshake, 30 Hz command stream,
snapshot/world-state tracking, the actor registry, local prediction, and the
presence HUD. It predicts the local character's planar movement, reconciles
server corrections with a decaying render offset, and samples remote actors at
the interpolation buffer. The dedicated server owns every authoritative
position and applies only validated intent.

### Server arguments

| Argument | Default | Meaning |
| --- | --- | --- |
| `--bind=ADDR` | `127.0.0.1` | Listen address. Keep loopback for a reverse proxy. |
| `--port=N` | `9443` | Listen port; `0` chooses an ephemeral port and prints it. |
| `--tls-cert=PATH` | none | PEM certificate. Requires `--tls-key`. |
| `--tls-key=PATH` | none | PEM private key. Requires `--tls-cert`. |
| `--handshake-timeout=SECONDS` | `5.0` | Deadline for TLS, WebSocket upgrade, hello, and character entry together. |
| `--reconnect-grace-ms=MILLISECONDS` | `10000` | How long a dropped character's slot and stable actor stay reserved. Test/ops override; the product contract is ten seconds. |
| `--auth-url=URL` | none | Loopback auth/portal base URL. Enables authenticated entry and persistence. |
| `--server-id=ID` | `godot:<port>` | Operator-readable identity stored with the online character lease. |
| `--require-auth` | off | Refuse to start without `--auth-url`. |

With no certificate pair the server speaks plain `ws://`; that is the intended
loopback-backend layout when Caddy terminates public TLS. With a pair it speaks
`wss://` directly. There is no "skip verification" server setting.

## Handshake

1. Client connects with a WebSocket upgrade (TLS when the URL is `wss://`).
2. Client sends one `hello` immediately:
   ```json
   {"t":"hello","protocol":1,"build":"0.1.0","name":"player",
    "content_sync":true,"content_version":"1.8.0",
    "content_fingerprint":"<sha256>","content_schema":1}
   ```
   `content_sync` says the client can stage a pack through the #107 transfer.
   `content_schema` is the schema the client build can validate. The version and
   fingerprint are a negotiation hint; all four fields are additive within
   protocol 1 and older servers ignore them.
   An authenticated launch adds two optional fields:
   ```json
   {"t":"hello","protocol":1,"build":"0.1.0","name":"player",
    "content_sync":true,"content_version":"1.8.0","content_schema":1,
    "game_token":"<single-use game handoff token>","character_id":7}
   ```
   `character_id` may be omitted or `0`, which asks the auth service to use the
   account's saved selection. A client resuming a dropped session sends the
   single-use capability issued in its previous `welcome` instead:
   ```json
   {"t":"hello","protocol":1,"build":"0.1.0","name":"player",
    "content_sync":true,"content_version":"1.8.0","content_schema":1,
    "reconnect_token":"<opaque 32-byte capability>","character_id":7}
   ```
   A reconnect token takes precedence over game-token entry. An unknown,
   expired, or already-consumed token is rejected with
   `invalid_reconnect_token` before any slot or body exists.
3. Server validates the protocol, build, and content compatibility **before**
   allocating a character slot, contacting the character store, or applying any
   gameplay state. An incompatible client therefore never consumes the
   single-use game token, creates a character, or receives world state.
4. When the server is configured with an auth URL (`--auth-url=`), it then
   consumes the game token and loads the selected character. A missing, unknown,
   expired, revoked, or already-consumed token is rejected with
   `missing_game_token` or `invalid_game_token` before any slot or body exists.
   A server started without an auth URL is an offline/development server and
   accepts only unauthenticated local characters.
6. A compatible client receives:
   ```json
   {"t":"welcome","ch":"reliable","protocol":1,"build":"0.1.0",
    "slot":0,"connection":7,"actor_id":14,
    "character":{"id":7,"name":"Ayla","body_color":"#aabbcc"},
    "reconnect_token":"<opaque 32-byte capability>","reconnect_grace_ms":10000,
    "rates":{"simulation":60,"input":30,"snapshot":20}}
   ```
   `slot` and `connection` remain routing/UI metadata. `actor_id` is the
   stable replicated identity; it is never reused for the server lifetime
   except through the reserved-identity reconnect path described below.
   `character`, `reconnect_token`, and `reconnect_grace_ms` are additive;
   offline entries omit `character`.
7. An incompatible client receives a `reject` with `code` one of
   `incompatible_protocol`, `incompatible_build`, `incompatible_content`,
   `bad_hello`, `handshake_required`, or `handshake_timeout`, then the server
   closes. A version rejection is marked `update_required: true` and carries the
   matrix described below.
8. A compatible client arriving when four characters are active receives a
   `reject` with `code: "server_full"` and `max_players: 4`. There is no queue
   and no spectator slot.
9. A second live character for an account that is already online receives a
   `reject` with `code: "character_online"`. The policy is **reject**, not
   replace: the connected character keeps its slot and state. A crashed server
   leaves a short lease (two minutes) that expires, after which the account may
   enter again. A disconnect keeps the lease for the ten-second reconnect grace;
   if no reconnect arrives, the final state is saved and the lease is released.

The client is closed if the full TLS/WebSocket/hello/entry exchange exceeds the
server deadline. The harness sets a one-second deadline for the timeout probe;
the product default is five seconds.

### Compatibility and update-required rejection

The pre-entry gate is evaluated in this order: transport handshake, `hello`
type, protocol, build, then content. It always runs before the reconnect
reservation, the four-character capacity gate, the game-token exchange, and any
character-store call. A rejected client therefore owns no slot, no character,
and no actor ID, and its single-use game token stays unspent.

The stable, machine-readable update contract is `reason_code:
"update_required"` (also `update_required: true`). The specific legacy `code`
remains for protocol-1 compatibility. `reason` says which direction the matrix
failed.

| `code` | `reason` | Meaning |
| --- | --- | --- |
| `incompatible_protocol` | `client_too_old` | Client protocol is below the server protocol. |
| `incompatible_protocol` | `client_too_new` | Client protocol is above the server protocol. |
| `incompatible_build` | `client_build_mismatch` | Protocol matches but the build identity differs. |
| `incompatible_content` | `content_schema_mismatch` | The client cannot validate the active pack schema. |
| `incompatible_content` | `content_version_mismatch` | A non-syncing client reports a different active pack version. |

A rejection carries the required and current values so a launcher can explain
the mismatch without guessing:

```json
{"t":"reject","ch":"reliable","code":"incompatible_protocol",
 "reason":"client_too_old","reason_code":"update_required","update_required":true,
 "protocol":1,"build":"0.1.0",
 "required_protocol":1,"allowed_protocol":{"min":1,"max":1},
 "server_protocol":1,"client_protocol":0,
 "required_build":"0.1.0","server_build":"0.1.0","client_build":"0.0.9",
 "required_content_schema":1,"server_content_version":"1.8.0"}
```

A content rejection additionally carries `allowed_content_schema`,
`server_content_schema`, `client_content_schema`, and the client version. None
of these fields contains a password, session token, game token, or reconnect
capability. `content_schema` is a build capability, so a stale but schema-
compatible pack is still recoverable through the #107 transfer and is not
rejected; a non-syncing client must already report the active version.

## Authenticated character entry and persistence

The dedicated server is the gameplay authority, but the auth service is the only
writer of the auth database. With `--auth-url=`, `GameServer` attaches an
`HTTPCharacterStore` that calls the loopback auth API; it never opens SQLite.
The store contract has four operations:

| Auth endpoint | Purpose |
| --- | --- |
| `POST /api/v1/game/enter` | Consume the single-use game token, enforce one online character per account, attach a character, and return durable state plus an opaque run token. |
| `POST /api/v1/game/save` | Transactionally persist durable state and renew the online lease. |
| `POST /api/v1/game/switch` | Save the outgoing character and attach the selected one in one transaction. |
| `POST /api/v1/game/leave` | Save final state and release the online lease. |

`enter` takes `{game_token, character_id, protocol, server_id}` and returns
`{status:"entered", token, expires_at, account_id, session_id, character}`. The
returned run token is scoped to that one online character; only its SHA-256 hash
is stored. The account session token never reaches the game server. Every later
call presents the run token as `Authorization: Bearer <run token>`.

Durable state is deliberately narrow:

```json
{"health":63.5,"position":[44.0,0.05,11.0],"equipped_weapon_id":"bow",
 "skill_cooldowns":{"evasive_shot":1796114833307},
 "dodge_charges":1,"dodge_recharge_at_ms":1796114828307,
 "dodge_cooldown_at_ms":1796114825507,
 "last_combat_at_ms":1796114800000,
 "deaths":4,"played_seconds":321.5}
```

Cooldown, dodge-recharge, and dodge-gate values are absolute Unix-millisecond
deadlines, so a restart resumes the same timer instead of restarting it.
`last_combat_at_ms` records the absolute instant of the last hit dealt or taken;
the server replays the out-of-combat delay and rate from it when the character
is restored (see [Offline progression](#offline-progression)). A zero value
means the row predates that field, so no offline regeneration is invented for
it.
`position` is the authoritative body position; the client can never supply one.
Lifetime metadata (`deaths`, `played_seconds`, and the account's `created_at`)
accumulates from a saved baseline, so repeated saves do not double-count.

Combo counters, combo grace, animation phase, input buffers, velocity, and every
other transient presentation value are not persisted. `CharacterStore` drops
unknown keys at the seam and the auth service ignores unknown JSON fields, so a
future caller cannot accidentally add them to the database.

The server autosaves every ten seconds and on every clean disconnect. Explicit
save is additive within protocol 1:

```json
{"t":"character_save","ch":"reliable"}
{"t":"character_saved","ch":"reliable","ok":true,"character":{"id":7,...}}
```

A character switch is also additive. The server captures the outgoing body,
calls the store's atomic switch, and only then replaces the local body:

```json
{"t":"character_switch","ch":"reliable","character_id":8}
{"t":"character_switch_result","ch":"reliable","ok":true,
 "character":{"id":8,"name":"Bran","body_color":"#112233"},
 "actor_id":31,"slot":0}
```

The successful result is followed by a fresh `world_state`. The old actor gets a
reliable `despawn` and the new actor a reliable `spawn`, so other clients update
without reloading the town. A rejected switch leaves the current character
untouched and reports `ok:false` with a stable `code`.

### Auth database schema

Migration `006_character_game_state.sql` adds durable columns to
`living_characters` (`deaths`, `played_seconds`, `dodge_recharge_at_ms`,
`dodge_cooldown_at_ms`, `last_played_at`) and the
`active_game_characters` lease table. Migration `007_offline_progression.sql`
adds `last_combat_at_ms` for offline health regeneration. `account_id` is the
primary key of the lease table, so the one-online-character rule is a database
invariant as well as a service check. A lease row carries the hashed run token,
the issuing session, the game server identity, the accepted protocol, and an
absolute expiry. Enter replaces an expired lease; save renews it; leave deletes
it.

### Protocol compatibility

The wire protocol stays at version 1. The hello gains optional `game_token`,
`character_id`, and `reconnect_token`; `welcome` gains an optional `character`
identity object plus optional `reconnect_token` / `reconnect_grace_ms`;
`actor_event` spawn gains an optional `rejoin:true` marker. The durable `state`
object gains optional `last_combat_at_ms`; a store that predates it returns
zero, which means "unknown", never a retroactive regeneration. The versioned
town snapshot gains an optional per-slot `health` value and otherwise keeps its
version-1 envelope. Offline harnesses and protocol-1 clients that do not send
or read the optional fields behave exactly as before.

Runtime content updates are additive within protocol 1. Applying a validated
pack at a safe simulation tick adds no required handshake field, message type,
or snapshot key. The server remains the authority for the active
`content_version`; an update rebinds server actors by stable content ID, and a
client that receives the same validated pack rebinds at its own safe boundary.
A quarantined removal keeps the old resource only for bodies that already
exist, and no removed ID is advertised as spawnable. A protocol-1 client that
does not know about a runtime update keeps rendering the actor records and
`content_id` values it already understands.

Synchronized reload (#107) uses these additive reliable messages:

```json
{"t":"content_state","ch":"reliable","version":"1.9.0",
 "fingerprint":"<sha256>","state":"active"}
{"t":"content_offer","ch":"reliable","version":"1.9.0",
 "fingerprint":"<sha256>","chunks":6,"total_bytes":36000,"reason":"update"}
{"t":"content_chunk","ch":"reliable","version":"1.9.0","index":0,"data":"<base64>"}
{"t":"content_ready","ch":"reliable","version":"1.9.0",
 "fingerprint":"<sha256>","ok":true}
{"t":"content_activate","ch":"reliable","version":"1.9.0",
 "fingerprint":"<sha256>","tick":4620}
{"t":"content_ack","ch":"reliable","version":"1.9.0","fingerprint":"<sha256>"}
{"t":"content_request","ch":"reliable"}
```

`welcome` gains an optional `content` object with the same
`version`/`fingerprint`/protocol/schema fields, and `hello` gains optional
`content_sync`, `content_version`, and `content_fingerprint` hints.

The manifest and every resource travel as one fingerprint-checked bundle. The
client installs it under its own `user://content_sync/client_<id>` cache,
rewrites only resource paths, validates through the same
`ContentPackStore.stage()` path, and replies `content_ready`. The server
publishes only after **every still-connected client** acknowledged the same
version: it applies at its tick boundary and sends `content_activate` before the
next snapshot. A client that rejects or never acknowledges keeps the previous
compatible pack and is not disconnected; the offer expires after five seconds
and a later offer must negotiate with it again. An invalid or incompatible
candidate never leaves the staged state, and the server never advertises a
removed ID as spawnable.

The dedicated server follows the data-deploy worker's `state.json` active
pointer when started with `--content-state=<path>`. A candidate is staged,
offered, acknowledged, and activated without reconnecting anyone; the previous
pack stays available for rollback.

## Disconnect grace and ephemeral reconnect

A dropped character leaves the world immediately. Before the body is removed,
the server clears `targetable` and latches `invulnerable`, then detaches it from
the simulation, unregisters its actor, broadcasts one reliable `actor_event`
despawn, and sends one `player_left` lifecycle event. The offline body therefore
cannot be acquired by enemy targeting, cannot take a same-frame hit, and never
appears in a snapshot or world state.

The admission slot, stable `actor_id`, durable state, and online lease are then
reserved for exactly ten seconds (`NetProtocol.RECONNECT_GRACE_MS`). The
reservation counts toward the four-character capacity, so no new player can take
the reserved slot while it is held. The final durable state is saved at
disconnect, but the lease remains held so another session cannot claim the
account during the window.

`welcome` issues an opaque 32-byte reconnect token to that client only. The
server stores only its SHA-256 hash; the plaintext token is never logged,
persisted, included in diagnostics, or sent to any other client. It is
single-use, short-lived, and bound to the dropped connection's account,
character, and session.

A reconnect hello carrying that token is validated before the capacity gate and
before the game-token path. On success the server:

1. consumes the token and rotates it in the new `welcome`,
2. restores the same admission slot and the same stable `actor_id`,
3. validates the saved position (finite, inside the level, above standable
   ground, and clear of every other player) and falls back to the authoritative
   town spawn when it is not safe,
4. restores health, weapon, cooldowns, and dodge timers from the captured
   durable state,
5. sends the reconnecting client a fresh reliable `world_state`, and
6. broadcasts one `actor_event` `spawn` with `"rejoin":true` and one
   `player_joined` lifecycle event to the other clients.

A rejoin spawn is the only case where an actor ID at or below the client's
never-reuse high-water mark may return; the client counts it as
`rejoin_spawns`, not a `reuse_violations` error. The other clients therefore see
exactly one leave and one rejoin, no duplicate actor, and no snapshot sequence
gap or duplicate: the despawn is reliable and precedes the next snapshot, and
the rejoin spawn precedes the first snapshot that contains the restored actor.

If no reconnect arrives, the reservation expires on a physics tick. The server
forgets the reserved identity, saves and releases the online lease, and frees
the slot. A fresh entry then receives a new stable actor ID; the retired ID is
never reused. An expired token is rejected with `invalid_reconnect_token`.

The in-process reconnect scenario proves the whole contract, including the
ten-second expiry and the unsafe-position fallback:

```sh
godot --headless --path . res://tests/reconnect_grace_smoke.tscn
```

## Offline progression

Durable timers keep expiring while the character is offline. Every deadline in
the durable state is an absolute Unix-epoch millisecond value, and the server
builds them from `ServerClock` (system time, injectable in tests), never from
`Time.get_ticks_msec()`. A process restart therefore cannot reset or shift a
cooldown, a dodge charge, or the out-of-combat timer; only the frequently
changing in-process cadences (handshake, reconnect grace, autosave, playtime)
use the monotonic tick clock.

When a character is restored — a fresh authenticated entry, an entry after a
server restart, or a token-authenticated reconnect inside the grace window —
`apply_persistent_state` replays the gap up to the current server time:

- **Skill cooldowns** keep the stored deadline. `remaining = deadline - now`;
  an expired deadline becomes zero and never starts a new cooldown.
- **Dodge charges** treat `dodge_recharge_at_ms` as the completion time of the
  next charge. Once that deadline has passed, the character has earned one
  charge plus one for every further full `dodge_charge_time` interval in the
  gap, capped at the maximum. No charge can be spent while offline, so a long
  absence fills the whole bar instead of granting a single charge.
- **The post-dodge gate** (`dodge_cooldown_at_ms`) expires the same way.
- **Health** regenerates under the same rules as live play: after
  `regen_delay` seconds without a hit dealt or taken, restore
  `regen_per_second` for the remaining gap, capped at `max_health`. Both values
  come from the character's validated player tunables, not a server-side copy.
  The live out-of-combat timer resumes at the delay boundary, so regeneration
  continues from the spawn frame instead of restarting a fresh ten-second wait.
- A zero or missing `last_combat_at_ms` (a pre-#96 row) and a non-positive
  health value never regenerate: no time is invented and a death record is not
  turned into health. A dead player's durable save is the pre-death state minus
  the dead body, and the character is respawned with full health, so a death
  record never feeds regeneration.

The auth service only stores and validates the absolute fields; it does not
reinterpret them. This keeps the gameplay rule (delay, rate, charge interval)
with the same tunables that run live play.

The standalone server can be restarted against the same store, and tests inject
a `ServerClock` to jump time forward. Go tests cover persistence and restart
around a simulated jump; the Godot scenarios cover the observable rules:

```sh
godot --headless --path . res://tests/character_persistence_smoke.tscn
godot --headless --path . res://tests/reconnect_grace_smoke.tscn
```

## Channels

WebSocket runs on TCP, so every frame is ordered and reliable at the transport
layer. Channels are an application contract:

- **`reliable`** — handshake, welcome, rejection, full `world_state` on join,
  join/leave `lifecycle` events (`player_joined`, `player_left`),
  `actor_event` spawn/death/despawn events, authoritative `combat_event`
  messages, and the per-player temporary-death `player_death` event. The
  receiver processes every message in order and never drops one.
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
after despawn, world reset, disconnect, or a later fresh rejoin. The one
exception is the reserved-identity reconnect: a character that returns inside
its ten-second grace window restores its own previously issued ID through
`ActorRegistry.reattach`; the ID is never handed to a different actor. The only
identity on the wire is `actor_id`; node paths, node names, and instance IDs stay
server-local. `slot` and `connection` remain routing/UI metadata for players.

An arrow is registered the moment the authoritative body launches it, not on
the next registry poll. Its reliable spawn event and `projectile` launch event
therefore carry the same stable `actor_id` to every client, including its
shooter. On hit, expiry, or disconnect the server unregisters the arrow and
sends one reliable `despawn`; a disconnect also retires every still-flying
arrow owned by that connection, so no ghost actor can outlive its session.

An actor record carries:

```json
{"actor_id":14,"kind":"player","content_id":"player_default",
 "pos":[44.0,0.05,14.0],"vel":[0.0,0.0,0.0],
 "target":[44.0,0.05,15.0],"alive":true,"state":"normal",
 "health":100.0,"max_health":100.0,
 "player_slot":0,"weapon_id":"greatsword","player_name":"Ayla"}
```

| Field | Meaning |
| --- | --- |
| `actor_id` | Stable registry identity. Never a node path or instance ID. |
| `kind` | `player`, `enemy`, `arrow`, or `storm`. |
| `content_id` | Stable validated content ID: player/enemy tunables (`player_default`, `grunt`, `brute`), or the firing weapon/skill ID for projectiles and storms. |
| `pos`, `vel` | Authoritative position and velocity, rounded to 0.01. |
| `target` | Server interpolation target: `pos + vel * 0.1 s`. |
| `alive`, `state` | Lowercase runtime state (`normal`, `dodge`, `skill`, `dead`, `idle`, `chase`, `windup`, `active`, `recover`, `stun`, `carried`, `return`, `flying`). |
| `health`, `max_health` | Present for players and enemies. |
| `player_slot`, `weapon_id` | Optional player metadata; never used as identity. |
| `player_name` | Optional player display name for the teammate HUD. It is the sanitized join name, never a node name. |
| `status` | Optional enemy state: server-owned `weakness_ms`, `stun_ms`, `knockback`, `carried`, and `carrier`. |
| `skills`, `dodge`, `cast` | Optional player cooldown/charge/phase mirror; see [Authoritative bow skills](#authoritative-bow-skills-and-arrow-storm). |

## World state and late join

Immediately after `welcome`, and before any `snapshot`, the server sends one
reliable full-world message to the joining client:

```json
{"t":"world_state","ch":"reliable","seq":42,"tick":3000,
 "players":[{"slot":2,"actor_id":18,"pos":[...],"health":100.0,"alive":true}],
 "actors":[...],"enemies_alive":15,"ended":false,
 "town":{"version":1,"phase":"active","respawn_at_ms":0,
         "server_now_ms":1796114773307,"enemies":[...]}}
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
- `death` is sent once when an enemy transitions from alive to dead. The server
  listens to the simulation's `enemy_died` signal, so the event is emitted at
  death time rather than waiting for a later registry poll. The actor remains
  in snapshots (with `alive:false`) until despawn so late state cannot
  resurrect it.
- A player death uses the per-player temporary flow below instead: every client
  receives a `despawn` for the dead player, while only the dying connection
  receives the `player_death` menu event. No player `death` actor event is
  broadcast.
- `despawn` is sent when an actor leaves the world: an arrow hits or expires, a
  storm ends, an enemy corpse is freed, a player dies (until it respawns), or a
  player disconnects.

The existing `lifecycle` `player_joined`/`player_left` messages remain for
compatibility and now also carry the player's `actor_id`. Join/leave remain the
session-level events; `actor_event` is the replicated-actor-level event. A
token-authenticated reconnect sends one `player_joined` and one `spawn` event
with `"rejoin":true`, restoring the same `actor_id` after the matching
`player_left` + `despawn` from the drop.

## Authoritative melee, damage, and death

Issue #83 moves the combat outcome to the dedicated server. The client still
sends only the attack/skill button bits; the authoritative body runs the swing
state machine, `HitZone` shape query, line-of-sight check, weapon and skill
cooldowns, weakness multiplier, knockback, enemy health, and enemy death. The
client predicts a swing for presentation the same frame the button edge is
sampled, so the animation never waits for a round trip, but that prediction
deals no damage and is replaced by the server's confirmation.

Swing, damage, and death are reliable `combat_event` messages:

```json
{"t":"combat_event","ch":"reliable","event":"swing",
 "swing_id":18,"actor_id":14,"attack":"light","attack_index":0,
 "weapon_id":"greatsword","tick":4620}
{"t":"combat_event","ch":"reliable","event":"damage",
 "hit_id":31,"swing_id":18,"attacker":14,"target":9,
 "amount":12.0,"health":68.0,"max_health":80.0,
 "kind":"light","killed":false,"tick":4621}
{"t":"combat_event","ch":"reliable","event":"death",
 "death_id":4,"hit_id":31,"attacker":14,"target":9,
 "kind":"light","tick":4621}
```

- `swing_id`, `hit_id`, and `death_id` are server-monotonic. The server records
  at most one damage event per `(swing_id, target)` pair and at most one death
  event per victim, so a replayed command, duplicate message, or reordered
  retransmission cannot apply an outcome twice.
- `damage.health` is the authoritative remaining health at the moment of the
  hit. It matches the next snapshot and gives both clients the same value even
  before that snapshot arrives.
- `death` is emitted once for the kill and is separate from the lifecycle
  `actor_event` death, which still drives spawn/despawn bookkeeping. The
  attacker may be omitted (`-1`) for an environmental death.
- A client applies each ID at most once and counts duplicates. Reliable
  delivery keeps events ordered; TCP replay/duplicate protection is defense in
  depth for reconnects and scripted probes.
- This is additive within protocol 1: unknown message types are ignored by
  existing clients, and no new field is required in `hello`, `welcome`, or a
  snapshot.

## Server-brokered character lobby and in-game character select

A new authenticated client asks for the lobby with the same `hello` used for
direct entry, adding `"lobby": true` and presenting the single-use game token.
The game server calls the auth service's service-internal lobby endpoint, which
consumes the game token, issues a short-lived opaque lobby token, and returns the
account roster. The lobby token stays in the game-server process and never
reaches the client.

The client sends stable lobby commands over WSS: `lobby_list`, `lobby_create`
(`name`, `body_color`), `lobby_select` (`character_id`), `lobby_delete`
(`character_id`, `name`), and `lobby_enter` (`character_id`). The server returns
a versioned `lobby_state` with the roster, selection, three-character limit, and
a stable error code on refusal:

```json
{"t":"lobby_state","ch":"reliable","ok":true,
 "characters":[{"id":101,"name":"Ayla","body_color":"#aabbcc",
                "created_at":"2026-03-01T10:00:00Z"}],
 "selected_id":101,"limit":3}
```

Creation selects the new character. Duplicate names, invalid names or colours,
the roster limit, a wrong typed deletion name, an already-online character, and
an expired lobby return stable codes that the in-game screen shows inline.
Deleting requires the typed character name and frees the slot immediately.
`lobby_enter` consumes the lobby token and then follows the normal welcome,
world-state, lease, and one-online-character path. The client never receives the
account session token, the lobby token, or the portal URL.

### Lobby token lifecycle

The lobby token is timed only by the auth service's injected clock, never by
wall-clock reads. One lifetime, `gamesession.LobbyTTL` (five minutes), drives the
auth lobby, the in-memory store (`CharacterStore.LOBBY_TTL_MS`, pinned to it by a
Go test), and the game server's lobby timeout (`GameServer.lobby_timeout_ms()`
takes the store's `lobby_ttl_ms()`; the auth-backed store adopts the
`expires_in_ms` the service reports). The unit is milliseconds everywhere.

A stale token is refused with one stable reason, carried in `lobby_state.code` or
a `reject` for entry:

| Code | Cause |
| --- | --- |
| `lobby_expired` | The TTL elapsed |
| `lobby_logged_out` | The account logged out |
| `lobby_reset` | A password reset revoked the lobby |
| `invalid_lobby_token` | Unknown, already used, or issued by another auth instance |

A token from a second auth instance is indistinguishable from an unknown one
because the store is per-process memory. Tests advance the injected clock
(`services/auth` `lobby_api_test.go`, `tests/lobby_lifecycle_smoke.gd`) rather
than sleeping.

### Character screen exit on a stale lobby

A stale-lobby code arrives either as a failed `lobby_state` (list, create,
select, delete) or as a `reject` (`lobby_enter`). Either way the character screen
treats it as terminal: it shows the reason, removes the roster cards and open
dialogs so nothing can be sent, keeps only **Quit**, closes the connection, and
requests the process exit after `CharacterSelect.EXIT_DELAY_SECONDS` (8 s) or
at once on Quit. The shared rule also covers an expired player session
(`show_session_expired`). `tests/character_lobby_exit_smoke.tscn`
(`net.lobby_exit`) scripts expired, logged-out, and reset lobbies against a real
server on a fake clock.

## Online enemy presentation

The server owns every enemy: its AI, action timeline (`windup`, `active`,
`recover`, `stun`, `carried`, `dead`, plus `chase`/`idle`/`return`), cooldowns,
damage, health, and death. Each enemy actor record carries the stable lowercase
`state` name, `health`, `max_health`, and `alive`; the reliable `swing`, `damage`,
and `death` combat events and the actor `death` event mark the instants.

The client never decides any of that. `OnlineWorldPresentation` spawns a
physics-less copy of the shared enemy body per replicated enemy and presents the
replicated state once per change:

| Replicated state | Presented |
| --- | --- |
| `windup` | amber telegraph on body and weapon, weapon raised over the content `windup_time` |
| `active` | telegraph off, weapon swing (a `swing` event restarts the same swing) |
| `recover` | no telegraph; a snapshot that skipped `active` still swings on the way in |
| `stun` | stun tint, weapon at rest |
| `dead` / `death` event | death look, health bar hidden, body removed after the death tween |
| other | no telegraph, body colour reset |

Health follows the snapshot and `damage` events flash the body. A live content
activation (`content_applied`, published before the next snapshot) swaps the
presentation world's registry and rebinds every enemy body to the new tunables,
keeping its health ratio. Geometry stays deploy-only. `tests/online_world_smoke`
drives a server enemy through each state and asserts what the client shows; the
`enemy_can_be_fought` probe in `net.wss_process_harness` walks to a real enemy
over WSS, hits it, and checks the server's damage and an enemy's windup.

## Pre-entry rejection screens

Every stable pre-entry rejection becomes a recoverable in-game screen (the HUD
status overlay, built by `PreEntryScreens`) that shows the server's reason. Quit
is always available; the table lists the other actions.

| Code | Screen | Actions |
| --- | --- | --- |
| `server_full` | The town is full | Retry, Quit |
| `already_online` | Already signed in | Quit |
| `character_online` | Character already online | Quit |
| `invalid_game_token`, `missing_game_token`, `session_expired`, `invalid_session` | Session expired: sign in again from the launcher | Quit; exits by itself after 8 s (the shared rule from #250) |
| `unreachable` (connect failure or dropped before the welcome), `handshake_timeout` | Cannot reach the town | Retry, Quit |
| `auth_unavailable`, `invalid_auth_response`, `lobby_open_failed`, `character_entry_failed` | Town temporarily unavailable | Retry, Quit |
| `incompatible_protocol`, `incompatible_build`, `incompatible_content` | No screen: the client exits with code 1 so the launcher can update | none |
| any other code | Cannot enter the town | Quit |
| `invalid_lobby_token`, `lobby_expired`, `lobby_logged_out`, `lobby_reset` | Owned by the character screen (see above) | Quit |

Retry reconnects the client. To keep that useful, a full server refuses a lobby
`hello` with `server_full` **before** the lobby spends the single-use game token.
The screens are scripted by `tests/pre_entry_screens_smoke.tscn`
(`client.pre_entry_screens`): each code through the presenter, plus the real
client shell against a real server for full, session-expired, and unreachable.

## Per-player temporary death and waypoint respawn

Death is a per-player, temporary event. Combat damage or the town harbour kill
plane kills only the player that was hit or fell. The town and every other
player keep simulating on the same scene, with no pause, world reload, reset, or
run-wide overlay. Local play and the dedicated server share the rule: a death
never ends the run and never removes the character.

When the authoritative body dies, the server:

1. removes the dead actor with a reliable `actor_event` `despawn` to every
   client,
2. keeps the living character row, its online lease, and its roster slot,
3. enters an awaiting-respawn state whose durable save is the state captured
   from the body at the moment of death (equipped weapon, absolute skill
   cooldown and dodge deadlines, lifetime deaths and playtime) with the last
   living health and position, so it never records a dead body or the death
   position, and
4. sends one `player_death` message to the dying connection only.

No reliable `death` actor event is broadcast for a player death. Other clients
therefore update their actor set without receiving a death UI or an
interruption, and only the dead player sees the respawn screen:

```json
{"t":"player_death","ch":"reliable","death_id":3,
 "actor_id":19,"slot":0,"cause":"harbour",
 "character":{"id":101,"name":"Ayla","body_color":"#aabbcc"},
 "can_respawn":true,"can_switch":false,
 "waypoints":[{"id":"town_spawn","name":"Town Spawn",
               "position":[44.0,0.05,14.0]}]}
```

`cause` is `combat` or `harbour`; `death_id` is server-monotonic, so a replayed
event is ignored. `waypoints` is the server-owned list resolved from live
`TownRules` content. The client renders pins from these positions and only
echoes an ID back; it never invents a waypoint.

Cooldown and dodge deadlines are absolute server time, so the dead time counts
toward them: after a respawn the cooldowns and dodge recharge have advanced by
the time spent dead instead of freezing or returning to the last save. Respawn
rebases the durable baseline on this captured state (lifetime deaths and
playtime, dead time included) and re-equips the pre-death items, so local and
online play follow the same rule (see [`SIMULATION.md`](SIMULATION.md)).

The dying client sends `{"t":"respawn","waypoint_id":"town_spawn"}`. The server
validates that the sender is awaiting respawn, that the ID resolves through the
validated content registry, and then spawns the same character at that post with
full health and a brief content-defined spawn protection. An empty
`waypoint_id` selects the default/current waypoint. An unknown ID is refused
with `code:"unknown_waypoint"`, and a request while alive with
`code:"not_dead"`. Repeated successful requests are harmless: the awaiting flag
is cleared by the first success and later requests report `not_dead`.

On the client, `OnlineWorldPresentation` is the only subscriber to
`player_death_received` and `player_respawned`. It owns the red screen, the
waypoint map and pins, hiding and restoring the local body, the HUD and cursor
transitions, and forwarding the chosen waypoint to `request_respawn`. A death is
recognised by its monotonic `death_id` and a respawn by its fresh actor ID, so a
repeated or replayed event is ignored. `ClientApp` does not touch these signals.
`tests/online_death_owner_smoke.tscn` runs the real shell against a real server
and fails if either layer handles an event twice.

A disconnect while dead reserves the slot, actor identity, and lease for the
grace window. A reconnect inside the window restores the death screen rather
than choosing a waypoint for the player. After the grace expires, or on a later
relaunch, the character is treated as respawned at the default/current waypoint
with full health; no dead durable state survives a session. Lifetime death and
playtime counters keep advancing.

The former permanent-death endpoint, public archive endpoints, and launcher
archive command are gone. The `dead_characters` table and its migrations remain
as dormant historical schema; existing rows are not rewritten or deleted. The
`player_death` additions stay inside protocol 1: a client that does not know
`waypoints` ignores it, and a client that omits `waypoint_id` gets the default
waypoint.

## Authoritative bow projectiles

Issue #84 makes basic bow arrows server-owned with the same stable-identity,
reliable-event, and duplicate-suppression pattern as #83 melee. The client still
sends only input intent: the attack or skill button bit. It never sends a
projectile position, a final hit, a target, or a damage value. `NetProtocol`
rejects an intent command carrying any of those outcome fields with
`untrusted_outcome`, alongside the existing `untrusted_position`.

The authoritative body owns the whole shot: it starts the attack state machine,
applies the weapon or skill cooldown, computes the chest-origin direction,
spawns the arrow, and drives the fixed-step swept-path `HitZone` query. That
query resolves world cover, the first enemy hit (or pierce), the weakness
multiplier, knockback, health, and death. Damage and death reuse the #83
reliable events; the client cannot substitute its own result.

Each launch adds one reliable, additive `combat_event`:

```json
{"t":"combat_event","ch":"reliable","event":"projectile",
 "actor_id":44,"attacker":14,"content_id":"bow",
 "pos":[44.0,1.15,13.0],"vel":[0.0,0.02,-44.99],"tick":4622}
```

- `actor_id` is the same stable arrow identity used by its spawn/despawn
  events and snapshots. `attacker` is the shooter's stable actor id.
- `content_id` is the validated weapon or skill id (`bow`, `evasive_shot`, and
  so on); client presentation may select an arrow or orb visual from it.
- `pos` and `vel` are the authoritative spawn state. The event carries no
  damage or hit decision.
- A duplicate launch for a known `actor_id` is counted and ignored.

The client tracer model (`ClientProjectiles`) starts a presentation-only local
launch on the attack edge and predicts a best-effort reticle hit against the
replicated enemy records. The reliable `projectile` event confirms the stable
arrow actor and records its positional correction. A matching projectile
`damage` event confirms the predicted hit; a reliable `despawn` without damage
(for example, an arrow stopped by cover) corrects it. Client rendering samples
the same previous/current/target interpolation as every replicated actor, with
a spawn + velocity fallback before the first snapshot. `ClientProjectilePresentation`
draws one tracer per arrow actor; prediction never applies damage.

Lifecycle is explicit: an arrow unregisters and emits one reliable `despawn` on
its first hit, on its three-second expiry, or when the owning connection
disconnects. A player death (#88/#97) does not cut the shot short: the arrow is
world-owned and finishes its flight, but a disconnect or character switch
retires it. Late joiners receive live arrows in the normal `world_state` actor
set.

The focused two-client scenario covers shared first-hit damage and death, cover
blocking with predicted-feedback correction, authoritative skill cooldowns,
smooth tracer sampling, and hit/expiry/disconnect cleanup:

```sh
godot --headless --path . res://tests/projectile_smoke.tscn
```

## Authoritative bow skills and Arrow Storm

Issue #86 keeps the same input contract for the full bow kit. The client still
sends only movement, look, and button intent; it never sends a skill cooldown, a
charge value, a storm position, a tick, or damage. The authoritative body runs
the skill phase machine for Evasive Shot, Triple Volley, Concussive Shot, and
Charged Shot, owns the cooldown spend and the charge time, spawns every skill
arrow through the #84 projectile path, and applies damage, stun, knockback,
death, and cooldowns on the server. Concussive status effects therefore reach
every client through the same reliable `damage`/`death` events as any other hit.

The player actor record gains three additive objects so presentation can mirror
the authoritative state without owning gameplay rules:

```json
{"actor_id":14,"kind":"player", ...,
 "skills":[
   {"slot":0,"id":"evasive_shot","behavior":5,"cooldown_ms":4000,
    "remaining_ms":0,"radius":2.4,"storm_radius":5.0,"cast_range":30.0},
   {"slot":2,"id":"arrow_storm","behavior":8,"cooldown_ms":14000,
    "remaining_ms":3200,"radius":2.4,"storm_radius":5.0,"cast_range":30.0}
 ],
 "dodge":{"charges":1,"max":2,"recharge_ratio":0.4,
          "recharge_ms":1600,"gate_ms":0},
 "cast":{"kind":"skill","slot":4,"id":"charged_shot","behavior":7,
         "phase":1,"phase_name":"charge","timer_ms":540}}
```

`skills` is the active weapon's ordered skill set; `remaining_ms` is the server
cooldown at record time. `dodge` is the shared charge resource and gate.
`cast` is present only while a skill or storm aim is in progress, so a client can
animate the server's Charged Shot charge without running a second rules engine.
All three are optional: a protocol-1 client that does not know them ignores
them, and an older server simply omits them.

The client mirror (`ClientSkills`) may spend a predicted cooldown on the input
edge so the hotbar reacts immediately. Every subsequent authoritative actor
record corrects that prediction; a second press inside the cooldown is counted
as a rejected prediction and never produces a local cast. The server's cooldown
check remains the only gate, so a lying or delayed client cannot cast early.

Arrow Storm keeps the same authority and adds two reliable combat events. The
zone is world-owned by the server, which assigns its stable actor id and its
absolute lifetime before the event is sent:

```json
{"t":"combat_event","ch":"reliable","event":"storm","actor_id":52,
 "attacker":14,"content_id":"arrow_storm","pos":[44.75,0.0,9.48],
 "radius":5.0,"duration_ms":5000,"tick_interval_ms":500,
 "tick_damage":14.0,"ticks_total":10,"tick":4622}
{"t":"combat_event","ch":"reliable","event":"storm_tick","actor_id":52,
 "attacker":14,"swing_id":91,"tick_index":3,"ticks_total":10,
 "hits":[{"actor_id":9,"health":44.0}],"tick":4624}
```

`storm` is the reliable placement and carries the authoritative geometry and
cadence; the actor's `spawn` event precedes it and its record repeats `radius`,
`caster`, `duration_ms`, `remaining_ms`, `tick_interval_ms`, `tick_damage`,
`ticks_total`, and `ticks_done` in every snapshot and world state. Each applied
tick emits `storm_tick` after the per-target `damage`/`death` events, with a
stable `swing_id` allocated independently of the caster's melee or arrow swing.
Overlapping storms therefore cannot suppress each other's damage, and duplicate
or replayed reports are counted and ignored.

The zone's ticks, damage, and lifetime are exhausted by the authoritative
fixed-step simulation. On expiry the server unregisters the actor and broadcasts
one reliable `despawn`, exactly like an arrow or enemy; a disconnect or character
switch retires the connection's still-active zones. A late joiner receives the
live zone in the normal `world_state` actor set. Clients draw the zone from the
replicated record and spawn falling-arrow particles locally; those particles are
cosmetic only and never enter the registry, collide, or deal damage.

Aiming is local so it never waits for a round trip. On the storm input edge the
client (`ClientStormAim`) starts its own marker, intersects the look ray with the
ground plane, and draws the predicted zone. The attack edge creates a
presentation-only placement. The reliable `storm` event confirms it, records the
positional correction, and the authoritative zone then replaces the prediction.
Pressing the storm skill again, jumping, dodging, or cancelling the UI ends the
local aim; the client also sends one skill edge so the server-side aim cancels in
the same command stream.

The focused two-client scenario covers all four bow skills, shared damage and
concussive status, server-owned cooldowns and charge phase, authoritative storm
placement/ticks/lifetime/cleanup, replicated dodge charges, prediction
correction, both clients rendering the same zone, and disconnect cleanup:

```sh
godot --headless --path . res://tests/bow_skills_smoke.tscn
```

## Authoritative greatsword kit, status, and carry

Issue #85 extends the same input and damage contract to the full greatsword kit.
The client sends only movement, look, and the skill button edge; it never sends
a hit, a target, a damage value, a cooldown, a stun, a knockback, or a carry
request. The authoritative body runs Dash, Repulse, Overhead, Jump Slam, and
Charged Sweep through the same `HitZone`, line-of-sight, weakness multiplier,
stun, knockback, death, and cooldown rules as local play. `NetProtocol` rejects
any command carrying `carry`, `carried`, `carrier`, `stun`, `stun_time`,
`knockback`, `weakness`, or `weakness_time` with `untrusted_outcome`.

Enemy status is part of the normal actor record, so a late join and every live
client see the same values without a second rules engine:

```json
{"actor_id":9,"kind":"enemy","content_id":"grunt",
 "pos":[44.0,0.05,7.0],"vel":[0.0,0.0,0.0],"alive":true,"state":"stun",
 "status":{"weakness_ms":4200,"stun_ms":600,
           "knockback":[9.0,0.0,0.0],"carried":false,"carrier":-1}}
```

- `weakness_ms` is the remaining Overhead weakness. Every subsequent hit uses
  the server's doubled damage before the client receives the `damage` event.
- `stun_ms` and `knockback` are present while the enemy is in the shared stun;
  the same vector drives the authoritative displacement and the replicated
  position.
- `carried` is true while a dash holds the enemy. `carrier` is the stable
  player actor id, resolved by the server registry. A dropped enemy clears both
  and enters the same `stun` state with the skill's release stun.
- `EnemyAction` remains the single owner of windup/active/recovery, stun, and
  carry. The record is a read-only view, not parallel status state.

Player bodies are the only carry authority, and they lift only live enemies.
Another player is rejected by the body guard before any state changes; the
attack target list contains the `enemies` group only. A dash through a teammate
therefore deals no friendly-fire damage and carries nobody.

Skill cooldowns remain server-owned on the authoritative move set. The client
mirror (`ClientSkills`) may animate a predicted spend on the input edge, but
the next actor record rebases it and a second press inside the cooldown is
counted as a rejected prediction while the server starts no cast.

The focused two-client scenario covers all five greatsword skills, shared
damage/timing, replicated weakness/stun/knockback/carry, carry displacement and
drop consistency, server-owned cooldowns and prediction correction, and the
player-carry rejection:

```sh
godot --headless --path . res://tests/greatsword_skills_smoke.tscn
```

## Co-op enemy targeting

`EnemyAwareness` (on the `EnemyCharacter` body) selects targets from the live
player group only:

- A player body exposes `is_targetable()`; offline placeholders and detaching
  sessions set `targetable = false`, and a disconnected body leaves the tree
  and is never acquired.
- An unclaimed enemy acquires the first **visible** player in stable
  `player_slot` order (instance id only breaks a slot tie). This is the
  deterministic first-visible rule.
- The first player who damages an enemy claims it. A later attacker cannot
  steal a living claim; the claim clears when the target dies, detaches, or the
  enemy returns to its post.
- A brief line-of-sight break is held. After more than three seconds without
  sight the enemy acquires another visible player or returns to its post.
- Players only ever query the `enemies` group for damage, so player attacks
  cannot damage teammates (no friendly fire).

The in-process acceptance test drives two real clients through this contract:

```sh
godot --headless --path . res://tests/shared_melee_smoke.tscn
```

The per-player death scenario drives two authenticated clients through a combat
death and proves that the character, its roster slot, and its lease are kept,
no archive path exists, only the dying client receives the `player_death`
screen, the dying client respawns at a validated waypoint, and the surviving
client and town keep ticking and moving:

```sh
godot --headless --path . res://tests/death_flow_smoke.tscn
```


## Town clear and timed respawn

Issue #90 makes the cleared town a shared, server-owned timeline. When the last
living enemy dies, the server starts exactly one sixty-second countdown. The
world keeps ticking and the town stays empty during that minute; there is no
scene reload, no simulation reset, and no world pause. When the deadline
expires, the authored roster respawns in place.

The deadline is an absolute Unix-millisecond timestamp from `ServerClock`, not
a per-connection timer. A client that disconnects and reconnects during the
countdown receives the original `respawn_at_ms` in its first `world_state`, so
the clock never restarts and the remaining time is shared by every client.

The timeline is durable. Issue #98 moves the versioned document into the auth
service's existing `world_state` table under the key `town_timeline`. The
dedicated server never opens SQLite: it loads and saves the document through
the loopback `POST /api/v1/game/town/load` and `POST /api/v1/game/town/save`
endpoints, alongside the character store. Each save writes the phase, the
absolute deadline, and every roster slot's `content_id`, `post`, `alive`, and
`health` in one transaction, so a restart can never combine a new deadline with
an old roster.

On startup the server holds new connections until that load completes, then
applies the saved timeline to the already-built simulation. There is no scene
reload: dead slots are removed, surviving slots keep their body and restored
health, and the phase/deadline are restored in place. If the countdown was
already running, it resumes with the original deadline and only the remaining
time. If the deadline elapsed while the process was down, the authored roster
respawns immediately at safe posts at full health instead of restarting the
sixty-second timer. The safe-post search is the same player-separation and
navmesh search used by the live timed respawn.

Writes happen on every phase transition, every placed-enemy death, a bounded
five-second autosave (health changes are frequent and not worth a write per
hit), and an explicit flush seam. Actor IDs and live positions are runtime
values and are not persisted; a restarted server issues fresh actor identities.

The versioned town snapshot is additive within protocol 1. It is embedded as
the optional `town` field in every `world_state` and `snapshot`, and is also
sent as a reliable `town_state` transition when the countdown starts and when
the roster respawns:

```json
{"t":"town_state","ch":"reliable","version":1,"phase":"countdown",
 "respawn_at_ms":1796114833307,"server_now_ms":1796114773307,
 "enemies":[
   {"slot":0,"content_id":"summoner","post":[8.0,0.05,1.0],
    "alive":false,"health":0.0},
   {"slot":1,"content_id":"grunt","post":[3.0,0.05,-2.0],
    "alive":true,"health":71.4,"actor_id":31,"pos":[4.2,0.05,-1.1]}
 ]}
```

| Field | Meaning |
| --- | --- |
| `version` | Town snapshot schema version; currently `1`. |
| `phase` | `active` or `countdown`. |
| `respawn_at_ms` | Absolute server deadline, or `0` while active. |
| `server_now_ms` | Server time at snapshot creation, used for display and latency-independent remaining time. |
| `enemies` | One entry per authored roster slot. `slot` is the stable roster index, never a node identity. `content_id` is the validated archetype ID, `post` is the authored spawn point, `alive` is the current clear state, and `health` is the authoritative remaining health (`0` when dead). Live slots add `actor_id` and `pos`. |

The roster is captured from the level's initial spawn pass, so it is the
current content-driven roster (fifteen enemies across plaza, market, docks, and
fields) rather than a hard-coded count. Summoned minions and later test spawns
are not part of the respawn plan. Each slot keeps its authored post when that
post is still safe. If an active player or an earlier respawn occupies it, the
server searches deterministic navmesh rings for a valid nearby point on solid
ground, outside every active player's minimum distance and clear of the other
respawned enemies.

## Snapshots

Every 20 Hz snapshot keeps the legacy `players`, `enemies_alive`, `ended`,
`seq`, and `tick` fields and adds an `actors` array with one record per live
replicated actor. `players` entries also carry `actor_id` alongside `slot`,
`pos`, `health`, and `alive`. The optional `town` field is the versioned town
snapshot described above.

Snapshots are the frequent-state channel. Reliable actor events are always sent
before the snapshot that reflects them. A client applies a snapshot only when
`seq` is newer, updates each actor by `actor_id`, and removes any known actor
missing from a valid snapshot so it converges without replaying old state.

Each snapshot also carries `input_acks`, a map from player `actor_id` to the
newest input sequence the server has applied for that character. The client
rewinds only commands newer than its ack; the map is per-recipient data but is
safe to broadcast because it contains no session secret.

## Input commands

Movement is intent, never position. The client sends one `input` message at
30 Hz on the reliable channel:

```json
{"t":"input","ch":"reliable","seq":101,"tick":4620,
 "cmd":{"seq":101,"tick":4620,"move":[0.0,1.0],"look":[1.20,-0.10],"buttons":8},
 "cmds":[{"seq":101,...},{"seq":100,...},{"seq":99,...}]}
```

| Field | Meaning |
| --- | --- |
| `seq` | Monotonically increasing command sequence. The server applies each sequence at most once. |
| `tick` | Client simulation tick. The server rejects commands too far ahead. |
| `move` | Raw axes: `x` strafes right, `y` moves forward. Length is bounded to 1.0. |
| `look` | Absolute camera yaw and pitch in radians. The server clamps pitch to the body's limits. |
| `buttons` | Bit mask: attack 1, jump 2, dodge 4, sprint 8, reserved 16, skills 1-5 32/64/128/256/512. The reserved bit is the former swap button; it is intentionally not renumbered while online equipment commands are deferred. |
| `cmds` | The newest `seq` plus up to five predecessors, newest first. Redundancy survives one or more lost messages without losing a jump, dodge, attack, or sprint transition. |

The legacy single-command form (`seq`/`move`/`look`/`buttons` at the top level)
is still accepted, so the change is additive within protocol 1. There is no
position field. Any command carrying `pos`, `position`, `client_pos`, or
`server_pos` is rejected with `untrusted_position`, because the server never
trusts a client's final position. Commands carrying a pre-resolved `hit_id`,
`damage`, `target`, `carry`, `stun`, `knockback`, `weakness`, or other outcome
field are rejected with `untrusted_outcome`; a hit, status effect, carry, and
its damage are server-owned.

The server validates each new sequence:

- the sequence must advance and stay within the redundancy/gap window,
- the tick must not run far ahead of the authoritative simulation,
- the move vector must be unit length or shorter,
- look angles must be finite and within the allowed range,
- buttons must fit the documented mask,
- the message rate must stay inside the 30 Hz token bucket.

Duplicates, retransmissions, and commands reordered behind a newer sequence are
ignored instead of disconnecting a lossy client. They do not consume the rate
budget because they advance no state. A message that carries a new sequence and
exceeds the sustained rate is rejected with `input_rate`; malformed or
impossible commands are rejected with `bad_input`, `impossible_movement`,
`untrusted_position`, `untrusted_outcome`, `input_sequence_gap`,
`input_tick_ahead`, `invalid_look`, or `bad_buttons`. Rejections close the connection, so a client cannot keep
probing after a hard validation failure.

## Client prediction and reconciliation

`NetworkClient.prediction` is a `MovementPrediction` for the local actor. It
integrates the same planar locomotion model as the authoritative body
(walk/sprint target speed, acceleration, camera-relative axes) for every new
command and keeps the unacknowledged command history.

On each snapshot the client:

1. reads its ack from `input_acks`,
2. rewinds to the server's authoritative `pos`,
3. replays only commands newer than the ack,
4. converts the difference between the old rendered position and the
   reconciled position into a render offset that decays over 120 ms.

Local movement and camera stay responsive because commands apply immediately;
a server correction can never appear as a visible snap because the offset is
always spread over the smoothing window. Vertical motion, collisions, dodge,
jump, and skill state remain authoritative. A healthy link keeps the
correction inside a few centimetres; the scripted loss test asserts the
rendered position is continuous at the instant a correction is applied.

## Presence HUD

`ClientPresence` classifies replicated players into exactly one local actor and
a teammate roster. `NetworkClient.get_local_presence()` returns only the local
actor record; `get_teammates()` excludes it and carries each teammate's
replicated `player_name`, health, max health, and alive state. The HUD health
bar and skill bar bind to the local actor only, while `Hud.set_presence()`
renders the teammate rows with names and health. In local play the roster is
empty and the existing single-player HUD is unchanged.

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
| `rejoin_spawns` | A reserved identity legitimately resumed with a `rejoin:true` spawn after its despawn. |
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
`alpha`. Remote players are sampled from this buffer for rendering; the local
body uses `MovementPrediction` instead of the remote interpolation path, so the
local HUD never lags its own input.

## Limits

| Limit | Value | Enforcement |
| --- | --- | --- |
| Active characters | 4 | Sessions plus reconnect reservations counted before spawn; the fifth gets `server_full`. |
| Online characters per account | 1 | Auth database primary key plus service check; second entry gets `character_online`. |
| Disconnect grace | 10 s | Slot, actor ID, durable state, and lease reserved; a token-authenticated resume restores them, expiry releases them. |
| Offline progression | absolute epoch ms | Cooldown, dodge, and last-combat deadlines resume across restart and offline gaps; health replays the live out-of-combat delay and rate. |
| Reconnect token | 32 bytes, single use | Only the SHA-256 hash is stored; sent once in `welcome`, never logged or persisted. |
| Message size | 16 KiB | WebSocket inbound buffer closes with code 1009; the parser also checks. |
| Handshake deadline | 5 s default | Pending connection is rejected and closed. |
| Input rate | 30 Hz | Token bucket (45-message burst, 30/s refill); excess gets `input_rate`. |
| Input redundancy | 6 commands | Newest-first window; oversized windows get `bad_input`. |
| Input tick window | 240 ticks ahead | Commands further ahead get `input_tick_ahead`. |
| Snapshot rate | 20 Hz | Server accumulator; clients ignore stale sequences. |
| Simulation | 60 Hz | The existing `LevelSimulation` physics tick. |

Redundant retransmissions of already-applied sequences are ignored and do not
consume input tokens. Only messages that advance the sequence are rate-limited.

## Offline stack

Offline play uses this exact protocol and server. The launcher starts the real
auth/portal service and the real dedicated server on IPv4 loopback, then points
the client at an ephemeral `ws://127.0.0.1:<port>` endpoint. The server receives
`--auth-url=http://127.0.0.1:8091`, so character entry, durable saves, town
persistence, temporary death and waypoint respawn, reconnect, and the
ten-second grace behave identically to online play. The auth/portal uses a separate offline SQLite file, and the
launcher never reads or writes the online database. Only the transport is
plaintext: loopback traffic is not exposed and no public VPS is contacted.

The launcher also owns the same validated content worker the VPS runs, pointed
at the isolated `<offline data dir>/content` deployment. The offline server
follows `<offline data dir>/content/state.json` with `--content-state`, so
validated `main` content hot-reloads through the same staging, offer, and
safe-boundary activation path as online. Content polling is the only optional
internet dependency; local play continues on the checked-in or last activated
pack when the mirror is unreachable. See
[`LAUNCHER.md`](LAUNCHER.md#offline-stack).

## Lifecycle

The server starts with zero players, creates a player slot, body, and stable
`actor_id` on an accepted handshake, and removes that body when the connection
closes or is rejected. Removal is a reliable `actor_event` despawn plus the
legacy `player_left` lifecycle event. It never stops when the last player
leaves: `GameServer` keeps ticking the town with zero players until the process
is terminated. The process harness proves this by reconnecting after every
client disconnects.

A disconnect saves the character and enters a ten-second reconnect grace: the
body leaves the world immediately, while the admission slot, stable actor ID,
durable state, and online lease stay reserved for a token-authenticated resume
(see [Disconnect grace and ephemeral reconnect](#disconnect-grace-and-ephemeral-reconnect)).
If no reconnect arrives, the server saves again, releases the lease, retires the
actor ID, and frees the slot. A server process that dies without releasing a
lease leaves at most the two-minute lease window; after that the next entry
replaces it. Durable deadlines are absolute server time, so neither the grace
nor a restart pauses cooldowns, dodge charges, or offline health regeneration
(see [Offline progression](#offline-progression)).

Offline/development servers without `--auth-url` keep the pre-#95 lifecycle:
they create an unpersisted character per accepted handshake and reserve its
actor ID and slot for the same reconnect window.

## Operator status and the admin socket

The dedicated server can expose one **loopback-only, read-only** diagnostics
listener for the ops CLI. It is disabled by default and is deliberately
separate from the game WebSocket protocol:

```sh
./rpg-godot-server.x86_64 --headless -- \
  --server --port=9100 --admin-port=9101 --admin-bind=127.0.0.1 \
  --auth-url=http://127.0.0.1:8081
```

- `--admin-port=-1` (the default) disables the listener. `0` asks the operating
  system for an ephemeral port; `SERVER READY` reports the actual port.
- `--admin-bind` must be a loopback name (`127.0.0.1`, `::1`, `localhost`, or a
  `127.*` address). Startup fails before binding when it is not loopback, so
  the diagnostics document cannot be exposed publicly by accident.
- The only request is read-only: `{"command":"status"}\n`. The response is one
  framed line, `RPG_GODOT_ADMIN {"ok":true,"command":"status","status":{...}}`,
  and the connection closes. There is no stop, start, reload, or gameplay
  command.
- The payload is the same `describe()` document printed in the `SERVER READY`
  line: build, protocol, server identity, connected sessions (`players`),
  capacity, connections, `health` (`liveness`, `readiness`, and per-check
  `checks`), content version, town restoration, autosave telemetry, and
  metrics. It contains no account, session, run, reconnect, or join-code
  secret; any local user who can reach the loopback port can read the same
  diagnostics that already appear in the server log.
- Every lifecycle transition also emits a JSON-line record with
  `time`/`level`/`service`/`event` fields. The legacy `SERVER READY` and
  `SERVER JOIN` markers remain for the launcher and WSS harness. Injected
  passwords, tokens, join codes, cookies, and Authorization values are replaced
  with `[REDACTED]` before either record is written.

The connected-player count is `players` = live character sessions on this
process. It is the only authoritative count. The ops CLI reports it directly
and fails closed with `connected_players: null` and exit code `2` when the
socket is unreachable or the field is missing; it never substitutes the number
of `active_game_characters` leases or a zero default.

Service control is local and out of band. `ops start/stop/restart` forks the
configured command, records a PID file, and signals the PID. Content rollback
delegates to the data-deploy worker. None of these operations is reachable
through a game RPC, and no auth or worker endpoint exists for them. See
[`services/ops/README.md`](../services/ops/README.md) for the full command, JSON
contract, and privilege boundary.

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
connections use the platform trust store; Caddy obtains and renews the public
certificate as described in [`DEPLOYMENT.md`](DEPLOYMENT.md).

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
- server survival after all clients disconnect,
- every disconnect-grace reservation expiring before a fresh entry,
- a successful rejoin after the grace releases the slots,
- two clients negotiating, staging, and activating the same content version,
- a protocol-2 candidate staying staged while both clients remain connected,
- the real `--client --connect=wss://...` mode joining the server.

Every scenario prints named `PASS`/`FAIL` lines. The script prints
`WSS HARNESS: PASS` or `WSS HARNESS: FAIL (n)` and exits nonzero on failure.
Logs are kept in `build/wss-harness/` for CI uploads.

The class-level gameplay scenarios below plus this process harness are wired
into the full-stack CI gate; run one category or everything with
`./scripts/integration/run.sh --category net` (see
[`INTEGRATION.md`](INTEGRATION.md)).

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

The content reload acceptance test starts the same real server and two clients,
offers a compatible scalar pack through the production negotiation path, proves
both clients and the server publish it only after agreement, and then proves a
protocol-2 pack stays staged with everyone on the previous version:

```sh
godot --headless --path . res://tests/content_sync_smoke.tscn
```

The movement authority acceptance test starts the same real server and drives a
client with delayed, duplicated, and out-of-order commands. It proves the
authoritative body moves, prediction converges without a rendered snap, remote
players interpolate at the intended buffer, the presence roster excludes the
local actor, and position/impossible-movement commands are rejected:

```sh
godot --headless --path . res://tests/movement_authority_smoke.tscn
```

The disconnect-grace acceptance test starts the real server and two real
clients, drops one, reattaches the same actor with the single-use token, proves
the unsafe-position fallback and the ten-second expiry, and checks that the
other client sees exactly one leave and one rejoin:

```sh
godot --headless --path . res://tests/reconnect_grace_smoke.tscn
```

## Out of scope

- Party/social features beyond the teammate presence roster.
- Session refresh inside a running game.
- Automatic respawn or reincarnation without returning to the character menu.
- Monitoring dashboards and alert routing beyond the systemd health timer
  described in [`DEPLOYMENT.md`](DEPLOYMENT.md).
- Rendering a full 3D client world; the client mode exposes prediction and
  presence data to presentation while the headless harness proves the paths.
