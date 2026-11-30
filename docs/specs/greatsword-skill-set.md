# Greatsword basic skill set and cooldown hotbar

## Problem Statement

The combat prototype has only one weapon skill: the dash attack on key `1`,
with a single cooldown bar tucked into the bottom-right corner. The greatsword
archetype is supposed to be a fast, swarm-capable weapon, but there is no basic
move set to play or tune. There is no radial crowd control, no single-target
weakening strike, no aerial slam, and no charged sweep. The player also cannot
see the state of more than one weapon skill at a time.

This blocks the next round of combat playtesting and gives future weapon
swapping no data-driven foundation: skills are currently hardcoded into the
player controller around one special-purpose dash state.

## Solution

Ship the greatsword's basic five-skill move set:

| Input | Skill |
|---|---|
| `1` | Dash attack |
| `2` | 360° repulse |
| `3` | Weakening overhead |
| `4` | Jump slam (airborne: dive slam) |
| `5` | Charged sweep |

All five skills have independent cooldowns and are backed by `SkillDef`
resources grouped into a `WeaponSkillSet` assigned to the player. The dash uses
**3 seconds** after the verticality pass; the other four use **5 seconds**. The
HUD reads the same set and renders a bottom-center hotbar of five square slots,
each showing its key, glyph, and remaining cooldown.

The existing dash attack keeps its behavior. The other four skills are new.
The overhead introduces an additive **weakness** debuff that doubles all
incoming damage. A generic skill state replaces the special-purpose dash
state, with one-way skill priority, dodge cancels, and cooldown consumption
that survives every interrupt.

## User Stories

1. As a player, I want keys `1`–`5` to activate the five greatsword skills, so
   that I can use the full basic move set without opening a menu.
2. As a player, I want each skill to have its own cooldown (3 seconds for the
   dash, 5 seconds for the others), so that I can rotate different skills
   instead of waiting on one shared timer.
3. As a player, I want every cooldown to start on press, so that the timing is
   predictable even when an attack is interrupted or whiffs.
4. As a player, I want interrupted skills to keep their cooldown, so that
   cancelling is a tactical choice rather than a free reset.
5. As a player, I want a square icon for each skill at the bottom center, so
   that I can see my whole loadout at a glance.
6. As a player, I want each icon to show its remaining cooldown in seconds, so
   that I know when a skill is ready without counting in my head.
7. As a player, I want ready skills to look different from cooling skills, so
   that I can read the bar during combat.
8. As a player, I want the key number in each slot, so that I can learn the
   bindings quickly.
9. As a player, I want a short skill name under each square, so that I can tell
   similar icons apart while learning.
10. As a player, I want empty slots when a weapon has fewer than five skills, so
    that the bar layout stays stable across weapons.
11. As a player, I want the old bottom-right dash bar removed, so that the HUD
    does not show the same cooldown twice.
12. As a player, I want dash attack to keep its existing 8 m camera-aimed
    behavior, so that the mobility I already learned still works.
13. As a player, I want dash attack to work on the ground and in the air, so
    that I can reposition vertically.
14. As a player, I want dash attack to scoop up light enemies and release them
    at the endpoint, so that it feels like an engaging tool rather than a plain
    damage line.
15. As a player, I want the brute to be immune to being carried, so that heavy
    enemies keep their identity.
16. As a player, I want repulse to hit every enemy around me, including behind
    me, so that I can escape a swarm.
17. As a player, I want repulse to push enemies away and stun them, so that I
    create space to recover.
18. As a player, I want repulse to damage and stun the brute without moving it,
    so that the brute remains an anchor enemy.
19. As a player, I want the overhead to hit exactly one reticle-assisted target,
    so that I can pick out a priority enemy inside a crowd.
20. As a player, I want the overhead to apply weakness after its own damage, so
    that the first hit is normal and follow-up hits are doubled.
21. As a player, I want repeated overheads to extend weakness by 6 seconds each,
    so that I can maintain the debuff on a tough target.
22. As a player, I want a visible `WEAK` timer above the enemy, so that I know
    when the debuff is about to expire.
23. As a player, I want weakness to affect the brute normally, so that the
    debuff is useful against every enemy type.
24. As a player, I want the overhead to whiff and still consume its cooldown
    when nothing is in range, so that aiming and timing matter.
25. As a player, I want jump slam to hop in place and slam a forward line on the
    ground, so that I have a committed area attack.
26. As a player, I want jump slam used in the air to dive straight down without
    an upward launch, so that I can end airtime with an attack.
27. As a player, I want the slam line locked to the camera direction at press,
    so that the attack direction is readable and cannot be steered mid-flight.
28. As a player, I want charged sweep to auto-fire after its charge, so that I
    do not need a second input.
29. As a player, I want camera aim to stay live during the charge, so that I can
    adjust the sweep before it fires.
30. As a player, I want the sweep direction to lock when the active frame begins,
    so that the hit matches the final aim.
31. As a player, I want the sweep to hit a wide front arc, so that it clears
    groups in front of me.
32. As a player, I want skills to interrupt my LMB combo during windup or
    recovery but not during active damage frames, so that skills have priority
    without breaking commitments.
33. As a player, I want skills to interrupt other skills during windup, charge,
    or recovery but not during active or committed frames, so that chaining feels
    responsive.
34. As a player, I want dodge to cancel skill windup, charge, and recovery but
    never active or committed frames, so that I can evade without skipping the
    dangerous part of a skill.
35. As a player, I want LMB input not to interrupt a skill, so that skill
    priority is one-way and predictable.
36. As a player, I want skill input during a dodge to be ignored, so that dodge
    remains a clean defensive commitment.
37. As a player, I want all five skills usable in the air, so that combat and
    movement combine.
38. As a player, I want the LMB combo to remain ground-only, so that the
    existing combo rules do not change.
39. As a player, I want my character to face the camera aim on cast, so that
    attacks go where I am looking.
40. As a player, I want the charged sweep to keep turning with the camera during
    its charge, so that the visual matches the live aim.
41. As a player, I want stationary skills to plant my horizontal movement while
    gravity still applies in the air, so that casts feel grounded without
    freezing me midair.
42. As a player, I want jump slam to drive its own vertical movement, so that
    the hop and dive are reliable.
43. As a player, I want death to cancel my active skill and release carried
    enemies, so that the death state is clean and no enemy is left attached.
44. As a player, I want hitstop scaled to the weight of each skill, so that
    heavy hits feel heavier.
45. As a combat designer, I want each skill defined as data, so that I can tune
    damage, range, stun, and timings without editing behavior code.
46. As a combat designer, I want a weapon skill set resource, so that a future
    weapon swap can replace the whole bar with one assignment.
47. As a combat designer, I want cooldown and phase state on the player rather
    than in the resources, so that shared skill definitions stay immutable.
48. As a future player with a different weapon, I want the HUD to read my
    equipped set, so that the bar works without hardcoded greatsword data.
49. As a tester, I want the headless smoke suite to cover each skill's hit
    shape, cooldown, and interrupt rules, so that regressions are caught without
    a manual playtest.
50. As a maintainer, I want the controls text and combat documentation updated,
    so that the prototype remains discoverable and accurate.

## Implementation Decisions

### Skill data model

Introduce a pure-data `SkillDef` resource with a behavior enum:

```gdscript
enum Behavior {
    DASH,
    RADIAL,
    OVERHEAD,
    JUMP_SLAM,
    CHARGED_ARC,
}
```

Resources hold **no runtime state**. Cooldowns, phase timers, hit IDs, and
targets live on the player.

| Group | Fields | Decisions |
|---|---|---|
| Identity | `id`, `display_name`, `color`, `behavior` | Stable `StringName` id, human-readable name, slot accent/glyph color, behavior switch |
| Cooldown | `cooldown` | Default 5.0 s |
| Hit | `damage`, `hit_kind`, `stun_time`, `knockback_speed`, `weakness_duration` | Base damage before weakness; hitstop/feedback key; enemy stun; flat push away from the player; seconds added on hit |
| Shape | `range`, `radius`, `arc_degrees`, `aim_assist_radius`, `line_length`, `line_width`, `line_offset` | Single-target/arc reach; radial reach; front arc width (default 180°); reticle assist (default 0.9 m); slam corridor dimensions and gap |
| Timing | `windup_time`, `active_time`, `recovery_time`, `charge_time` | Phase durations; charge is the charged-sweep windup |
| Dash | `dash_distance`, `dash_duration`, `dash_hit_radius`, `dash_release_stun` | Defaults preserve the existing 8 m / 0.3 s / 1.2 m / 0.8 s dash |
| Slam | `hop_height`, `hop_up_time`, `hop_down_time`, `dive_speed` | Defaults 1.4 m, 0.25 s, 0.25 s, 18 m/s |

A `WeaponSkillSet` resource holds a display name and an ordered
`Array[SkillDef]`. Index 0 is slot 1, index 1 is slot 2, and so on. A null entry
draws an empty hotbar slot and is ignored by input. The player exports one
`WeaponSkillSet`; the HUD reads the same resource and does not hardcode names,
colors, or glyphs.

Ship five skill resources and one greatsword set resource. All skill resources
use the same `SkillDef` script; there are no per-skill scripts. The behavior
switch lives in the player controller.

### Input

Register physical keys `1`–`5` as `skill_1` … `skill_5`. Rename the existing
`dash_attack` action to `skill_1` and update tests, docs, and controls text. The
slot owns the key, not the skill.

### Skill definitions

The dash uses `cooldown = 3.0`; the other four use `cooldown = 5.0`. All are
independent.

| Key | ID | Behavior | Damage | Shape | Control | Timings |
|---|---|---|---|---|---|---|
| 1 | `dash_attack` | `DASH` | 25 | 8 m dash, 1.2 m contact radius | 0.8 s release stun, 4 m/s push | 0.3 s dash |
| 2 | `repulse` | `RADIAL` | 24 | 360°, 3.2 m radius | 0.6 s stun, 9 m/s outward | 0.18 / 0.12 / 0.30 s |
| 3 | `weakening_overhead` | `OVERHEAD` | 20 | One target, 2.8 m, 0.9 m assist | 0.6 s stun, 1.5 m/s push | 0.28 / 0.10 / 0.35 s |
| 4 | `jump_slam` | `JUMP_SLAM` | 30 | 5.0 × 2.4 m line, 0.4 m ahead | 0.8 s stun, 7 m/s along the line | 0.25 up, 0.25 down, 0.12 impact, 0.35 recovery |
| 5 | `charged_sweep` | `CHARGED_ARC` | 45 | 180° front arc, 4.0 m | 1.0 s stun, 10 m/s push | 0.75 charge, 0.12 active, 0.45 recovery |

### Skill behavior

**Dash attack (`DASH`)** is the mobility skill:

- Travel 8 m along the camera forward over 0.3 s.
- On the ground, clamp the vertical component to zero or upward: looking down
  or horizontally is a flat dash, looking up launches.
- In the air, follow the full 3D camera direction, including downward dives.
- Collide-and-slide along walls, stair lips, and platform edges; a head-on wall
  still blocks forward progress. The dash ends at its normal travel distance.
- Damage every enemy contacted with a 1.2 m radius, once per dash.
- Carry living light enemies however the dash is aimed, including upward
  launches and downward dives; they ride along the dash direction. Never carry
  the brute.
- Release carried enemies at the endpoint.
- The 0.3 s travel is committed and cannot be cancelled by dodge or another
  skill.
- The verticality pass set the cooldown to 3.0 s.

**360° repulse (`RADIAL`)**:

- On the active frame, hit every enemy within a 3.2 m sphere centered on the
  player, including behind.
- Each hit deals 24, stuns for 0.6 s, and pushes directly away from the player at
  9 m/s.
- The brute takes damage and stun but no knockback.
- The player is planted: horizontal movement is zero for the cast. Gravity still
  applies if cast airborne.
- Hit kind: `spin`.

**Weakening overhead (`OVERHEAD`)**:

- Choose a single target on the active frame using the existing reticle aim
  assist and nearest-enemy fallback.
- Candidates must be within 2.8 m. The reticle assist radius is 0.9 m plus the
  enemy's body radius.
- Exactly one enemy is hit; nearby off-reticle enemies are unaffected.
- Deal 20 normally.
- After the damage lands, apply weakness for 6.0 s. The overhead's own hit is
  **not** doubled.
- If no valid target exists, the swing whiffs, plays its animation, and still
  consumes the cooldown.
- The player is planted; gravity applies if cast airborne.
- Hit kind: `overhead`.

**Jump slam (`JUMP_SLAM`)** chooses a sequence from the player's ground state at
press.

Grounded sequence:

1. Hop up for 0.25 s to 1.4 m. Horizontal velocity is zero. This phase is
   cancelable by another skill or dodge, though dodge normally needs the floor.
2. Drop for 0.25 s. This phase is committed: no dodge and no skill cancel.
3. Impact for 0.12 s. On entry, hit every enemy in the line corridor. The player
   is on the floor.
4. Recovery for 0.35 s. Cancelable.

Airborne sequence:

1. No upward launch. Horizontal velocity is zeroed and vertical velocity is set
   to −18 m/s, straight down.
2. The dive is committed until landing.
3. On landing, enter impact, hit the line corridor, then recovery.

Line corridor:

- Starts 0.4 m in front of the player.
- 5.0 m long and 2.4 m wide.
- Direction is the flat camera forward at the moment of press and is locked for
  the whole skill.
- Height tolerance must cover enemy bodies on the arena floor. A ground-level
  box or several sphere casts along the line are both acceptable.

Damage:

- 30 to every enemy in the corridor.
- 0.8 s stun and 7 m/s push along the locked forward direction.
- Brute: damage and stun, no knockback.
- No i-frames at any point.
- Hit kind: `slam`.

**Charged sweep (`CHARGED_ARC`)**:

- Press once; the skill charges for 0.75 s and auto-fires. There is no
  hold/release input.
- The player is planted for the entire cast; gravity applies if cast airborne.
- Camera aim remains live during the charge: the visual turns with the camera.
- The sweep direction locks when the active frame begins.
- On the active frame, hit every enemy within 4.0 m and within 180° of the locked
  forward direction.
- Deal 45, stun for 1.0 s, and push at 10 m/s. The brute takes damage and stun
  but no knockback.
- 0.12 s active and 0.45 s recovery.
- Hit kind: `charged`.

### Weakness

Weakness is a persistent debuff on an enemy, not a one-off damage bonus.

- While active, all incoming damage is multiplied by 2.0.
- Each application adds 6.0 s to the remaining time. There is no cap.
  Applications do not multiply the multiplier.
- The timer decays during stun, windup, recovery, and while carried. It does not
  decay while dead because the enemy is removed.
- Apply order for the overhead is `apply_hit(...)` first, then
  `apply_weakness(6.0)`. A second overhead therefore hits for 40 and extends the
  timer by another 6 s.
- Weakness applies to the brute normally.
- Weakness never applies to the player.

Implementation:

- `apply_hit` multiplies the incoming amount by 2.0 when weakness is active.
- Tick weakness in the enemy physics step **before** the dead/carried early
  return so carried enemies keep decaying.
- Add a billboard `Label3D` above the health bar:
  - Text `WEAK 6.0s`, one decimal.
  - Visible only while weakness is active.
  - Violet, billboard enabled, no depth test, render priority above the health
    bar.
  - Hidden on death.
- Keep the existing body-color language: blue for stun, yellow for telegraph,
  white for hit flash.

### Player cast state

Keep `NORMAL`, `DODGE`, and `DEAD`. Replace the single-purpose `DASH` state with
a generic `SKILL` state that stores:

```gdscript
var _active_skill_slot := -1
var _active_skill: SkillDef
var _skill_phase := ...      # behavior-specific
var _skill_timer := 0.0
var _skill_dir := Vector3.FORWARD
var _skill_target: Node3D
var _skill_hit_ids := {}
```

Move the existing dash logic under the `DASH` behavior, including carried
enemies.

Cooldowns:

- The player keeps an array of cooldown remaining times sized from the equipped
  skill set at ready time.
- Tick all cooldowns in the physics step before state handling.
- Emit one aggregate signal each physics tick:

```gdscript
signal skill_state_changed(ratios: Array[float], remaining: Array[float])
```

- `ratios[i]` is `1.0 - remaining[i] / skill.cooldown`, clamped to 0…1.
- Empty slots report ready (`1.0`, `0.0`).
- Set a cooldown to the skill's cooldown at the moment of activation.

Activation priority:

A skill press is processed only when:

- The player is alive and not dodging.
- The slot exists, the skill is not null, and its cooldown is 0.
- The current skill/combo is in a cancelable phase, or nothing is active.

Priority rules:

1. Skills interrupt the LMB combo during windup or recovery. The LMB active
   frames cannot be interrupted.
2. Skills interrupt another skill during windup, charge, or recovery. Active and
   committed frames cannot be interrupted.
3. Dodge interrupts windup, charge, and recovery, never active or committed
   frames, matching the existing attack rule. Dodge does not refund the skill
   cooldown.
4. LMB input does not interrupt a skill; skill priority is one-way.
5. Skill input during a dodge is ignored.
6. An interrupted skill keeps its cooldown.

Cancelable and committed frames:

| Skill | Cancelable frames | Committed frames |
|---|---|---|
| Dash | None during travel | 0.3 s travel |
| Repulse | 0.18 windup, 0.30 recovery | 0.12 active |
| Overhead | 0.28 windup, 0.35 recovery | 0.10 active |
| Jump slam (ground) | 0.25 hop-up, 0.35 recovery | 0.25 drop + 0.12 impact |
| Jump slam (air) | 0.35 recovery | Dive + 0.12 impact |
| Charged sweep | 0.75 charge, 0.45 recovery | 0.12 active |

Movement during casts:

- Skills 2, 3, and 5 plant horizontal movement at zero for the cast.
- Gravity continues to apply if cast airborne, using the existing gravity path.
- Skill 4 zeroes horizontal movement and drives vertical movement itself.
- Skill 1 uses the 3D dash direction and carry rules above.
- The player visual faces the flat camera forward on cast. Skill 5 keeps turning
  during the charge. Existing aim and facing conventions stay.

Air rules:

- All five skills can be used while airborne.
- Skill 4 checks `is_on_floor()` at press:
  - Floor → hop-up sequence.
  - Air → immediate downward dive, no launch.
- Skills 2, 3, and 5 cast normally in the air and keep falling.
- The LMB combo remains ground-only.

Death:

- On death, cancel the active skill, release carried enemies, clear skill state,
  and stop accepting skill input.
- No special cooldown handling is needed.

### HUD

Replace the dash bar and dash label with a bottom-center hotbar:

- `HBoxContainer` anchored bottom-center.
- Five 64×64 px square slots, 8 px separation, 24 px bottom margin.
- The arena calls `hud.setup_skills(player.skill_set)` after the player is ready,
  then seeds the bar with the initial ready state.
- The player's `skill_state_changed` signal replaces `dash_state_changed`.
  Remove the old HUD wiring and the dash bar/label nodes.

Each slot:

- Dark square panel with a 2 px border.
- Key number `1`–`5` in the top-left corner.
- Simple vector glyph drawn in the skill color.
- Cooldown number in the center formatted `%.1f`, hidden when ready.
- Translucent black fill rising from the bottom proportional to the remaining
  cooldown, or an equivalent desaturation effect.
- Ready: full-color glyph, skill-colored border, no number.
- Cooling: dimmed glyph, gray border, visible countdown.
- A short name label under the square: `Dash`, `Repulse`, `Overhead`, `Slam`,
  `Charge`. This is a visual suggestion and can be removed without affecting
  behavior.

Glyphs, drawn in code, one per behavior:

| Skill | Glyph |
|---|---|
| Dash | Two forward chevrons |
| Repulse | Circle with four outward ticks |
| Overhead | Downward arrow with `×2` |
| Jump slam | Downward arrow ending on a horizontal line |
| Charged sweep | Curved arc with an arrowhead |

Suggested colors:

- Dash: cyan `(0.30, 0.72, 0.85)`
- Repulse: amber `(0.86, 0.60, 0.18)`
- Overhead: violet `(0.62, 0.42, 0.90)`
- Jump slam: orange-red `(0.85, 0.35, 0.25)`
- Charged sweep: gold `(0.96, 0.78, 0.30)`

Other HUD text:

- The controls label becomes:
  `SPACE  jump / double jump      LMB  combo / air slash      SHIFT  dodge / sprint      1-5  skills      ESC  free cursor`
- Health bar, crosshair, and end overlay are unchanged.
- The hotbar freezes with the game when paused.

### Hitstop

Extend the arena's hit-kind mapping:

| Kind | Hitstop |
|---|---|
| `light` | 0.035 s |
| `finisher` | 0.09 s |
| `dash` | 0.06 s |
| `spin` | 0.06 s |
| `overhead` | 0.07 s |
| `slam` | 0.09 s |
| `charged` | 0.11 s |

### Documentation

Update the combat prototype documentation with the new controls, skill table,
weakness rules, and architecture. Update the README controls section. Change the
game design document's Skills status line to note that the basic greatsword
weapon move set is implemented while acquisition and progression remain future
work.

## Testing Decisions

### One seam

Test everything through the existing headless arena smoke harness. It boots the
real arena scene, presses the real `Input` actions, and inspects live nodes and
the HUD. This is the highest existing seam and the closest thing to a player
driving the game.

Do not add a second test scene and do not add test-only hooks to production
code. New tests assert external behavior:

- Enemy health, stun state, position, and the visible `WEAK` label.
- Player position, vertical motion, and whether a skill started.
- HUD slot labels, countdown text, and visibility.
- The aggregate `skill_state_changed` signal for cooldown ratios and remaining
  time.

### What makes a good test

A good test observes what a player or designer can observe. It should fail when
the behavior regresses but survive internal renames, new private helpers, and
resource refactors. Avoid asserting private implementation details such as phase
enum values or tween state unless the existing suite already does so for that
area.

### Coverage

1. **Resources and input**
   - The skill set loads with five non-null definitions.
   - All cooldowns are 5.0.
   - `skill_1` … `skill_5` actions exist.
2. **Repulse**
   - Enemies at 1.5 m and 3.0 m take 24; an enemy at 3.5 m takes none.
   - Hit enemies are stunned and pushed away from the player.
   - The brute takes damage and stun but does not move.
   - The cooldown starts at 5 and blocks a second cast.
3. **Overhead and weakness**
   - A reticle target at about 2.2 m takes 20; a nearby off-reticle enemy takes
     none.
   - Weakness time is 6.0 and the `WEAK` label is visible.
   - A follow-up light hit deals double damage.
   - A second application adds 6 s (for example, 4 remaining → 10).
   - An out-of-range cast whiffs, consumes the cooldown, and applies no weakness.
4. **Jump slam**
   - Ground cast: player x/z stays put, enemies in the 5 × 2.4 m line take 30, an
     off-line enemy takes none, and the player returns to the floor.
   - Air cast: player starts at y = 3, presses 4, never gains upward velocity,
     lands, and hits the line.
5. **Charged sweep**
   - No damage before 0.75 s.
   - Damage lands after the charge without a release input.
   - 45 to a front target, none behind.
   - The cooldown is already running during the charge.
6. **Priority and cancellation**
   - Skill 2 interrupts LMB windup and LMB recovery, but not LMB active.
   - Skill 2 interrupts skill 5's charge; skill 5's cooldown remains consumed.
   - Another skill cannot interrupt skill 2's active frame.
   - Dodge cancels a charge and consumes the cooldown.
7. **Hotbar**
   - The HUD creates five slots with key labels.
   - Using a skill shows a countdown value in its slot.
   - The slot returns to ready when the cooldown is cleared.

Prior art: the existing smoke suite already covers combo targeting, reticle
assist, dash carry/release, downward-aimed dash movement, brute stun and
knockback rules, dodge i-frames, cooldown gating, and both end screens. Follow
its style of arranging enemies, pressing actions, waiting for phases, and
asserting observable results.

Run the suite headlessly after every ticket:

```sh
/home/gilgamesh/Applications/godot/godot --headless --path . res://tests/combat_smoke.tscn
```

## Acceptance Criteria

- [ ] Keys 1–5 activate the five skills; each has an independent 5 s cooldown.
- [ ] All five square hotbar icons are visible at the bottom and show the
      remaining cooldown time.
- [ ] Skill 2 hits 360° and pushes enemies away from the player.
- [ ] Skill 3 hits exactly one reticle-assisted target, applies additive +6 s
      weakness, and weakness doubles all subsequent damage.
- [ ] Skill 4 hops in place on the ground and hits a locked 5 × 2.4 m line; in
      the air it dives straight down with no launch and hits the same line.
- [ ] Skill 5 charges for 0.75 s, auto-fires a 180° sweep, and keeps camera aim
      live during the charge.
- [ ] Skill-priority cancels, dodge cancels, and cooldown consumption match the
      rules above.
- [ ] Brute knockback immunity and stun rules are preserved.
- [ ] Existing combo, dash, dodge, enemy, death, and clear tests pass.
- [ ] The project opens without script or resource errors.
- [ ] Docs and controls text are updated.

## Out of Scope

- Skill acquisition, progression trees, or unlock UI.
- Weapon-swap UI or additional weapons.
- The full classless character-skill system.
- Real models, skeletal animations, audio, or particle VFX.
- Floating damage numbers.
- A normal jump button or general airborne movement.
- Gamepad support, lock-on, or key rebinding UI.
- Post-playtest balance tuning.
- Real icon art; the hotbar glyphs are code-drawn placeholders.

## Further Notes

All balance values in this spec are first-pass numbers. Damages, cooldowns,
ranges, dive speed, hitstop durations, glyph shapes, colors, and whether the
short name labels stay are all expected to be tuned during implementation or the
first playtest.

The skill set abstraction is deliberately narrow: it supports the greatsword
now and a future weapon swap later. It is not the full classless character-skill
system.

Related design context lives in the combat prototype documentation and the game
design document. The greatsword is the "Fast Greatsword Warrior" archetype, and
this change implements its basic move set without starting progression work.
