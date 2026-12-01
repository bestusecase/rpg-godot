using System;
using Launcher.Core.Ports;

namespace Launcher.Core.Internal
{
    // Read-only observation: Git discovery, activation refresh, and cold-start
    // rehydration. None of these paths downloads, installs, or discards
    // anything, and a failure already on screen is preserved until Retry.
    internal sealed class StatusMonitor
    {
        private readonly LauncherSession _session;
        private readonly EngineInstaller _installer;
        private readonly EngineLauncher _launcher;

        public StatusMonitor(
            LauncherSession session,
            EngineInstaller installer,
            EngineLauncher launcher)
        {
            _session = session;
            _installer = installer;
            _launcher = launcher;
        }

        // Asks the Git port where a usable Git came from and re-derives the
        // prerequisite state from that answer. The caller (window or headless
        // diagnose mode) decides when to probe; construction stays offline.
        public LauncherSnapshot DiscoverGit()
        {
            GitDiscoveryResult discovery = _session.Ports.Git.Discover();
            if (discovery == null)
            {
                discovery = GitDiscoveryResult.NotFound(false);
            }

            LauncherFacts facts = _session.Facts;
            facts.GitDiscovery = discovery;
            facts.PrerequisitesAvailable = discovery.Found;
            facts.MissingPrerequisiteReason = discovery.Found
                ? string.Empty
                : discovery.Summary;
            _session.ReassessIfStable();
            return _session.BuildSnapshot();
        }

        // Called when the window is activated. Re-reads the checkout so a
        // branch switch, commit, or dirty tree made in GitHub Desktop shows up
        // without restarting, and re-observes the game/editor the launcher
        // started so an exit re-enables the actions immediately. It also
        // re-reads the committed manifest, so pulling a branch that changes the
        // engine pin surfaces EngineUpgradeRequired without another Setup. An
        // existing failure is preserved until Retry, and this path never
        // downloads anything.
        public LauncherSnapshot RefreshStatus()
        {
            _launcher.PollTrackedProcess();

            if (!TryInspectCanonicalCheckout("status-refresh"))
            {
                return _session.BuildSnapshot();
            }

            // A manifest that disappeared or became invalid is a real failure:
            // Setup cannot trust the checkout. Do not run this over an
            // unrelated failure the co-developer has not retried yet, and never
            // turn a running game/editor into Failed from a background refresh.
            if (_session.State != LauncherState.Failed
                && !StatePolicy.IsTransient(_session.State))
            {
                LauncherSnapshot reading = _installer.ReadEngineManifest();
                if (reading.State == LauncherState.Failed)
                {
                    return reading;
                }
            }
            return _session.BuildSnapshot();
        }

        // Cold start: restore the saved checkout, manifest, and verified engine
        // cache from disk. Without this a finished setup reopens as SetupNeeded
        // and makes the co-developer run Setup again. Read-only; it never
        // downloads, installs, or discards anything.
        public LauncherSnapshot Rehydrate()
        {
            _launcher.PollTrackedProcess();

            if (!TryInspectCanonicalCheckout("rehydrate"))
            {
                return _session.BuildSnapshot();
            }

            LauncherSnapshot reading = _installer.ReadEngineManifest();
            if (reading.State == LauncherState.Failed)
            {
                return reading;
            }
            _installer.RefreshInstalledEngineFacts();
            _session.ReassessIfStable();
            return _session.BuildSnapshot();
        }

        // Shared read-only inspection for activation refresh and cold start.
        // Returns true only when a canonical checkout was found and its facts
        // were applied. A folder that is not the canonical checkout is left
        // alone rather than made Ready.
        private bool TryInspectCanonicalCheckout(string logPrefix)
        {
            RepositoryFolderPath path;
            if (!_session.Facts.PrerequisitesAvailable
                || !RepositoryFolderPath.TryCreate(_session.Facts.RepositoryPath, out path))
            {
                return false;
            }

            RepositoryInspection inspection;
            try
            {
                inspection = _session.Ports.Git.InspectRepository(path.Value);
            }
            catch (Exception ex)
            {
                _session.AppendLog(logPrefix + ": " + ex.Message);
                return false;
            }

            if (inspection == null || !inspection.IsRepository)
            {
                return false;
            }
            if (!inspection.HasCanonicalOrigin)
            {
                _session.AppendLog(
                    logPrefix + ": checkout at " + path.Value + " is not the canonical project");
                return false;
            }

            _session.ApplyInspectionFacts(inspection);
            return true;
        }
    }
}
