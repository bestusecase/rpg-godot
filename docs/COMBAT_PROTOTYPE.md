# Combat Prototype

A playable 3D over-the-shoulder combat arena built to tune the first sword
archetype before the classless skill system exists. Godot **4.7.2** (Forward+).

## Run

```sh
./run.sh
```

The script uses `$HOME/Applications/godot/godot`. Override it with
`GODOT_BIN=/path/to/godot ./run.sh` if the editor lives elsewhere.

## Controls

| Input | Action |
|---|---|
| `WASD` | Move relative to the camera |
| Mouse | Aim the camera and attacks |
| `LMB` | Three-hit combo |
| `Shift` | Press: dodge with i-frames. Hold: sprint after the dodge |
| `1`–`5` | Greatsword weapon skills (see below) |
| `R` | Reload the arena on the death / clear screen |
| `Esc` | Release / recapture the mouse cursor |

## Warrior

| Stat | Value |
|---|---|
| Health | 100 |
| Walk / sprint | 5.5 / 8.0 m/s |
| Dodge | 4 m over 0.25 s, 0.35 s i-frames, 0.5 s cooldown |
| Light 1 / 2 | 12 / 14 damage, 0.12 / 0.10 / 0.25 s windup / active / recovery |
| Finisher | 35 damage, 0.35 / 0.12 / 0.45 s, 180° arc at 3.2 m, 4 m knockback |
| Dash attack | 25 damage, 8 m over 0.3 s, 1.2 m hit radius |
| Repulse | 24 damage, 3.2 m radial, 0.18 / 0.12 / 0.30 s |
| Weakening overhead | 20 damage, one target within 2.8 m, +6 s weakness |
| Jump slam | 30 damage, 5.0 × 2.4 m line, 0.25 s up / 0.25 s down |
| Charged sweep | 45 damage, 180° arc at 4.0 m, 0.75 s charge |
| Skill cooldowns | 5 s each, independent, start on press |

- Lights target the enemy closest to the centre reticle within a 2.4 m front
  sphere, with 0.9 m of aim assist. The finisher hits everything in its 3.2 m
  forward arc.
- The character always faces the camera aim, including while strafing.
- Light attacks allow strafing at 60% walk speed. The finisher is planted.
- Dodge cancels an attack during windup or recovery, never during active damage
  frames.
- Combo window is 0.6 s after recovery; attack inputs buffer for 0.3 s.
- The camera yaw pivot sits on the character and the shoulder offset is applied
  to the spring arm, so the character stays anchored to the lower-left of the
  reticle instead of drifting across the screen while turning.
- Dash attack follows the flat camera aim (pitch is ignored, so looking down
  never drives it into the floor), locks its direction on press, and works
  mid-air. Gravity resumes when it ends.
- The dash scoops every light enemy it contacts, carries them with collision
  disabled, and releases them at the endpoint or when the player hits geometry.
  The brute is never carried.
- The player has **no post-hit invulnerability**; every connected enemy swing
  deals damage.
- Basic LMB attacks deal damage and knockback but **never stun**. Weapon skills
  are the only attacks that interrupt enemy actions.

## Weapon skills

The warrior exports one `WeaponSkillSet`. The slot owns the key; the greatsword
set fills all five slots with `SkillDef` resources. Every skill has an
independent **5-second cooldown** that starts on press, so an interrupted or
whiffed cast still costs the cooldown. The bottom-center hotbar reads the same
set and shows each slot's key, code-drawn glyph, short name, and remaining
seconds.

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
straight down at 18 m/s when cast airborne. Dash preserves its existing
camera-aimed travel and light-enemy carry.

Skills have one-way priority over the LMB combo: they interrupt combo windup and
recovery, but never active damage frames. Another skill can interrupt a skill's
windup, charge, or recovery, but not its active or committed frames. Dodge can
cancel the same cancelable skill phases and never refunds the cooldown. LMB
never interrupts a skill, and skill input during a dodge is ignored.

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

| Stat | Grunt ×3 | Brute ×1 |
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

## Scenario

Flat 30×30 m checkered arena with 3 m walls and an invisible 10 m ceiling.
Three grunts spawn ahead, the brute opposite. Kill all four to show **AREA
CLEARED**; death shows **YOU DIED**. Both freeze the game and accept `R` to
reload the scene.

## Layout

```
project.godot
scenes/arena.tscn        # arena, spawns, HUD instance
scenes/player.tscn       # over-the-shoulder camera rig + warrior visuals
scenes/enemy.tscn        # shared grunt/brute scene
scenes/hud.tscn
scripts/arena.gd         # environment, run flow, hitstop
scripts/player.gd        # movement, combo, dodge, weapon skill state
scripts/enemy.gd         # chase/telegraph/strike/stun/carry, weakness
scripts/hud.gd           # health, five-slot hotbar, overlays
scripts/skill_def.gd     # pure-data skill definition and behavior enum
scripts/weapon_skill_set.gd
scripts/input_setup.gd   # input actions registered before the scene loads
resources/skills/        # five SkillDefs and the greatsword WeaponSkillSet
tests/combat_smoke.tscn  # headless combat checks
```

Weapon balance values live in the `SkillDef` resources. Warrior and enemy base
stats are exported on `player.tscn` / `enemy.tscn`, and the brute overrides live
on its instance in `arena.tscn`.

## Validation

```sh
godot --headless --path . res://tests/combat_smoke.tscn
```

The smoke test covers combo targeting, no-stun basic attacks, the finisher arc,
brute stun rules, dash damage/carry/release, downward-aimed dash movement,
camera framing across yaw angles, reticle-based light targeting, cooldown
gating, dodge i-frames, both end screens, and each weapon skill: radial
range/stun/push, reticle overhead and weakness damage/timer/label, ground and
air slam corridors, charged sweep delay/auto-fire/aim lock, skill priority and
dodge cancels, and the five-slot hotbar.

## Deferred

Real models and animations, audio, lock-on, gamepad support, a normal jump and
air combo, stamina, skill acquisition/progression, weapon swapping and extra
weapon sets, saving, additional enemy types, and navigation/obstacle layout.
