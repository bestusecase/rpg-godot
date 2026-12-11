# Combat Prototype

A playable 3D over-the-shoulder combat arena built to tune the fast greatsword
and bow archetypes before the classless skill system exists. Godot **4.7.2**
(Forward+). The equipped weapon owns the combo, the five skill slots, the
air-attack mode, and the visible weapon. Press `I` in local play to open the
equipment screen and choose one weapon or none.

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
| `RMB` | Hold: zoom the camera (same for every weapon) |
| `Space` | Jump; press again in midair for the single air jump, or while sliding down a wall for a chainable wall jump |
| `LMB` | Equipped weapon's three-hit combo; greatsword air slash or airborne bow combo |
| `Shift` | Press: ground or midair dodge with i-frames (2 charges, 4 s each). Hold: sprint after the dodge |
| `1`–`5` | Equipped weapon's skills (see below) |
| `I` | Open or close the local equipment screen |
| `R` | Reset the arena or town after a clear |
| `Enter` / click on the death screen | Respawn: open the waypoint map; click a pin to respawn |
| `Esc` | Close the waypoint map (back to the death screen, no respawn), close the equipment screen, cancel Arrow Storm aiming, or toggle the mouse cursor capture |

## Player

| Stat | Value |
|---|---|
| Health | 100 |
| Out-of-combat regen | 10 HP/s after 10 s without dealing or taking damage |
| Walk / sprint | 5.5 / 12.0 m/s |
| Zoom | hold RMB, 75° → 50° FOV over ~0.2 s |
| Ground jump | ~1.5 m apex |
| Air jump | one per airtime, ~1.2 m additional apex |
| Double jump | ~2.7 m total; resets only on landing |
| Wall jump | ~1.5 m apex, 5 m/s push-off, never refreshes the double jump |
| Coyote / jump buffer | 0.1 s / 0.1 s |
| Dodge | 4 m over 0.25 s, 0.35 s i-frames, 2 charges, 4 s per charge, 0.5 s minimum between dodges |

- The character always faces the camera aim, including while strafing.
- Dodge works on the ground and in midair, and cancels an attack during windup
  or recovery, never during active damage frames. It starts with two charges and
  refills one charge every 4 s; the shared refill timer keeps running while
  dodging, using skills, and airborne, and sprinting still works at zero charges.
- An air dodge keeps the current vertical velocity, lets gravity continue, and
  travels the same 4 m over 0.25 s. Movement input sets its direction; with no
  input it follows horizontal momentum above 1 m/s, otherwise it backsteps
  relative to the camera. It exits with the dodge's horizontal speed so normal
  air control and drag take over, and a dodge that touches down early keeps
  sliding for its remaining duration.
- Holding Shift with a movement direction through a ground dodge does not stop
  at the end: the 16 m/s dodge peak eases into 12 m/s sprint over 0.15 s. A tap
  dodge with no held sprint still stops at its normal endpoint.
- Combo window is 0.6 s after recovery; attack inputs buffer for 0.3 s.
- The camera yaw pivot sits on the character and the shoulder offset is applied
  to the spring arm, so the character stays anchored to the lower-left of the
  reticle instead of drifting across the screen while turning.
- Holding RMB narrows the camera to 50° FOV; releasing eases it back to the
  scene's 75°. Zoom is presentation-only and identical for the greatsword and
  bow, with no weapon-specific branching.
- The player has **no post-hit invulnerability**; every connected enemy swing
  deals damage.
- After **10 seconds** without dealing or taking damage, health regenerates at
  **10 HP/s** until full. Any landed hit — given or received — restarts the
  delay.
- Basic LMB attacks deal damage and knockback but **never stun**. Weapon skills
  are the only attacks that interrupt enemy actions.

## Weapons and equipment

The player owns both starting weapons and fourteen starter cosmetic items from
the beginning. Press `I` to open the character sheet: armor slots on the left,
weapon/off-hand/accessory slots on the right, a front-view preview in the
centre, and the derived inventory across the bottom. Double-click an inventory
item to equip it; double-click an equipped item to return it to the inventory.
There is no drag-and-drop and no hidden swap key.

The weapon slot holds at most one weapon, or nothing. Equipping a weapon
updates the active profile and skill set after any in-flight action settles. An
in-flight basic attack or skill snapshots the weapon it started with, so a
mid-action equipment change cannot alter its damage, shape, timing, or visible
weapon.

Per-weapon cooldowns are keyed by stable weapon ID and keep ticking while the
weapon is in the inventory. Re-equipping a weapon shows its remaining cooldowns;
the hotbar rebuilds through the same skill-set-changed path.

Empty slots are legal in every slot. A two-handed weapon keeps the off-hand item
in its slot but makes it **inactive**: the item is dimmed in the character sheet
and hidden on the character and preview. Unequipping the two-handed weapon
reactivates it. Accessories are interchangeable and fill the first empty
accessory slot; equipping one while both slots are full is blocked with a status
message. The off-hand accepts only non-weapon items.

The equipment screen is a local-session feature. Online equipment commands,
snapshot fields, cosmetic replication, and cosmetic persistence are deferred.

## Unarmed

An empty weapon slot is the unarmed state, represented by a code-built profile
rather than an inventory item. Unarmed reuses the greatsword's basic-attack
timings, ranges, arcs, knockback, hitstop, and strafe multiplier, but halves the
damage: 6 for light 1, 7 for light 2, 17.5 for the finisher, and 6 for the air
slash. It has no weapon skills, so the hotbar renders five empty slots. There is
no weapon mesh and no unique animation. The off-hand item is active while
unarmed because unarmed is not two-handed.

## Greatsword

| Stat | Value |
|---|---|
| Light 1 / 2 | 12 / 14 damage, 0.12 / 0.10 / 0.25 s windup / active / recovery |
| Finisher | 35 damage, 0.35 / 0.12 / 0.45 s, 180° arc at 3.2 m, 10 m/s push |
| Air slash | 12 damage, 2.5 knockback, one per airtime |
| Lights | 2.4 m front sphere, 0.9 m aim assist, 2.5 m/s push |
| Strafing | All three hits at 60% walk speed |
| Stun | None on the basic combo |

- Lights target the enemy closest to the centre reticle within their front
  sphere. The finisher hits everything in its forward arc.
- LMB while airborne performs one air slash per airtime. It aims with the full
  3D camera direction and uses light-attack damage and knockback, but no stun.
  It resets on landing.
- Lights, the finisher, and greatsword skills use the full camera pitch. Level
  aim keeps the same horizontal sector; looking up or down rotates it into a
  true 3D cone, so a rooftop player can strike enemies below and an enemy above
  a ledge can be struck by looking up.

## Bow

| Stat | Value |
|---|---|
| Light 1 / 2 | 10 / 11 damage, 0.10 / 0.08 / 0.18 s windup / active / recovery |
| Heavy | 30 damage, 0.30 / 0.10 / 0.35 s, 5 m/s push, stops at the first enemy |
| Arrow | 45 m/s, no gravity drop, no aim assist or homing |
| Lifetime | 3 s safety valve; arrows otherwise fly until they hit something |
| Strafing | All three hits at 60% walk speed |
| Stun | None on the basic combo |
| Air attack | Airborne LMB continues the normal combo; the bow has no air slash |

- Every shot is a visible arrow fired from chest height toward the world point
  under the centre reticle. The arrow does not snap to enemies or home; the
  reticle ray only selects the far aim point. Arrows cast from their previous
  position to their next position each physics step, so they cannot tunnel
  through a target at speed.
- World floors, walls, crates, and cliffs stop and despawn an arrow. A normal
  arrow despawns on its first enemy hit; the charged skill's arrow pierces.
  Arrows do not collide with the player or other arrows.
- The three-hit combo uses the same attack state machine and input buffer as the
  greatsword. It works on the ground and in the air. Landing after any airborne
  time resets the chain, attack buffer, and combo grace; jumping mid-chain
  preserves the next step.

### Jump and air slash

- Space jumps. A second press in midair spends the single air jump. The count
  resets on landing and is never refreshed by dashing or dodging, so jump and
  dash stay independent cooldowns.
- Shift dodges in midair as well as on the ground. It cannot interrupt active
  damage frames, the dash skill, or the jump-slam dive, but it cancels an air
  slash in windup or recovery and any cancelable skill. It spends the shared
  dodge charge and does not refresh or consume the air jump.
- Walking off a ledge keeps one air jump. A 0.1 s coyote window still treats a
  jump as a ground jump, and a 0.1 s buffer lets a jump pressed just before
  landing fire on touchdown.
- Pressing Jump while sliding down a wall launches up and away from it. Wall
  jumps never refresh the double jump, but they can be chained endlessly: each
  contact only has a 0.12 s cooldown, so holding into a wall and tapping Jump as
  the body slides climbs it. The same rule applies whether or not the air jump
  is spent. Contact during the rising part of a normal jump stays a normal
  double jump, so tier walls do not steal the air jump.
- Jump cancels attack windup or recovery, and cancelable skill windup,
  charge, or recovery (matching the dodge rule), but not active damage frames.
  Jump is unavailable during a dash. Sprinting horizontal momentum carries into
  the jump.
- LMB while airborne performs one air slash per airtime with the greatsword. It
  aims with the full 3D camera direction and uses light-attack damage and
  knockback, but no stun. It resets on landing and applies normal gravity; there
  is no hover. With the bow equipped, airborne LMB continues the normal arrow
  combo instead.
- Greatsword lights, the finisher, and skills follow the full camera pitch:
  level aim keeps the existing horizontal arc, while pitched aim uses a true 3D
  cone that reaches enemies above or below the player.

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
  also kept out of arena geometry: a stair ramp lifts the enemy onto the
  slope, and a wall, pillar, or cliff face holds it at its last valid position
  until the dash moves clear, so the endpoint release can never shove it
  through a wall.

### Vertical combat

- Enemy melee attacks use a vertical hit band of ±1.2 m plus a line-of-sight
  ray at strike time, so a player who jumps over a swing is missed.
- Player melee attacks use the full 3D camera aim. Level aim keeps the original
  band-clipped sector; pitched aim rotates the same range and arc into a true
  3D cone. This is not a free radial sweep: the attack only reaches where the
  reticle points. Looking down from a rooftop therefore hits enemies below, and
  looking up hits enemies above a ledge.
- Floors, crates, pillars, and cliffs still block damage through the
  line-of-sight ray; other characters do not.

### Hit-zone volumes

Every greatsword attack and skill, plus every enemy melee swing, briefly draws a
red 3D volume matching its damage area. The storm draws its own cylinder, and
arrows query their flight path. `HitZone` is the single attack-shape module: it
derives the shape from the existing weapon, skill, enemy, or storm data, draws
it, and answers what that same shape hits. Callers pass the attack definition
and direction, never radii, arcs, bands, or offsets, so the telegraph and the
damage query cannot disagree. A single volume per actor keeps overlapping fights
readable.

| Attack | Red volume |
|---|---|
| Light 1 / 2 | Level aim: chest sphere, 2.4 m, band-clipped, 168.5° sector. Pitched aim: 3D cone, same range/arc |
| Finisher | Level aim: chest sphere, 3.2 m, band-clipped, 191.5° sector. Pitched aim: 3D cone, same range/arc |
| Air slash | True 3D spherical cone from the chest, 2.8 m, 130°, not band-clipped |
| Dash | Level aim: forward half of the chest 1.2 m contact sphere, band-clipped. Pitched aim: 3D contact sphere |
| Repulse | Level aim: chest sphere, 3.2 m, band-clipped. Pitched aim: 3D sphere |
| Overhead | Level aim: full chest candidate sphere, 2.8 m, band-clipped. Pitched aim: 3D candidate sphere |
| Jump slam | 2.4 × 5.0 × 3.0 m box, 0.4 m ahead, band-clipped, impact only |
| Charged sweep | Level aim: chest sphere, 4.0 m, band-clipped, 180° arc. Pitched aim: 3D cone, same range/arc |
| Enemy swing | Half-cylinder on the root, `attack_range + 0.45` m, ±1.2 m, 180° |
| Archer bow bash | Half-cylinder on the root, `bash_range + 0.45` m, ±1.2 m, 180° |
| Enemy arrow / orb | Zero-width swept path from the caster, targets the player and world only |
| Arrow storm | Cylinder, 5 m radius, ±1.5 m height band |
| Arrow path | Zero-width swept path from the chest, ends at the first wall |

The light and finisher sector angles come from the same 0.1 / -0.1 dot
thresholds as their hit tests. Skill shapes read the existing `SkillDef` shape
fields, enemy shapes read `attack_range` or an explicit shorter override such as
the archer's `bash_range`, and the storm reads its `SkillDef` storm fields. The
enemy zone reads `vertical_hit_band` from its owning actor;
the player uses it only while aim is level. A pitched player volume is a true
3D cone with no band clipping, so tuning the band cannot change where a pitched
attack lands. The storm reads its `SkillDef`, and the arrow path is zero-width.
Band clipping covers where a target's root can be, not its full body.

The dash volume is deliberately the forward half of the contact sphere, and
damage only lands inside that half. Enemies behind the player are no longer hit
by a forward dash, matching the volume that was already drawn.

The same shape drives the hit query. `HitZone` intersects the shape with the
target set supplied by the attack, excludes the attacker, ignores dead targets,
and returns an ordered report with each collider, hit position, and whether the
entry is a target or a world stop. Line of sight, damage, stun, knockback,
weakness, pierce, and cooldowns stay in the attack code. The zone has no
collision shape of its own and never applies damage.

Player and enemy volumes are visible only during the attack's `ACTIVE` phase,
the slam's `IMPACT` phase, or the enemy's `ACTIVE` state. They hide during idle,
windup, charge, recovery, stun, carry, and death, including whiffs. The storm's
cylinder stays visible for its full world-owned lifetime, including after the
caster dies. Hitstop slows the active timer, so landed heavy hits naturally hold
a player or enemy volume longer on screen.

The material is unshaded, double-sided, and depth-tested, with a translucent red
fill and brighter rim. Shadows are disabled. Walls, floors, attackers, and
enemies occlude it normally. Level player volumes and enemy swings are clipped
to the vertical band; pitched player attacks and the air slash keep their true
3D cone. The storm's ring and faint side
wall are one cylinder shape, so its height band is visible and cannot disagree
with its damage. An arrow's `HitZone` is query-only because the arrow mesh is
already its visual.

## Weapon skills

Each `WeaponDef` owns one `WeaponSkillSet`. The slot owns the key; the equipped
weapon's set fills all five slots with `SkillDef` resources. The bottom-center
hotbar reads the active set through the skill-set-changed signal and shows each
slot's key, code-drawn glyph, short name, and remaining seconds.

### Greatsword skills

The dash has a **3-second** cooldown; the other four skills have independent
**5-second** cooldowns. Every cooldown starts on press, so an interrupted or
whiffed cast still costs it.

| Key | Skill | Behavior | Damage | Shape | Control | Timings |
|---|---|---|---|---|---|---|
| `1` | Dash | `DASH` | 25 | 8 m dash, 1.2 m contact | 0.8 s release stun, 4 m/s push | 0.3 s travel |
| `2` | Repulse | `RADIAL` | 24 | 360°, 3.2 m | 0.6 s stun, 9 m/s outward | 0.18 / 0.12 / 0.30 s |
| `3` | Overhead | `OVERHEAD` | 20 | one target, 2.8 m, 0.9 m assist | 0.6 s stun, 1.5 m/s push | 0.28 / 0.10 / 0.35 s |
| `4` | Slam | `JUMP_SLAM` | 30 | 5.0 × 2.4 m line, 0.4 m ahead | 0.8 s stun, 7 m/s along line | 0.25 up / 0.25 down / 0.12 / 0.35 s |
| `5` | Charge | `CHARGED_ARC` | 45 | 180° front arc, 4.0 m | 1.0 s stun, 10 m/s push | 0.75 charge / 0.12 / 0.45 s |

In online co-op the dedicated server runs this whole kit. Clients send only the
skill button edge, so damage, weakness, stun, knockback, cooldowns, and the dash
carry are decided once on the authoritative body and replicated in the enemy
actor's `status` plus the normal snapshots. `EnemyAction` owns stun and carry on
the server. A player body can lift live enemies only; another player is rejected
before any carry state changes, and a client cannot submit a carry target.

### Bow skills

| Key | Skill | Behavior | Damage | Shape | Control | Cooldown | Timings |
|---|---|---|---|---|---|---|---|
| `1` | Evasive | `SINGLE_SHOT` | 28 | one arrow, 4.5 m backward hop | 0.4 s stun, no i-frames | 4 s | immediate shot / 0.25 s hop |
| `2` | Triple | `BURST_SHOT` | 16 × 3 | three live-aimed arrows | No stun, no knockback | 5 s | one arrow every 0.1 s |
| `3` | Storm | `STORM` | 14 × 10 ticks | 5 m radius, ±1.5 m band, 30 m cast range | No stun, no knockback, no LOS | 14 s | 5 s zone, tick every 0.5 s |
| `4` | Concussive | `SINGLE_SHOT` | 40 | one arrow, stops at first enemy | 0.6 s stun, 13 m/s knockback | 6 s | standard shot |
| `5` | Charged | `PIERCE_SHOT` | 120 | one arrow, pierces every enemy | 1.0 s stun, no knockback | 5 s | 0.9 charge / 0.1 / 0.45 s |

- Evasive Shot fires immediately and launches the player 4.5 m flat backwards
  from the camera's horizontal aim over 0.25 s. The hop is committed, works in
  the air with horizontal displacement only, and grants no invulnerability.
- Triple Volley fires three arrows at the live reticle at the moment each arrow
  leaves the bow, and allows reduced-speed strafing.
- Charged Shot tracks the live aim during its charge and auto-fires at the end
  without a release input. Its arrow records each enemy once and stops only on
  world geometry.
- All bow skills work on the ground and in the air. Timed bow skills plant
  horizontal movement during their windup, active, and recovery phases, except
  the Evasive hop and Triple Volley's reduced-speed strafe.

### Arrow Storm

Pressing `3` enters a ground-aiming mode rather than casting immediately. A
translucent ring follows the camera ray to the nearest upward-facing floor
within **30 m** of the player, ignoring walls and ceilings. The marker is hidden
when no floor point is in range, and LMB then does nothing. While aiming, the
player moves at walk speed and cannot sprint.

LMB confirms the placement and starts the 14 s cooldown. Esc, pressing `3`
again, jump, dodge, an equipment change, or another skill cancels aiming without
spending the cooldown; canceling still performs the other action where one
applies. The
placed zone lasts 5 s, damages every enemy within 5 m horizontally and ±1.5 m
vertically of the placement point for 14 every 0.5 s (ten ticks), and ignores
line of sight. Weakness doubles the tick damage. The height band is the only
vertical rule, so enemies on other arena tiers are safe. Two cosmetic arrows
fall every 0.25 s with no collision or damage.

The zone is world-owned: it keeps raining through equipment changes and player
death, and frees itself after five seconds. The HUD shows a short aiming prompt
while the marker is active.

All five skills work on the ground and in the air. Repulse, overhead, and
charged sweep plant horizontal movement while gravity continues to apply. Jump
slam drives its own vertical movement: it hops in place on the ground and dives
straight down at 18 m/s when cast airborne. Dash preserves its camera-aimed
travel and light-enemy carry, with the vertical rules above.

Skills have one-way priority over the LMB combo: they interrupt combo windup and
recovery, but never active damage frames. Another skill can interrupt a skill's
windup, charge, or recovery, but not its active or committed frames. Dodge can
cancel the same cancelable skill phases on the ground or midair and never
refunds the cooldown. Jump can
also cancel those phases, but not a dash. LMB never interrupts a skill, and
skill input during a dodge is ignored. Equipment changes never cancel an
in-flight action: the action finishes with the weapon profile it started with,
and the new weapon appears once that action settles.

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
| `arrow` | 0.035 s |
| `burst` | 0.03 s |
| `knockback` | 0.06 s |
| `storm` | none |

## Enemies

| Stat | Grunt | Brute | Dagger | Archer | Summoner |
|---|---|---|---|---|---|
| Health | 80 | 320 | 40 | 55 | 150 |
| Move speed | 3.6 | 2.4 | 5.8 | 4.2 | 6.5 |
| Damage | 16 | 40 | 8 | 14 | 8 (orb) |
| Attack range | 1.8 | 2.4 | 1.4 | 14 m | 18 m orb lob |
| Windup / active / recovery | 0.45 / 0.12 / 0.60 s | 0.90 / 0.20 / 1.00 s | 0.28 / 0.10 / 0.30 s | 0.65 / 0.10 / 0.45 s | 0.40 / 0.10 / 0.30 s |
| Attack interval | 1.0 s | 1.6 s | 0.55 s | 1.8 s | 1.5 s orb |
| Stun | weapon skills only | weapon skills only; dash capped at 0.5 s | weapon skills only | weapon skills only | weapon skills only |
| Carried by dash | yes | no | yes | yes | yes |

The town's fixed roster is six grunts, two brutes, three dagger skirmishers,
three archers, and one summoner. Every archetype is defined by a validated
`EnemyTunables` resource; the body, behaviour, and procedural props all read
that data.

All enemies telegraph attacks with a yellow flash and raised weapon, act on
independent timers, and share the same state machine.

- **Melee (grunt, brute, dagger).** Chases into reach and swings. The dagger
  skirmisher is fast and fragile: 40 HP, 5.8 m/s, and frequent 8-damage swings.
- **Archer.** Uses the 8–14 m band only to choose movement: it retreats when the
  player is inside 8 m, closes when the player is beyond 14 m, and strafes
  between. Distance and vertical separation do not gate its shot: with line of
  sight and a ready attack it draws at any range inside 14 m, including inside
  8 m and from the street at a player on a rooftop. It plants and faces the
  player while drawing, glows during the 0.65 s windup, then looses a 45 m/s
  arrow at the player's chest with no predictive lead. The windup, not the
  projectile, is the dodge cue. It needs line of sight to aggro and to fire,
  and its arrows can only hurt the player.
- **Bow bash.** Inside 3 m and its vertical hit band, a ready archer bashes
  instead of starting a new draw; a draw already in progress still finishes and
  fires. A player above the band is shot at instead, not bashed. The bash plants,
  flashes yellow, and raises the bow for a 0.2 s windup, then deals 6 damage in
  the same short forward half-cylinder it draws and shoves the player 14 m/s
  away. It applies no stun, does not interrupt the player's current action, and
  never spawns an arrow. The bash and the shot share the archer's attack
  interval, so an archer whose bash is cooling down keeps retreating.
- **Summoner.** Never melees. It flees while engaged, summons a dagger
  skirmisher every 5 s up to four living minions, and lobs a visible 20 m/s orb
  every 1.5 s whenever it is waiting out the summon cooldown or at the cap. It
  is slower than a sprinting player, so the chase is winnable. Summoned minions
  spawn with full health, attack immediately, count toward the remaining-enemy
  total, and survive the summoner's death.
- **Orbs** reuse the arrow projectile's fixed-step swept-path `HitZone` query,
  so they cannot tunnel through the player. They register under the existing
  arrow actor kind with a summoner-orb content ID; there is no new actor kind.
- Enemy melee and the archer's bow bash use a `HitZone` half-cylinder; melee
  derives it from `attack_range`, while the bash passes its shorter
  `bash_range`. Ranged attacks use the projectile's swept-path query. Every
  drawn telegraph matches its damage shape.
- Enemies use a runtime-baked navmesh and a `NavigationAgent3D`, so they follow
  stairs and ramps between tiers. The navmesh agent radius accommodates the
  brute.
- An idle enemy aggros when the player is within **10 m true 3D distance** and
  in line of sight. The sight ray goes from the enemy's eye to the player's
  chest; world geometry blocks it, other enemies do not.
- Any living enemy damaged by any source is **provoked**, even from beyond the
  10 m aggro radius or without line of sight at the moment of the hit. It
  targets the player and enters the chase immediately unless it is already
  winding up, active, recovering, or stunned. Only the enemy that took the hit
  is provoked.
- **There is no hard post leash.** An engaged enemy keeps chasing while it has
  line of sight, however far it is from where it spawned. It gives up only after
  **3 seconds without line of sight**, then walks back to its post, idles, and
  re-aggros when the conditions are met again. Every hit resets the 3-second
  give-up clock.
- There is no patrol behavior and no shared group aggro.
- Attacks use the same ±1.2 m vertical band and line-of-sight check as the
  player, so enemies cannot strike through floors, crates, or walls.

An aggroed enemy can now follow the player across district boundaries. That is
intended: distance alone no longer disengages a fight, so breaking line of sight
and using cover are the disengage tools.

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
Kill all seven enemies to show **AREA CLEARED**; death shows **YOU DIED** with a
Respawn button (see the town's death screen). Neither end state pauses the shared
simulation. `R` resets the arena in place.

The camera spring arm collides with the generated geometry, so the new tiers do
not put the camera through floors or cliffs.

## Layout

```
project.godot
scenes/town.tscn          # default town simulation + HUD + local client
scenes/arena.tscn         # secondary arena simulation + HUD + local client
scenes/player.tscn        # over-the-shoulder camera rig + shared appearance stack
scenes/player_appearance.tscn  # reusable body, facing marker, sword, and bow
scenes/enemy.tscn         # shared grunt/brute scene + NavigationAgent3D
scenes/hud.tscn
scripts/simulation/level_simulation.gd  # authoritative world, slots, navmesh, run flow
scripts/client/local_presentation.gd    # HUD, hitstop, end screens, R reset
scripts/town.gd           # coastal site, districts, water kill plane
scripts/building_kit.gd   # house, stall, fountain, tower, pier, tree builders
scripts/blockout_kit.gd   # shared box, cylinder, roof, and ramp primitives
scripts/arena.gd          # octagonal tiers, stairs, cover
scripts/player.gd         # actor body: collision, health/regen, camera, HitZone host
scripts/player_appearance.gd  # shared body/cosmetic builder, materials, flash, and weapon swing presentation
scripts/player_equipment.gd# owned/equipped slots, derived inventory, accessory and off-hand rules
scripts/equipment_def.gd  # pure-data cosmetic item definition and slot enum
scripts/player_move_set.gd # private combat runtime: combo, jump, dodge, weapon selection, skills, storm
scripts/actor_intent.gd   # one tick of sampled actor input (held + edge-pressed)
scripts/actor_locomotion.gd # per-tick locomotion request applied by the actor body
scripts/combat_snapshot.gd# read-only combat observation surface (fresh copy)
scripts/combat_enums.gd   # canonical state/phase values shared by actor and runtime
scripts/skill_cast.gd     # skill phase machine + behavior-handler table
scripts/storm_aim.gd      # Arrow Storm aiming, marker, confirmation, cooldown
scripts/target_picker.gd  # candidates, alive filter, aim assist, vertical band, LOS
scripts/player_feedback.gd# camera shake, facing, and appearance event bridge
scripts/player_loadout.gd # stable-ID saved equipment capture and restore
scripts/enemy.gd          # enemy body: collision, health, HitZone host, visuals, signals, staging
scripts/enemy_action.gd   # windup/active/recovery timeline, stun/carry, strikes and projectiles
scripts/enemy_awareness.gd# aggro, first-attacker claim, LOS give-up, return, archetype chase
scripts/enemy_presentation.gd # health bar, weakness label, materials, telegraph glow, weapon tween
scripts/enemy_snapshot.gd # read-only enemy awareness/action/presentation observation surface
scripts/hit_zone.gd       # attack-shape module: derive, draw, and query volumes
scripts/hud.gd            # health, five-slot hotbar, storm prompt, equipment screen, overlays
scripts/skill_def.gd      # pure-data skill definition and behavior enum
scripts/weapon_def.gd     # weapon combo profile, air mode, skills, visual style, two_handed
scripts/weapon_skill_set.gd
scripts/arrow.gd          # anti-tunneling projectile shared by bow shots and summoner orbs
scripts/arrow_storm.gd    # world-owned five-second storm damage zone
scripts/input_setup.gd    # input actions registered before the scene loads
resources/skills/         # SkillDefs plus the greatsword and bow WeaponSkillSets
resources/weapons/        # greatsword and bow WeaponDefs
resources/equipment/      # 14 cosmetic EquipmentDefs for the starter wardrobe
tests/town_smoke.tscn     # headless town layout, navmesh, and end-flow checks
tests/combat_smoke.tscn   # headless combat and arena integration checks
tests/equipment_smoke.tscn# headless equipment screen, unarmed, cosmetics, and modal-input checks
tests/hit_zone_smoke.tscn # headless shape table, target filtering, and path checks
tests/moveset_smoke.tscn  # headless move-set runtime, intent, snapshot, and handler table
tests/loadout_smoke.tscn  # headless runtime loadout and saved-equipment checks
tests/flat_arena.tscn     # flat mechanics fixture derived from arena.tscn
```

Weapon combo values and skill balance live in the `WeaponDef` and `SkillDef`
resources, resolved through the validated content registry instead of actor
scene overrides. Player and enemy base stats come from the identified tunable
resources. Arena ring dimensions, town district coordinates, and spawn points
are named constants in `scripts/arena.gd` and `scripts/town.gd`.

## Validation

```sh
godot --headless --path . res://tests/combat_smoke.tscn
godot --headless --path . res://tests/private_access_smoke.tscn
godot --headless --path . res://tests/hit_zone_smoke.tscn
godot --headless --path . res://tests/moveset_smoke.tscn
godot --headless --path . res://tests/town_smoke.tscn
godot --headless --path . res://tests/loadout_smoke.tscn
godot --headless --path . res://tests/equipment_smoke.tscn
```

The private-access guard scans every test script for `owner._member` reads. It
allows only world-fixture helpers (`town`, `arena`, `simulation`); actor state
must go through intents, snapshots, or the enemy staging verbs.

The dedicated shape test boots no player or arena: it stages collision bodies
and world walls, then asserts the written shape table, target filtering,
attacker and dead-target exclusion, ordered path reports, and the forward-half
dash regression through `HitZone`'s four domain verbs and its read-only shape
description.

The scene-level combat smoke test loads a flat fixture for movement and combat
mechanics, then the real vertical arena for integration. It covers combo
targeting, no-stun basic attacks, the finisher arc, brute stun rules, dash
damage/carry/release and its forward-half hit regression, grounded and airborne
dash direction, collide-and-slide, dash cooldown gating, jump height, double-jump
reset rules, coyote time, jump buffering, jump cancels, sprint momentum,
air-slash 3D aim and one-per-airtime gating, vertical hit bands, cover LOS,
player-only enemy swing targets, camera framing across yaw angles,
reticle-based light targeting, dodge i-frames and charges, air-dodge vertical
conservation and direction fallbacks, air-slash committed frames, touchdown
continuation, airborne exit velocity, out-of-combat health regen,
both end screens, every greatsword skill (radial range/stun/push, reticle
overhead and weakness, ground and air slam corridors, charged sweep
delay/auto-fire/aim lock), hit-zone node ownership, visibility timing, cancels
and death, shape descriptions, overlapping attack ownership, weapon data and
equipment changes, in-flight weapon snapshots, per-weapon cooldown persistence,
visible arrow travel, query-only path ownership, and cover, the bow 10/11/30
combo, airborne combo and landing reset, Evasive Shot and its hop, Triple
Volley sequencing, Arrow Storm
targeting/cancels/ticks/height band/cylinder shape/persistence, Concussive Shot
knockback and brute immunity, Charged Shot pierce and aim tracking, bow hit
kinds and weakness, skill priority and dodge cancels, the five-slot hotbar, all
twelve stair routes, navmesh baking and cross-tier
pathing, enemy chase across tiers, 10 m LOS aggro, damage provocation, the
3 s give-up rule with no hard post leash, the archer kite/telegraph/cover flow,
the summoner cap and orb pressure, return-to-post, re-aggro, spawn distribution,
and the seven-enemy clear flow.

The equipment smoke test boots the real content pack, flat arena simulation,
player, HUD, and local presentation layer. It covers the fourteen starter
cosmetics, the starting equipped set and derived inventory, opening the screen
with `I`, cursor/modal state, live movement and sprint, suppressed camera and
combat input, double-click equip/unequip, the unarmed profile and air attack,
off-hand inactivity under a two-handed weapon, accessory interchangeability and
the full-slots rule, hotbar rebuilds, per-weapon cooldowns surviving a
round-trip, world/preview cosmetic parity, and closing the screen on run end and
reset.

The town smoke test covers the safe spawn, fountain animation, the fifteen-enemy
roster and its district composition, procedural enemy props, archer kiting and
cover, dagger pressure, the summoner cap and surviving summons, summoned minions
counting toward the clear, camera collision, navmesh paths from every post,
AREA CLEARED, the water death flow, and R resetting the town in place.

## Deferred

Real models and animations, audio, lock-on, gamepad support, air combo chains,
stamina, skill acquisition/progression, stealth mechanics, additional weapons,
further enemy types beyond the five shipped archetypes, enemy
patrol/shared-aggro behavior, and saving.
