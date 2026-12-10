# Data deploy worker

Pull-only content deployment worker for the RPG Godot server. It polls a Git
repository, validates candidate content packs through the same Godot CLI the
game and CI use, activates newer `main` packs, and keeps the previous pack for
rollback.

There is **no public deployment webhook**. The worker never starts an HTTP
listener and accepts no inbound activation request; it only reads Git.

## What it does

- Mirrors the source repository under the data directory and runs
  `git fetch --prune` on every poll (default every 30 seconds).
- Extracts every candidate commit with `git archive` into an immutable pack
  directory named by its full commit SHA.
- Stamps `source_commit` in `content/manifest.json` with that SHA.
- Runs the Godot import pass when needed, then
  `scripts/content/validate_content_cli.gd`. A non-zero exit, a timeout, or a
  missing `CONTENT VALIDATION: PASS` marker rejects the candidate.
- Activates only the configured `main` branch. A feature branch is validated
  and recorded as staged, but never activated.
- Applies state transitions under an operating-system file lock and refuses
  out-of-order content versions.
- Retains the previous active pack so `rollback` can restore it.

## Commands

Run from `services/data-deploy`:

```sh
# Poll immediately, then every DATA_DEPLOY_POLL_INTERVAL (default 30s).
go run ./cmd/data-deploy run --repo git@github.com:bestusecase/rpg-godot.git

# One poll, useful for cron or a manual deploy check.
go run ./cmd/data-deploy poll --repo git@github.com:bestusecase/rpg-godot.git

# Status as text or machine-readable JSON.
go run ./cmd/data-deploy status --data-dir /srv/rpg-deploy
go run ./cmd/data-deploy status --data-dir /srv/rpg-deploy --json

# Restore the previous active pack. This is the only path that moves content
# backwards; running it again rolls forward.
go run ./cmd/data-deploy rollback --data-dir /srv/rpg-deploy
```

`run --once` is equivalent to `poll`. `status` and `rollback` only read or
update the data directory and do not clone or fetch Git.

## Configuration

Flags override environment variables, which override defaults.

| Setting | Env | Flag | Default |
| --- | --- | --- | --- |
| Source repository | `DATA_DEPLOY_REPO` | `--repo` | required for `run`/`poll` |
| Data directory | `DATA_DEPLOY_DATA_DIR` | `--data-dir` | `data/data-deploy` |
| Branch that may activate | `DATA_DEPLOY_MAIN_BRANCH` | `--main-branch` | `main` |
| Feature-branch prefixes | `DATA_DEPLOY_STAGE_PREFIXES` | `--stage-prefix` | `feat/` |
| Poll interval | `DATA_DEPLOY_POLL_INTERVAL` | `--poll-interval` | `30s` |
| Godot executable | `DATA_DEPLOY_GODOT` | `--godot` | `godot` |
| Per-step Godot timeout | `DATA_DEPLOY_VALIDATE_TIMEOUT` | `--validate-timeout` | `2m` |
| Manifest path | `DATA_DEPLOY_MANIFEST` | `--manifest` | `content/manifest.json` |

`--stage-prefix` accepts a comma-separated list, for example
`--stage-prefix feat/,fix/`.

## Offline reuse

The offline player launcher does not fork this worker. It imports the public
`deploy` package and runs the same `Service` in-process with a different
configuration:

| Setting | Online VPS | Offline launcher |
| --- | --- | --- |
| Data directory | operator-chosen deploy root | `<offline data dir>/content` |
| Source repository | deploy Git mirror | game checkout `origin`, or `--offline-content-repo` |
| Godot validator | server Godot binary | the same `--godot` client binary |
| Poll interval | 30 s | 30 s (`--offline-content-poll`) |
| Game server pointer | `--content-state` | `--content-state=<offline data dir>/content/state.json` |

Both modes run the identical poll, mirror/fetch/archive, manifest stamp,
Godot validation, monotonic activation, staging, rejection, rollback, and
file-locking path. The only differences are the data directory and the Git
source, so a given commit resolves to the same `content_version` and stamped
`source_commit` in both modes. The local server follows the pointer with
`--content-state`, stages the offered pack, and hot-reloads it at its normal
safe boundary, exactly like the online server.

Offline polling is best-effort: a missing Git executable, an unreachable
mirror, or a slow clone only logs a status line. Local gameplay continues on the
checked-in content or the last activated pack, so it never depends on the public
VPS being reachable.

## Data directory layout

```
<data-dir>/
├── repo.git/              # mirror clone; the only Git state the worker keeps
├── state.json             # active, previous, staged, sequence, last poll
├── state.lock             # cross-process advisory lock
└── packs/
    └── <full-commit-sha>/ # immutable extracted project with a stamped manifest
```

`state.json` is the authoritative pointer. It is written to a temporary file,
synced, and renamed over the previous document while `state.lock` is held, so a
reader sees either the whole old status or the whole new one. The document is
written with mode `0640` so a separate game-server/ops runtime group can read
the pointer without gaining write access. Pack directories are content-addressed
by commit and are never mutated after extraction, so a reader can follow any
path in a status snapshot safely. Unreferenced packs older than 24 hours are
pruned.

## Status contract

`status --json` prints one JSON object:

```json
{
  "schema_version": 1,
  "data_dir": "/srv/rpg-deploy",
  "sequence": 3,
  "active": {
    "branch": "main",
    "version": "1.8.0",
    "commit": "0123456789abcdef0123456789abcdef01234567",
    "path": "/srv/rpg-deploy/packs/0123456789abcdef0123456789abcdef01234567",
    "valid": true,
    "activated_at": "2026-12-01T12:00:00Z"
  },
  "previous": {
    "branch": "main",
    "version": "1.7.0",
    "commit": "fedcba9876543210fedcba9876543210fedcba98",
    "path": "/srv/rpg-deploy/packs/fedcba9876543210fedcba9876543210fedcba98",
    "valid": true,
    "activated_at": "2026-12-01T11:59:00Z"
  },
  "staged": [
    {
      "branch": "feat/next-pack",
      "version": "1.9.0",
      "commit": "aaaabbbbccccddddeeeeffff0000111122223333",
      "path": "/srv/rpg-deploy/packs/aaaabbbbccccddddeeeeffff0000111122223333",
      "valid": true,
      "staged_at": "2026-12-01T12:00:00Z"
    }
  ],
  "main": {
    "branch": "main",
    "version": "1.8.0",
    "commit": "0123456789abcdef0123456789abcdef01234567",
    "path": "/srv/rpg-deploy/packs/0123456789abcdef0123456789abcdef01234567",
    "valid": true
  },
  "main_outcome": "activated",
  "last_poll_at": "2026-12-01T12:00:00Z"
}
```

- `active` is the pack a running game may consume. It is `null` before the first
  successful activation.
- `previous` is the retained rollback target, `null` before the second
  activation.
- `staged` is sorted by branch and contains feature-branch candidates. Check
  `valid` and `errors` on each entry. A staged pack is never active, even when
  its version is newer than `active`.
- `main_outcome` is `activated`, `up_to_date`, or `rejected`. A rejected main
  candidate leaves `active` and `previous` unchanged and explains itself in
  `last_error`.
- Invalid candidates keep their `errors` array and `valid: false`.

The text form prints the same fields, one pack per line, so an operator can see
`active`, `previous`, and every staged branch version without parsing JSON.

## Activation, locking, and monotonic versions

Every poll ends in one `state.Store.WithLock` critical section:

1. Load the latest `state.json` after acquiring `state.lock`.
2. Compare the candidate `content_version` with the active version.
3. Activate only when the candidate is strictly newer.
4. Write the new document atomically and release the lock.

Content versions are compared as a dotted numeric core with an optional
semver-style prerelease (`1.10.0` is newer than `1.9.0`; `2.0.0` is newer than
`2.0.0-rc.1`). An equal version is `up_to_date` and does not churn the active or
previous pack. An older version is rejected as an out-of-order activation, so a
delayed fetch or a replayed poll cannot move content backwards. `sequence`
increments on every activation and rollback and gives operators an audit
counter that cannot decrease.

The file lock is real cross-process exclusion (`flock` on Unix and `LockFileEx`
on Windows), not an in-memory mutex. Two workers pointed at one data directory
serialise their read-modify-write cycles. Feature-branch validation happens
outside the lock; only the final state transition is serialised.

Rollback is explicit and does not violate the monotonic rule accidentally: it
swaps `active` and `previous`, increments `sequence`, and records the restored
pack. Running it again swaps them back.

## Validation source of truth

The worker does not reimplement the content validator. `GodotValidator` runs:

```sh
godot --headless --path <pack> --import
godot --headless --path <pack> -s res://scripts/content/validate_content_cli.gd \
  -- --manifest=res://content/manifest.json
```

The import pass is skipped when `.godot/global_script_class_cache.cfg` already
exists, and is required for a fresh `git archive` because Godot's `class_name`
registry is generated by the editor. Each command is bounded by
`--validate-timeout`; the process group is killed on timeout so a helper cannot
keep the output pipe open.

## Tests

```sh
cd services/data-deploy
go test ./...
go vet ./...
gofmt -l .        # must print nothing
go build ./...
GOOS=windows go build ./...
```

`internal/worker/worker_test.go` creates a temporary Git repository and drives
the real mirror/fetch/archive path with a fake validator. It covers:

- a valid `main` commit activating and retaining the previous pack,
- an invalid `main` commit leaving `active` and `previous` unchanged,
- a newer feature branch being staged but never activated,
- an older `main` commit being rejected as out of order,
- rollback restoring the previous pack.

`internal/lock` and `internal/state` add unit tests for cross-process locking,
monotonic version ordering, staging isolation, persistence, and concurrent
writers.
