using System;
using System.Threading;
using Launcher.Core.Ports;

namespace Launcher.Core.Internal
{
    // Safe update: fetch and fast-forward main from the canonical origin. The
    // guard is deliberately conservative and re-inspects the checkout right
    // before the one mutating Git operation.
    internal sealed class UpdateCoordinator
    {
        private readonly LauncherSession _session;
        private readonly EngineInstaller _installer;

        public UpdateCoordinator(LauncherSession session, EngineInstaller installer)
        {
            _session = session;
            _installer = installer;
        }

        public LauncherSnapshot BeginUpdateCheck()
        {
            return _session.Enter(LauncherState.CheckingForUpdates);
        }

        // Facts are re-inspected immediately before the mutating step so a
        // branch switch or edit made in GitHub Desktop cannot slip through. The
        // port exposes only FastForward; this method can never stash, reset,
        // clean, rebase, force-checkout, or create a merge commit.
        public LauncherSnapshot Update(
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            LauncherSnapshot snapshot = _session.BuildSnapshot();
            if (_session.State != LauncherState.Ready
                || _session.Facts.IsGameOrEditorRunning
                || !snapshot.Actions.IsEnabled(LauncherAction.Update))
            {
                return snapshot;
            }

            RepositoryFolderPath path;
            if (!RepositoryFolderPath.TryCreate(_session.Facts.RepositoryPath, out path))
            {
                return _session.FailStep(
                    "update", "No repository folder is available. Choose a folder first.");
            }

            RepositoryInspection inspection;
            try
            {
                inspection = _session.Ports.Git.InspectRepository(path.Value);
            }
            catch (Exception ex)
            {
                return _session.FailStep(
                    "update", "Could not inspect the repository: " + ex.Message);
            }
            if (inspection == null || !inspection.IsRepository)
            {
                return _session.FailStep("update",
                    "The chosen folder is no longer a Git repository. Nothing was changed.");
            }
            if (!inspection.HasCanonicalOrigin)
            {
                return _session.FailStep("update",
                    "The repository origin is not the canonical project. Nothing was changed.");
            }

            _session.ApplyInspectionFacts(inspection);
            snapshot = _session.BuildSnapshot();
            if (!snapshot.Actions.IsEnabled(LauncherAction.Update))
            {
                return snapshot;
            }

            _session.Enter(LauncherState.CheckingForUpdates);
            _session.ProgressMessage = "Fetching main from origin...";
            _session.AppendLog("update: start -> " + path.Value);

            UpdateOutcome outcome;
            try
            {
                outcome = _session.Ports.Git.FastForward(
                    path.Value,
                    new ProgressForwarder(_session, progress, "update"),
                    cancellationToken);
            }
            catch (Exception ex)
            {
                return _session.FailStep("update", "Could not update main: " + ex.Message);
            }
            if (outcome == null)
            {
                return _session.FailStep("update", "Git returned no update result.");
            }
            if (outcome.Canceled)
            {
                _session.ProgressMessage = "Update canceled. Nothing else was changed.";
                _session.AppendLog("update: canceled");
                return _session.CompleteTransient();
            }
            if (!outcome.Succeeded)
            {
                return _session.FailStep("update", outcome.Message);
            }

            // Re-read the checkout so the window shows the new HEAD, tracking
            // counts, and cleanliness immediately after a successful update.
            try
            {
                RepositoryInspection after = _session.Ports.Git.InspectRepository(path.Value);
                if (after != null && after.IsRepository)
                {
                    _session.ApplyInspectionFacts(after);
                }
            }
            catch (Exception ex)
            {
                _session.AppendLog("update: could not refresh status: " + ex.Message);
            }

            // The repository may now declare a different pinned engine. Re-read
            // the manifest from the updated checkout before returning to a
            // stable state; the same EngineAssessment decision then keeps Play
            // disabled until Setup installs and verifies the new engine.
            LauncherSnapshot manifestSnapshot = _installer.ReadEngineManifest();
            if (manifestSnapshot.State == LauncherState.Failed)
            {
                return manifestSnapshot;
            }

            _session.ProgressMessage = outcome.Message;
            bool engineUpgradeRequired =
                EngineAssessment.Evaluate(_session.Facts) != EngineReadiness.Ready;
            if (engineUpgradeRequired)
            {
                _session.ProgressMessage = "Updated main. Godot " +
                    _session.Facts.RequiredEngineVersion +
                    " must be installed before Play is available again.";
            }
            _session.AppendLog("update: " + outcome.Message);
            if (engineUpgradeRequired)
            {
                _session.AppendLog("update: engine upgrade required -> " +
                    _session.Facts.RequiredEngineVersion +
                    " (installed " + LauncherSession.Display(_session.Facts.InstalledEngineVersion) + ")");
            }
            return _session.CompleteTransient();
        }
    }
}
