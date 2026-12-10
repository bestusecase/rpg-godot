# Game Design Document

> Living design document for the RPG project. Captures the vision, systems, and
> ideas for later development. Nothing in the **Future Development** section is
> scheduled for implementation unless explicitly promoted.

## Design Direction

The game is envisioned as a hybrid inspired by **Guild Wars 2** and
**Warframe**, aiming for **more build customization options than either**.

- **Guild Wars 2** is the reference for the open world, dynamic events, and
  event-driven exploration.
- **Warframe** is the reference for deep, modular build customization and
  varied loadouts.
- The goal is to go **further than both** in the number and variety of viable
  builds.

This is a directional target rather than locked scope; the specific systems
borrowed from each reference will be decided as they are designed.

### World & Technology

**Status:** Design note — not yet implemented.

The world is **science fantasy**: a medieval society whose most advanced
technology is driven by **aether**, a force that behaves like magic and is
studied with the rigor of engineering. Aethercraft is rare, handmade, and
guild-bound — rune-inscribed brass and oak, aether-lit halls, engines tended
by licensed attuners — so daily life still looks medieval even where the
machinery is extraordinary.

An aether engine is part machine, part instrument, and part shrine. It cannot be
mass-produced; it depends on rare **ley springs**, skilled **attuners**, and the
charters that control both. That scarcity is the setting's central political
fact: powers that monopolize aethercraft keep the Wilds — the lands between
the cities — dependent, and the current flows toward the cities long before it
reaches the settlements.

This is not steampunk with a fantasy coat. There are no factories or universal
fuel; each engine is built for its site and purpose, and its maintenance is a
guild secret. The playable slice does not yet show aethercraft — this note
describes how technology should read as it is introduced, visible in lamps,
workshops, and engines before it becomes common in play.

### Characters

Characters are **anthropomorphic animals** presented in a
**Disney/Pixar-inspired** visual style. The first four species planned for the
cast are:

- **Wolf**
- **Cat**
- **Frog**
- **Falcon**

---

## Playable Prototype

**Status:** In development.

The first playable slice launches into a **coastal town** roughly 110 x 80 m:
a central plaza with an animated fountain, a market street, two climbable
towers, two piers over the water, and a field strip. A fixed occupying force of
fifteen enemies across four district identities holds the town: grunts, brutes,
dagger skirmishers, archers, and a plaza summoner. Clearing all fifteen ends the
run. Falling into the harbour ends it too. The layout is a seeded, code-built
dressed blockout with pastel houses, prism roofs, awned stalls, and a
golden-hour sky. See [`docs/TOWN_LEVEL.md`](docs/TOWN_LEVEL.md) for the layout,
roster, and architecture.

The original **three-ring arena** remains available as a secondary scene. It
tests the fast sword archetype (three-hit combo, dodge, full-3D dash attack),
vertical traversal and combat (double jump, upward/diving dash, 3D air slash),
and enemy awareness (navmesh chasing, line-of-sight aggro, and a three-second
give-up rule with no hard post leash) ahead of the classless skill system. Local
play now uses a character sheet opened with `I` instead of the old backtick
weapon swap; it supports empty slots, unarmed combat, cosmetic gear, and a
derived inventory. See
[`docs/COMBAT_PROTOTYPE.md`](docs/COMBAT_PROTOTYPE.md) for controls, stats, and
architecture.

---

## Future Development

### Skills

**Status:** The combat prototype still uses fixed five-skill weapon kits. The
tree-based, classless system below is designed but not implemented; the
equipment screen (#210–#216) lands first. See
[`docs/specs/skill-trees.md`](docs/specs/skill-trees.md) for the full spec.

Skills are **classless**. Characters are defined by the nodes they have unlocked
and the loadout they bring, not by a fixed class. The system has two layers:
progression (a finite pool of skill points spent in trees) and a combat loadout
(three weapon slots, three utility slots, and three trait slots).

#### Trees and loadout

For slot rules, there are two tree categories:

- **Weapon trees** — one per weapon type (greatsword, bow, unarmed, staff, ...).
  Their active skills fill the three weapon slots and require that weapon
  equipped. Every weapon type auto-unlocks three free default skills on first
  equip, so a character can always fill the weapon bar. Unarmed has its own
  tree and is available from the start.
- **Non-weapon trees** — magic schools (Fire, Water, Air, Earth, Summoning,
  Illusion, Necromancy, ...) and other trees (Mobility, Survival, Stealth, ...).
  Their active skills are **utility skills** and fill the three utility slots
  regardless of equipped weapon. Some non-weapon nodes may require weapon-tree
  nodes (for example, advanced magic requiring staff techniques), but casting
  is never weapon-gated.

**Traits** are passive nodes from any tree. They fill a separate three-slot
Passive Loadout and remain active regardless of the equipped weapon. In the
first version they are flat or simple conditional modifiers; triggered procs,
summon traits, and ally effects come later.

#### Progression

Every node is single-rank. Advanced nodes require specific named prerequisite
skills, and all listed prerequisites must be unlocked. Prerequisites may cross
any tree boundary at any tier, creating hybrid builds. Each weapon type starts
with its three defaults; everything else costs points, with higher tiers costing
more.

A character earns a finite pool of roughly 30 skill points from levels and major
quests, so builds specialize rather than eventually unlocking everything.
Weapon trees are discovered by equipping the weapon type; non-weapon trees are
learned from trainers or quests. A full respec is available at trainers for a
modest fee.

Loadouts are reconfigured out of combat anywhere: three weapon skills from the
equipped weapon's tree, three utility skills from non-weapon trees, and three
traits. Each weapon type remembers its chosen three. Cooldowns follow the skill,
not the slot, so swapping a skill out and back never skips a timer. Skills are
cooldown-gated; a mana or energy system may be added later.

This structure also leaves room for:

- New weapons and weapon types with their own trees.
- New magic schools and utility trees.
- Special **legendary weapons** that grant unique nodes unavailable anywhere
  else.

#### Initial Character Archetypes

The first three character archetypes to receive developed skill sets are:

- **Hulking Mace Warrior** — Wields a mace and relies on slow, devastating
  attacks. Known abilities include a shoulder charge and grabbing and throwing
  enemies. More abilities TBD.
- **Fast Greatsword Warrior** — Wields a greatsword with a fast fighting style
  built for taking on swarms of enemies.
- **Sneaky Archer** — A stealth-oriented archer. Known abilities include rain
  of arrows and a charge shot.

These are archetypes and build directions within the classless skill system,
not rigid classes.

### Open World, Dynamic Events & Procedural Dungeons

**Status:** Design note — not yet implemented.

The game takes place in an **open world** where **dynamic events** occur
independently of the player. Players can choose to follow these events rather
than only pursuing fixed questlines.

- **Dynamic events** unfold across the world. Some are self-contained
  encounters, while others lead the player into **procedurally generated
  dungeons**.
- **Procedurally generated dungeons** are not limited to one theme or shape.
  They could be anything from a human-made mansion to a lava-filled cave
  system, with the theme determined by the event that spawned them.
- **Interconnected outcomes:** the results of events affect one another and
  persist in the world. Whether the player intervenes — and how — changes
  future events.

**Illustrative example:**

1. A group of monsters attacks a village as a dynamic event.
2. If nobody stops the monsters, they take over the village, kill all the NPCs
   there, and begin preparing another attack from it.
3. That follow-up attack can be prevented by reclaiming the village — a new
   event created by the outcome of the first.

This creates a chain of consequences where ignored or failed events escalate,
and player actions can spawn, redirect, or resolve later events.

### Cities & Civilizations

**Status:** Design note — not yet implemented.

The open world is interspersed with **cities belonging to different
civilizations**. Cities range from **diverse, multi-species hubs** to
**monorace settlements**, giving each its own identity. These cities act as
**safe zones** where players can take a break from adventuring and:

- Craft items.
- Buy and sell items.
- Unwind and prepare for the next expedition.

Different civilizations provide a natural basis for distinct architecture,
culture, and available goods.

### The Wilds

**Status:** Design note — not yet implemented.

The lands between the cities are known as **The Wilds**. They are populated by
loose collections of:

- Tribes.
- Families.
- Adventurers.
- Settlements belonging to the city-states.

By default, player characters are part of The Wilds.
