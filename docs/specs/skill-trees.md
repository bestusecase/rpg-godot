# Skill trees, loadouts, and progression

> Design spec. Not implemented yet. The equipment HUD work (#210–#216) lands
> first; this document is the source of truth for the skill system that follows.

## Problem Statement

The combat prototype gives every weapon one fixed `WeaponSkillSet` of exactly
five skills. A player cannot choose which skills to bring, unlock anything, or
build a character around a combination of weapon, magic, and passive effects.
Content validation hard-requires five slots (`REQUIRED_SKILL_SLOTS`), the HUD
draws exactly five squares, and keys `1`–`5` activate them.

This blocks the classless build customization described in `GAME_DESIGN.md`.
The game is meant to have more viable builds than Guild Wars 2 or Warframe:
characters should be defined by what they have unlocked and what they choose to
bring, not by a fixed class or a weapon's preset kit.

The equipment screen (#210–#216) is already scoped as the first step toward
deliberate loadouts. It equips one weapon at a time and treats an empty weapon
slot as unarmed. This spec defines the skill layer that sits on top of it.

## Solution

Replace the fixed five-skill kit with a tree-based build system:

- **3 weapon slots** filled from the equipped weapon type's tree.
- **3 utility slots** filled from non-weapon trees (magic schools and other
  trees). Utility skills are inherent to the character and never require a
  weapon to cast.
- **3 trait slots** in a separate Passive Loadout, filled from any tree. Traits
  are weapon-agnostic once unlocked.

Progression is a finite, respeccable pool of skill points. Nodes are
single-rank and gated by specific named prerequisites, which may cross any tree
boundary at any tier. Every weapon tree auto-unlocks three prerequisite-free
default skills, so any character can always fill the weapon bar after equipping
a weapon.

The first implementation slice ships the greatsword, bow, and unarmed weapon
trees, the Fire magic school, and the Mobility utility tree, local-only.

## Vocabulary

| Term | Meaning |
| --- | --- |
| **Weapon tree** | One tree per weapon type (greatsword, bow, unarmed, staff, ...). Its active nodes fill the 3 weapon slots. |
| **Non-weapon tree** | Any tree that is not a weapon tree. Includes magic schools (Fire, Water, Air, Earth, Summoning, Illusion, Necromancy, ...) and other trees (Mobility, Survival, Stealth, ...). |
| **Weapon skill** | An active node in a weapon tree. Requires that weapon equipped. |
| **Utility skill** | An active node in a non-weapon tree. Castable regardless of equipped weapon. |
| **Trait** | A passive node from any tree. Equipped in the Passive Loadout. |
| **Default skills** | The three tier-1 active nodes of a weapon tree, auto-unlocked on first equipping that weapon type. |
| **Node** | One unlockable entry in a tree. Either an active skill or a trait. |
| **Tier** | A node's depth in its tree. Tier 1 is the entry tier. |
| **Discovered tree** | A tree the character can spend points in. Discovery is separate from spending. |
| **Loadout** | The 3 weapon + 3 utility active slots plus the 3 trait slots. |

For slot rules, the only tree distinction that matters is **weapon vs
non-weapon**. The magic/utility family split is presentation and content
grouping, not a slot rule.

## User Stories

1. As a player, I want to choose three skills from my equipped weapon's tree,
   so that two characters with the same weapon can play differently.
2. As a player, I want three utility skills from magic and other trees, so that
   my weapon choice does not dictate my entire build.
3. As a player, I want three passive traits in a separate menu, so that I can
   shape my character without spending active slots.
4. As a player, I want to equip a weapon and immediately have three usable
   skills, so that I am never stranded with an empty weapon bar.
5. As a player, I want unarmed to have its own tree, so that fighting without a
   weapon is a real build rather than a punishment.
6. As a player, I want magic to work with any weapon, so that I can be a
   spellblade, a pure caster, or a martial artist without a staff tax.
7. As a player, I want staff techniques to unlock advanced magic, so that
   weapon investment and spell investment can reinforce each other.
8. As a player, I want to see locked trees and nodes with their requirements,
   so that I can plan a build.
9. As a player, I want limited points, so that my choices define a build
   instead of eventually unlocking everything.
10. As a player, I want prerequisites to be specific named skills, so that
    paths through a tree are legible and intentional.
11. As a player, I want prerequisites to be checked by what I have unlocked,
    not by what is currently slotted, so that changing my bar never invalidates
    progress.
12. As a player, I want to respec fully at a trainer for a modest cost, so that
    I can experiment without being trapped.
13. As a player, I want to change my loadout out of combat anywhere, so that I
    can adapt between fights.
14. As a player, I want loadout changes locked during combat, so that I cannot
    counter-pick mid-fight.
15. As a player, I want each weapon type to remember its chosen three skills, so
    that re-equipping a weapon restores my configuration.
16. As a player, I want cooldowns to follow the skill, not the slot, so that
    swapping a skill out and back cannot skip a timer.
17. As a player, I want empty slots to be legal, so that I can run a partial
    build while I unlock more.
18. As a player, I want no duplicate skills in my bar, so that the loadout stays
    meaningful.
19. As a player, I want to reorder my slots freely out of combat, so that I can
    build muscle memory.
20. As a player, I want keys `1`–`3` for weapon skills and `4`–`6` for utility
    skills, so that the two halves of the bar are predictable.
21. As a player, I want a dedicated Skills screen, so that tree spending and
    loadout management are not buried in the equipment screen.
22. As a player, I want the equipment screen to stay about gear, so that the two
    systems remain easy to learn.
23. As a player, I want magic to be cooldown-based for now, so that I do not
    need to manage a second resource while learning the build system.
24. As a player, I want traits to be simple stat or conditional bonuses in the
    first version, so that I can understand what they do.
25. As a player, I want my unlocked nodes and loadouts saved per character, so
    that my build survives sessions.
26. As a player, I want a removed or renamed node to refund its points instead
    of corrupting my character, so that content updates are safe.
27. As a combat designer, I want trees and nodes defined as data, so that I can
    tune content without editing behaviour code.
28. As a combat designer, I want validation to reject broken trees, so that a
    bad content pack never becomes active.
29. As a developer, I want the first skills slice to be local-only, so that the
    build system can land before server authority and protocol work.
30. As a developer, I want stable IDs for trees, nodes, and effects, so that
    saves and future online play reference the same content.

## Implementation Decisions

### Tree and node data model

Add `SkillTreeDef` and `SkillNodeDef` resources, plus a new `TraitDef`
passive payload:

- `SkillTreeDef` — one tree. Fields:
  - `id: StringName`
  - `display_name: String`
  - `category: Category` — `WEAPON` or `NON_WEAPON`.
  - `family: Family` — `WEAPON`, `MAGIC`, or `UTILITY`. Presentation and
    content grouping only; slot rules read `category` only.
  - `weapon_type: StringName` — required for weapon trees; names the stable
    weapon type (`greatsword`, `bow`, `unarmed`, `staff`, ...). Empty for
    non-weapon trees.
  - `default_node_ids: Array[StringName]` — exactly three for weapon trees.
  - `discovery: Discovery` — `START`, `AUTO`, `TRAINER`, or `QUEST`.
    Weapon trees use `AUTO` (first equip) except `unarmed`, which uses `START`.
    Non-weapon trees use `TRAINER` or `QUEST`.
  - `discovery_ref: StringName` — trainer/quest stable ID; required unless
    discovery is `START` or `AUTO`.
  - `nodes: Array[SkillNodeDef]`

- `SkillNodeDef` — one node. Fields:
  - `id: StringName`
  - `display_name: String`
  - `description: String`
  - `color: Color`
  - `tree_id: StringName`
  - `tier: int` — 1, 2, or 3.
  - `cost: int` — 0, 1, 2, or 3 by schedule.
  - `kind: Kind` — `ACTIVE` or `TRAIT`.
  - `active_skill: SkillDef` — set when `kind == ACTIVE`.
  - `trait: TraitDef` — set when `kind == TRAIT`.
  - `prerequisites: Array[StringName]` — node IDs; all required (AND).
  - `branch: StringName` — optional grouping for UI layout.

`SkillDef` remains the active-skill payload: behaviour, cooldown, damage,
shape, timing, projectile, and storm fields. `TraitDef` is the new passive
payload (see below). A node sets exactly one of `active_skill` or `trait`,
matching its `kind`.

`WeaponSkillSet` and `REQUIRED_SKILL_SLOTS` are retired. `WeaponDef` no longer
owns an ordered five-skill set; the weapon type resolves to its `SkillTreeDef`.

### Tree shape and costs

| Tree | Shape | Costs |
| --- | --- | --- |
| Weapon | 3 defaults (all of tier 1) + ~4 tier-2 + ~5 tier-3 ≈ 12 nodes across 2–3 branches | Tier 1 = 0, tier 2 = 1, tier 3 = 2 |
| Magic school | ~10 nodes, 3 tiers (≈3/4/3) | Tier 1 = 1, tier 2 = 2, tier 3 = 3 |
| Utility tree (non-magic, non-weapon) | 6–8 nodes, 2 tiers | Tier 1 = 1, tier 2 = 2 |

All nodes are single-rank. Buying a node once unlocks it permanently until a
respec. Maxing a weapon tree costs ≈12 points; maxing a 10-node non-weapon tree
costs ≈20.

Magic schools have no free cantrip. Their entry nodes cost 1 point. Weapon
tier-1 defaults are the only free nodes in the system.

### Defaults and the weapon-slot floor

Every weapon tree has exactly three **default nodes**. They are:

- tier 1;
- active (`kind == ACTIVE`);
- cost 0;
- prerequisite-free;
- auto-unlocked the first time the character equips that weapon type;
- the tree's only tier-1 nodes.

The three defaults pre-fill that weapon's three weapon slots. They remain owned
afterwards, including across respec, and can be replaced in the bar once other
nodes are unlocked.

`unarmed` is a weapon type for skill purposes. It has its own tree and defaults,
and is available from character creation. The equipment layer still represents
unarmed as an empty weapon slot, not an inventory item or manifest equipment
entry (see #210/#212). The skills layer resolves an empty weapon slot to the
`unarmed` tree.

Every non-weapon tree must contain at least one prerequisite-free entry node so
that a character can start spending in it after discovery.

### Prerequisites

- Prerequisites are specific named node IDs. There are no generic "any two
  nodes" requirements in v1.
- All listed prerequisites must be unlocked (AND). OR groups may be added later.
- Prerequisites check **unlocked** state, not current slotting.
- Prerequisites may cross active/trait and weapon/non-weapon boundaries at any
  tier. A weapon tier-1 node may require a node in another tree; a magic node
  may require a staff-tree node; a trait may require an active, and vice versa.
- The unlock graph must be acyclic across all trees.
- A node cannot list itself or a duplicate prerequisite.
- Unlocking a node requires every prerequisite to be unlocked first; the
  unlock action is rejected otherwise.
- Default nodes never have prerequisites.

### Progression and point economy

- A character has a finite pool of **about 30 skill points** at full
  progression, earned from level-ups plus major quests and trainer milestones.
  The exact curve is tuning; there is no infinite grind.
- Active and passive nodes draw from the same pool.
- Spent points are derived from the costs of unlocked nodes; they are never
  stored separately.
- Weapon trees are discovered automatically when the character first equips
  that weapon type. Unarmed is discovered from the start.
- Non-weapon trees are discovered through a trainer or quest. Discovery does
  not cost points and does not unlock nodes.
- After discovery, points and prerequisites are the only gates.
- Single-rank nodes. No ranks, no per-node levelling.
- **Full respec only**, at a trainer, for a modest fee (free in the prototype):
  - refunds every point spent on non-default nodes;
  - relocks every non-default node;
  - keeps default nodes, discovered trees, and earned points;
  - resets weapon loadouts to defaults and clears utility/trait loadouts that
    are no longer owned.
- Per-tree or per-node respec is out of scope for v1; cross-tree prerequisites
  make partial refunds unsafe without dependency-aware handling.

### Loadout rules

- Three weapon slots, three utility slots, three trait slots.
- Weapon slots accept only active nodes from the equipped weapon's tree.
- Utility slots accept any unlocked active node from a non-weapon tree.
- Trait slots accept any unlocked trait from any tree.
- Empty slots are legal. A newly equipped weapon pre-slots its three defaults.
- Each weapon type remembers its own three-skill selection. Re-equipping a
  weapon restores that selection; a missing or no-longer-unlocked skill falls
  back to a default.
- No duplicate skill or trait in the same bar. The same node cannot occupy two
  slots.
- Reordering is free out of combat.
- Loadout changes are allowed out of combat anywhere and are free and instant.
  They are locked during combat. Initial definition of "in combat": the
  existing damage/regen timer has not expired (about 5 seconds since the
  character last dealt or took damage); tune later.
- Keys `1`–`3` = weapon slots; `4`–`6` = utility slots.
- Trait slots are not on the main bar; they are managed and displayed on the
  Passive Loadout page.
- Cooldowns are per skill ID. They tick while the skill is unslotted or its
  weapon is swapped out, and loadout changes never refund or reset them. A
  newly slotted skill arrives already cooling down if recently used.

### Cooldowns and resources

- All active skills are cooldown-gated. There is no mana, energy, focus, or
  stamina resource in v1.
- Trait effects do not add a resource system in v1.
- A later energy/mana layer is explicitly deferred.

### Trait effects

`TraitDef` is a pure-data passive effect. V1 supports two kinds:

- **Flat modifier** — always-on change to a player stat. Examples: `+10%`
  damage, `+20` max health, `+1` dodge charge, `-10%` cooldown on a named tree.
- **Conditional modifier** — a flat modifier that applies while a condition
  holds. Examples: `+10%` damage while above 50% health; `+15%` move speed for
  3 seconds after equipping a weapon.

V1 constraints:

- Traits affect the player only. No ally, summon, or enemy effects.
- No triggered procs ("on kill", "on hit", "on dodge") in v1.
- No per-skill behaviour scripting in v1. A later schema can add trigger and
  skill-modifier fields.
- Same-stat percentage modifiers stack additively in v1; caps are tuning.
- A trait is active only while equipped in one of the three trait slots.

### Persistence

Per character, stable IDs only. The saved skill state contains:

| Field | Rule |
| --- | --- |
| `skill_points_earned` | Non-negative integer. Total points ever granted. |
| `discovered_tree_ids` | Array of tree stable IDs. |
| `unlocked_node_ids` | Array of node stable IDs, including free defaults. |
| `weapon_skill_loadouts` | Map of weapon-type ID → ordered array of three node IDs (empty entries allowed). |
| `utility_skill_slots` | Ordered array of three node IDs or empty entries. |
| `trait_slots` | Ordered array of three node IDs or empty entries. |
| `skill_cooldowns` | Map of skill ID → absolute Unix-ms deadline (existing shape). |

Rules:

- Spent points are derived from the sum of unlocked node costs. A save with a
  mismatched or impossible spend is rejected or repaired by dropping nodes,
  never by trusting a stored spent total.
- Every ID resolves through the active `ContentRegistry` on load.
- An unknown/removed unlocked node is dropped and its points effectively
  refunded. An unknown loadout entry falls back to that weapon's default or an
  empty slot.
- A loadout entry pointing at a node the character no longer has unlocked falls
  back the same way.
- Saved state never contains `res://` paths, resource objects, instance IDs, or
  display names.
- Persistence is per character, consistent with the existing character store.
- The first skills slice is local-only. Server-authoritative activation,
  trait effects, and online persistence are a follow-up.

### UI

- The equipment screen (`I`) remains gear-only: weapon/off-hand/accessory slots,
  armor, inventory, and preview. It hides the normal hotbar while open.
- Add a separate **Skills screen** (`K`) with two pages:
  - **Trees** — a tree browser grouped by Weapon / Magic / Utility. Shows node
    tier, cost, prerequisites, lock state, and current points. Spending is
    blocked in combat or when requirements are unmet, with a status message.
  - **Loadout** — the 3 weapon slots, 3 utility slots, and 3 trait slots.
    Assignment and reordering are blocked in combat.
- The combat HUD shows six active slots in two visually separated groups
  (`1`–`3` weapon, `4`–`6` utility). Optionally show three compact trait
  indicators near the health bar; the Passive Loadout page is the authoritative
  view.
- Locked trees and nodes are visible but dimmed with their requirements shown,
  so players can plan.
- The Skills screen may open in combat for inspection, but spending and loadout
  changes are disabled.

### Content, manifest, and migration

- Retire `WeaponSkillSet` resources and the `weapon_skill_set` manifest type.
- Add `skill_tree` and `skill_node` manifest types. Nodes reference their
  `SkillDef` or `TraitDef` payload by stable ID.
- `WeaponDef` gains a `weapon_type`/tree reference or the tree declares its
  `weapon_type`; validation enforces exactly one tree per weapon type.
- The content schema version is bumped. The content version is bumped for the
  migration.
- Existing `SkillDef` resources are kept. The ten current weapon skills become
  node payloads.
- Existing content migration:
  - Greatsword defaults: `dash_attack`, `repulse`, `weakening_overhead`.
  - Greatsword tier 2: `jump_slam`, `charged_sweep`.
  - Bow defaults: `evasive_shot`, `triple_volley`, `concussive_shot`.
  - Bow tier 2: `arrow_storm`, `charged_shot`.
  - Unarmed: all-new defaults and later tiers.
- Tier 3 nodes for the existing weapons are authored in a later content pass;
  the first slice may ship the five existing nodes per weapon plus the new
  Fire/Mobility/Unarmed content needed to exercise the rules.
- At least one cross-tree prerequisite must ship in the first slice (for
  example, a Fire node requiring a Mobility node) so the rule is exercised.
- Input actions extend to `skill_6`. The local slice does not require a network
  protocol change; online authority is deferred.
- `unarmed` is a reserved weapon-type ID used by the skill tree layer. It is
  not an inventory item or a manifest equipment entry.

### Validation

The content registry must reject a pack when:

- a tree or node ID is missing, malformed, or duplicated;
- a resource's class does not match its manifest type;
- a tree's `category`, `family`, or `discovery` is invalid;
- a weapon tree has no `weapon_type`, or a non-weapon tree has one;
- a weapon tree does not have exactly three default nodes;
- a default node is not tier 1, is not active, has a cost other than 0, or has
  prerequisites;
- a weapon tree contains any tier-1 node outside its default set;
- a non-weapon tree has no prerequisite-free node;
- a node's tier, cost, or kind is outside the schedule;
- a node sets both or neither of `active_skill` and `trait`, or the set payload
  does not match `kind`;
- a node's `tree_id` does not match its containing tree;
- a prerequisite ID is unknown, self-referential, or duplicated;
- the unlock graph contains a cycle;
- a weapon tree's `weapon_type` does not resolve to a known weapon type
  (including `unarmed`);
- a non-weapon tree's discovery reference is missing or unresolvable;
- the `unarmed` tree is absent, or an equipment item claims the `unarmed` ID;
- a trait payload uses a deferred effect kind or an unsupported stat/condition.

Validation runs before activation, as with the current content pack. A failed
pack leaves the active registry unchanged.

## Testing Decisions

Tests use the existing headless content and gameplay seams. Do not add a second
test scene or test-only production hooks. The suites to extend:

- **Content registry smoke** — valid tree pack; exactly three defaults;
  duplicate/unknown IDs; bad tier/cost; default with prerequisites; cycle;
  cross-tree prerequisite; wrong node payload; missing non-weapon entry node;
  missing `unarmed` tree; equipment item claiming `unarmed`.
- **Loadout smoke** — per-weapon selection memory; three weapon + three utility
  + three traits; empty slots; duplicate rejection; reorder; fallback when a
  selected node is no longer unlocked; unarmed resolution from an empty weapon
  slot.
- **Progression smoke** — point grant, spend, derived spent total; AND
  prerequisites; discovery gating; unlock rejection; full respec refunds and
  relocks; defaults survive respec; loadouts reset correctly.
- **Combat smoke** — weapon active requires the weapon; utility casts with any
  weapon; traits remain active across weapon changes; cooldowns follow skill
  IDs across slot and weapon changes; keys `1`–`6`; six-slot HUD.
- **Trait smoke** — flat modifier changes the player stat; conditional modifier
  applies only while its condition holds; traits affect the player only.
- **HUD smoke** — six active slots in two groups; three trait slots on the
  Loadout page; locked trees/nodes show requirements; status messages for
  combat lock and unmet requirements.
- **Equipment integration** — equipping/unequipping updates the weapon tree and
  unarmed fallback; the equipment screen still hides the normal bar; in-flight
  attacks finish with their original weapon.

Run the full headless suite after each ticket, as the current specs do.

## Acceptance Criteria

- [ ] A character can equip a weapon and immediately use its three default
      tier-1 skills.
- [ ] Weapon trees have exactly three defaults; defaults are free,
      prerequisite-free, and survive respec.
- [ ] The bar has three weapon slots, three utility slots, and a separate
      three-slot trait loadout.
- [ ] Weapon slots accept only the equipped weapon's active nodes; utility
      slots accept any unlocked non-weapon active; traits accept any unlocked
      trait.
- [ ] Magic and other non-weapon actives are castable with any weapon.
- [ ] Traits remain active regardless of equipped weapon.
- [ ] Cross-tree prerequisites work at any tier, in any tree, including
      weapon↔non-weapon and active↔trait.
- [ ] Prerequisites are AND-only and check unlocked state, not current slotting.
- [ ] Node costs follow the weapon/magic/utility schedule; nodes are single-rank.
- [ ] The point pool is finite and capped around 30 at full progression; spent
      points are derived.
- [ ] Weapon trees discover on first equip; non-weapon trees discover via
      trainer/quest; unarmed is available from the start.
- [ ] Full respec at a trainer refunds points, relocks non-defaults, keeps
      defaults/discovery, and resets loadouts.
- [ ] Loadouts change out of combat anywhere and lock during combat.
- [ ] Each weapon type remembers its own three-skill selection.
- [ ] Cooldowns are per skill ID, keep ticking while unslotted/swapped, and are
      not refunded by loadout changes.
- [ ] The Skills screen (`K`) has Trees and Loadout pages; the equipment screen
      (`I`) stays gear-only.
- [ ] The HUD shows six active slots in two groups and exposes the trait
      loadout.
- [ ] Saved state uses stable IDs only and safely drops/refunds removed nodes.
- [ ] Invalid content packs fail validation without activating.
- [ ] Existing weapon, equipment, combat, loadout, network, and content suites
      still pass (network suites updated for the local-only slice as needed).
- [ ] The first slice ships greatsword, bow, unarmed, Fire, and Mobility
      content, including at least one cross-tree prerequisite.

## Out of Scope

- Mana, energy, focus, or any second resource system.
- Node ranks or per-node levelling.
- OR prerequisite groups.
- Triggered trait procs ("on kill", "on hit", "on dodge").
- Summon, pet, ally, or enemy trait effects.
- Skills affecting allies or summons.
- Full summoning, necromancy, and illusion systems and their content.
- Remaining magic schools and utility trees beyond the first slice.
- Online authority, protocol changes, and network persistence for the new
  skill system; first slice is local-only.
- Legendary weapons granting unique nodes or unique tree branches.
- Per-tree or per-node respec.
- Drag-and-drop UI, gamepad support, and key rebinding UI.
- Real icon art; code-drawn placeholder icons are acceptable.
- Final balance numbers, point curve, respec fee, and trait caps.
- The equipment screen's own unarmed/skill display beyond the empty-slot
  fallback; #212's "five empty hotbar slots" is superseded when this system
  lands.

## Further Notes

All balance values are first-pass. Point costs, the ~30-point cap, tree sizes,
cooldown values, trait percentages, and the combat-lock window are expected to
change after playtesting.

The tree schema is deliberately a single cross-tree DAG. That is what makes
hybrid builds possible, but it also means content authors must be careful with
cycles and reachability. Validation is the guardrail, not convention.

The equipment screen (#210–#216) remains the prerequisite. This spec assumes its
one-weapon-at-a-time model and its empty-slot unarmed state. When the skills
system lands, the five-slot hotbar and the "unarmed has no skills" behaviour
from #212 are replaced by the 3+3 bar and the `unarmed` tree.

Related design context lives in `GAME_DESIGN.md` and
`docs/COMBAT_PROTOTYPE.md`. The existing greatsword and bow kits become the
first weapon-tree content; their current fixed-set spec remains useful as
behaviour documentation for the individual skills.
