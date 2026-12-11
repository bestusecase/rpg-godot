# RPG Godot

An open-world, classless action RPG built in Godot.

## Documents

- [Game design document](GAME_DESIGN.md) — vision, systems, and future development notes.
- [Story notes](STORY.md) — narrative premise, rebellion themes, and the Undertow resistance.
- [Coastal town level](docs/TOWN_LEVEL.md) — default level layout, districts, roster, and architecture.
- [Combat prototype](docs/COMBAT_PROTOTYPE.md) — controls, kit stats, enemy rules, and arena architecture.
- [Greatsword skill set spec](docs/specs/greatsword-skill-set.md) — design and acceptance criteria for the five-skill bar.
- [Skill trees spec](docs/specs/skill-trees.md) — tree-based weapons, magic, traits, loadouts, and progression.
- [Content manifest](docs/CONTENT_MANIFEST.md) — stable IDs, validation, compatibility, and the `.tres` content pack.
- [Data deploy worker](services/data-deploy/README.md) — pull-only polling, staging, validation, atomic activation, status, and rollback.
- [Systemd and Caddy deployment](docs/DEPLOYMENT.md) — unit topology, automatic TLS/WSS, operator runbook, and local deployment tests.
- [Operations runbook](docs/RUNBOOK.md) — VPS provisioning, DNS/TLS, email, secrets, deploy/rollback, backups, incidents, and crash/reboot recovery.
- [VPS acceptance record](docs/acceptance/VPS_ACCEPTANCE.md) — the live #120 checklist and the per-friend latency, packet-loss, interpolation, combat, death/respawn, and reconnect templates.
- [Ops status and control CLI](services/ops/README.md) — fail-closed player count, health/autosave/migration/content/deploy status, and local service control.
- [Dedicated server and WSS](docs/NETWORKING.md) — server/client modes, handshake, channels, limits, and the process harness.
- [Player launcher](docs/LAUNCHER.md) — Go navigation shell, registration/verification commands, local IPC handoff, signed release verification, threat model, and build commands.
- [Signed releases](docs/RELEASES.md) — version-tag build, manifest schema, ed25519 signing, trust and rotation, portal serving, and download-and-verify checks.
- [Full-stack integration suite](docs/INTEGRATION.md) — the one-command CI gate over real WSS, HTTPS, SQLite, content, launcher, and deployment paths.
- [Agent guide](AGENTS.md) — branch, worktree, and pull request workflow for parallel development.

## Play the coastal town

The project launches directly into a seeded coastal town with a plaza, market
street, climbable towers, docks, and fields. A fixed occupying force of fifteen
enemies holds it; clear them all to win:

```sh
./run.sh
```

`run.sh` uses `$HOME/Applications/godot/godot`; override it with
`GODOT_BIN=/path/to/godot ./run.sh`.

- `WASD` move, mouse aim
- `Space` jump; press again in midair for the double jump
- `LMB` equipped weapon combo; air slash with the greatsword, continuing arrows with the bow
- `Shift` dodge / hold to sprint
- `1`–`5` equipped weapon skills
- `I` open or close the local equipment screen
- Death shows the red **YOU DIED** screen with a **Respawn** button (focused, so `Enter` or a click works); Respawn opens a top-down waypoint map, a pin respawns you, and `Esc` or **Back** returns to the death screen without respawning
- `R` reset the town after a clear (the world keeps running until you do)
- `Esc` close the equipment screen, cancel Arrow Storm aiming, or toggle mouse capture

The original arena is still available directly:

```sh
./run.sh res://scenes/arena.tscn
```

See [`docs/TOWN_LEVEL.md`](docs/TOWN_LEVEL.md) for the town layout and
[`docs/COMBAT_PROTOTYPE.md`](docs/COMBAT_PROTOTYPE.md) for the full kit,
enemy awareness rules, skill set, and arena design.

## Online server and client

The same project starts an authoritative headless server or an online client
shell from user arguments. The dedicated-server export starts in server mode
automatically:

```sh
# Source checkout, with a local test certificate.
godot --headless --path . -- --server --port=9443 \
  --tls-cert=/tmp/rpg-wss/test-cert.pem --tls-key=/tmp/rpg-wss/test-key.pem

# Client shell.
godot --headless --path . -- --client --connect=wss://127.0.0.1:9443 --tls-unsafe
```

See [`docs/NETWORKING.md`](docs/NETWORKING.md) for the handshake, channel
semantics, limits, local certificate generation, and the real-process WSS
harness. The online client loads the town in presentation-only mode, renders
predicted local movement, teammate bodies, enemies, projectiles, storms, and the
shared death/respawn flow. It opens the in-game character screen on first entry
and never talks to the portal.

## Tests

```sh
godot --headless --path . res://tests/town_smoke.tscn
godot --headless --path . res://tests/combat_smoke.tscn
godot --headless --path . res://tests/hit_zone_smoke.tscn
godot --headless --path . res://tests/content_registry_smoke.tscn
godot --headless --path . res://tests/handoff_smoke.tscn
godot --headless --path . res://tests/net_smoke.tscn
GODOT_BIN=/path/to/godot ./scripts/net/wss_harness.sh
```

The launcher shell has its own Go tests and headless self-test; see
[`docs/LAUNCHER.md`](docs/LAUNCHER.md). The WSS harness starts the real server
and real client processes and prints named `PASS`/`FAIL` results.

The full-stack integration suite runs all of these paths together and is the
CI gate:

```sh
GODOT_BIN="$HOME/.local/bin/godot" ./scripts/integration/run.sh
```

See [`docs/INTEGRATION.md`](docs/INTEGRATION.md) for the scenario matrix,
runtime, and the real-versus-faked boundary.

The public-VPS acceptance harness is separate from the CI suite because it reads
a live deployment:

```sh
scripts/acceptance/vps.sh --self-test       # no VPS required
scripts/acceptance/vps.sh --dry-run         # show the live checks
```

See [`docs/RUNBOOK.md`](docs/RUNBOOK.md) and
[`docs/acceptance/VPS_ACCEPTANCE.md`](docs/acceptance/VPS_ACCEPTANCE.md).

## Builds

Tracked export presets produce a Windows client, a Linux client, and a Linux
dedicated server. Install the pinned Godot 4.7.2 editor and matching export
templates, then run:

```sh
./scripts/export-builds.sh
```

Artifacts land in `build/` (ignored by Git). Every exported binary reports its
build, protocol, and mode identity:

```sh
./build/linux-client/RpgGodot.x86_64 --headless -- --print-build-info
./build/linux-server/rpg-godot-server.x86_64 --headless -- --print-build-info
```

The dedicated-server preset carries the `dedicated_server` feature tag and is
run with `--headless`. `scripts/export-builds.sh` uses the same default engine
path as `run.sh` (`$HOME/Applications/godot/godot`) and honours `GODOT_BIN` for
non-default engine installs; `EXPORT_TARGETS=linux` or `windows` narrows the
output when cross-exporting.

CI (`.github/workflows/godot.yml`) pins and verifies Godot 4.7.2 and its export
templates by SHA-256, runs the gameplay and content smoke scenarios, exports
all three presets,
starts the Linux client, Linux dedicated server, and Windows client to verify
their build identity, and uploads the artifacts. It runs on pull requests,
pushes to `main`, and manually from the Actions tab.

Version tags (`v*`) additionally run `.github/workflows/release.yml`, which
builds the Windows/Linux clients, Linux server, and Go launcher, signs a
release manifest with the protected `RELEASE_SIGNING_KEY`, publishes the
artifacts to the GitHub Release, and downloads them again to verify the
detached signature and every SHA-256 with the public key embedded in the
launcher. See [`docs/RELEASES.md`](docs/RELEASES.md).

## Getting started

1. Install [Godot 4](https://godotengine.org/) (the prototype targets 4.7.2, Forward+).
2. Open `project.godot` in the editor, or launch it with `./run.sh`.
3. Enable the repository hooks once per clone:

   ```sh
   git config core.hooksPath .githooks
   ```

## Development workflow

`main` is integration-only. Read [`AGENTS.md`](AGENTS.md) before starting work.
