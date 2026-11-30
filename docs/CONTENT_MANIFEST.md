# Content manifest and stable-ID registry

The content manifest is the checked-in description of every deployable
gameplay resource. The registry loads that manifest into an isolated, validated
lookup table so a headless server, a connected client, or the deployment worker
can use the same stable IDs to reach the same `.tres` data.

The first version covers the existing weapons and skills. Geometry, scenes,
navigation, and code remain deploy-only and are intentionally not described by
the manifest.

## Files

| Path | Purpose |
| --- | --- |
| `content/manifest.json` | Checked-in content pack description. |
| `scripts/content/content_manifest.gd` | JSON reader and structural validator. |
| `scripts/content/content_registry.gd` | Resource loader, range/reference validator, and stable-ID lookup. |
| `scripts/content/validate_content_cli.gd` | Headless pass/fail entry point for CI or a deploy worker. |
| `tests/content_registry_smoke.gd` | Acceptance and invalid-pack test suite. |

`ContentRegistry.load_and_validate(path)` returns a `Result` with an `errors`
array. The `registry` field stays `null` unless every check passes, so callers
never activate a partially loaded pack.

## Manifest schema

```json
{
  "content_schema_version": 1,
  "content_version": "1.0.0",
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
| `type` | Exactly `weapon`, `skill`, or `weapon_skill_set`. Unknown types are rejected. |
| `path` | Existing `res://` path to the `.tres` resource. |
| `references` | Array of stable IDs. Weapons list their five hotbar skills; weapon skill sets list their five slot skills; skills use an empty array. Every reference must resolve. |
| `skill_set` | Required for `weapon`; stable ID of the `weapon_skill_set` the weapon actually assigns. |

The checked-in manifest groups weapons, weapon skill sets, and skills, and sorts
IDs inside each group. It uses `source_commit: "local"` because a committed file
cannot name its own commit; the deploy worker replaces that field with the
candidate commit before activation. Keep the order stable to make reviews and
diffs predictable.

## Stable ID rules

- IDs are lower-case ASCII: `[a-z][a-z0-9_]*`, at most 64 characters.
- An ID is permanent for the lifetime of the content it names. Renaming an ID is
  a structural change because saved state may refer to it.
- IDs must be non-empty and unique across every resource type, not just within
  a type.
- The ID in the manifest must equal the resource's own `id` property. Weapons,
  skills, and weapon skill sets all carry that property.
- Skill `arc_degrees` values must be within `(0, 360]`; dash and projectile
  radii and distances must be strictly positive.
- References always use IDs, never object paths, resource instance IDs, or
  display names.

## Validation rules

The manifest reader rejects:

- missing, malformed, or non-object JSON;
- missing or wrongly typed top-level fields;
- an unsupported or out-of-range content schema version;
- an invalid `source_commit`;
- a protocol or schema compatibility range whose minimum is not positive or
  exceeds its maximum;
- missing, empty, wrongly typed, or non-`res://` resource paths;
- paths that do not exist;
- missing required fields on a resource entry;
- unknown resource types;
- malformed, empty, or duplicate stable IDs;
- duplicate resource paths;
- malformed or duplicate reference lists;
- references that do not resolve, or that point at the wrong type;
- weapon entries without a resolvable `weapon_skill_set`.

After the manifest structure passes, the registry:

1. Loads every resource under `res://`.
2. Verifies the loaded class matches the declared type.
3. Verifies the resource's own `id` equals the manifest ID.
4. Builds one stable-ID-to-resource map for all types.
5. Checks enum values: `WeaponDef.visual_style`, `attack_mode`, `air_mode`, and
   `SkillDef.behavior`.
6. Checks non-negative cooldowns, damage values, timings, stun/knockback, and
   projectile counts.
7. Checks positive ranges, radii, line sizes, speeds, arcs, and storm values.
8. Checks every weapon has its declared `WeaponSkillSet`.
9. Checks each skill set has exactly five non-null `SkillDef` slots and that
   each slot's ID, path, and data match the independently registered skill.
10. Checks manifest references match the actual slot order in the resources.

Any failure leaves `Result.registry` null. The active registry is never
mutated, so an invalid pack cannot change live content.

## Compatibility and activation staging

The manifest declares two compatibility axes:

- **Protocol version** covers code-visible network and resource semantics. A
  server or client whose protocol is outside the pack's range rejects the pack
  before loading resources.
- **Content schema version** covers the manifest's own shape. A build rejects a
  manifest it cannot safely parse, and the manifest rejects a compatibility
  range that excludes its own schema.

The deploy worker, synchronized hot reload, and rollback automation arrive in
later issues (#100–#108). This section defines the activation contract the
registry is designed to support:

1. The deploy worker checks out the candidate commit and reads
   `content/manifest.json`.
2. It loads the pack into a fresh, inactive registry.
3. If validation fails, the worker logs the errors and leaves the current active
   registry and content version untouched.
4. If validation succeeds, the worker retains the previous pack for rollback and
   atomically swaps the active registry at a safe simulation boundary.
5. Connected clients receive the same `content_version` and manifest, validate
   them locally through the same entry point, and hot-reload at their own safe
   boundary.

Incompatible structural changes are staged until a client release. The previous
pack remains available. Gameplay code must keep a reference to the active
registry and read entities through it so no tick can observe a half-applied
pack.

### How server and client agree on a version

The server is the authority for the active pack. It advertises
`content_version` plus the schema and protocol versions carried by the manifest.
A client accepts the pack only if:

- its own protocol lies inside the manifest compatibility range;
- the manifest validates;
- the resulting `content_version` exactly matches the version the server
  advertised.

Both sides then resolve IDs through their own validated registry. Stable IDs
and resource paths must match; the test suite loads two independent registries
and compares every ID's path and representative gameplay data. Clients never
receive raw object paths as authoritative references.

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
   and list the five skills in slot order under both `references` arrays.
3. Keep all IDs and existing paths unchanged unless the change is intentionally
   structural.
4. Run the content smoke test and the gameplay smoke tests.
5. Let the deploy worker set `source_commit` and publish the validated pack.

## Running validation

Full acceptance suite:

```sh
godot --headless --path . res://tests/content_registry_smoke.tscn
```

Small CI/deploy check:

```sh
godot --headless --path . -s res://scripts/content/validate_content_cli.gd
godot --headless --path . -s res://scripts/content/validate_content_cli.gd \
    -- --manifest=res://content/manifest.json
```

Both commands exit non-zero on the first invalid pack. The smoke test also
generates temporary invalid manifests under `user://content_registry_smoke/`,
generates invalid resource fixtures under `tests/.content_registry_tmp/`, and
removes them before exiting. Generated files are never committed.

## Current inventory

The initial pack contains 2 weapons, 2 weapon skill sets, and 10 standalone
`SkillDef` resources. The two other `.tres` files in `resources/skills/` are the
weapon skill sets, not skills.
