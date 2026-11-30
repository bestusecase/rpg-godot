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
headless smoke test, and uploads a PR artifact. Releases are a separate ticket.

## Public core seam for later tickets

`LauncherCore(LauncherPorts ports)` is the only object the window talks to. Its
observable output is `LauncherSnapshot`:

- `State` — one of `PrerequisitesMissing`, `SetupNeeded`, `Cloning`,
  `InstallingEngine`, `Ready`, `CheckingForUpdates`, `EngineUpgradeRequired`,
  `Launching`, `Running`, `Failed`.
- `EnabledActions` / `IsEnabled(action)` — `Setup`, `Play`, `OpenEditor`,
  `Update`, `OpenFolder`, `Diagnostics`.
- `Reason` / `WhyDisabled(action)` — user-facing explanation, including why
  `Update` is blocked (branch, dirty tree, in-progress operation, running process).
- `Status` — repository path, branch, clean/dirty, installed and required engine.
- `Failure` — failed step and message when `Failed`.

Facts come in through `ApplyFacts(LauncherFacts)`. `Assess()` re-derives stable
states from those facts; `BeginClone`, `BeginEngineInstall`, `BeginUpdateCheck`,
`BeginLaunch`, `MarkRunning`, and `CompleteTransient` mark in-progress work;
`ReportFailure` and `Retry` handle failure and resumption. All transitions are
idempotent, and facts survive failures and in-progress operations.

The four ports — `IGitPort`, `IHttpPort`, `IFileSystemPort`, `IProcessPort` —
currently expose only `Describe()` for diagnostics. Later tickets add discovery,
clone/fast-forward, verified download/extract, and process launch/tracking to
those same interfaces without changing the facade's shape. `ScaffoldPorts` in
the app are placeholders until then.

`BuildDiagnostics()` returns a plain-text `DiagnosticsReport` with the sections
`Launcher`, `Environment`, `Git`, `Repository`, `Manifest`, `Engine`, `Network`,
`Storage`, `Processes`, `Log`. Its contents are expanded by later tickets; the
section list is the stable packaging contract.
