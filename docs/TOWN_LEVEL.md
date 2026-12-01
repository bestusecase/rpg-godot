# Coastal Town

The project's default level is a seeded coastal town blockout. It is a combat
slice dressed as a settlement: an occupying force holds four districts, and
killing all thirteen enemies shows **AREA CLEARED**. Falling into the harbour
shows **YOU DIED**. Both end screens accept `R` to restart the town in
place without pausing or reloading the shared simulation.

Run it with `./run.sh`. The original arena remains available directly:

```sh
godot --path . res://scenes/arena.tscn
```

## Layout

The site is roughly 110 x 80 m. Land fills the north and east sides, with
stone boundary cliffs closing those edges. Water fills the west and south
edges; the land drops straight into a kill plane, so knockback near the docks
is dangerous. Any body that falls into the harbour dies, including enemies
knocked off a pier, so a shove cannot leave the town permanently uncleared. A
fixed seed (`layout_seed`) drives house placement, size, and palette, plus tree
variation, so the same seed produces the same town.

| Area | Contents |
|---|---|
| Central plaza | Animated fountain, lamps, and the plaza garrison |
| Market street | Nine awned stalls and three grunts, one posted forward as a scout |
| Training yard | Three-sided practice yard, friendly blob, and three refilling dummies |
| Towers | Two 8.5 m towers with exterior switchback stairs to parapets |
| Docks | Two piers over the water, two grunts, and a brute |
| Fields | Tree strip, crop rows, two grunts, and a brute |
| Streets | Thirty pastel and terracotta houses with prism roofs |

The player spawns at the east gate, 18 m from the nearest enemy and well clear
of the water. One market grunt is posted forward on the east approach as the
first fight; the other two hold the stall street together.

North of the spawn is a three-sided training yard with a friendly blob and
three static dummies. The dummies keep a health bar that drains under attack
and refills at zero; they are not part of the occupying force, never attack,
and are always available.

## Occupying force

| District | Grunts | Brutes | Posts |
|---|---|---|---|
| Plaza | 3 | 1 | Around the fountain |
| Market | 3 | 0 | One forward scout, two along the stall street |
| Docks | 2 | 1 | Piers and waterfront |
| Fields | 2 | 1 | Tree strip |
| **Total** | **10** | **3** | 13 leashed posts |

Grunts and brutes keep the arena's stats, attack timings, stun rules, and
carry rules, resolved from the validated `grunt` and `brute` content IDs. Each
enemy is leashed to the position where it spawned.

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
- `scripts/town.gd` builds the ground, water, cliffs, districts, and spawn
  layout, including the three-sided training yard north of the east-gate
  spawn. It also animates the fountain water and runs the water kill check
  against the player and enemy slots.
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
godot --headless --path . res://tests/combat_smoke.tscn
```

The town smoke test covers a clean headless load, the safe spawn, the fountain
animation, all thirteen enemies and their stats, the blob and three refilling
dummies, camera collision at a house wall, navmesh paths from every leash post
to the plaza, navmesh paths from
street level to both tower parapets, the absence of walkable navmesh in the
water, AREA CLEARED on a full clear, YOU DIED after falling into the harbour,
the zero-player headless tick/reset path, and R restarting the town
in place without a pause.
