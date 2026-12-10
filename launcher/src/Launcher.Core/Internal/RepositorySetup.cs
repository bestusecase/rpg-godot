using System;
using System.Threading;
using Launcher.Core.Ports;

namespace Launcher.Core.Internal
{
    // Repository folder choice and clone/reuse. The whole clone is synchronous
    // so the window can run it on a worker and keep progress/cancel responsive;
    // cancellation is a normal return to setup, not a failure.
    internal sealed class RepositorySetup
    {
        private readonly LauncherSession _session;

        public RepositorySetup(LauncherSession session)
        {
            _session = session;
        }

        public LauncherSnapshot BeginClone()
        {
            if (!_session.CanStartSetup())
            {
                return _session.BuildSnapshot();
            }
            return _session.Enter(LauncherState.Cloning);
        }

        // Called once on window load. A saved choice is restored; a missing or
        // corrupt setting falls back to the adapter's safe default and marks the
        // folder as suggested so the window can show the one-time picker.
        public LauncherSnapshot InitializeRepositoryFolder()
        {
            string saved = null;
            try
            {
                saved = _session.Ports.Settings.ReadRepositoryFolderSetting();
            }
            catch
            {
                saved = null;
            }

            RepositoryFolderPath savedPath;
            if (RepositoryFolderPath.TryCreate(saved, out savedPath))
            {
                _session.Facts.RepositoryPath = savedPath.Value;
                _session.FolderIsSuggested = false;
            }
            else
            {
                _session.Facts.RepositoryPath = _session.SafeDefaultFolder();
                _session.FolderIsSuggested = true;
            }

            _session.RepositorySource = RepositorySource.None;
            _session.ProgressMessage = string.Empty;
            _session.ReassessIfStable();
            return _session.BuildSnapshot();
        }

        // Persists the co-developer's choice per user. Changing the folder
        // invalidates a previous checkout: setup must reassess the new path.
        public LauncherSnapshot ChooseRepositoryFolder(string path)
        {
            RepositoryFolderPath chosenPath;
            if (!RepositoryFolderPath.TryCreate(path, out chosenPath))
            {
                return _session.BuildSnapshot();
            }

            string chosen = chosenPath.Value;
            LauncherFacts facts = _session.Facts;
            if (!string.Equals(facts.RepositoryPath, chosen, StringComparison.OrdinalIgnoreCase))
            {
                facts.RepositoryPath = chosen;
                facts.RepositoryReady = false;
                facts.Branch = string.Empty;
                facts.IsWorkingTreeClean = false;
                facts.IsMainBranch = false;
                _session.RepositorySource = RepositorySource.None;
            }
            _session.FolderIsSuggested = false;

            try
            {
                _session.Ports.Settings.WriteRepositoryFolderSetting(chosen);
            }
            catch (Exception ex)
            {
                // The in-memory choice still works for this run; the failure is
                // recorded so a persistent settings problem is diagnosable.
                _session.AppendLog("settings: could not persist folder: " + ex.Message);
            }

            _session.ReassessIfStable();
            return _session.BuildSnapshot();
        }

        // Reuses a canonical clone, or creates one, at the chosen folder.
        public LauncherSnapshot CloneRepository(
            string destination,
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            LauncherFacts facts = _session.Facts;
            RepositoryFolderPath folderPath;
            if (!RepositoryFolderPath.TryCreate(destination, out folderPath))
            {
                if (!RepositoryFolderPath.TryCreate(facts.RepositoryPath, out folderPath))
                {
                    return _session.FailStep(
                        "clone", "No repository folder is available. Choose a folder first.");
                }
            }
            string folder = folderPath.Value;
            if (!_session.CanStartSetup())
            {
                return _session.BuildSnapshot();
            }

            BeginClone();
            _session.ProgressMessage = "Preparing " + folder;
            _session.RepositorySource = RepositorySource.None;
            facts.RepositoryPath = folder;
            _session.AppendLog("clone: start -> " + folder);

            try
            {
                bool exists = _session.Ports.FileSystem.DirectoryExists(folder);
                bool occupied = exists && !_session.Ports.FileSystem.IsDirectoryEmpty(folder);
                RepositoryInspection inspection = occupied
                    ? (_session.Ports.Git.InspectRepository(folder) ?? RepositoryInspection.NotRepository())
                    : null;

                // Never touch an unrelated folder: refuse before any clone,
                // write, or settings change.
                if (inspection != null && !inspection.IsRepository)
                {
                    return _session.FailStep("repository-check",
                        "The chosen folder is not empty and is not a Git repository. " +
                        "Existing unrelated files were left untouched; nothing was changed. " +
                        "Choose an empty folder or an existing canonical clone.");
                }
                if (inspection != null && !inspection.HasCanonicalOrigin)
                {
                    return _session.FailStep("repository-check",
                        "The existing Git repository has origin '" + LauncherSession.Display(inspection.Origin) +
                        "', not the canonical project. Nothing was changed. " +
                        "Choose an empty folder or the canonical clone.");
                }

                if (inspection != null)
                {
                    // A killed clone can leave a valid-looking .git directory
                    // without the rest of the checkout. Requiring the committed
                    // manifest before reuse keeps that partial tree from being
                    // accepted and then failing later with a confusing error.
                    string manifest;
                    try
                    {
                        manifest = _session.Ports.RepositoryFiles.ReadEngineManifest(folder);
                    }
                    catch (Exception ex)
                    {
                        return _session.FailStep("repository-check",
                            "Could not check the existing clone for the engine manifest: " + ex.Message);
                    }
                    if (string.IsNullOrWhiteSpace(manifest))
                    {
                        return _session.FailStep("repository-check",
                            "The existing canonical clone at '" + folder +
                            "' is incomplete or checked out to a branch without " +
                            "launcher/engine-manifest.json. Nothing was changed. " +
                            "Switch to main in GitHub Desktop, choose an empty folder, " +
                            "or choose a complete clone.");
                    }

                    _session.ApplyInspectionFacts(inspection);
                    _session.RepositorySource = RepositorySource.Reused;
                    _session.ProgressMessage = "Using the existing clone at " + folder;
                    _session.AppendLog("clone: reused canonical clone at " + folder);
                    return _session.CompleteTransient();
                }

                return PerformClone(folder, progress, cancellationToken);
            }
            catch (Exception ex)
            {
                return _session.FailStep("clone", ex.Message);
            }
        }

        private LauncherSnapshot PerformClone(
            string folder,
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                _session.ProgressMessage = "Clone canceled before it started.";
                _session.AppendLog("clone: canceled before start");
                return _session.CompleteTransient();
            }

            // The destination was checked to be empty before this method runs.
            // If the clone does not finish, remove what Git left behind so a
            // retry starts clean instead of reusing a partial .git directory.
            bool mayHavePartialClone = false;
            try
            {
                GitCloneRequest request = new GitCloneRequest(
                    LauncherProject.CanonicalOriginUrl, folder);
                mayHavePartialClone = true;
                OperationOutcome outcome = _session.Ports.Git.Clone(
                    request, new ProgressForwarder(_session, progress), cancellationToken);

                if (outcome == null)
                {
                    DiscardPartialClone(folder);
                    return _session.FailStep("clone", "Git returned no result.");
                }
                if (outcome.Canceled || cancellationToken.IsCancellationRequested)
                {
                    DiscardPartialClone(folder);
                    _session.ProgressMessage = "Clone canceled. You can retry when you are ready.";
                    _session.AppendLog("clone: canceled");
                    return _session.CompleteTransient();
                }
                if (!outcome.Succeeded)
                {
                    DiscardPartialClone(folder);
                    return _session.FailStep("clone", outcome.Message);
                }
                mayHavePartialClone = false;

                LauncherFacts facts = _session.Facts;
                facts.RepositoryReady = true;
                facts.RepositoryPath = folder;
                // The canonical repository's default branch is main. A later ticket
                // refines this from the checkout when it collects branch facts.
                facts.Branch = "main";
                facts.IsMainBranch = true;
                facts.IsWorkingTreeClean = true;
                facts.IsOperationInProgress = false;
                _session.RepositorySource = RepositorySource.Cloned;
                _session.ProgressMessage = "Clone complete.";
                _session.AppendLog("clone: succeeded at " + folder);
                return _session.CompleteTransient();
            }
            catch (Exception ex)
            {
                if (mayHavePartialClone)
                {
                    DiscardPartialClone(folder);
                }
                return _session.FailStep("clone", ex.Message);
            }
        }

        // Only reached for a destination that was empty before the clone began,
        // so removing it cannot discard co-developer work. The cleanup is best
        // effort: the original failure is reported even if deletion is blocked.
        private void DiscardPartialClone(string folder)
        {
            try
            {
                _session.Ports.FileSystem.DeleteDirectory(folder);
                if (_session.Ports.FileSystem.DirectoryExists(folder))
                {
                    _session.AppendLog("clone: partial clone could not be removed from " + folder);
                    return;
                }
                _session.AppendLog("clone: removed partial clone at " + folder);
            }
            catch (Exception ex)
            {
                _session.AppendLog("clone: could not remove partial clone at " + folder + ": " + ex.Message);
            }
        }
    }
}
