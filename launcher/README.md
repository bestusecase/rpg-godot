# Windows launcher

C# / .NET Framework 4.8 WinForms launcher for the demo. Built entirely from
source; the UI is code-only (no designer files). This folder is marked
`.gdignore` so Godot does not scan it.

## Projects

| Path | Purpose |
| --- | --- |
| `src/Launcher.Core` | Facade, state model, ports, diagnostics. No UI or IO types. |
| `src/Launcher.App` | WinForms window, headless `--self-test` / `--diagnose` entry point. |
| `tests/Launcher.Core.Tests` | xUnit scenario tests against `LauncherCore` with fake ports. |

Build from `launcher/`:

```sh
dotnet restore RPG.Godot.Launcher.sln
dotnet build RPG.Godot.Launcher.sln -c Release
dotnet test tests/Launcher.Core.Tests/Launcher.Core.Tests.csproj -c Release
```

CI (`.github/workflows/launcher-windows.yml`) builds, tests, publishes, runs the
headless smoke test, and uploads a PR artifact.

## Release (issue #63)

Pushing a `launcher-v*` tag runs the same Windows build and then a release job
that publishes the stable-named `RpgGodotLauncher.exe` and its
`RpgGodotLauncher.exe.sha256` checksum from that artifact. Tags containing
`-rc`, `-beta`, or `-pre` are marked prerelease. Release notes come from
`launcher/RELEASE_NOTES.md` and explain the unsigned SmartScreen warning and the
manual fallback. The tag version is embedded in the executable and checked
against `--self-test` before publishing; there is no launcher self-update.

`Launcher.Core.dll` is embedded by Costura.Fody, so the download is one exe.
Every PR runs a single-file smoke test that copies only
`RPG.Godot.Launcher.exe` to an empty folder and runs `--self-test` there, so a
missing dependency fails before a tag is cut.


## Public core seam for later tickets

`LauncherCore(LauncherPorts ports)` is the only object the window talks to. Its
observable output is `LauncherSnapshot`:

- `State` — one of `PrerequisitesMissing`, `SetupNeeded`, `Cloning`,
  `InstallingEngine`, `Ready`, `CheckingForUpdates`, `EngineUpgradeRequired`,
  `Launching`, `Running`, `Failed`.
- `Actions` — the state's `Reason`, `EnabledActions` / `IsEnabled(action)`
  (`ChooseFolder`, `Setup`, `Play`, `OpenEditor`, `Update`, `OpenFolder`,
  `Diagnostics`), and `WhyDisabled(action)` — user-facing explanation, including
  why `Update` is blocked (branch, dirty tree, in-progress operation, running
  process).
- `Status` — grouped observations: `Checkout` (repository path, branch,
  clean/dirty, ahead/behind), `Engine` (installed and required versions),
  `Process` (running flag plus the last command, log, and exit code), and
  `GitDiscovery`.
- `Failure` — failed step and message (including the rolling log path) when `Failed`.
- `Setup` — `Source` (`None`, `Cloned`, or `Reused`), `FolderIsSuggested`
  (marks the un-chosen default so the window shows the one-time picker),
  `ProgressMessage` (latest clone update), and `LogPath` (the log failures point at).
- `Prerequisite` — `DownloadLabel` / `DownloadUrl` for the optional prerequisite link.
- `LauncherVersion` — the embedded launcher build version.

Facts come in through `ApplyFacts(LauncherFacts)`. `Assess()` re-derives stable
states from those facts; `BeginClone`, `BeginEngineInstall`, `BeginUpdateCheck`,
`BeginLaunch`, `MarkRunning`, and `CompleteTransient` mark in-progress work;
`ReportFailure` and `Retry` handle failure and resumption. All transitions are
idempotent, and facts survive failures and in-progress operations.

Repository setup (issue #55) adds `InitializeRepositoryFolder()`,
`ChooseRepositoryFolder(path)`, and `CloneRepository(path, progress, token)`.
The first restores a saved choice or the safe default; the second persists a
choice per user; the third inspects the folder, reuses a canonical clone, or
clones `LauncherProject.CanonicalOriginUrl` anonymously with terminal prompts
and line-ending conversion disabled. A non-empty non-repository folder (or a
repository with another origin) is refused without touching its files, and an
existing canonical clone without the committed engine manifest is rejected as
incomplete rather than reused. Git progress is forwarded to the window,
cancellation returns to `SetupNeeded`, and failures name their step and the
rolling log path. A canceled or failed clone removes the partial destination it
created, so Retry starts clean.

On window load `Rehydrate()` follows the folder choice: it inspects the saved
checkout, re-reads the committed manifest, and verifies the cached engine. A
completed setup therefore reopens as `Ready`, not `SetupNeeded`, without
downloading or installing anything again.

The ports are `IGitPort`, `IHttpPort`, `IProcessPort`, and `IShellPort`, plus
the former filesystem grab-bag split into one narrow seam per responsibility:
`ISettingsPort` (safe default folder and saved choice), `IRollingLogPort` (the
rolling launcher log), `IRepositoryFilesPort` (manifest and `project.godot`
reads), `IEngineCachePort` (cache/executable paths, temporary and staging
creation, checksum, extraction, and atomic publish), `IGameLogPort` (fresh
per-launch log naming), and `IStorageDiagnosticsPort` (the storage-location
summary). `IFileSystemPort` now holds only the genuinely shared existence and
best-effort deletion primitives. `IGitPort`, `IHttpPort`, `IProcessPort`,
`IShellPort`, and `IStorageDiagnosticsPort` expose `Describe()` for diagnostics.
`IGitPort` also exposes discovery, read-only repository inspection, clone, and
the guarded fast-forward; `IProcessPort` launches and tracks game/editor
processes; `IShellPort` opens folders in Explorer and URLs/files with the OS
default handler. Those operations were added without changing the facade's
shape.

## Engine manifest and install (issue #56)

`launcher/engine-manifest.json` is the committed source of truth for the pinned
engine. It declares the schema version, engine version, Windows x64 HTTPS
download URL, SHA-256, byte size, and the two executable names. The hash and
size were taken from the official Godot 4.7.2 win64 artifact published by
`godotengine/godot` and independently re-verified with `sha256sum`.

`ReadEngineManifest()` validates the schema (a newer schema fails with an
explicit "download a newer launcher" message), HTTPS URL and allowed host
(`github.com`), version shape, checksum shape, byte size, and safe `.exe` file
names. The pinned version and the chosen checkout folder are validated value
objects (`EngineVersion`, `RepositoryFolderPath`) once at the seam: the per-version
cache folder is derived only from a parsed `EngineVersion`, so separators,
traversal, and relative text can never become an install path. Manifest JSON and
display strings are unchanged. `InstallEngine(progress, token)` downloads to a
temporary file, checks size and SHA-256 **before extracting anything**, extracts
only the two declared entries into a staging folder, verifies the executable's
`--version` output, and atomically publishes it into
`%LOCALAPPDATA%\RPG.Godot.Launcher\engines\<version>`.
Existing versions are verified and reused rather than overwritten. A corrupt or
partial cache at the expected version path is discarded and reinstalled, and
temporary files, staging folders, and failed installs are discarded so retry
needs no manual cleanup. Cancel returns to `SetupNeeded` without a failure, and
success reaches `Ready`. Play, Open Editor, and Update are wired by their own
tickets after setup.

`BuildDiagnostics()` returns a plain-text `DiagnosticsReport` with the sections
`Launcher`, `Environment`, `Git`, `Repository`, `Manifest`, `Engine`, `Network`,
`Storage`, `Processes`, `Log`. The `Log` section carries the last 20 lines of the
rolling log; every section body is redacted before it is rendered, so no
credential or token leaves the process. The section list is the stable packaging
contract. Both the in-window Diagnostics button (Copy report / Open log) and the
headless `--diagnose` mode render this same report.

## Play (issue #57)

`Play()` runs the manifest's **console** executable with
`--path <checkout> <run/main_scene from project.godot>`. It reads the current
checkout on every press, so a feature branch plays its own code; no game build
is exported and no network call is made. Before starting, Play re-verifies the
engine with `--version` and refuses to run an unvalidated manifest, a mismatched
engine, or a checkout without a configured main scene.

Engine stdout/stderr are redirected to a fresh per-launch log under
`%LOCALAPPDATA%\RPG.Godot.Launcher\logs`. The exact command, process id, exit
code, and log path are appended to the rolling launcher log and exposed through
`LauncherStatus.Process.Command`, `Process.LogPath`, and `Process.ExitCode`.
`RefreshGameProcess()` polls the launcher-started process: while it runs the
state is `Running` and both Play and Update are disabled; on exit the launcher
returns to `Ready` with the code and log still recorded. The window polls once a
second while a game it started is alive.

## Open Editor and launcher-owned processes (issue #58)

`OpenEditor()` runs the manifest's **editor** executable with
`--path <checkout> --editor`, so the pinned editor opens the current checkout in
editor mode instead of running the configured main scene. It shares Play's
offline safety checks (validated manifest, verified engine version at launch
time, fresh per-launch log, recorded command) and the same process port: the
window no longer presses Play and Open Editor separately wired to different
tracking paths.

Both game and editor launches are tracked through the same handle. While any
launcher-started process is alive, Play and Open Editor are both disabled with a
"still running" reason, duplicate presses launch nothing, and Update stays
blocked. `RefreshStatus()` — the method the window calls on `Activated` — also
polls that process, so closing the editor or game while GitHub Desktop has focus
is reflected when the launcher window is activated. The per-launch command and
exit code remain visible after the return to `Ready`.

## Safe update (issue #59)

`Update(progress, token)` is the only mutating action, and it only moves `main`
forward from the canonical origin. It re-inspects the checkout immediately
before acting and refuses to run unless HEAD is `main`, the working tree is
clean, no merge/rebase/cherry-pick is in progress, no launcher-started game or
editor is alive, and the origin is `LauncherProject.CanonicalOriginUrl`. The
window disables Update with the specific reason in every other case and points
the co-developer at GitHub Desktop.

`IGitPort.FastForward(path, progress, token)` fetches `origin` without terminal
prompts and then runs `merge --ff-only origin/main`; an already-current checkout
is reported as up to date. The port deliberately exposes no reset, clean, stash,
rebase, force-checkout, or merge-commit operation, so the launcher cannot damage
unfinished work. Successful updates re-read the checkout so branch, cleanliness,
and ahead/behind counts are current; failures name the `update` step and preserve
the checkout for retry.

## Engine upgrades after an update (issue #60)

After a successful (or already-current) update, `Update` re-reads the manifest
from the updated checkout. If it pins a version other than the installed one,
the launcher enters `EngineUpgradeRequired`: Play and Open Editor are disabled,
Setup is offered, and the status shows both the required and installed versions.

`InstallEngine` now re-reads the manifest before every install, not only when no
manifest has been seen yet, so Setup after an update installs the newly pinned
engine rather than the previous one. Sibling versions remain in the verified
per-version cache; installing a new version neither deletes nor overwrites the
old one. Re-reading the manifest also recomputes whether the installed engine
matches the pin, which is what surfaces a changed manifest as an upgrade.

## Git prerequisites

`DiscoverGit()` asks `IGitPort.Discover()` for a `GitDiscoveryResult` and
re-derives the prerequisite state from it. The window calls it on load; headless
`--diagnose` calls it too, while `--self-test` keeps the offline initial state.
The real adapter searches PATH, standard Git for Windows locations, then the
versioned GitHub Desktop application directory, and reports the source, path,
and version through `LauncherStatus.GitDiscovery.Summary`. It never bundles or installs
Git. If no usable Git is found, the snapshot stays in `PrerequisitesMissing`,
setup is disabled (and setup steps refuse to start), and
`Prerequisite.DownloadLabel` / `Prerequisite.DownloadUrl` carry the GitHub Desktop
link so the window can offer it before any download begins.

## Live status and Open Folder (issue #61)

`LauncherStatus.Checkout` now carries `AheadBy` / `BehindBy` (both `null` when
Git cannot report an upstream, with `HasAheadBehind` for a single check) alongside
the branch, clean/dirty flag, and repository path; `Engine` carries the
installed/required engine versions, and `LauncherSnapshot.LauncherVersion` stays
top-level. Every disabled action has a sentence through `Actions.WhyDisabled(action)`:
the state's general reason with the action name, or a specific reason such as the
Update guard's branch/dirty/operation/running explanation.

`RefreshStatus()` re-reads the checkout through `IGitPort.InspectRepository`
(read-only) and updates branch, clean/dirty, tracking counts, in-progress
operation facts, and the committed engine manifest. The window calls it on
`Activated`, so work done in GitHub Desktop appears without a restart and a
changed engine pin surfaces `EngineUpgradeRequired`; an in-progress setup is
left alone and a failure is never silently cleared. `OpenFolder()` asks
`IShellPort` to open `Status.Checkout.RepositoryPath` in Explorer only while
`OpenFolder` is enabled; setup and failed states offer it whenever a checkout
already exists, so a broken setup can still be inspected. The same shell port
opens the prerequisite download link and the diagnostics log, so no UI code
starts a shell directly. Status, disabled reasons, and Open Folder are covered
by `StatusScenarioTests` through the facade with fake ports;
`ShellScenarioTests` pins the download-link and log routes.
