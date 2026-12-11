# Coastal Town

The project's default level is a seeded coastal town blockout. It is a combat
slice dressed as a settlement: an occupying force holds four district
identities, and killing all fifteen enemies shows **AREA CLEARED**. Falling into
the harbour shows **YOU DIED**. Both end screens accept `R` to restart the town
in place without pausing or reloading the shared simulation.

Online, the dedicated server owns one shared clear countdown. Every client sees
the same deadline, a reconnect keeps the remaining time, and the authored roster
respawns in place at safe posts away from active players. The countdown length,
the post-respawn cooldown, and the respawn safe distance are live content
(`town_rules`); the enemy roster and its posts are live content too
(`town_spawn_layout`). The countdown and roster slots travel in the versioned
town snapshot described in [`NETWORKING.md`](NETWORKING.md). That timeline is
also durable: the cleared state, enemy health, and absolute deadline are written
through the auth service to SQLite and restored in place across a server
restart. Local play keeps the immediate AREA CLEARED overlay and `R` restart.

Run it with `./run.sh`. The original arena remains available directly:

```sh
godot --path . res://scenes/arena.tscn
```

## Layout

The site is roughly 110 x 80 m. Land fills the north and east sides, with
stone boundary cliffs closing those edges. Water fills the west and south
edges; the land drops straight into a kill plane, so knockback near the docks
is dangerous. Any body that falls into the harbour dies, including enemies
knocked off a pier, so a shove cannot leave the town permanently uncleared. On
the dedicated server the harbour kill plane kills only the falling player: the
town and every other player keep simulating, and only that player receives the
temporary death menu (the same red screen, Respawn button, waypoint map, and
`Esc`/Back behaviour as local play). A fixed seed (`layout_seed`) drives house placement, size,
and palette, plus tree variation, so the same seed produces the same town.

| Area | Contents |
|---|---|
| Central plaza | Animated fountain, lamps, and the summoner boss with two grunts |
| Market street | Nine awned stalls, two dagger skirmishers, one archer, and one grunt |
| Training yard | Three-sided practice yard, friendly blob, and three refilling dummies |
| Towers | Two 8.5 m towers with exterior switchback stairs to parapets |
| Docks | Two piers over the water, an archer, two grunts, and a brute |
| Fields | Tree strip, crop rows, an archer, a dagger skirmisher, a grunt, and a brute |
| Streets | Thirty pastel and terracotta houses with prism roofs |

The player spawns at the east gate, 18 m from the nearest enemy and well clear
of the water. A market dagger skirmisher is posted forward on the east approach
as the first fight; the rest of the market mixes a second dagger, an archer, and
a grunt. The four co-op entry posts around that point are also the fallback for
a reconnect whose saved position is no longer safe: water, the harbour kill
plane, out-of-bounds points, occupied ground, and mid-air positions all fall
back to the authoritative slot spawn.

Those entry posts and every enemy post are named deploy-time anchors in
`scripts/town_posts.gd`. The live spawn layout
(`resources/town/coastal_town_spawns.tres`) chooses which named anchor each
player entry and each enemy slot uses, but it cannot author a coordinate. A
content pack therefore re-posts the occupying force and re-shuffles co-op entries
without reshaping the town, moving collision, or rewriting the navmesh.

North of the spawn is a three-sided training yard with a friendly blob and
three static dummies. The dummies keep a health bar that drains under attack
and refills at zero; they are not part of the occupying force, never attack,
and are always available.

## Occupying force

| District | Grunts | Brutes | Daggers | Archers | Summoners | Posts |
|---|---|---|---|---|---|---|
| Plaza | 2 | 0 | 0 | 0 | 1 | Around the fountain |
| Market | 1 | 0 | 2 | 1 | 0 | Forward scout and stall street |
| Docks | 2 | 1 | 0 | 1 | 0 | Piers, waterfront, and cargo lane |
| Fields | 1 | 1 | 1 | 1 | 0 | Tree strip and crop rows |
| **Total** | **6** | **2** | **3** | **3** | **1** | **15 posts** |

The checked-in layout uses slot indexes `0..14` in that order and names the
anchors `plaza_summoner`, `plaza_grunt_west`, `plaza_grunt_east`,
`market_forward_scout`, `market_stall_street`, `market_archer`, `market_grunt`,
`docks_waterfront`, `docks_pier_west`, `docks_pier_east`,
`docks_cargo_lane`, `fields_archer`, `fields_dagger`, `fields_tree_strip`, and
`fields_crop_rows`. Slot index is the identity the town snapshot and the durable
`town_timeline` document use, so renumbering a slot is a structural change.
Validation rejects a duplicate slot, an unknown post, and a dangling enemy
content ID before the pack can activate.

Every enemy reads its stats, awareness timings, behaviour, and procedural props
from a validated stable-ID `EnemyTunables` resource (`grunt`, `brute`, `dagger`,
`archer`, `summoner`). There is no hard post leash: an engaged enemy keeps
chasing while it has line of sight and gives up only after three seconds without
it. The summoner flees rather than melees, summons a dagger skirmisher every five
seconds while engaged up to four living minions, and lobs slow orbs between
summons. Its minion archetype is content: the summoner tunables name it through
`summon_enemy_id`, and validation rejects a dangling ID.

The clear countdown, post-respawn cooldown, and respawn safe distance come from
the live `TownRules` resource (`coastal_town_rules`), not from server code. The
checked-in values are 60 s, 10 s, and 6 m. Surviving minions count toward the clear and remain after the summoner
dies. A reset removes every summoned body and restores the initial roster.

## Architecture

- `scripts/simulation/level_simulation.gd` is the authoritative shared
  simulation. It owns environment construction and tuning, geometry and spawn
  hooks, player and enemy slots, post capture, runtime navmesh baking,
  enemy-clear tracking, deaths, and world ticking. It has no HUD, hitstop, or
  local-input dependency; server-owned player slots disable the body's local
  camera/input rig.
- `scripts/client/local_presentation.gd` is the local client adapter. It wires
  the HUD, shows end overlays, applies client-local hitstop, owns mouse capture,
  and turns `R` into an in-place simulation reset.
- `scripts/town.gd` builds the ground, water, cliffs, districts, and the
  three-sided training yard north of the east-gate spawn. It resolves the live
  spawn layout to place players and enemies on named posts, animates the
  fountain water, and runs the water kill check against the player and enemy
  slots. `scripts/town_posts.gd` owns the deploy-time anchor coordinates, and
  `scripts/town_rules.gd` owns the town timing values content can tune.
- `scripts/enemy.gd` is the enemy body. `scripts/enemy_action.gd` runs the
  attack timeline, `scripts/enemy_awareness.gd` owns perception and chase
  policy, and `scripts/enemy_presentation.gd` owns the health bar, weakness
  label, materials, and weapon tween. `scripts/enemy_snapshot.gd` is the
  read-only observation surface used by tests.
- `scripts/friendly_blob.gd` is the non-combat spawn mascot and its billboarded
  speech bubble. `scripts/training_dummy.gd` extends the enemy body with a
  static, non-hostile, refilling practice target.
- See [`SIMULATION.md`](SIMULATION.md) for the simulation/presentation seam and
  the headless zero-player workflow.
- `scripts/building_kit.gd` composes reusable builders for houses, stalls,
  fountains, towers, piers, and trees.
- `scripts/blockout_kit.gd` provides the shared box, cylinder, roof-prism, and
  ramp primitives used by the arena and the building kit.
- Buildings, stairs, piers, tree trunks, stalls, and cliffs join the
  `nav_geometry` group. Water meshes have no collision and never join it.
- The camera spring arm now carries a sphere shape, so it stops at walls and
  roofs instead of clipping through them. The player body is on layer 2 while
  the spring arm only probes layer 1, so it never collides with the player.

## Validation

```sh
godot --headless --path . res://tests/town_smoke.tscn
godot --headless --path . res://tests/town_clear_smoke.tscn
godot --headless --path . res://tests/town_persistence_smoke.tscn
godot --headless --path . res://tests/combat_smoke.tscn
godot --headless --path . res://tests/reconnect_grace_smoke.tscn
```

The town smoke test covers a clean headless load, the safe spawn, the fountain
animation, the fifteen-enemy roster and its district composition, procedural
archetype props, archer kiting/telegraph/cover, dagger pressure and durability,
the summoner cap and orb pressure, summoned minions counting toward the clear,
the blob and three refilling dummies, camera collision at a house wall, navmesh
paths from every post to the plaza, navmesh paths from
street level to both tower parapets, the absence of walkable navmesh in the
water, AREA CLEARED on a full clear, YOU DIED after falling into the harbour,
the zero-player headless tick/reset path, and R restarting the town
in place without a pause.

The town clear scenario runs the real `GameServer` and two real clients. It
proves the shared one-minute deadline reaches both clients, survives a token
reconnect without restarting, keeps the world ticking and cleared, respawns the
current authored roster in place, keeps every respawn on valid ground away from
active players, and round-trips the versioned deadline and enemy slots.

The town persistence scenario restarts the real server against the same durable
timeline store repeatedly. It proves a partial-damage roster survives with its
health, a cleared town restores the original absolute deadline and remaining
time, and a deadline that elapsed while the server was down respawns the whole
roster immediately on valid posts away from an active player, without resetting
the timer or reloading the scene.
