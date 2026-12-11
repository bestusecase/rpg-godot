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
| Town rules | `scripts/town.gd` | Coastal geometry, content-driven spawn placement, fountain animation, harbour kill plane |
| Arena rules | `scripts/arena.gd` | Tier geometry, spawn layout |
| Local client | `scripts/client/local_presentation.gd` | HUD wiring, end overlay, client-local hitstop, mouse capture, `R` reset |
| Player actor | `scripts/player.gd` | CharacterBody integration, health/regen, collision, camera and aim point, HitZone host, visual-node host, actor signals, intent sampling |
| Player runtime | `scripts/player_move_set.gd` | Combo, finisher, air slash, jump/coyote/buffer, dodge, weapon-slot selection and unarmed profile, skill casting, storm aiming, cooldowns, cancel/priority matrix |
| Skill cast | `scripts/skill_cast.gd` | Shared skill phase machine and the handler table covering every `SkillDef.Behavior` |
| Storm aim | `scripts/storm_aim.gd` | Aiming mode, floor search, marker lifecycle, confirmation, cancellation, cooldown spending |
| Target policy | `scripts/target_picker.gd` | Candidate enemies, alive filtering, aim assist, vertical band, line of sight (shape queries stay in `HitZone`) |
| Player feedback | `scripts/player_feedback.gd` | Flash, camera shake, weapon tweens, visual facing, driven by move-set events |
| Combat seam | `scripts/actor_intent.gd`, `scripts/actor_locomotion.gd`, `scripts/combat_snapshot.gd` | Per-tick input value, per-tick locomotion request, and the read-only combat snapshot |
| Enemy body | `scripts/enemy.gd` | Collision, health, the `HitZone` host, visual-node hosting, actor signals, tunables, summon links, and the read-only snapshot entry point |
| Enemy action | `scripts/enemy_action.gd` | Windup/active/recovery timeline, attack cooldown, stun, carry, strikes, arrows, orbs, and projectile bookkeeping |
| Enemy awareness | `scripts/enemy_awareness.gd` | Aggro, first-attacker claim, deterministic acquisition, line-of-sight give-up, return-to-post, and melee/archer/summoner chase policy |
| Enemy presentation | `scripts/enemy_presentation.gd` | Health bar, weakness label, body/weapon materials, telegraph flash, weapon tween, and visual facing |
| Enemy snapshot | `scripts/enemy_snapshot.gd` | Read-only awareness, action, weakness, carry, health-bar, and telegraph view (fresh copy) |

`LevelSimulation` never reads the HUD, never pauses the scene tree, and never
reloads a scene. The player actor samples one `ActorIntent` per physics tick
and the private `PlayerMoveSet` returns every decision as domain state or a
locomotion request, so a headless or future server body can reuse the same
combat runtime without camera nodes, local input, or presentation.
The enemy body follows the same split: `EnemyAction` runs the attack timeline,
`EnemyAwareness` owns perception and chase policy, and `EnemyPresentation` owns
the health bar, weakness label, materials, and weapon tween. Tests observe the
read-only `EnemySnapshot` and drive deterministic scenarios through narrow
staging verbs (`stage_at_post`, `force_target`, `force_state`,
`force_attack_ready`, and `advance_awareness`) instead of private fields.
`LevelSimulation` also emits `run_ended(outcome, title, color)` and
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
- In the online client the same enemy body is spawned presentation-only
  (`spawn_presentation_enemy`: no physics, AI, or collision). The client
  presents the server's replicated action state, health, and death on it and
  rebinds its tunables on live content activation; the server keeps all combat
  decisions (see [`NETWORKING.md`](NETWORKING.md)).
- `request_summon(summoner)` is the single summon entry point. It enforces the
  per-summoner cap from tunables, names minions uniquely for the run, snaps them
  beside the summoner onto the navmesh, and reuses `spawn_enemy`. Summoned bodies
  carry a `summon_owner` reference, count toward the clear, and are removed by
  reset along with every other actor.
- The simulation loads the checked-in pack through the same validator as the
  deploy worker, server, and client. If validation fails, no actor spawns from
  guessed defaults and the validation errors are logged.
- The initial level spawn pass records the authored enemy roster (slot index,
  content ID, and post). `summon` and later test spawns are excluded, so a timed
  respawn restores exactly the current placed roster instead of a hard-coded
  archetype count. The town roster and co-op entry posts come from the live
  `TownSpawnLayout` (`coastal_town_spawns`); each slot names an existing enemy
  content ID and a named anchor from the deploy-only `TownPosts` table.
  Validation rejects a dangling enemy ID, an unknown post, or a duplicate slot
  before a single body spawns.
- Enemy death removes the enemy from the active slot array immediately, even
  while the corpse finishes its short visual tween.
- Player death removes the body from the active player slots but keeps the
  character, lease, and roster slot. Local play and a dedicated co-op server
  share the temporary-death rule: the town keeps simulating, the dying client
  gets the respawn screen, and a validated waypoint returns the same character
  with full health and brief spawn protection (see [`NETWORKING.md`](NETWORKING.md)).
  Both modes share one cooldown-progress rule: the dying body's durable state
  (`PlayerCharacter.capture_death_state`, equipped items via
  `capture_equipment_ids`) is captured at the moment of death with absolute
  skill-cooldown and dodge deadlines, then applied to the respawned body. The
  dead time therefore counts: cooldowns and dodge recharge have advanced, and
  nothing is frozen or restored stale. The weapon, loadout, and cosmetics return
  as they were; health and placement are always the respawn's.
- On a dedicated server, `GameServer` assigns every player, enemy, arrow, and
  storm a stable `actor_id` and replicates them in world state, reliable actor
  events, and snapshots. The simulation itself never depends on network IDs;
  see [`NETWORKING.md`](NETWORKING.md).
- Bow skill casts and Arrow Storm zones always run on the authoritative body,
  including cooldowns, dodge charges, the Charged Shot charge phase, storm
  ticks, damage, status effects, lifetime, and cleanup. The online client keeps
  aim/storm-aim local for responsiveness, mirrors cooldown/charge data from the
  actor record, and renders the same replicated zone plus cosmetic falling
  arrows; it never resolves a cast, tick, or damage value.
- The greatsword kit runs on the same authoritative body. Dash, Repulse,
  Overhead, Jump Slam, and Charged Sweep apply their local damage, timing,
  weakness, stun, knockback, and carry rules only on the server. Enemy actor
  records carry a `status` view (`weakness_ms`, `stun_ms`, `knockback`,
  `carried`, `carrier`) so every client sees the same displacement and status.
  `EnemyAction` stays the single owner of stun and carry; player bodies reject
  non-enemy carry targets, so players can never carry other players.
- A restored character body replays offline progression before it spawns.
  `PlayerCharacter.apply_persistent_state` receives the absolute server time,
  keeps skill cooldowns and the dodge gate at their stored deadlines, refills
  every dodge charge whose interval elapsed, and regenerates health with the
  same out-of-combat delay and rate as live tick. Durable deadlines come from
  `ServerClock`, never from process-uptime ticks, so they survive a restart;
  see [Offline progression](NETWORKING.md#offline-progression).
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


## Live content updates

`LevelSimulation` owns a `RuntimeContentApplier`. Player slots, enemy slots,
HUD hotbars, arrows, and storms bind to it by stable runtime key and stable
content ID, never by node path or instance ID. `stage_content_update(path)`
validates a candidate off to the side. At the start of the next physics step
the applier publishes it if every affected body is between actions; an
in-flight attack, skill cast, storm aim, or enemy action leaves the candidate
pending so the action finishes with its old values.

A compatible scalar update rebinds the same stable IDs and preserves health
ratios, skill-cooldown progress, dodge progress, and every state machine phase.
New stable IDs affect only new spawns. A removed or type-changed ID that a live
body still uses is quarantined on that binding while the rest of the candidate
applies atomically; new spawns lose the ID, and the retained old resource is
released only after the dependent body leaves the world. Temporary deferred
updates never reload the scene, replace the navmesh, or pause the tree.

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
- On the dedicated server, the clear starts one shared deadline.
  `GameServer` owns the absolute `ServerClock` timestamp, keeps the world
  ticking, and calls `respawn_cleared_enemies()` in place on expiry. No scene,
  player, navmesh, or simulation tick is reset. The respawn prefers each
  authored post and searches nearby navmesh points when an active player or an
  earlier respawn occupies it. The countdown length, the post-respawn cooldown,
  and the safe player distance come from the live `TownRules` resource
  (`coastal_town_rules`); geometry and navigation remain deploy-only.
- When a town store is configured, the phase, absolute deadline, and every
  roster slot's alive/health state are written transactionally through the auth
  service. A restart restores that document in place: a running countdown keeps
  its original deadline, and an already-elapsed deadline respawns the full
  roster immediately at safe posts. Actor IDs and live positions are runtime
  values and are not persisted.
- A player death never sets a run outcome. Local and online presentation both
  go through `DeathPresentation`: the shared red death screen with a labelled,
  icon-bearing, focused Respawn button; Respawn opens the live top-down map
  with waypoint pins, and `Esc` or Back closes the map back to the death screen
  without respawning; the dying client chooses a content waypoint and the
  same character respawns at full health. Only the dying client gets the death
  message while the town and every other player keep running.
- Death or clear during an in-flight hitstop cancels that hitstop; the visible
  world keeps running at normal speed.
- The world keeps ticking after a clear. Only the client overlays change.
- `R` while the run is cleared calls `reset()`: actors are freed and respawned,
  geometry and navmesh stay, and the HUD rebinds to the new player.
