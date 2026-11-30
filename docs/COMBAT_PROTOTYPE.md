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
| Mouse | Aim the camera / dash direction |
| `LMB` | Three-hit combo |
| `Shift` | Press: dodge with i-frames. Hold: sprint after the dodge |
| `1` | Dash attack (ground or air) |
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
| Dash attack | 25 damage, 8 m over 0.3 s, 3 s cooldown, 1.2 m hit radius |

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

## Enemies

| Stat | Grunt ×3 | Brute ×1 |
|---|---|---|
| Health | 40 | 160 |
| Move speed | 3.6 | 2.4 |
| Damage | 8 | 20 |
| Attack range | 1.8 | 2.4 |
| Windup / active / recovery | 0.45 / 0.12 / 0.60 s | 0.90 / 0.20 / 1.00 s |
| Stun | every hit | lights ignored, finisher 1.0 s, dash 0.5 s |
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
scripts/player.gd        # movement, combo, dodge, dash carry
scripts/enemy.gd         # chase/telegraph/strike/stun/carry
scripts/hud.gd           # health, dash cooldown, overlays
scripts/input_setup.gd   # input actions registered before the scene loads
tests/combat_smoke.tscn  # headless combat checks
```

All balance values are exported variables on `player.tscn` / `enemy.tscn`, and
the brute overrides live on its instance in `arena.tscn`.

## Validation

```sh
godot --headless --path . res://tests/combat_smoke.tscn
```

The smoke test covers combo targeting, the finisher arc, brute stun rules,
dash damage/carry/release, downward-aimed dash movement, camera framing across
yaw angles, reticle-based light targeting, cooldown gating, dodge i-frames, and
both end screens.

## Deferred

Real models and animations, audio, lock-on, gamepad support, jumping and normal
air attacks, stamina, RPG progression, saving, additional enemy types, and
navigation/obstacle layout.
