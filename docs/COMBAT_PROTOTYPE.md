# Combat Prototype

A playable 3D over-the-shoulder combat arena built to tune the first sword
archetype before the classless skill system exists. Godot **4.7.2** (Forward+).

## Run

```sh
./run.sh
```

The project launches into the [coastal town](TOWN_LEVEL.md) by default. This
document covers the combat prototype, which is still available as the arena
scene:

```sh
./run.sh res://scenes/arena.tscn
```

`run.sh` uses `$HOME/Applications/godot/godot`. Override it with
`GODOT_BIN=/path/to/godot ./run.sh` if the editor lives elsewhere.

## Controls

| Input | Action |
|---|---|
| `WASD` | Move relative to the camera |
| Mouse | Aim the camera and attacks |
| `Space` | Jump; press again in midair for the single air jump |
| `LMB` | Three-hit combo on the ground; one 3D air slash while airborne |
| `Shift` | Press: dodge with i-frames. Hold: sprint after the dodge |
| `1`–`5` | Greatsword weapon skills (see below) |
| `R` | Reload the arena on the death / clear screen |
| `Esc` | Release / recapture the mouse cursor |

## Warrior

| Stat | Value |
|---|---|
| Health | 100 |
| Out-of-combat regen | 10 HP/s after 10 s without dealing or taking damage |
| Walk / sprint | 5.5 / 8.0 m/s |
| Ground jump | ~1.5 m apex |
| Air jump | one per airtime, ~1.2 m additional apex |
| Double jump | ~2.7 m total; resets only on landing |
| Coyote / jump buffer | 0.1 s / 0.1 s |
| Dodge | 4 m over 0.25 s, 0.35 s i-frames, 0.5 s cooldown |
| Light 1 / 2 | 12 / 14 damage, 0.12 / 0.10 / 0.25 s windup / active / recovery |
| Finisher | 35 damage, 0.35 / 0.12 / 0.45 s, 180° arc at 3.2 m, 4 m knockback |
| Dash attack | 25 damage, 8 m over 0.3 s, 1.2 m hit radius, 3 s cooldown |
| Air slash | 12 damage, 2.5 knockback, one per airtime |
| Repulse | 24 damage, 3.2 m radial, 0.18 / 0.12 / 0.30 s |
| Weakening overhead | 20 damage, one target within 2.8 m, +6 s weakness |
| Jump slam | 30 damage, 5.0 × 2.4 m line, 0.25 s up / 0.25 s down |
| Charged sweep | 45 damage, 180° arc at 4.0 m, 0.75 s charge |
| Skill cooldowns | Dash 3 s; other skills 5 s, independent, start on press |

- Lights target the enemy closest to the centre reticle within a 2.4 m front
  sphere, with 0.9 m of aim assist. The finisher hits everything in its 3.2 m
  forward arc.
- The character always faces the camera aim, including while strafing.
- Light attacks allow strafing at 60% walk speed. The finisher is planted.
- Dodge cancels an attack during windup or recovery, never during active damage
  frames. Dodge remains ground-only.
- Combo window is 0.6 s after recovery; attack inputs buffer for 0.3 s.
- The camera yaw pivot sits on the character and the shoulder offset is applied
  to the spring arm, so the character stays anchored to the lower-left of the
  reticle instead of drifting across the screen while turning.
- The player has **no post-hit invulnerability**; every connected enemy swing
  deals damage.
- After **10 seconds** without dealing or taking damage, health regenerates at
  **10 HP/s** until full. Any landed hit — given or received — restarts the
  delay.
- Basic LMB attacks deal damage and knockback but **never stun**. Weapon skills
  are the only attacks that interrupt enemy actions.

### Jump and air slash

- Space jumps. A second press in midair spends the single air jump. The count
  resets on landing and is never refreshed by dashing, so jump and dash stay
  independent cooldowns.
- Walking off a ledge keeps one air jump. A 0.1 s coyote window still treats a
  jump as a ground jump, and a 0.1 s buffer lets a jump pressed just before
  landing fire on touchdown.
- Jump cancels attack windup or recovery, and cancelable skill windup,
  charge, or recovery (matching the dodge rule), but not active damage frames.
  Jump is unavailable during a dash. Sprinting horizontal momentum carries into
  the jump.
- LMB while airborne performs a single air slash per airtime. It aims with the
  full 3D camera direction and uses light-attack damage and knockback, but no
  stun. It resets on landing and applies normal gravity; there is no hover.
- Grounded lights and the finisher stay horizontal. The air slash is the tool
  that reaches enemies above or below the player.

### Dash

- The dash uses the camera forward vector. On the ground its vertical component
  is clamped to zero or upward, so looking down or horizontally produces a flat
  ground dash and looking up launches onto a higher tier.
- In the air the dash follows the full camera direction, including downward
  dives.
- The dash travels 8 m over 0.3 s and uses collide-and-slide: a glancing wall,
  stair lip, or platform edge redirects it, while a head-on wall still blocks
  forward progress. It ends at its normal travel distance.
- Dashes scoop light enemies and carry them to the endpoint at any pitch,
  including upward launches and downward dives. The brute is never carried.
  Carried enemies ride along the dash direction for the whole dash, so they are
  never dropped early regardless of how the dash is aimed. Carried enemies are
  also kept out of arena geometry: a stair ramp lifts the enemy onto the slope, and
  a wall, pillar, or cliff face holds it at its last valid position until the
  dash moves clear, so the endpoint release can never shove it through a wall.

### Vertical combat

- Player and enemy melee attacks use a vertical hit band of ±1.2 m plus a
  line-of-sight ray at strike time. Floors, crates, pillars, and cliffs block
  damage; other characters do not.
- A player who jumps over a swing is missed. Grounded lights and the finisher
  remain horizontal; the 3D air slash is the deliberate cross-tier attack.

### Hit-zone volumes

Every player attack and skill, plus every enemy melee swing, briefly draws a red
3D volume matching its damage area. The shared `HitZone` child owns the mesh,
material, and visibility; gameplay code only configures the shape when the
active window begins. A single volume per actor keeps overlapping fights
readable.

| Attack | Red volume |
|---|---|
| Light 1 / 2 | Chest sphere, 2.4 m, band-clipped, 168.5° front sector |
| Finisher | Chest sphere, 3.2 m, band-clipped, 191.5° front sector |
| Air slash | True 3D spherical cone from the chest, 2.8 m, 130°, not band-clipped |
| Dash | Forward half of the chest 1.2 m contact sphere, band-clipped |
| Repulse | Chest sphere, 3.2 m, band-clipped |
| Overhead | Full chest candidate sphere, 2.8 m, band-clipped |
| Jump slam | 2.4 × 5.0 × 3.0 m box, 0.4 m ahead, band-clipped, impact only |
| Charged sweep | Chest sphere, 4.0 m, band-clipped, 180° front arc |
| Enemy swing | Half-cylinder on the root, `attack_range + 0.45` m, ±1.2 m, 180° |

The light and finisher sector angles come from the same 0.1 / -0.1 dot
thresholds as their hit tests. Skill shapes read the existing `SkillDef` shape
fields, and enemy shapes read `attack_range`, so retuning balance also retunes
the visual. Band clipping uses `vertical_hit_band`: a volume covers where a
target's root can be, not its full body.

The volume is visible only during the attack's `ACTIVE` phase, the slam's
`IMPACT` phase, or the enemy's `ACTIVE` state. It hides during idle, windup,
charge, recovery, stun, carry, and death, including whiffs. Hitstop slows the
active timer, so landed heavy hits naturally hold the volume longer on screen.

The material is unshaded, double-sided, and depth-tested, with a translucent red
fill and brighter rim. Shadows are disabled. There are no collision shapes,
physics bodies, input handling, or gameplay signals; the zone never changes hit
detection. Walls, floors, attackers, and enemies occlude it normally. The air
slash keeps its true 3D cone; every grounded volume is clipped to the vertical
band.

## Weapon skills

The warrior exports one `WeaponSkillSet`. The slot owns the key; the greatsword
set fills all five slots with `SkillDef` resources. The dash has a **3-second**
cooldown; the other four skills have independent **5-second** cooldowns. Every
cooldown starts on press, so an interrupted or whiffed cast still costs it. The
bottom-center hotbar reads the same set and shows each slot's key, code-drawn
glyph, short name, and remaining seconds.

| Key | Skill | Behavior | Damage | Shape | Control | Timings |
|---|---|---|---|---|---|---|
| `1` | Dash | `DASH` | 25 | 8 m dash, 1.2 m contact | 0.8 s release stun, 4 m/s push | 0.3 s travel |
| `2` | Repulse | `RADIAL` | 24 | 360°, 3.2 m | 0.6 s stun, 9 m/s outward | 0.18 / 0.12 / 0.30 s |
| `3` | Overhead | `OVERHEAD` | 20 | one target, 2.8 m, 0.9 m assist | 0.6 s stun, 1.5 m/s push | 0.28 / 0.10 / 0.35 s |
| `4` | Slam | `JUMP_SLAM` | 30 | 5.0 × 2.4 m line, 0.4 m ahead | 0.8 s stun, 7 m/s along line | 0.25 up / 0.25 down / 0.12 / 0.35 s |
| `5` | Charge | `CHARGED_ARC` | 45 | 180° front arc, 4.0 m | 1.0 s stun, 10 m/s push | 0.75 charge / 0.12 / 0.45 s |

All five skills work on the ground and in the air. Repulse, overhead, and
charged sweep plant horizontal movement while gravity continues to apply. Jump
slam drives its own vertical movement: it hops in place on the ground and dives
straight down at 18 m/s when cast airborne. Dash preserves its camera-aimed
travel and light-enemy carry, with the vertical rules above.

Skills have one-way priority over the LMB combo: they interrupt combo windup and
recovery, but never active damage frames. Another skill can interrupt a skill's
windup, charge, or recovery, but not its active or committed frames. Dodge can
cancel the same cancelable skill phases and never refunds the cooldown. Jump can
also cancel those phases, but not a dash. LMB never interrupts a skill, and
skill input during a dodge is ignored.

### Weakness

The weakening overhead applies its damage first, then adds **6 seconds of
weakness**. While weakened, the target takes **double damage** from every
source. Repeated overheads add another 6 seconds without multiplying the
multiplier. The timer decays during stun and while the enemy is carried. A
violet `WEAK 6.0s` billboard label above the health bar shows the remaining
time. Weakness affects the brute normally; the player never gains it.

### Hitstop

| Hit kind | Hitstop |
|---|---|
| `light` | 0.035 s |
| `finisher` | 0.09 s |
| `dash` | 0.06 s |
| `spin` | 0.06 s |
| `overhead` | 0.07 s |
| `slam` | 0.09 s |
| `charged` | 0.11 s |

## Enemies

| Stat | Grunt ×6 | Brute ×1 |
|---|---|---|
| Health | 80 | 320 |
| Move speed | 3.6 | 2.4 |
| Damage | 16 | 40 |
| Attack range | 1.8 | 2.4 |
| Windup / active / recovery | 0.45 / 0.12 / 0.60 s | 0.90 / 0.20 / 1.00 s |
| Stun | weapon skills only | weapon skills only; dash capped at 0.5 s |
| Carried by dash | yes | no |

All enemies telegraph attacks with a yellow flash and raised weapon, act on
independent timers, and share the same state machine.

- Enemies use a runtime-baked navmesh and a `NavigationAgent3D`, so they follow
  stairs and ramps between tiers. The navmesh agent radius accommodates the
  brute.
- An idle enemy aggros when the player is within **10 m true 3D distance** and
  in line of sight. The sight ray goes from the enemy's eye to the player's
  chest; world geometry blocks it, other enemies do not.
- An aggroed enemy gives up after **3 seconds without line of sight**, or when
  the player is more than **15 m from the enemy's post**. It then walks back to
  its post, idles, and re-aggros when the conditions are met again.
- There is no patrol behavior and no shared or group aggro.
- Attacks use the same ±1.2 m vertical band and line-of-sight check as the
  player, so enemies cannot strike through floors, crates, or walls.

## Scenario

A 48×48 m symmetric three-ring stepped arena around a 12×12 m central tower.
The tiers are regular octagons: outer ring at 0 m (about 7 m wide at the
sides), middle ring at 2.2 m (6 m wide), inner ring at 4.5 m (5 m wide), and
the tower at 7 m. Each tier has four stair routes, rotated 45° between tiers so
the ascent zigzags. The stairs are visual steps over a smooth collision ramp.

The player starts on the south outer ring. Two grunts hold the outer ring, three
grunts hold the middle ring, one grunt holds the inner ring, and the brute holds
the tower. Ledges between rings are open for drop-downs. Low crates and stone
blocks (0.8–1.2 m) break sightlines, a few 3 m pillars cut the long lanes, and
18–20 m boundary cliffs plus an invisible 20 m ceiling keep the fight inside.
Kill all seven enemies to show **AREA CLEARED**; death shows **YOU DIED**. Both
freeze the game and accept `R` to reload the scene.

The camera spring arm collides with the generated geometry, so the new tiers do
not put the camera through floors or cliffs.

## Layout

```
project.godot
scenes/town.tscn          # default town level, player, thirteen enemies, HUD
scenes/arena.tscn         # secondary arena, player, seven enemies, HUD
scenes/player.tscn        # over-the-shoulder camera rig + warrior visuals
scenes/enemy.tscn         # shared grunt/brute scene + NavigationAgent3D
scenes/hud.tscn
scripts/level_base.gd     # shared environment/spawn hooks, navmesh, run flow
scripts/town.gd           # coastal site, districts, water kill plane
scripts/building_kit.gd   # house, stall, fountain, tower, pier, tree builders
scripts/blockout_kit.gd   # shared box, cylinder, roof, and ramp primitives
scripts/arena.gd          # octagonal tiers, stairs, cover
scripts/player.gd         # movement, jump, dash, combo, air slash, weapon skills
scripts/enemy.gd          # navmesh chase, awareness, telegraph/strike, stun/carry
scripts/hit_zone.gd       # shared cosmetic red damage-volume mesh and material
scripts/hud.gd            # health, five-slot hotbar, overlays
scripts/skill_def.gd      # pure-data skill definition and behavior enum
scripts/weapon_skill_set.gd
scripts/input_setup.gd    # input actions registered before the scene loads
resources/skills/         # five SkillDefs and the greatsword WeaponSkillSet
tests/town_smoke.tscn     # headless town layout, navmesh, and end-flow checks
tests/combat_smoke.tscn   # headless combat and arena integration checks
tests/flat_arena.tscn     # flat mechanics fixture derived from arena.tscn
```

Weapon balance values live in the `SkillDef` resources. Warrior and enemy base
stats are exported on `player.tscn` / `enemy.tscn`. The brute overrides live on
its instances in the level scenes. Arena ring dimensions, town district
coordinates, and spawn points are named constants in `scripts/arena.gd` and
`scripts/town.gd`.

## Validation

```sh
godot --headless --path . res://tests/combat_smoke.tscn
godot --headless --path . res://tests/town_smoke.tscn
```

The scene-level combat smoke test loads a flat fixture for movement and combat
mechanics, then the real vertical arena for integration. It covers combo
targeting, no-stun basic attacks, the finisher arc, brute stun rules, dash
damage/carry/release, grounded and airborne dash direction, collide-and-slide,
dash cooldown gating, jump height, double-jump reset rules, coyote time, jump
buffering, jump cancels, sprint momentum, air-slash 3D aim and one-per-airtime
gating, vertical hit bands, cover LOS, camera framing across yaw angles,
reticle-based light targeting, dodge i-frames, out-of-combat health regen,
both end screens, every weapon
skill (radial range/stun/push, reticle overhead and weakness, ground and air
slam corridors, charged sweep delay/auto-fire/aim lock), hit-zone node ownership,
visibility timing, cancels and death, representative volume bounds, skill
priority and dodge cancels, the five-slot hotbar, all twelve stair routes,
navmesh baking and
cross-tier pathing, enemy chase across tiers, 10 m LOS aggro, 3 s give-up, 15 m
leash, return-to-post, re-aggro, spawn distribution, and the seven-enemy clear
flow.

The town smoke test covers the safe spawn, fountain animation, all thirteen
enemies and their stats, camera collision, navmesh paths from every leash post
to the plaza and from street level to both tower parapets, the water-free
navmesh, AREA CLEARED, the water death flow, and R reloading the town.

## Deferred

Real models and animations, audio, lock-on, gamepad support, air combo chains,
stamina, skill acquisition/progression, weapon swapping and extra weapon sets,
saving, additional enemy types, and enemy patrol/shared-aggro behavior.
