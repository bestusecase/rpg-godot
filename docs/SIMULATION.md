# Simulation and presentation

The town and arena share one authoritative simulation. Local play and the
dedicated server run the same world rules and actor slots. Local play adds the
presentation adapter. The player body still carries its local camera and input
rig for local play; `local_control = false` disables every local input read for
server-owned slots, and a replicated `PlayerInputState` supplies the same
movement, look, jump, dodge, sprint, attack, and skill verbs from the sequenced
client command stream. The headless server bootstrap, WSS handshake, input
authority, prediction, and channel contract live in
[`NETWORKING.md`](NETWORKING.md).

## Seam

| Layer | Script | Owns |
| --- | --- | --- |
| Simulation | `scripts/simulation/level_simulation.gd` | Environment and geometry hooks, navmesh bake, player slots, enemy slots, world tick, environmental death, enemy clear state, run outcome |
| Town rules | `scripts/town.gd` | Coastal geometry, spawn layout, fountain animation, harbour kill plane |
| Arena rules | `scripts/arena.gd` | Tier geometry, spawn layout |
| Local client | `scripts/client/local_presentation.gd` | HUD wiring, end overlay, client-local hitstop, mouse capture, `R` reset |
| Player actor | `scripts/player.gd` | CharacterBody integration, health/regen, collision, camera and aim point, HitZone host, visual-node host, actor signals, intent sampling |
| Player runtime | `scripts/player_move_set.gd` | Combo, finisher, air slash, jump/coyote/buffer, dodge, weapon swap and loadout, skill casting, storm aiming, cooldowns, cancel/priority matrix |
| Skill cast | `scripts/skill_cast.gd` | Shared skill phase machine and the handler table covering every `SkillDef.Behavior` |
| Storm aim | `scripts/storm_aim.gd` | Aiming mode, floor search, marker lifecycle, confirmation, cancellation, cooldown spending |
| Target policy | `scripts/target_picker.gd` | Candidate enemies, alive filtering, aim assist, vertical band, line of sight (shape queries stay in `HitZone`) |
| Player feedback | `scripts/player_feedback.gd` | Flash, camera shake, weapon tweens, visual facing, driven by move-set events |
| Combat seam | `scripts/actor_intent.gd`, `scripts/actor_locomotion.gd`, `scripts/combat_snapshot.gd` | Per-tick input value, per-tick locomotion request, and the read-only combat snapshot |
| Enemy body | `scripts/enemy.gd`, `scripts/enemy_snapshot.gd` | Collision, health, awareness/action state, telegraph, strike, carry, and a read-only enemy snapshot |

`LevelSimulation` never reads the HUD, never pauses the scene tree, and never
reloads a scene. The player actor samples one `ActorIntent` per physics tick
and the private `PlayerMoveSet` returns every decision as domain state or a
locomotion request, so a headless or future server body can reuse the same
combat runtime without camera nodes, local input, or presentation. It emits `run_ended(outcome, title, color)` and
`run_reset`. The local adapter turns those into an overlay and a fresh HUD bind.

## Actor slots

- `spawn_player_slot(slot_id, position, local_control)` creates a player body.
  A headless server sets `local_control` to false: camera capture, mouse
  actions, movement, jump, dodge, attack, and skill inputs are all disabled.
  `GameServer` attaches that slot's `PlayerInputState`, so the same body ticks
  gravity, collisions, cooldowns, and regeneration while its control verbs come
  only from validated client commands.
- `spawn_enemy(name, position, tunables_id)` creates any enemy archetype from
  the shared scene and resolves its stats, awareness timings, behaviour, ranged
  numbers, and presentation from the validated stable ID (`grunt`, `brute`,
  `dagger`, `archer`, or `summoner`). It defaults to `grunt`, so simple call
  sites keep their meaning. Placed and summoned enemies both use this single
  path, so spawn signals, death tracking, replication, slot bookkeeping, and the
  remaining-enemy count stay uniform.
- `request_summon(summoner)` is the single summon entry point. It enforces the
  per-summoner cap from tunables, names minions uniquely for the run, snaps them
  beside the summoner onto the navmesh, and reuses `spawn_enemy`. Summoned bodies
  carry a `summon_owner` reference, count toward the clear, and are removed by
  reset along with every other actor.
- The simulation loads the checked-in pack through the same validator as the
  deploy worker, server, and client. If validation fails, no actor spawns from
  guessed defaults and the validation errors are logged.
- Enemy death removes the enemy from the active slot array immediately, even
  while the corpse finishes its short visual tween.
- Player death removes the body from the active player slots and run logic. Local
  play leaves the corpse node in the scene for the presentation layer until
  reset. A dedicated co-op server treats the death as temporary: it removes the
  dead actor for every client, keeps the session/character alive, and owns the
  respawn or replacement placement (see [`NETWORKING.md`](NETWORKING.md)).
- On a dedicated server, `GameServer` assigns every player, enemy, arrow, and
  storm a stable `actor_id` and replicates them in world state, reliable actor
  events, and snapshots. The simulation itself never depends on network IDs;
  see [`NETWORKING.md`](NETWORKING.md).
- Enemy targeting only considers player bodies whose `targetable` flag is set
  and that are alive and in the tree. Acquisition is deterministic by stable
  player slot. The first player who damages an enemy claims it; a brief
  line-of-sight interruption is held, and only after more than three seconds
  without sight does the enemy retarget another visible player or return to its
  post. Detaching a player sets `targetable = false` and latches `invulnerable`
  before the body leaves the tree, so a disconnected body is never a live target
  and a same-frame hit cannot damage it. The reconnect grace then keeps the
  admission slot and stable actor ID reserved without a body in the world.
- `is_safe_reconnect_position(position, slot)` validates a saved reconnect
  position before a character reattaches. It requires a finite point, a level
  hazard/bounds check, at least `RECONNECT_MIN_PLAYER_SEPARATION` from every
  other player, and standable ground under the point. Levels override the
  hazard hook; the town rejects the harbour kill plane and anything outside the
  playable footprint.


## Headless zero-player workflow

Set `spawn_local_player = false` before adding a `town.gd` node, or instantiate
it directly:

```gdscript
var sim = load("res://scripts/town.gd").new()
sim.spawn_local_player = false
add_child(sim)
await get_tree().process_frame
sim.simulation_ticks # advances without a client
sim.reset()          # replaces actors in place; no HUD or camera required
```

`tests/town_smoke.tscn` exercises this path every run.

## Run outcomes

- Clearing every enemy sets `run_outcome = "clear"` and emits `run_ended`.
- The last living player dying sets `run_outcome = "death"` and emits
  `run_ended`. A co-op world keeps running while another slot is alive. A
  dedicated server disables the last-death run outcome so every death is
  temporary and the town keeps simulating; only the dying client gets the
  death menu.
- Death or clear during an in-flight hitstop cancels that hitstop; the visible
  world keeps running at normal speed.
- The world keeps ticking after both outcomes. Only the client overlays change.
- `R` while the run is ended calls `reset()`: actors are freed and respawned,
  geometry and navmesh stay, and the HUD rebinds to the new player.
