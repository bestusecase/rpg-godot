# Full-stack integration suite

`scripts/integration/run.sh` is the single executable gate for the online
stack. It exercises the real public interfaces of the game server, auth/portal,
persistence layer, content pipeline, launcher, and deployment state machine.
Only external providers and operating-system effects are faked.

The suite exists so a change cannot pass unit tests while breaking the contract
between two services. It is the CI check named **Full-stack integration suite**
(`.github/workflows/integration.yml`).

## Run it

Install the pinned toolchain once:

```sh
# Go 1.27.x, git, timeout (coreutils), bash 4+
# Godot 4.7.2, for example:
install -d ~/.local/bin
ln -sf "$HOME/Applications/godot/godot" ~/.local/bin/godot

# Import the project once so every headless scene starts without a cache miss.
~/.local/bin/godot --headless --path . --import
```

Then run everything:

```sh
GODOT_BIN="$HOME/.local/bin/godot" ./scripts/integration/run.sh
```

Focused runs:

```sh
# List the scenario matrix.
./scripts/integration/run.sh --list

# Run one CI slice.
./scripts/integration/run.sh --category net

# Run scenarios whose stable name matches a regular expression.
./scripts/integration/run.sh --filter 'content|launcher'

# Run independent scenarios concurrently. Keep the default (1) for the Godot
# slices: they share the project's user:// cache. The CI matrix parallelizes
# categories on separate runners instead.
./scripts/integration/run.sh --jobs 2
```

The runner prints one `RUN`, `PASS`, or `FAIL` line per scenario, a summary
table, and `INTEGRATION SUITE: PASS` or `INTEGRATION SUITE: FAIL`. Any failure
exits nonzero and prints the tail of that scenario's log. Every scenario writes
a full log to `build/integration/<UTC timestamp>/` (ignored by Git). On CI, the
logs are uploaded when a category fails.

### Runtime

Measured on the development host with the pinned Godot 4.7.2 toolchain:

| Category | Scenarios | Wall clock |
| --- | ---: | ---: |
| `net` | 10 | ~90 s |
| `auth` | 6 | ~8 s |
| `persistence` | 5 | ~16 s |
| `content` | 7 | ~8 s |
| `launcher` | 10 | ~30 s |
| `deployment` | 8 | ~12 s |
| **All, sequential** | **43** | **~2 min 10 s** |

The CI matrix runs the six categories in parallel, so the critical path is the
`net` job plus checkout, Go setup, and the pinned Godot install/import. The job
timeout is 30 minutes; the suite normally finishes far below it.

## Scenario matrix

The manifest is `scripts/integration/scenarios.txt`. Each line is
`category<TAB>name<TAB>timeout<TAB>workdir<TAB>command<TAB>description`.

### Netcode: real headless server and scripted clients

| Scenario | Covers |
| --- | --- |
| `net.wss_process_harness` | Real dedicated-server process and four scripted Godot client processes over TLS/WSS: join, actor world state, version rejection, handshake/message/input limits, four active characters, fifth rejection, sustained 30 Hz input, a scripted client fighting a real enemy (damage and windup telegraph), reconnect grace, rejoin, client mode, two-client content reload |
| `net.prediction_movement_authority` | Client prediction and reconciliation against authoritative movement, with transport delay/duplicate/reorder shaping |
| `net.shared_combat_targeting` | Two real clients, shared melee health/death, first-attacker claim, deterministic acquisition, LOS grace/retarget/leash, no friendly fire, offline bodies ignored |
| `net.projectile_authority` | Server-owned arrows, cover, first hit, shared projectile state |
| `net.bow_skills`, `net.greatsword_skills` | Server-authoritative weapon skills, cooldowns, status, storms, knockback, stun, carry |
| `net.lobby_exit` | Expired, logged-out, and reset lobbies show their reason, lock the character screen to Quit, and exit automatically or on Quit |
| `client.pre_entry_screens` | Server full, already/character online, session expired, unreachable, unavailable, and incompatibility screens with their actions |
| `net.lobby_lifecycle` | Lobby token expiry, logout and reset revocation, typed refusal reasons, and the single TTL on an injected clock |
| `net.per_player_death` | One player dies while the town keeps running for everyone else |
| `net.online_death_owner` | The online client shell and world presentation share one death/respawn owner; replayed death and respawn events apply exactly once |
| `net.reconnect_grace` | Slot/actor reservation, ephemeral reconnect, offline invulnerability |
| `net.town_clear_respawn` | Shared clear countdown and timed roster respawn across a reconnect |
| `net.actor_replication` | Stable actor IDs, reliable lifecycle events, late-join world state |

The WSS harness uses separate OS processes for the dedicated server and clients.
The gameplay scenarios start the same real `GameServer` and real `NetworkClient`
transport in a headless Godot process with two scripted clients, because their
combat staging hooks are test seams rather than network messages.

### Auth/portal: real HTTPS, temporary SQLite, fake email

| Scenario | Covers |
| --- | --- |
| `auth.https_api_journey` | One HTTPS listener over a real temporary SQLite file and `email.Fake`: registration, email verification, login, session validation, password reset plus session revocation, characters, the character lobby (open, list, create, select, delete, enter; roster, selection, and entered character asserted; expired, reused, logout-revoked, reset-revoked, and second-instance tokens refused), and game save/switch/leave |
| `auth.account_sessions` | Join-code policy, token expiry/single use, non-disclosing errors, one session per account, game handoff, rate limits |
| `auth.character_roster` | Three-character cap, unique names, body colours, typed deletion, ownership isolation, audit rows |
| `auth.database_migrations` | Migrations, checksums, WAL/foreign keys, transaction rollback, dormant archive schema, one-active-session constraints |
| `auth.townstate` | Town timeline validation and transactional persistence |
| `auth.offline_parity` | Online and offline databases apply the same rules but remain isolated |

The email provider is the only fake. TLS, HTTP, SQLite, password hashing, the
clock seam, and the database files are real.

### Persistence: restart, offline progression, restore

| Scenario | Covers |
| --- | --- |
| `persistence.character_restart_offline` | Explicit save, rejoin, server restart, and offline replay of absolute cooldowns, dodge charges, and health regeneration |
| `persistence.town_timeline_restart` | Town clear deadline and every roster slot survive a restart |
| `persistence.gamesession_restart` | Durable state across a reopened database and the one-online lease |
| `persistence.transactional_character` | Atomic save, switch, and leave of the living character |
| `persistence.backup_restore` | Encrypted backup includes uncheckpointed WAL, restore drill, live restore with safety copy, wrong-key/corrupt refusal |

### Content: packs, live updates, staging, rollback

| Scenario | Covers |
| --- | --- |
| `content.manifest_validation` | Checked-in content manifest, stable IDs, schema and references |
| `content.registry_valid_invalid` | Valid and invalid packs, schema/reference/range rejection |
| `content.pack_store` | Pack installation, cache isolation, fingerprinting |
| `content.scalar_updates` | Scalar live updates preserve health ratios and cooldown progress at a safe boundary |
| `content.client_server_agreement` | Two clients negotiate and activate the same pack; an incompatible successor stays staged |
| `content.worker_staging_rollback` | Real temporary Git repository: valid `main` activation, invalid rejection, feature-branch staging, previous-pack rollback |
| `content.content_worker_state` | Monotonic state, locking, version ordering, manifest stamping, validator boundaries |

Only the deploy worker's Godot validator is faked in the Git worker scenario;
the worker's Git mirror, fetch, archive, state file, lock, and rollback paths are
real. The Godot content scenarios run the real pack validator and applier.

### Launcher: releases, updates, credentials, offline, handoff

| Scenario | Covers |
| --- | --- |
| `launcher.release_verification` | Signed manifest, artifact size/SHA-256, tamper refusal, unknown/test-only keys, download-and-verify |
| `launcher.release_cli` | `player-launcher release verify` against a signed local release |
| `launcher.update_rollback` | HTTPS signed update, signature/hash/size/version failures, interrupted download, retained-build rollback |
| `launcher.credential_storage` | Opt-in credential records and the fake Secret Service/`secret-tool` seam |
| `launcher.offline_startup` | Loopback auth/server startup, isolated offline database, saved session, expired session, process lifecycle |
| `launcher.token_handoff` | Single-use token, private descriptor, TTL, wrong/missing/expired denial, no argv/environment exposure |
| `launcher.app_cli` | Login/register/verify/reset, remembered password, offline run, token handoff, redaction |
| `launcher.presenter` | Signed-in gating, parallel update states, progress, retry, and Play lifecycle |
| `launcher.fyne_build` | The Fyne window builds with cgo and the X11/OpenGL libraries |
| `launcher.linux_package_install` | Builds the Fyne launcher, packages it, extracts the tarball and installs it with `install.sh --prefix` into a throwaway prefix (HOME and XDG variables also point at an empty throwaway home): the installed launcher passes `--self-test`; the desktop entry has the required keys, an absolute `Exec` that resolves to the installed launcher, and passes `desktop-file-validate` when present; the icon is installed; the command link works; the CLI stub is refused; reinstall is idempotent; an upgrade keeps the paths, entry and managed state; uninstall removes the owned launcher, managed root, icon, entry and link and leaves unrelated files and the throwaway home untouched |

`launcher.linux_package_install` drives the installer through one mechanism,
`--prefix` (the canonical one in [`LAUNCHER.md`](LAUNCHER.md#linux-desktop-install));
the installer's own Go tests assert that the XDG defaults place the same files.
It runs the real installer and the real Fyne build; only the OS desktop shell is
absent, so menu, task-bar pin, relaunch and self-update behaviour on GNOME and
KDE Plasma are recorded as a manual checklist in
[`acceptance/LINUX_LAUNCHER_ACCEPTANCE.md`](acceptance/LINUX_LAUNCHER_ACCEPTANCE.md).

The OS credential manager is a fake seam. The release server is a real HTTPS
`httptest` server with generated test keys; the install directory, files, and
rollback swaps are real.

### Deployment: guards, snapshots, rollback, health, config

| Scenario | Covers |
| --- | --- |
| `deployment.empty_server_guard` | Occupied, unknown-player-count, unreachable-admin, and unconfirmed deploys refuse before any side effect |
| `deployment.autosave_barrier` | Autosave must complete with no pending write and no late join |
| `deployment.snapshot` | `VACUUM INTO` snapshot includes committed WAL and passes integrity checks |
| `deployment.migration_rollback` | Migration failure restores the previous binaries and database snapshot |
| `deployment.health_rollback` | Unhealthy build rolls back; a failed rollback is never reported as success |
| `deployment.recovery_journal` | Interrupted-deploy refusal and journaled recovery |
| `deployment.config_caddy_systemd_tls` | systemd restart policy and hardening, Caddy loopback/WebSocket policy, real local TLS/WSS proxy, install-script syntax |
| `deployment.ops_live_services` | Real auth binary, real Godot server with admin socket, real SQLite: ops status/control and content rollback |

systemd lifecycle, health probes, and the migrator are faked in the deploy
state-machine tests; the filesystem, database, snapshots, binaries, journal, and
rollback swaps are real. `deployment.ops_live_services` then starts the real
services through the ops CLI.

## Acceptance-criteria trace

| Issue #119 criterion | Scenarios |
| --- | --- |
| Real headless server with 2–4 scripted clients: prediction, shared combat, targeting, per-player death, reconnect, town clear/respawn | `net.*` |
| Real HTTPS + temporary SQLite + fake email: registration, verification, login, reset, sessions, characters, game state | `auth.https_api_journey`, `auth.account_sessions`, `auth.character_roster`, `auth.database_migrations` |
| Persistence: restart, offline cooldown/regeneration, transactional character updates, backup restore | `persistence.*` |
| Content: valid/invalid packs, scalar updates, structural staging, client/server agreement, previous-pack rollback | `content.*` |
| Launcher: release verification, update rollback, credential storage, offline startup, token handoff without password exposure | `launcher.*` |
| Launcher package installs into a throwaway home (#256): install, self-test, entry, icon, idempotent reinstall, upgrade, uninstall | `launcher.linux_package_install` |
| Deployment: empty-server guard, autosave, snapshot, migration-failure rollback, health-check rollback, occupied refusal | `deployment.*` |
| CI named pass/fail and nonzero exit | `.github/workflows/integration.yml`, `run.sh` summary/exit code |

## What is real and what is faked

Real in the suite:

- TLS listeners and certificates generated for the test process
- WSS dedicated-server and client processes
- temporary SQLite databases and WAL files
- filesystem installs, retained builds, snapshots, journals, and lock files
- Git repositories, commits, branches, and the data-deploy mirror
- process start/stop/restart and health/admin sockets
- signed release manifests, ed25519 keys generated per test, and HTTPS downloads

Faked, and only where the dependency is external or an OS effect:

- email/SMTP delivery (`email.Fake` or an in-memory provider)
- systemd, migration, and health commands in the deploy state machine
- S3-compatible backup destination
- OS password/credential manager
- DNS/TLS certificates for a public host (tests use local self-signed certs or
  `httptest`'s trusted test certificate)

Nothing under test is replaced by a mock. A failing component fails the suite.

## CI

`.github/workflows/integration.yml` runs on every pull request, every push to
`main`, and manual dispatch. It builds a six-way matrix over the manifest
categories:

1. `Integration (net)`
2. `Integration (auth)`
3. `Integration (persistence)`
4. `Integration (content)`
5. `Integration (launcher)`
6. `Integration (deployment)`

Each job installs Go 1.27.x and the pinned Godot 4.7.2 build, imports the
project (the `launcher` job also installs `gcc`, the X11/OpenGL development
packages, and `desktop-file-utils` for the window build and desktop-entry
validation), and runs `./scripts/integration/run.sh --category <name>`. The final
`Full-stack integration suite` job is the single aggregate gate: it fails unless
all six matrix jobs succeed. Failed jobs upload `build/integration/**` logs.

## Adding a scenario

Add one TAB-separated line to `scripts/integration/scenarios.txt`, then run:

```sh
./scripts/integration/run.sh --filter your.scenario --list
./scripts/integration/run.sh --filter your.scenario
```

Rules:

- Exercise a public interface, not a private method.
- Use real SQLite/TLS/WSS/filesystem/processes whenever the contract depends on
  them. Fake only the external provider or OS effect that cannot run in CI.
- Print named results from the scenario itself and exit nonzero on failure.
- Keep test data in a temporary directory owned by the scenario. Never write a
  database, pack, certificate, secret, or `.godot/` cache into the repository.
- Prefer wiring an existing deterministic test into a new scenario over
  duplicating it.
