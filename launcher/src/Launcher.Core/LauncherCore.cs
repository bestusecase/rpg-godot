using System;
using System.Threading;
using Launcher.Core.Internal;

namespace Launcher.Core
{
    // The single facade the window and the headless modes talk to. Its public
    // shape is unchanged; each seam is now implemented by an internal
    // collaborator that keeps the ports and the state:
    //
    //   RepositorySetup  - folder choice, clone, and canonical reuse
    //   EngineInstaller  - manifest validation and the verified engine cache
    //   UpdateCoordinator- the guarded fetch/fast-forward
    //   EngineLauncher   - Play, Open Editor, and process tracking
    //   StatusMonitor    - Git discovery, activation refresh, cold start
    //   ShellActions     - Open Folder, download link, and the rolling log
    //   DiagnosticsBuilder - the stable diagnostics report
    //
    // The launcher still never references a UI type and never performs IO
    // itself; Git/HTTP/filesystem/process work arrives through LauncherPorts.
    public sealed class LauncherCore
    {
        private readonly LauncherSession _session;
        private readonly RepositorySetup _setup;
        private readonly EngineInstaller _installer;
        private readonly UpdateCoordinator _updates;
        private readonly EngineLauncher _games;
        private readonly StatusMonitor _status;
        private readonly ShellActions _shell;
        private readonly DiagnosticsBuilder _diagnostics;

        public LauncherCore(LauncherPorts ports)
            : this(ports, null)
        {
        }

        public LauncherCore(LauncherPorts ports, string launcherVersion)
        {
            if (ports == null)
            {
                throw new ArgumentNullException("ports");
            }

            _session = new LauncherSession(ports, launcherVersion);
            _setup = new RepositorySetup(_session);
            _installer = new EngineInstaller(_session);
            _updates = new UpdateCoordinator(_session, _installer);
            _games = new EngineLauncher(_session);
            _status = new StatusMonitor(_session, _installer, _games);
            _shell = new ShellActions(_session);
            _diagnostics = new DiagnosticsBuilder(_session);
        }

        public string LauncherVersion
        {
            get { return _session.LauncherVersion; }
        }

        public LauncherSnapshot Snapshot
        {
            get { return _session.BuildSnapshot(); }
        }

        public LauncherFacts Facts
        {
            get { return _session.Facts.Copy(); }
        }

        // -- Assessment -----------------------------------------------------

        // Re-derives a stable state from the latest facts. Idempotent: a second
        // call with the same facts returns the same state. It never overwrites
        // an in-progress transient operation.
        public LauncherSnapshot Assess()
        {
            _session.ReassessIfStable();
            return _session.BuildSnapshot();
        }

        // Supplies observations from adapters. If an operation is in flight,
        // the facts are kept for when it completes but the state is unchanged.
        public LauncherSnapshot ApplyFacts(LauncherFacts facts)
        {
            if (facts == null)
            {
                throw new ArgumentNullException("facts");
            }

            _session.Facts = facts.Copy();
            _session.ReassessIfStable();
            return _session.BuildSnapshot();
        }

        // Asks the Git port where a usable Git came from and re-derives the
        // prerequisite state from that answer. The caller (window or headless
        // diagnose mode) decides when to probe; construction stays offline.
        public LauncherSnapshot DiscoverGit()
        {
            return _status.DiscoverGit();
        }

        // -- Live status and shell actions ----------------------------------

        // Called when the window is activated. Re-reads the checkout, the
        // committed manifest, and the tracked process without downloading
        // anything; an existing failure is preserved until Retry.
        public LauncherSnapshot RefreshStatus()
        {
            return _status.RefreshStatus();
        }

        // Cold start: restore the saved checkout, manifest, and verified engine
        // cache from disk so a finished setup reopens as Ready.
        public LauncherSnapshot Rehydrate()
        {
            return _status.Rehydrate();
        }

        public LauncherSnapshot OpenFolder()
        {
            return _shell.OpenFolder();
        }

        public void OpenDownloadUrl()
        {
            _shell.OpenDownloadUrl();
        }

        public void OpenLog()
        {
            _shell.OpenLog();
        }

        // -- Transitions ----------------------------------------------------

        public LauncherSnapshot BeginClone()
        {
            return _setup.BeginClone();
        }

        // -- Repository folder and clone ------------------------------------

        public LauncherSnapshot InitializeRepositoryFolder()
        {
            return _setup.InitializeRepositoryFolder();
        }

        public LauncherSnapshot ChooseRepositoryFolder(string path)
        {
            return _setup.ChooseRepositoryFolder(path);
        }

        // Reuses a canonical clone, or creates one, at the chosen folder. The
        // whole operation is synchronous so the window can run it on a worker
        // and keep progress/cancel responsive; cancellation is a normal return
        // to setup, not a failure.
        public LauncherSnapshot CloneRepository(
            string destination,
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            return _setup.CloneRepository(destination, progress, cancellationToken);
        }

        public LauncherSnapshot BeginEngineInstall()
        {
            return _installer.BeginEngineInstall();
        }

        // -- Engine manifest and install ------------------------------------

        public LauncherSnapshot ReadEngineManifest()
        {
            return _installer.ReadEngineManifest();
        }

        // Downloads, verifies, and atomically publishes the pinned engine. A
        // failed or canceled attempt leaves no temporary or staging artifacts.
        public LauncherSnapshot InstallEngine(
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            return _installer.InstallEngine(progress, cancellationToken);
        }

        public LauncherSnapshot BeginUpdateCheck()
        {
            return _updates.BeginUpdateCheck();
        }

        // -- Update ---------------------------------------------------------

        // Fetches and fast-forwards main from the canonical repository. The
        // port exposes only FastForward; this method can never stash, reset,
        // clean, rebase, force-checkout, or create a merge commit.
        public LauncherSnapshot Update(
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            return _updates.Update(progress, cancellationToken);
        }

        // A duplicate launch while already launching/running is a no-op: it
        // refuses to start a second game/editor process.
        public LauncherSnapshot BeginLaunch()
        {
            return _games.BeginLaunch();
        }

        public LauncherSnapshot MarkRunning()
        {
            return _games.MarkRunning();
        }

        // -- Play and Open Editor -------------------------------------------

        public LauncherSnapshot Play()
        {
            return _games.Play();
        }

        public LauncherSnapshot OpenEditor()
        {
            return _games.OpenEditor();
        }

        // The timer-facing name from the Play ticket. It now polls the one
        // launcher-owned process, whether that process is a game or an editor.
        public LauncherSnapshot RefreshGameProcess()
        {
            return _games.RefreshGameProcess();
        }

        // -- Outcome and recovery -------------------------------------------

        // Ends a transient operation and re-assesses from the preserved facts.
        public LauncherSnapshot CompleteTransient()
        {
            return _session.CompleteTransient();
        }

        public LauncherSnapshot ReportFailure(string step, string message)
        {
            return _session.ReportFailure(step, message);
        }

        // Resumable recovery: go back to the state the preserved facts support.
        public LauncherSnapshot Retry()
        {
            return _session.Retry();
        }

        // -- Diagnostics ----------------------------------------------------

        // The headless diagnose mode and the in-window Copy/Open-log affordance
        // both render this same report.
        public DiagnosticsReport BuildDiagnostics()
        {
            return _diagnostics.Build();
        }
    }
}
