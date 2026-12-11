# Content manifest and stable-ID registry

The content manifest is the checked-in description of every deployable
gameplay resource. The registry loads that manifest into an isolated, validated
lookup table so a headless server, a connected client, or the deployment worker
can use the same stable IDs to reach the same `.tres` data.

The pack covers the existing weapons and skills, the player and enemy
tunables that drive health, movement, combat stats, awareness, behaviour
selection, ranged attacks, and archetype presentation, the cosmetic starter
wardrobe, plus the town spawn layout and town timeline rules. Equipment
definitions carry no gameplay stats. Geometry, scenes, navigation, and the named
spawn anchors themselves remain deploy-only and are intentionally not described
by the manifest.

## Files

| Path | Purpose |
| --- | --- |
| `content/manifest.json` | Checked-in content pack description. |
| `scripts/content/content_manifest.gd` | JSON reader and structural validator. |
| `scripts/content/content_registry.gd` | Resource loader, range/reference validator, stable-ID lookup, and saved-loadout resolver. |
| `scripts/content/content_pack_store.gd` | Isolated candidate staging, atomic activation, and rollback. |
| `scripts/content/runtime_content_applier.gd` | Stable-ID live bindings and the safe-tick-boundary update applier. |
| `scripts/content/content_pack_bundle.gd` | Fingerprinted manifest/resource bundle that installs a received pack under the client's `user://` cache. |
| `scripts/net/content_sync_server.gd` | Server negotiation: stage, offer, collect ready acks, expire, and publish at the shared boundary. |
| `scripts/net/content_state_watcher.gd` | Follows the deploy worker's `state.json` active-pack pointer. |
| `scripts/content/validate_content_cli.gd` | Headless pass/fail entry point for CI or a deploy worker. |
| `scripts/player_loadout.gd` | Stable-ID-only save/load seam for equipped weapon references. |
| `scripts/equipment_def.gd` | Pure-data cosmetic item definition and equipment-slot enum. |
| `scripts/player_equipment.gd` | Owned/equipped slot state, derived inventory, and local equip rules. |
| `scripts/player_tunables.gd` | Player health, movement, jump, camera, dodge, and combo fields. |
| `scripts/enemy_tunables.gd` | Enemy stats, awareness timings, and archetype fields. |
| `scripts/town_spawn_layout.gd` | Stable-ID player/enemy roster that references named posts. |
| `scripts/town_spawn_slot.gd` | One enemy posting: stable slot index, enemy ID, and post ID. |
| `scripts/town_rules.gd` | Town clear countdown, respawn cooldown, respawn safe distance, respawn invulnerability, and the respawn waypoint list. |
| `scripts/respawn_waypoint_def.gd` | One respawn waypoint: stable ID, display name, post reference, and halo scene. |
| `scripts/respawn_waypoint.gd` | Shared in-world halo marker instanced at each waypoint's post. |
| `scenes/respawn_waypoint.tscn` | The checked-in halo scene referenced by the `town_spawn` waypoint. |
| `scripts/town_posts.gd` | Deploy-only named spawn anchors; content may only reference them. |
| `resources/tunables/` | Checked-in player and enemy tuning resources. |
| `resources/town/` | Checked-in town spawn layout, town rules, and respawn waypoint resources. |
| `resources/equipment/` | Checked-in cosmetic `EquipmentDef` resources. |
| `tests/content_registry_smoke.gd` | Acceptance and invalid-pack test suite. |
| `tests/content_pack_store_smoke.gd` | Store outcome, activation, and rollback test suite. |
| `tests/content_pack_bundle_smoke.gd` | Reads a deployed project tree, installs it, and proves staging uses the pack's values. |
| `tests/content_applier_smoke.gd` | Live update scenario: health ratio, cooldowns, HUD, new spawns, and quarantine. |
| `tests/content_sync_smoke.gd` | Two-client negotiation, shared activation, prediction rebind, and incompatible staging. |
| `tests/loadout_smoke.gd` | Runtime weapon loadout and saved-equipment reference suite. |
| `tests/equipment_smoke.gd` | Local equipment screen, unarmed, cosmetics, and modal-input suite. |

`ContentRegistry.load_and_validate(path)` returns a `Result` with an `errors`
array and a `failure` classification. The `registry` field stays `null` unless
every check passes, so callers never activate a partially loaded pack.
`ContentPackStore` builds on that entry point to stage, activate, and roll back
whole packs without exposing the live registry to candidates.

## Manifest schema

```json
{
  "content_schema_version": 1,
  "content_version": "1.9.0",
  "source_commit": "local",
  "compatibility": {
    "min_protocol_version": 1,
    "max_protocol_version": 1,
    "min_content_schema_version": 1,
    "max_content_schema_version": 1
  },
  "resources": [
    {
      "id": "greatsword",
      "type": "weapon",
      "path": "res://resources/weapons/greatsword.tres",
      "skill_set": "greatsword_skills",
      "references": [
        "dash_attack",
        "repulse",
        "weakening_overhead",
        "jump_slam",
        "charged_sweep"
      ]
    },
    {
      "id": "greatsword_skills",
      "type": "weapon_skill_set",
      "path": "res://resources/skills/greatsword.tres",
      "references": [
        "dash_attack",
        "repulse",
        "weakening_overhead",
        "jump_slam",
        "charged_sweep"
      ]
    },
    {
      "id": "dash_attack",
      "type": "skill",
      "path": "res://resources/skills/dash_attack.tres",
      "references": []
    }
  ]
}
```

### Top-level fields

| Field | Rule |
| --- | --- |
| `content_schema_version` | Positive integer understood by the reader. This build supports `1`. |
| `content_version` | Non-empty opaque version string. Server and client activation compares it exactly. |
| `source_commit` | Full or abbreviated Git commit (7-40 hex characters), or `local`/`dev` for a checked-in pack. The deploy worker stamps the candidate commit when it builds an activatable pack. |
| `compatibility` | Object with positive `min_*` / `max_*` protocol and content-schema versions. Minimums may not exceed maximums. |
| `resources` | Non-empty array of stable resource entries. |

### Resource entry fields

| Field | Rule |
| --- | --- |
| `id` | Stable ID. Unique across the whole manifest. |
| `type` | Exactly `weapon`, `skill`, `weapon_skill_set`, `player_tunables`, `enemy_tunables`, `town_spawn_layout`, `town_rules`, or `equipment`. Unknown types are rejected. |
| `path` | Existing `res://` path to the `.tres` resource. A client-installed pack rewrites received files to its own `user://` cache, so an installed manifest uses `user://` for the same entries. |
| `references` | Array of stable IDs. Weapons list their five hotbar skills; weapon skill sets list their five slot skills; skills, tunables, town spawn layouts, town rules, and equipment use an empty array. Every reference must resolve. |
| `skill_set` | Required for `weapon`; stable ID of the `weapon_skill_set` the weapon actually assigns. |

The checked-in manifest groups weapons, weapon skill sets, skills, enemy
tunables, player tunables, the town content, and the cosmetic equipment, and
sorts IDs inside each group. It uses
`source_commit: "local"` because a committed file cannot name its own commit;
the deploy worker replaces that field with the candidate commit before
activation. Keep the order stable to make reviews and diffs predictable.

The simulation resolves the player body from the `player_default` stable ID and
each enemy from its archetype stable ID (`grunt`, `brute`, `dagger`, `archer`,
or `summoner`). Both the server and a client loading the same pack therefore
apply the same values; no content-spawned actor carries its own stat overrides
in a scene or a code literal. The runtime fields on a content-spawned actor are
populated only by `apply_tunables`, so a pack that omits a required ID cannot
silently fall back to prototype values.

## Town spawn and rule content

The coastal town resolves two stable IDs at startup:

| ID | Type | Purpose |
| --- | --- | --- |
| `coastal_town_spawns` | `town_spawn_layout` | Co-op entry posts plus the fifteen authored enemy postings. |
| `coastal_town_rules` | `town_rules` | Clear countdown, post-respawn cooldown, the respawn safe distance, player respawn invulnerability, and the respawn waypoints. |

A `town_spawn_layout` resource carries:

| Field | Rule |
| --- | --- |
| `id` | Stable ID that must equal the manifest ID. |
| `player_post_ids` | Non-empty ordered list of named deploy-time anchors. Slot N uses entry N modulo the list length. No duplicate anchors. |
| `slots` | Non-empty ordered list of `TownSpawnSlot` postings. |

A `town_spawn_slot` carries:

| Field | Rule |
| --- | --- |
| `slot` | Stable wire and persistence identity, `>= 0`, unique within the layout. |
| `enemy_id` | Registered `enemy_tunables` stable ID. |
| `post_id` | Named anchor in `TownPosts`. |

A `town_rules` resource carries:

| Field | Rule |
| --- | --- |
| `clear_countdown_ms` | `>= 0`. Milliseconds the town stays cleared before the roster respawns. The checked-in value is `60000`. |
| `respawn_cooldown_ms` | `>= 0`. Milliseconds after a completed respawn before a fresh clear countdown may start. |
| `respawn_min_player_distance_m` | `> 0`. Minimum horizontal distance a respawning enemy keeps from a living player. |
| `respawn_invulnerability_ms` | `>= 0`. Milliseconds of invulnerability a player gets after respawning at a waypoint. `0` disables the guard. The checked-in value is `2000`. The death handler never hardcodes a duration. |
| `waypoints` | Ordered array of `RespawnWaypointDef` entries, described below. Each entry is validated as listed under "Respawn waypoints". |

### Respawn waypoints

Player death is temporary: the character, roster slot, and online lease are
kept, and the player respawns at a waypoint (see `docs/NETWORKING.md`). The
waypoints are content, owned by the `town_rules` resource. Adding one is a data
change, not a code change. The checked-in pack authors exactly one,
`town_spawn`, in `resources/town/respawn_waypoint_town_spawn.tres`.

A `RespawnWaypointDef` (an entry of `town_rules.waypoints`, not a separate
manifest entry) carries:

| Field | Rule |
| --- | --- |
| `id` | Stable waypoint ID, the only value the server and client exchange. It follows the stable-ID grammar and must be unique within the town rules' waypoint list. Waypoint IDs are not manifest resource IDs, so they do not share the manifest-wide uniqueness check. The checked-in value is `town_spawn`. |
| `display_name` | Non-empty after trimming whitespace. The name shown on the death-screen map pin. The checked-in value is `Town Spawn`. |
| `post_id` | Named anchor in the deploy-only `TownPosts` table. It must resolve. The checked-in value is `player_east_gate`. |
| `halo_scene_path` | Existing `res://` path of a `PackedScene` for the in-world marker, instanced at the post by `LevelSimulation` in local play and in the online presentation. The checked-in value is `res://scenes/respawn_waypoint.tscn` (a hovering blue halo over a glowing ground circle). |

Town respawn rules:

- A waypoint's position is never content data. The server resolves `post_id`
  through `TownPosts`, so a content update cannot place a respawn over water,
  inside geometry, or off the navmesh. The wire description of a waypoint is
  `{id, name, position}`, built from the server-resolved post position.
- Waypoint order is the stable order the server advertises and the client
  renders. The first authored waypoint is the default/current waypoint, used
  when a respawn request carries an empty `waypoint_id` and when a reconnect
  after the grace window respawns the character without a choice.
- The client sends only a waypoint ID. A request whose ID does not resolve
  through the active town rules is refused with `unknown_waypoint`; a request
  while alive is refused with `not_dead`.
- A respawned body has full health and is invulnerable for
  `respawn_invulnerability_ms`, applied identically by local play and the
  dedicated server.
- A waypoint whose post no longer resolves, or whose halo scene fails to load,
  is skipped at runtime rather than guessed: it is neither advertised nor
  marked in the world. Pack validation rejects these cases before activation,
  so this only guards against an unvalidated pack.

Waypoint validation rejects the whole pack, with an error naming the town
rules entry and waypoint index, for:

- a `null` entry in `waypoints`;
- an `id` that is not a valid stable ID;
- a duplicate waypoint `id` inside the same `waypoints` list (the error names
  the index of the first use);
- an empty or whitespace-only `display_name`;
- a `post_id` that is not a post in `TownPosts` (checked verbatim, so an
  unknown, empty, or misspelled post is rejected);
- an empty `halo_scene_path`, a path that does not exist, or a path that is not
  a `PackedScene`;
- a negative `respawn_invulnerability_ms`.

Validation does not currently require `waypoints` to be non-empty. A pack with
no waypoints still activates, but its death screen has no pin to respawn at, so
every town pack should author at least one.

The named anchors themselves are deploy-only scene data in
`scripts/town_posts.gd`. A content pack can re-post the occupying force and
choose which co-op entry anchors are used, but it can never supply or move a
coordinate, reshape collision, or change the navmesh. Validation resolves every
`player_post_ids` and `slot.post_id` against that anchor table, so a dangling
post ID rejects the whole pack before activation.

The slot index is also the identity used by the versioned #90 town snapshot and
the durable #98 `town_timeline` document. Renumbering or removing a slot is a
structural change: existing saved timelines key enemy state by that index.
Changing an enemy ID, a post, or a timing is a compatible content update.

The summoned minion archetype is content too: a `summoner` names it through
`summon_enemy_id` (checked-in value `dagger`), and validation rejects a dangling
reference just like a roster slot.

## Runtime weapon loadout

`LevelSimulation.spawn_player_slot` arms every player slot before the body's
`_ready` runs. It resolves the ordered `PlayerCharacter.DEFAULT_WEAPON_IDS`
(`greatsword`, `bow`) and `PlayerCharacter.DEFAULT_ACTIVE_WEAPON_ID` through the
active `ContentRegistry`, then calls
`PlayerCharacter.apply_content_loadout(registry)`. A pack that lacks either
weapon, its skill set, or any of its five skills is still a valid content pack
and can be activated, but this `LevelSimulation` refuses to spawn actors from it.

The spawned body records the stable weapon IDs in `weapon_ids` and reads every
weapon and skill value from those resources: the combo profile, air mode, five
`SkillDef` slots, cooldowns, damage, shapes, timings, and the projectile
speed/lifetime all come from the registry-owned `WeaponDef`, `WeaponSkillSet`,
and `SkillDef` instances. `get_active_weapon_id()`, `get_weapon_ids()`, and
`get_active_skill_set_id()` expose the current selection as stable IDs.

`PlayerCharacter` carries no preload fallback and no exported or literal
tuning default. A body that is not armed through `apply_content_loadout` has no
weapons, and a body that is not populated through `apply_tunables` has no
stats; both are required content seams. Standalone editor or fixture bodies
resolve their values through a validated `ContentRegistry` the same way the
gameplay spawn path does.

## Saved equipment references

`PlayerLoadout` is the save/load seam for the equipped weapon. The persistence
ticket stores one stable content ID:

```json
{
  "equipped_weapon_id": "greatsword"
}
```

| Field | Rule |
| --- | --- |
| `equipped_weapon_id` | Registered `weapon` stable ID. It must resolve against the player's candidate weapon list. |

The serialized dictionary never contains `res://` paths, resource paths,
`Resource` objects, engine instance IDs, display names, weapon lists, or derived
skill-set IDs. The owned weapon list and its order stay content-defined:
`PlayerCharacter.capture_loadout()` records only the equipped ID, and
`PlayerCharacter.restore_loadout(loadout, registry)` resolves it against the
body's existing weapons or the default loadout for a fresh body.

`ContentRegistry.resolve_weapon_loadout(weapon_ids, equipped_weapon_id)` returns
a `WeaponLoadout` with the resolved `weapons`, validated `weapon_ids`, and
`active_index`. IDs are validated verbatim against the shared stable-ID grammar;
they are never trimmed. Unknown IDs, padded or path-like IDs, wrong types,
duplicates, an empty list, or an equipped ID outside the list produce `errors`
and clear the resolved weapons. Restore is therefore all-or-nothing: a corrupt
or dangling reference leaves the player's existing weapons, equipped selection,
and skill set unchanged.

The loadout smoke test captures an equipped bow loadout, proves the serialized
form contains only the stable equipped ID, restores it onto fresh and live
players, clears per-player skill-set overrides in favour of the validated set,
rejects unknown/padded/wrong-type/corrupt references, and resolves the same ID
through two independently loaded registries.

## Stable ID rules

- IDs are lower-case ASCII: `[a-z][a-z0-9_]*`, at most 64 characters.
- An ID is permanent for the lifetime of the content it names. Renaming an ID is
  a structural change because saved state may refer to it.
- IDs must be non-empty and unique across every resource type, not just within
  a type.
- The ID in the manifest must equal the resource's own `id` property. Weapons,
  skills, weapon skill sets, player tunables, and enemy tunables all carry that
  property.
- Skill `arc_degrees` values must be within `(0, 360]`; dash and projectile
  radii and distances must be strictly positive.
- Weapon melee ranges plus `projectile_speed` and `projectile_lifetime` must be
  strictly positive; projectile timing is content, never a projectile-class
  default. `two_handed` is a data-driven boolean on every weapon.
- Equipment entries must define a non-weapon cosmetic slot, a non-empty display
  name and visual style, and unit-range primary/secondary colours. Invalid
  slots, wrong resource types, duplicate stable IDs, and missing resources are
  rejected before activation.
- Player tunables require positive health, movement, jump, camera, dodge, and
  vertical-band values, unit-range `air_control`, at least one dodge charge,
  and ordered pitch limits inside `-90..90`.
- Enemy tunables require positive health, movement, attack, awareness, ranged,
  and body values, non-negative damage/timings/summon-cap, a unit-range body
  colour, a valid `behavior` / `weapon_kind` value, and a summoner's
  `summon_enemy_id` must resolve to an existing enemy archetype.
- Town spawn layouts require at least one player entry post and one enemy slot,
  unique non-negative slot indexes, unique post anchors, and every enemy ID and
  post ID must resolve. Unknown posts and dangling enemy IDs are rejected.
- Town rules require a non-negative clear countdown and respawn cooldown plus a
  positive respawn safe distance. Negative timings are rejected. They also
  require a non-negative `respawn_invulnerability_ms` and valid respawn
  waypoints: stable, unique IDs, non-empty display names, resolvable posts, and
  existing halo scenes.
- References always use IDs, never object paths, resource instance IDs, or
  display names.
- Saved equipment references use the shared stable-ID grammar. IDs are checked
  verbatim, so leading or trailing whitespace and path-like strings are
  rejected instead of being trimmed into a match.

## Validation rules

The manifest reader rejects:

- missing, malformed, or non-object JSON;
- missing or wrongly typed top-level fields;
- an unsupported or out-of-range content schema version;
- an invalid `source_commit`;
- a protocol or schema compatibility range whose minimum is not positive or
  exceeds its maximum;
- missing, empty, wrongly typed, or non-`res://`/`user://` resource paths;
- paths that do not exist;
- missing required fields on a resource entry;
- unknown resource types;
- malformed, empty, or duplicate stable IDs;
- duplicate resource paths;
- malformed or duplicate reference lists;
- references on a skill, player-tunables, enemy-tunables, town-spawn-layout, or
  town-rules entry;
- references that do not resolve, or that point at the wrong type;
- weapon entries without a resolvable `weapon_skill_set`.

The saved-equipment seam rejects, without partially applying them:

- unknown weapon IDs, including skill and skill-set IDs that are not in the
  candidate weapon list;
- empty, padded, path-like, object, or non-string values masquerading as IDs;
- an equipped weapon ID that is absent from the candidate weapon list.

After the manifest structure passes, the registry:

1. Loads every resource under `res://`.
2. Verifies the loaded class matches the declared type.
3. Verifies the resource's own `id` equals the manifest ID.
4. Builds one stable-ID-to-resource map for all types.
5. Checks enum values: `WeaponDef.visual_style`, `attack_mode`, `air_mode`, and
   `SkillDef.behavior`.
6. Checks non-negative cooldowns, damage values, timings, stun/knockback, and
   projectile counts.
7. Checks positive ranges, radii, line sizes, speeds, projectile lifetimes,
   arcs, and storm values.
8. Checks every weapon has its declared `WeaponSkillSet`.
9. Checks each skill set has exactly five non-null `SkillDef` slots and that
   each slot's ID, path, and data match the independently registered skill.
10. Checks manifest references match the actual slot order in the resources.
11. Checks player tunables for positive stats and movement values, unit-range
    air control, a valid dodge charge count, and ordered pitch limits.
12. Checks enemy tunables for positive stats, attack, awareness, ranged, and
    body values, non-negative damage, timing, and summon-cap fields, valid
    `behavior` and `weapon_kind` names, a unit-range body colour, and a
    resolvable summoner `summon_enemy_id`.
13. Checks a town spawn layout for non-empty player entries and slots, unique
    slot indexes and post anchors, known post IDs in `TownPosts`, and enemy IDs
    that resolve to registered `enemy_tunables`.
14. Checks town rules for non-negative timings (including
    `respawn_invulnerability_ms`) and a positive respawn safe distance.
15. Checks each respawn waypoint for a stable, unique ID, a non-empty display
    name, a post known to `TownPosts`, and a halo scene that exists and is a
    `PackedScene`.

`LevelSimulation` additionally requires the default starting loadout to resolve
before it spawns actors. This is a simulation spawn requirement, not a registry
or `ContentPackStore` activation rule: a pack without a playable greatsword/bow
set still validates and can be activated, but a `LevelSimulation` reports
`content_error` and spawns nothing.

Any failure leaves `Result.registry` null. The active registry is never
mutated, so an invalid pack cannot change live content.

### Deployed packs and exported builds

A `data-deploy` pack mirrors the project root: `content/manifest.json` keeps
`res://` resource paths, and the files they name live under the same root. The
bundle reader resolves every `res://` entry against that root, so the dedicated
server distributes the pack's own bytes rather than the copies embedded in its
executable. When staging a runtime update, `ContentSyncServer` installs those
bytes into a writable `user://` cache and validates the installed manifest, so
the live registry also carries the pack's values. Without that step an exported
server would validate old PCK data under a new content version.

The export setting `editor/export/convert_text_resources_to_binary` must stay
`false` (the project default here). With conversion enabled, `.tres` files ship
as `.remap` + binary and cannot be read back with `FileAccess`, which leaves the
startup fingerprint empty and makes late joins fail with
`content_unavailable`. CI asserts that the exported dedicated server advertises
a non-empty fingerprint.

### Failure classification

`Result.failure` separates two conditions that both keep the registry null:

| Classification | Meaning | Examples |
| --- | --- | --- |
| `Failure.INVALID` | The pack itself is broken or this build cannot parse it. | Malformed JSON, unsupported schema, duplicate or empty IDs, dangling references, unreadable resources, bad ranges. |
| `Failure.INCOMPATIBLE` | The pack is well-formed, but its compatibility range excludes this build. | A protocol 2 pack on a protocol 1 build, or a pack that excludes the build's content schema. |

Validation runs from the outside in. Manifest structure and identifiers are
checked first, so a pack that cannot be parsed is `INVALID` even if its
embedded compatibility claims would exclude this build. Compatibility is
checked next, before resources load: a structurally valid candidate that
excludes this build is `INCOMPATIBLE`, and its resources are not loaded. Only
compatible packs proceed to resource and gameplay-range validation; failures
there are `INVALID`. `ContentPackStore` maps these classifications directly to
its `invalid` and `incompatible` staging outcomes.

## Compatibility and activation staging

The manifest declares two compatibility axes:

- **Protocol version** covers code-visible network and resource semantics. A
  server or client whose protocol is outside the pack's range rejects the pack
  before loading resources.
- **Content schema version** covers the manifest's own shape. A build rejects a
  manifest it cannot safely parse, and the manifest rejects a compatibility
  range that excludes its own schema.

`ContentPackStore` implements the in-process staging, activation, and rollback
contract. It has no Node, scene-tree, or tick dependency, so the deploy worker,
dedicated server, client, and tests share it:

```gdscript
var store := ContentPackStore.new()

var staged := store.stage("res://content/manifest.json")
if staged.is_staged():
    # staged.registry is validated but not live; other work can run here.
    store.activate(staged)

# At a later safe simulation boundary:
if store.can_rollback():
    store.rollback()
```

`stage(path)` reads and validates a candidate into a fresh, inactive
`ContentRegistry`; it never reads or writes `store.active` or `store.previous`.
Resources are reloaded from disk with `CACHE_MODE_IGNORE`, so a changed `.tres`
cannot be validated from a stale instance that the active pack still caches.
`activate(staged)` publishes that registry, and `stage_and_activate(path)` is
the convenience form for callers with no separate safe-boundary scheduler.

| Staging outcome | Meaning | Active pack |
| --- | --- | --- |
| `staged` | The candidate validated but is not live. | Unchanged. |
| `activated` | The candidate was published; the old active pack became `previous`. | Replaced. |
| `invalid` | The candidate has a schema, ID, reference, range, or resource failure. | Unchanged. |
| `incompatible` | The candidate is well-formed but excludes this build's protocol or content schema. | Unchanged. |
| `rolled_back` | `rollback()` restored the retained previous pack. | Replaced by the previous pack. |

`ContentPackStore` exposes `active`, `previous`, `last_result`,
`last_errors`, and `last_outcome_name()` for status and diagnostics. A failed
staging operation never clears the active pack and never replaces the previous
pack.

Activation is atomic in the single-threaded gameplay sense. `activate()` assigns
`previous = active` and then `active = staged.registry` in one synchronous call
with no `await`, signal, or engine callback between the assignments. The
candidate registry is fully built and immutable by convention before
publication. A tick therefore reads either the whole old registry or the whole
new one, never a partially applied pack. Callers that must apply compatible
scalar changes to existing entities at a safe boundary (later issue #105)
should schedule `activate()` themselves instead of using the immediate
convenience form.

A successful activation retains the pack that was active before it. The
`previous` registry is exposed for inspection, and `rollback()` swaps it back
into `active` while retaining the replaced pack as the new `previous`, so a
rollback can itself be rolled forward. `can_rollback()` is false before the
first activation. Each rollback records a fresh `rolled_back` result whose
`registry` is the pack it just restored.

The deploy worker (`services/data-deploy`, issue #106) polls `main`, validates
candidates through the same Godot CLI, activates newer packs under a file lock,
and stages feature branches without activating them. The dedicated server can
follow the worker's `state.json` active pointer with
`--content-state=<path>`; it validates that pointer's
`<active.path>/content/manifest.json`, negotiates it with connected clients, and
publishes it at a shared safe boundary. Incompatible packs are never activated;
the worker/server keep the candidate staged while the previous compatible pack
stays active.

Offline polling (#108) runs the same worker in-process from the player
launcher, pointed at `<offline data dir>/content` and the same Git stream. The
offline game server receives `--content-state=<offline data dir>/content/
state.json` and follows that pointer through the same staging and safe-boundary
reload. Online and offline therefore derive the same `content_version` and
fingerprint for the same commit; an invalid pack leaves the offline active
version unchanged, exactly as it does online. The worker is best-effort, so an
unreachable mirror never blocks local play.

See [`services/data-deploy/README.md`](../services/data-deploy/README.md) for
the worker CLI, status contract, data-directory layout, and rollback rules. The
worker is pull-only and never exposes a deployment webhook.

## Runtime updates and the safe-boundary applier

`RuntimeContentApplier` is the live half of the seam. It owns stable runtime
bindings for player and enemy bodies, HUD hotbars, and world effects. A binding
key is a content identity such as `player_slot:0`, `enemy_slot:3`,
`hud:player_slot:0`, or `effect:arrow_storm:7`; node paths, node names, and
engine instance IDs are never binding identity. The applier resolves every
resource through the active `ContentRegistry` by stable ID.

The update lifecycle is:

```gdscript
# Validate into an isolated candidate; live actors and HUD stay untouched.
var staged := simulation.stage_content_update(candidate_manifest)

# A tick boundary inside LevelSimulation applies it when every affected body
# is between actions. Tests/tools can disable auto-apply and call this.
var result := simulation.apply_content_update()
if result.is_deferred():
    # An attack, skill cast, storm aim, or enemy action is in flight.
    pass
```

`LevelSimulation` calls `apply_at_tick_boundary()` at the start of its physics
step, before this tick's actor callbacks. The registry swap and every rebind
happen synchronously inside one function with no engine callback between them,
so a tick observes either the whole old pack or the whole new pack.

| Change class | Runtime behaviour |
| --- | --- |
| Compatible scalar change (health, damage, timing, cooldown, movement) | Existing actors and HUDs rebind to the same stable IDs. Health keeps its ratio, a skill cooldown keeps its progress fraction, dodge recharge/gate keep their progress fractions, and the current state machine phase is untouched. |
| Structural addition (new stable ID) | Existing bindings are unchanged. Only a new spawn or a new effect can resolve the added ID. |
| Removal | Live bindings that use the removed ID are quarantined: they keep the previous validated resource and the rest of the candidate applies atomically. New spawns cannot resolve the removed ID. `commit_quarantine()` releases the retained resource only after every dependent body is gone. |
| Type change or incompatible archetype change | Handled like a removal: the affected binding is quarantined instead of being half-mutated. A player loadout or HUD skill set that no longer resolves is also quarantined. |

An in-flight attack, skill cast, storm aim, or enemy action **defers the whole
update** to a later tick boundary; the action therefore finishes with the
values it started with. Arrows and Arrow Storm zones copy their damage, timing,
and geometry when they spawn, so an already-live effect finishes on the old
pack while an effect spawned after the boundary uses the candidate pack. This
is the single defined outcome for effects: finish with old values, never split.

The scenario test drives a real town through two live updates, including an
in-flight attack deferral, a HUD rebind, a new-spawn archetype, an in-flight
projectile, and a staged `dagger` removal:

```sh
godot --headless --path . res://tests/content_applier_smoke.tscn
```

The two-client negotiation scenario starts the real server and two real
clients, offers a compatible scalar pack, proves both publish it only after the
server's activation (and that prediction rebases to the new tunables), then
offers a protocol-2 pack and proves it stays staged:

```sh
godot --headless --path . res://tests/content_sync_smoke.tscn
```

### How server and client agree on a version

The server is the authority for the active pack. It advertises
`content_version` plus a SHA-256 `fingerprint` of the exact manifest and
resource bytes, and the schema/protocol versions carried by the manifest. The
advertisement rides in `welcome` and in reliable `content_state` notices, so it
is additive within protocol 1.

The negotiation is:

1. **Stage.** `GameServer.offer_content_update(path)` validates a candidate
   through `RuntimeContentApplier`. The live pack and every actor keep running.
   An invalid or incompatible candidate is recorded as staged and never
   distributed.
2. **Offer.** The server builds one `ContentPackBundle` containing the manifest
   and every `.tres` it names, verifies the SHA-256 fingerprint covers the raw
   bytes, and sends reliable `content_offer` + `content_chunk` messages. Chunks
   stay inside the 16 KiB message cap.
3. **Ready.** The client checks the fingerprint, installs the files in its own
   `user://content_sync/client_<id>` cache (rewriting manifest and
   `ext_resource` paths, never code or scene paths), validates through the same
   `ContentPackStore.stage()` entry point, and replies `content_ready`. A
   missing dependency, schema/protocol mismatch, bad fingerprint, or invalid
   resource replies `ok:false` and keeps the previous pack.
4. **Activate.** When every still-connected client acknowledged the same
   version, the server applies it at its tick boundary with
   `apply_content_update()` (deferring while an actor is mid-action) and sends
   `content_activate`. Clients publish their staged registry on receipt, then
   reply `content_ack`. The reliable activation precedes the next snapshot, so
   a client never renders a snapshot from the new pack with old local rules.
5. **Agreement.** Client prediction reuses the reloaded `player_default`
   walk/sprint/acceleration tunables, and HUD health/cooldowns continue to
   rebase from the same authoritative actor records. A client that never
   acknowledged is not disconnected; the offer expires after five seconds and
   the next offer must negotiate with it again.

A late join advertises its local version/fingerprint in `hello`. When they
differ from the server's active pack, the server sends the active bundle; the
client stages it and receives `content_activate`. Stable IDs remain the only
gameplay references; paths are transport details rewritten into each client's
own cache.

## Source commit

`source_commit` records which Git revision produced the pack. The checked-in
value is `local`, because a committed file cannot name its own commit. The
planned deployment pipeline rewrites it with the candidate commit's
`git rev-parse HEAD` before validation, or with `local`/`dev` for a developer
checkout that is not being published. The validator accepts 7-40 hex characters
or the exact strings `local` and `dev`; it rejects branches, tags, or arbitrary
text.

`source_commit` is provenance, not an activation key. Two commits can produce
the same content version only if their resource data and schema are identical.

## Adding or changing content

1. Add or edit the `.tres` resource and give it a permanent `id`.
2. Add the matching manifest entry. For a weapon, also add its skill set entry
   and list the five skills in slot order under both `references` arrays. For
   the town layout, keep every slot index and post anchor stable.
3. Keep all IDs and existing paths unchanged unless the change is intentionally
   structural.
4. Run the content registry, content pack store, runtime applier, and loadout
   smoke tests plus the gameplay smoke tests.
5. Let the deploy worker set `source_commit` and publish the validated pack.

## Running validation

Full acceptance suites:

```sh
godot --headless --path . res://tests/content_registry_smoke.tscn
godot --headless --path . res://tests/content_pack_store_smoke.tscn
godot --headless --path . res://tests/content_sync_smoke.tscn
godot --headless --path . res://tests/loadout_smoke.tscn
```

Small CI/deploy check:

```sh
godot --headless --path . -s res://scripts/content/validate_content_cli.gd
godot --headless --path . -s res://scripts/content/validate_content_cli.gd \
    -- --manifest=res://content/manifest.json
```

Both commands exit non-zero on the first invalid or incompatible pack; the CLI
prints `CONTENT VALIDATION: INCOMPATIBLE` for a well-formed pack outside this
build's compatibility range and `CONTENT VALIDATION: FAIL` otherwise. The smoke
tests generate temporary candidate packs under
`user://content_registry_smoke/`, `user://content_pack_store_smoke/`, and
`user://loadout_smoke/`, generate real resource fixtures under
`tests/.content_registry_tmp/` and `tests/.content_pack_store_tmp/`, and remove
them before exiting. Generated files are never committed.

## Current inventory

The checked-in pack contains 2 weapons, 2 weapon skill sets, 10 standalone
`SkillDef` resources, 1 `PlayerTunables` resource, 5 `EnemyTunables` resources
(`grunt`, `brute`, `dagger`, `archer`, `summoner`), 1 `TownSpawnLayout`
(`coastal_town_spawns`), 1 `TownRules` (`coastal_town_rules`), and 14 cosmetic
`EquipmentDef` resources for 36 manifest entries. The town layout posts all
fifteen authored enemies and four
co-op entry anchors; the rules hold a 60 s clear countdown, a 10 s respawn
cooldown, a 6 m respawn safe distance, a 2 s respawn invulnerability, and one
respawn waypoint (`town_spawn`, "Town Spawn", at post `player_east_gate`). The two other `.tres` files in
`resources/skills/` are the weapon skill sets, not skills.
