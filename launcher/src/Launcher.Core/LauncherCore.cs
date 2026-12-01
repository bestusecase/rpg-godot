using System;
using System.Collections.Generic;
using System.Globalization;
using System.Runtime.Versioning;
using System.Threading;
using Launcher.Core.Internal;
using Launcher.Core.Ports;

namespace Launcher.Core
{
    // The single facade the window and the headless modes talk to. It owns
    // assessment, state transitions, and diagnostics; it never references a
    // UI type and never performs IO itself. Git/HTTP/filesystem/process work
    // arrives later through LauncherPorts.
    public sealed class LauncherCore
    {
        private readonly LauncherPorts _ports;
        private readonly string _launcherVersion;
        private LauncherFacts _facts;
        private LauncherState _state;
        private LauncherFailure _failure;
        private bool _folderIsSuggested = true;
        private RepositorySource _repositorySource = RepositorySource.None;
        private string _progressMessage = string.Empty;
        private EngineManifest _manifest;
        private GameProcessHandle _gameHandle;
        private string _gameCommand = string.Empty;
        private string _gameLogPath = string.Empty;
        private int? _gameExitCode;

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

            _ports = ports;
            _launcherVersion = string.IsNullOrWhiteSpace(launcherVersion)
                ? global::Launcher.Core.LauncherVersion.Value
                : launcherVersion;
            _facts = new LauncherFacts();
            _state = AssessState(_facts);
        }

        public string LauncherVersion
        {
            get { return _launcherVersion; }
        }

        public LauncherSnapshot Snapshot
        {
            get { return BuildSnapshot(); }
        }

        public LauncherFacts Facts
        {
            get { return _facts.Copy(); }
        }

        // -- Assessment -----------------------------------------------------

        // Re-derives a stable state from the latest facts. Idempotent: a second
        // call with the same facts returns the same state. It never overwrites
        // an in-progress transient operation.
        public LauncherSnapshot Assess()
        {
            ReassessIfStable();
            return BuildSnapshot();
        }

        // Supplies observations from adapters. If an operation is in flight,
        // the facts are kept for when it completes but the state is unchanged.
        public LauncherSnapshot ApplyFacts(LauncherFacts facts)
        {
            if (facts == null)
            {
                throw new ArgumentNullException("facts");
            }

            _facts = facts.Copy();
            ReassessIfStable();
            return BuildSnapshot();
        }

        // Asks the Git port where a usable Git came from and re-derives the
        // prerequisite state from that answer. The caller (window or headless
        // diagnose mode) decides when to probe; construction stays offline.
        public LauncherSnapshot DiscoverGit()
        {
            GitDiscoveryResult discovery = _ports.Git.Discover();
            if (discovery == null)
            {
                discovery = GitDiscoveryResult.NotFound(false);
            }

            _facts.GitDiscovery = discovery;
            _facts.PrerequisitesAvailable = discovery.Found;
            _facts.MissingPrerequisiteReason = discovery.Found
                ? string.Empty
                : discovery.Summary;
            ReassessIfStable();
            return BuildSnapshot();
        }

        // -- Live status and Open Folder ------------------------------------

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
            PollTrackedProcess();

            if (!TryInspectCanonicalCheckout("status-refresh"))
            {
                return BuildSnapshot();
            }

            // A manifest that disappeared or became invalid is a real failure:
            // Setup cannot trust the checkout. Do not run this over an
            // unrelated failure the co-developer has not retried yet, and never
            // turn a running game/editor into Failed from a background refresh.
            if (_state != LauncherState.Failed && !StatePolicy.IsTransient(_state))
            {
                LauncherSnapshot reading = ReadEngineManifest();
                if (reading.State == LauncherState.Failed)
                {
                    return reading;
                }
            }
            return BuildSnapshot();
        }

        // Cold start: restore the saved checkout, manifest, and verified engine
        // cache from disk. Without this a finished setup reopens as SetupNeeded
        // and makes the co-developer run Setup again. Read-only; it never
        // downloads, installs, or discards anything.
        public LauncherSnapshot Rehydrate()
        {
            PollTrackedProcess();

            if (!TryInspectCanonicalCheckout("rehydrate"))
            {
                return BuildSnapshot();
            }

            LauncherSnapshot reading = ReadEngineManifest();
            if (reading.State == LauncherState.Failed)
            {
                return reading;
            }
            RefreshInstalledEngineFacts();
            ReassessIfStable();
            return BuildSnapshot();
        }

        // Shared read-only inspection for activation refresh and cold start.
        // Returns true only when a canonical checkout was found and its facts
        // were applied. A folder that is not the canonical checkout is left
        // alone rather than made Ready.
        private bool TryInspectCanonicalCheckout(string logPrefix)
        {
            RepositoryFolderPath path;
            if (!_facts.PrerequisitesAvailable
                || !RepositoryFolderPath.TryCreate(_facts.RepositoryPath, out path))
            {
                return false;
            }

            RepositoryInspection inspection;
            try
            {
                inspection = _ports.Git.InspectRepository(path.Value);
            }
            catch (Exception ex)
            {
                AppendLog(logPrefix + ": " + ex.Message);
                return false;
            }

            if (inspection == null || !inspection.IsRepository)
            {
                return false;
            }
            if (!inspection.HasCanonicalOrigin)
            {
                AppendLog(logPrefix + ": checkout at " + path.Value + " is not the canonical project");
                return false;
            }

            ApplyInspectionFacts(inspection);
            return true;
        }

        // Re-derives the installed-engine facts from the per-version cache.
        // Cold start has no prior facts, so an existing verified engine must be
        // discovered here. A corrupt cache stays untouched on this read-only
        // path; a later Setup discards and replaces it.
        private void RefreshInstalledEngineFacts()
        {
            if (_manifest == null || !_facts.ManifestValid)
            {
                return;
            }

            EngineVersion version = _manifest.EngineVersion;
            string versionPath;
            string editorPath;
            try
            {
                versionPath = _ports.FileSystem.EngineInstallPath(version);
                editorPath = _ports.FileSystem.EngineExecutablePath(
                    versionPath, _manifest.EditorExecutable);
            }
            catch (Exception ex)
            {
                AppendLog("engine-cache: could not locate the cache: " + ex.Message);
                return;
            }

            if (!_ports.FileSystem.DirectoryExists(versionPath)
                || !_ports.FileSystem.FileExists(editorPath))
            {
                if (EngineVersionsMatch(_facts.InstalledEngineVersion, version.ToString()))
                {
                    _facts.EngineInstalled = false;
                    _facts.InstalledEngineVersion = string.Empty;
                }
                _facts.EngineMatchesRequired = false;
                return;
            }

            string reported;
            try
            {
                reported = _ports.Processes.ReadEngineVersion(editorPath);
            }
            catch (Exception ex)
            {
                AppendLog("engine-cache: could not verify " + editorPath + ": " + ex.Message);
                _facts.EngineInstalled = false;
                _facts.EngineMatchesRequired = false;
                return;
            }

            if (IsExpectedEngineVersion(reported, version))
            {
                AcceptInstalledEngine(version);
                AppendLog("engine-cache: verified cached engine " + version);
                return;
            }

            AppendLog("engine-cache: cached " + version + " reports '" +
                Display(reported) + "'");
            if (string.IsNullOrWhiteSpace(reported))
            {
                _facts.EngineInstalled = false;
                _facts.InstalledEngineVersion = string.Empty;
            }
            else
            {
                _facts.EngineInstalled = true;
                _facts.InstalledEngineVersion = reported;
            }
            _facts.EngineMatchesRequired = false;
        }

        // Opens the repository in the OS file explorer. The gate lives here so
        // the window never needs to know when the action is allowed; a blocked
        // or invalid path is a no-op, and a failed launch names its step.
        public LauncherSnapshot OpenFolder()
        {
            LauncherSnapshot snapshot = BuildSnapshot();
            RepositoryFolderPath path;
            if (!snapshot.Actions.IsEnabled(LauncherAction.OpenFolder)
                || !RepositoryFolderPath.TryCreate(_facts.RepositoryPath, out path))
            {
                return snapshot;
            }

            try
            {
                _ports.Shell.OpenFolder(path.Value);
            }
            catch (Exception ex)
            {
                return ReportFailure("open-folder", "Could not open the repository folder: " + ex.Message);
            }
            return snapshot;
        }

        // Opens the prerequisite download link in the OS browser. An empty link
        // is a no-op; the window owns the warning when the shell rejects the
        // launch, matching the previous direct call from the link handler.
        public void OpenDownloadUrl()
        {
            string url = BuildSnapshot().Prerequisite.DownloadUrl;
            if (string.IsNullOrWhiteSpace(url))
            {
                return;
            }
            _ports.Shell.OpenUrl(url);
        }

        // Opens the rolling launcher log with the OS default handler. An empty
        // path is a no-op; the window owns the warning when the shell rejects
        // the launch, matching the previous direct call from DiagnosticsForm.
        public void OpenLog()
        {
            string path = LogPath;
            if (string.IsNullOrWhiteSpace(path))
            {
                return;
            }
            _ports.Shell.OpenFile(path);
        }

        // -- Transitions ----------------------------------------------------

        public LauncherSnapshot BeginClone()
        {
            if (!CanStartSetup())
            {
                return BuildSnapshot();
            }
            return Enter(LauncherState.Cloning);
        }

        // -- Repository folder and clone ------------------------------------

        // Called once on window load. A saved choice is restored; a missing or
        // corrupt setting falls back to the adapter's safe default and marks the
        // folder as suggested so the window can show the one-time picker.
        public LauncherSnapshot InitializeRepositoryFolder()
        {
            string saved = null;
            try
            {
                saved = _ports.FileSystem.ReadRepositoryFolderSetting();
            }
            catch
            {
                saved = null;
            }

            RepositoryFolderPath savedPath;
            if (RepositoryFolderPath.TryCreate(saved, out savedPath))
            {
                _facts.RepositoryPath = savedPath.Value;
                _folderIsSuggested = false;
            }
            else
            {
                _facts.RepositoryPath = SafeDefaultFolder();
                _folderIsSuggested = true;
            }

            _repositorySource = RepositorySource.None;
            _progressMessage = string.Empty;
            ReassessIfStable();
            return BuildSnapshot();
        }

        // Persists the co-developer's choice per user. Changing the folder
        // invalidates a previous checkout: setup must reassess the new path.
        public LauncherSnapshot ChooseRepositoryFolder(string path)
        {
            RepositoryFolderPath chosenPath;
            if (!RepositoryFolderPath.TryCreate(path, out chosenPath))
            {
                return BuildSnapshot();
            }

            string chosen = chosenPath.Value;
            if (!string.Equals(_facts.RepositoryPath, chosen, StringComparison.OrdinalIgnoreCase))
            {
                _facts.RepositoryPath = chosen;
                _facts.RepositoryReady = false;
                _facts.Branch = string.Empty;
                _facts.IsWorkingTreeClean = false;
                _facts.IsMainBranch = false;
                _repositorySource = RepositorySource.None;
            }
            _folderIsSuggested = false;

            try
            {
                _ports.FileSystem.WriteRepositoryFolderSetting(chosen);
            }
            catch (Exception ex)
            {
                // The in-memory choice still works for this run; the failure is
                // recorded so a persistent settings problem is diagnosable.
                AppendLog("settings: could not persist folder: " + ex.Message);
            }

            ReassessIfStable();
            return BuildSnapshot();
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
            RepositoryFolderPath folderPath;
            if (!RepositoryFolderPath.TryCreate(destination, out folderPath))
            {
                if (!RepositoryFolderPath.TryCreate(_facts.RepositoryPath, out folderPath))
                {
                    return FailSetupStep(
                        "clone", "No repository folder is available. Choose a folder first.");
                }
            }
            string folder = folderPath.Value;
            if (!CanStartSetup())
            {
                return BuildSnapshot();
            }

            BeginClone();
            _progressMessage = "Preparing " + folder;
            _repositorySource = RepositorySource.None;
            _facts.RepositoryPath = folder;
            AppendLog("clone: start -> " + folder);

            try
            {
                bool exists = _ports.FileSystem.DirectoryExists(folder);
                bool occupied = exists && !_ports.FileSystem.IsDirectoryEmpty(folder);
                RepositoryInspection inspection = occupied
                    ? (_ports.Git.InspectRepository(folder) ?? RepositoryInspection.NotRepository())
                    : null;

                // Never touch an unrelated folder: refuse before any clone,
                // write, or settings change.
                if (inspection != null && !inspection.IsRepository)
                {
                    return FailSetupStep("repository-check",
                        "The chosen folder is not empty and is not a Git repository. " +
                        "Existing unrelated files were left untouched; nothing was changed. " +
                        "Choose an empty folder or an existing canonical clone.");
                }
                if (inspection != null && !inspection.HasCanonicalOrigin)
                {
                    return FailSetupStep("repository-check",
                        "The existing Git repository has origin '" + Display(inspection.Origin) +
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
                        manifest = _ports.FileSystem.ReadEngineManifest(folder);
                    }
                    catch (Exception ex)
                    {
                        return FailSetupStep("repository-check",
                            "Could not check the existing clone for the engine manifest: " + ex.Message);
                    }
                    if (string.IsNullOrWhiteSpace(manifest))
                    {
                        return FailSetupStep("repository-check",
                            "The existing canonical clone at '" + folder +
                            "' is incomplete or checked out to a branch without " +
                            "launcher/engine-manifest.json. Nothing was changed. " +
                            "Switch to main in GitHub Desktop, choose an empty folder, " +
                            "or choose a complete clone.");
                    }

                    ApplyInspectionFacts(inspection);
                    _repositorySource = RepositorySource.Reused;
                    _progressMessage = "Using the existing clone at " + folder;
                    AppendLog("clone: reused canonical clone at " + folder);
                    return CompleteTransient();
                }

                return PerformClone(folder, progress, cancellationToken);
            }
            catch (Exception ex)
            {
                return FailSetupStep("clone", ex.Message);
            }
        }

        private LauncherSnapshot PerformClone(
            string folder,
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                _progressMessage = "Clone canceled before it started.";
                AppendLog("clone: canceled before start");
                return CompleteTransient();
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
                OperationOutcome outcome = _ports.Git.Clone(
                    request, new ProgressForwarder(this, progress), cancellationToken);

                if (outcome == null)
                {
                    DiscardPartialClone(folder);
                    return FailSetupStep("clone", "Git returned no result.");
                }
                if (outcome.Canceled || cancellationToken.IsCancellationRequested)
                {
                    DiscardPartialClone(folder);
                    _progressMessage = "Clone canceled. You can retry when you are ready.";
                    AppendLog("clone: canceled");
                    return CompleteTransient();
                }
                if (!outcome.Succeeded)
                {
                    DiscardPartialClone(folder);
                    return FailSetupStep("clone", outcome.Message);
                }
                mayHavePartialClone = false;

                _facts.RepositoryReady = true;
                _facts.RepositoryPath = folder;
                // The canonical repository's default branch is main. A later ticket
                // refines this from the checkout when it collects branch facts.
                _facts.Branch = "main";
                _facts.IsMainBranch = true;
                _facts.IsWorkingTreeClean = true;
                _facts.IsOperationInProgress = false;
                _repositorySource = RepositorySource.Cloned;
                _progressMessage = "Clone complete.";
                AppendLog("clone: succeeded at " + folder);
                return CompleteTransient();
            }
            catch (Exception ex)
            {
                if (mayHavePartialClone)
                {
                    DiscardPartialClone(folder);
                }
                return FailSetupStep("clone", ex.Message);
            }
        }

        // Only reached for a destination that was empty before the clone began,
        // so removing it cannot discard co-developer work. The cleanup is best
        // effort: the original failure is reported even if deletion is blocked.
        private void DiscardPartialClone(string folder)
        {
            try
            {
                _ports.FileSystem.DeleteDirectory(folder);
                if (_ports.FileSystem.DirectoryExists(folder))
                {
                    AppendLog("clone: partial clone could not be removed from " + folder);
                    return;
                }
                AppendLog("clone: removed partial clone at " + folder);
            }
            catch (Exception ex)
            {
                AppendLog("clone: could not remove partial clone at " + folder + ": " + ex.Message);
            }
        }

        // A failed step always names itself and points at the rolling log.
        private LauncherSnapshot FailSetupStep(string step, string detail)
        {
            string path = LogPath;
            string message = detail + (string.IsNullOrWhiteSpace(path)
                ? string.Empty
                : " See the log at " + path + ".");
            AppendLog(step + ": " + detail);
            return ReportFailure(step, message);
        }

        private void AppendLog(string message)
        {
            try
            {
                _ports.FileSystem.AppendLog(DateTime.Now.ToString("s") + " " + message);
            }
            catch
            {
                // A broken log must never break setup.
            }
        }

        private string LogPath
        {
            get
            {
                try { return _ports.FileSystem.LogPath ?? string.Empty; }
                catch { return string.Empty; }
            }
        }

        private string SafeDefaultFolder()
        {
            string folder = null;
            try
            {
                folder = _ports.FileSystem.GetDefaultRepositoryFolder();
            }
            catch
            {
                folder = null;
            }
            RepositoryFolderPath path;
            return RepositoryFolderPath.TryCreate(folder, out path) ? path.Value : string.Empty;
        }

        // One mapping from a read-only Git inspection to facts, shared by the
        // reuse path in setup and by the status refresh on window activation.
        private void ApplyInspectionFacts(RepositoryInspection inspection)
        {
            _facts.RepositoryReady = true;
            _facts.Branch = inspection.Branch;
            _facts.IsMainBranch = string.Equals(
                inspection.Branch, "main", StringComparison.OrdinalIgnoreCase);
            _facts.IsWorkingTreeClean = inspection.IsWorkingTreeClean;
            _facts.IsOperationInProgress = inspection.IsOperationInProgress;
            _facts.AheadBy = inspection.AheadBy;
            _facts.BehindBy = inspection.BehindBy;
        }

        // Forwards an adapter's progress to the window and into the rolling log
        // while keeping the latest line on the snapshot for assertions.
        private sealed class ProgressForwarder : IProgress<string>
        {
            private readonly LauncherCore _owner;
            private readonly IProgress<string> _inner;
            private readonly string _step;

            public ProgressForwarder(LauncherCore owner, IProgress<string> inner)
                : this(owner, inner, "clone")
            {
            }

            public ProgressForwarder(LauncherCore owner, IProgress<string> inner, string step)
            {
                _owner = owner;
                _inner = inner;
                _step = step;
            }

            public void Report(string value)
            {
                string text = value ?? string.Empty;
                _owner._progressMessage = text;
                _owner.AppendLog(_step + "-progress: " + text);
                if (_inner != null)
                {
                    _inner.Report(text);
                }
            }
        }

        public LauncherSnapshot BeginEngineInstall()
        {
            if (!CanStartSetup())
            {
                return BuildSnapshot();
            }
            return Enter(LauncherState.InstallingEngine);
        }

        // -- Engine manifest and install ------------------------------------

        // Reads the manifest from the repository checkout and applies it only
        // after every field has been validated. A manifest from a newer schema
        // gets its own failure step and an explicit "newer launcher" message.
        public LauncherSnapshot ReadEngineManifest()
        {
            string text;
            try
            {
                text = _ports.FileSystem.ReadEngineManifest(_facts.RepositoryPath ?? string.Empty);
            }
            catch (Exception ex)
            {
                return FailSetupStep("manifest", "Could not read the engine manifest: " + ex.Message);
            }

            if (string.IsNullOrWhiteSpace(text))
            {
                return FailSetupStep("manifest",
                    "The engine manifest is missing from the repository checkout.");
            }

            EngineManifest parsed;
            try
            {
                parsed = EngineManifestReader.Parse(text);
            }
            catch (ManifestException ex)
            {
                _manifest = null;
                _facts.ManifestValid = false;
                return FailSetupStep(ex.IsNewerSchema ? "manifest-schema" : "manifest", ex.Message);
            }

            _manifest = parsed;
            _facts.ManifestValid = true;
            _facts.RequiredEngineVersion = parsed.EngineVersion.ToString();
            // Recompute against the installed version: re-reading after an
            // update must surface a newly pinned engine as an upgrade, even
            // though the previous manifest's version was installed and matched.
            _facts.EngineMatchesRequired = _facts.EngineInstalled
                && EngineVersionsMatch(
                    _facts.InstalledEngineVersion, _facts.RequiredEngineVersion);
            AppendLog("manifest: valid schema " + parsed.SchemaVersion +
                ", engine " + parsed.EngineVersion);
            ReassessIfStable();
            return BuildSnapshot();
        }

        // Downloads the pinned archive to a temporary file, checks its byte size
        // and SHA-256 before extracting anything, verifies the executable's
        // version, and only then moves it into a per-version cache. All partial
        // artifacts are discarded, so a retry never needs manual cleanup.
        public LauncherSnapshot InstallEngine(
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            if (!CanStartSetup())
            {
                return BuildSnapshot();
            }
            // Always re-read the checkout's manifest: after an update it may
            // pin a newer engine, and Setup must install that version rather
            // than the manifest object held from the previous setup.
            LauncherSnapshot reading = ReadEngineManifest();
            if (_manifest == null)
            {
                return reading;
            }

            BeginEngineInstall();
            EngineVersion version = _manifest.EngineVersion;
            string tempPath = null;
            string stagingPath = null;
            _progressMessage = "Preparing Godot " + version;
            AppendLog("engine-install: start -> " + version);

            try
            {
                string versionPath = _ports.FileSystem.EngineInstallPath(version);
                string editorPath = _ports.FileSystem.EngineExecutablePath(
                    versionPath, _manifest.EditorExecutable);

                // Cache versions rather than overwriting: a complete cached
                // version is reused after its executable proves its version.
                // A corrupt or partial cache at the expected version path is
                // discarded, so Retry can recover without manual cleanup.
                if (_ports.FileSystem.DirectoryExists(versionPath))
                {
                    if (cancellationToken.IsCancellationRequested)
                    {
                        return CancelEngineInstall();
                    }
                    string cached = _ports.FileSystem.FileExists(editorPath)
                        ? _ports.Processes.ReadEngineVersion(editorPath)
                        : string.Empty;
                    if (IsExpectedEngineVersion(cached, version))
                    {
                        AcceptInstalledEngine(version);
                        _progressMessage = "Using the verified cached engine " + version + ".";
                        AppendLog("engine-install: reused cached engine at " + versionPath);
                        return CompleteTransient();
                    }

                    AppendLog("engine-install: discarding invalid cached engine at " +
                        versionPath + " (reported '" + Display(cached) + "')");
                    _ports.FileSystem.DeleteDirectory(versionPath);
                    if (_ports.FileSystem.DirectoryExists(versionPath))
                    {
                        return FailSetupStep("engine-install",
                            "The cached engine at '" + versionPath +
                            "' did not verify and could not be removed. " +
                            "Close any running Godot process and retry.");
                    }
                }

                if (cancellationToken.IsCancellationRequested)
                {
                    return CancelEngineInstall();
                }

                tempPath = _ports.FileSystem.CreateTemporaryFile("godot-" + version + "-");
                _progressMessage = "Downloading Godot " + version + "...";
                AppendLog("engine-install: downloading " + _manifest.Url + " -> " + tempPath);
                OperationOutcome download = _ports.Http.Download(
                    _manifest.Url,
                    tempPath,
                    new ProgressForwarder(this, progress, "engine-download"),
                    cancellationToken);

                if (download == null)
                {
                    return FailSetupStep("engine-install", "The download returned no result.");
                }
                if (download.Canceled || cancellationToken.IsCancellationRequested)
                {
                    return CancelEngineInstall();
                }
                if (!download.Succeeded)
                {
                    return FailSetupStep("engine-install", download.Message);
                }
                if (cancellationToken.IsCancellationRequested)
                {
                    return CancelEngineInstall();
                }

                // Verification happens before extraction. Nothing from the
                // archive is unpacked until both checks pass.
                _progressMessage = "Verifying the downloaded archive...";
                long actualSize = _ports.FileSystem.FileLength(tempPath);
                if (actualSize != _manifest.ByteSize)
                {
                    return FailSetupStep("engine-install",
                        "The download byte size is " + actualSize + " bytes but the manifest declares " +
                        _manifest.ByteSize + ". The archive was discarded before extraction.");
                }
                string actualHash = _ports.FileSystem.ComputeSha256(tempPath);
                if (!string.Equals(actualHash, _manifest.Sha256, StringComparison.OrdinalIgnoreCase))
                {
                    return FailSetupStep("engine-install",
                        "The download's SHA-256 does not match the manifest checksum. " +
                        "The archive was discarded before extraction.");
                }
                if (cancellationToken.IsCancellationRequested)
                {
                    return CancelEngineInstall();
                }

                stagingPath = _ports.FileSystem.CreateStagingDirectory("godot-" + version + "-stage-");
                _progressMessage = "Extracting the verified Godot archive...";
                _ports.FileSystem.ExtractArchive(tempPath, stagingPath, _manifest.ExpectedEntries);

                string stagedEditor = _ports.FileSystem.EngineExecutablePath(
                    stagingPath, _manifest.EditorExecutable);
                string reported = _ports.Processes.ReadEngineVersion(stagedEditor);
                if (!IsExpectedEngineVersion(reported, version))
                {
                    return FailSetupStep("engine-install",
                        "The extracted engine reports version '" + Display(reported) +
                        "' instead of the required " + version +
                        ". The partial install was discarded.");
                }
                if (cancellationToken.IsCancellationRequested)
                {
                    return CancelEngineInstall();
                }

                // Atomic publish: the version directory appears only when the
                // staged tree is complete and verified. An existing cache entry
                // is never overwritten.
                _progressMessage = "Installing Godot " + version + "...";
                if (_ports.FileSystem.DirectoryExists(versionPath))
                {
                    // Another setup run may have finished while this one was
                    // downloading. Verify that cached executable before using it.
                    string existingEditor = _ports.FileSystem.EngineExecutablePath(
                        versionPath, _manifest.EditorExecutable);
                    string existingVersion = _ports.FileSystem.FileExists(existingEditor)
                        ? _ports.Processes.ReadEngineVersion(existingEditor)
                        : string.Empty;
                    if (!IsExpectedEngineVersion(existingVersion, version))
                    {
                        return FailSetupStep("engine-install",
                            "A cached folder for " + version +
                            " appeared during setup but did not verify. The staging install was discarded.");
                    }
                    AcceptInstalledEngine(version);
                    _progressMessage = "Using the verified cached engine " + version + ".";
                    AppendLog("engine-install: cache appeared during install; staging discarded");
                    return CompleteTransient();
                }
                _ports.FileSystem.CommitInstall(stagingPath, versionPath);
                AcceptInstalledEngine(version);
                _progressMessage = "Godot " + version + " installed.";
                AppendLog("engine-install: committed " + version + " at " + versionPath);
                return CompleteTransient();
            }
            catch (Exception ex)
            {
                return FailSetupStep("engine-install",
                    "Installation failed and the partial install was discarded: " + ex.Message);
            }
            finally
            {
                // A failed, canceled, or completed attempt leaves no temporary
                // archive or staging directory behind.
                CleanupPath(tempPath, true);
                CleanupPath(stagingPath, false);
            }
        }

        private static bool IsExpectedEngineVersion(string reported, EngineVersion expected)
        {
            EngineVersion reportedVersion;
            return EngineVersion.TryParseToolOutput(reported, out reportedVersion)
                && reportedVersion.Equals(expected);
        }

        // Facts keep their user-visible text (a mismatch can carry the raw
        // engine banner, which the window still shows). Compare the parsed
        // versions when both are clean; fall back to the exact text comparison
        // the launcher used before so display and status never disagree.
        private static bool EngineVersionsMatch(string required, string installed)
        {
            EngineVersion requiredVersion;
            EngineVersion installedVersion;
            if (EngineVersion.TryParse(required, out requiredVersion)
                && EngineVersion.TryParse(installed, out installedVersion))
            {
                return requiredVersion.Equals(installedVersion);
            }
            return string.Equals(required, installed, StringComparison.Ordinal);
        }

        private void AcceptInstalledEngine(EngineVersion version)
        {
            _facts.ManifestValid = true;
            _facts.RequiredEngineVersion = version.ToString();
            _facts.EngineInstalled = true;
            _facts.EngineMatchesRequired = true;
            _facts.InstalledEngineVersion = version.ToString();
        }

        private LauncherSnapshot CancelEngineInstall()
        {
            _progressMessage = "Engine install canceled. You can retry when you are ready.";
            AppendLog("engine-install: canceled");
            return CompleteTransient();
        }

        private void CleanupPath(string path, bool isFile)
        {
            if (string.IsNullOrWhiteSpace(path))
            {
                return;
            }
            try
            {
                if (isFile)
                {
                    _ports.FileSystem.DeleteFile(path);
                }
                else
                {
                    _ports.FileSystem.DeleteDirectory(path);
                }
            }
            catch
            {
                // Cleanup is best effort; a failure is already recorded as the
                // step that caused it and must not mask the original error.
            }
        }

        public LauncherSnapshot BeginUpdateCheck()
        {
            return Enter(LauncherState.CheckingForUpdates);
        }

        // -- Update ---------------------------------------------------------

        // Fetches and fast-forwards main from the canonical repository. The
        // guard is deliberately conservative: a clean main checkout, no Git
        // operation in progress, and no launcher-started game or editor. Facts
        // are re-inspected immediately before the mutating step so a branch
        // switch or edit made in GitHub Desktop cannot slip through. The port
        // exposes only FastForward; this method can never stash, reset, clean,
        // rebase, force-checkout, or create a merge commit.
        public LauncherSnapshot Update(
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            LauncherSnapshot snapshot = BuildSnapshot();
            if (_state != LauncherState.Ready
                || _facts.IsGameOrEditorRunning
                || !snapshot.Actions.IsEnabled(LauncherAction.Update))
            {
                return snapshot;
            }

            RepositoryFolderPath path;
            if (!RepositoryFolderPath.TryCreate(_facts.RepositoryPath, out path))
            {
                return FailSetupStep("update", "No repository folder is available. Choose a folder first.");
            }

            RepositoryInspection inspection;
            try
            {
                inspection = _ports.Git.InspectRepository(path.Value);
            }
            catch (Exception ex)
            {
                return FailSetupStep("update", "Could not inspect the repository: " + ex.Message);
            }
            if (inspection == null || !inspection.IsRepository)
            {
                return FailSetupStep("update",
                    "The chosen folder is no longer a Git repository. Nothing was changed.");
            }
            if (!inspection.HasCanonicalOrigin)
            {
                return FailSetupStep("update",
                    "The repository origin is not the canonical project. Nothing was changed.");
            }

            ApplyInspectionFacts(inspection);
            snapshot = BuildSnapshot();
            if (!snapshot.Actions.IsEnabled(LauncherAction.Update))
            {
                return snapshot;
            }

            Enter(LauncherState.CheckingForUpdates);
            _progressMessage = "Fetching main from origin...";
            AppendLog("update: start -> " + path.Value);

            UpdateOutcome outcome;
            try
            {
                outcome = _ports.Git.FastForward(
                    path.Value,
                    new ProgressForwarder(this, progress, "update"),
                    cancellationToken);
            }
            catch (Exception ex)
            {
                return FailSetupStep("update", "Could not update main: " + ex.Message);
            }
            if (outcome == null)
            {
                return FailSetupStep("update", "Git returned no update result.");
            }
            if (outcome.Canceled)
            {
                _progressMessage = "Update canceled. Nothing else was changed.";
                AppendLog("update: canceled");
                return CompleteTransient();
            }
            if (!outcome.Succeeded)
            {
                return FailSetupStep("update", outcome.Message);
            }

            // Re-read the checkout so the window shows the new HEAD, tracking
            // counts, and cleanliness immediately after a successful update.
            try
            {
                RepositoryInspection after = _ports.Git.InspectRepository(path.Value);
                if (after != null && after.IsRepository)
                {
                    ApplyInspectionFacts(after);
                }
            }
            catch (Exception ex)
            {
                AppendLog("update: could not refresh status: " + ex.Message);
            }

            // The repository may now declare a different pinned engine. Re-read
            // the manifest from the updated checkout before returning to a
            // stable state; a changed version makes AssessState report
            // EngineUpgradeRequired, which keeps Play disabled until Setup
            // installs and verifies the new engine.
            LauncherSnapshot manifestSnapshot = ReadEngineManifest();
            if (manifestSnapshot.State == LauncherState.Failed)
            {
                return manifestSnapshot;
            }

            _progressMessage = outcome.Message;
            bool engineUpgradeRequired = !EngineVersionsMatch(
                _facts.RequiredEngineVersion, _facts.InstalledEngineVersion);
            if (engineUpgradeRequired)
            {
                _progressMessage = "Updated main. Godot " + _facts.RequiredEngineVersion +
                    " must be installed before Play is available again.";
            }
            AppendLog("update: " + outcome.Message);
            if (engineUpgradeRequired)
            {
                AppendLog("update: engine upgrade required -> " + _facts.RequiredEngineVersion +
                    " (installed " + Display(_facts.InstalledEngineVersion) + ")");
            }
            return CompleteTransient();
        }

        // A duplicate launch while already launching/running is a no-op: it
        // refuses to start a second game/editor process.
        public LauncherSnapshot BeginLaunch()
        {
            if (_state != LauncherState.Launching && _state != LauncherState.Running)
            {
                _state = LauncherState.Launching;
            }
            return BuildSnapshot();
        }

        public LauncherSnapshot MarkRunning()
        {
            if (!_facts.IsGameOrEditorRunning)
            {
                _facts.IsGameOrEditorRunning = true;
            }
            _state = LauncherState.Running;
            return BuildSnapshot();
        }

        // -- Play and Open Editor -------------------------------------------

        // Runs the pinned engine against the current checkout from source. It
        // is offline: the manifest and engine already live on disk. Nothing is
        // exported, and an engine that cannot prove its version is never
        // launched. The process handle is retained so a second launch is a
        // no-op until the game/editor exits.
        public LauncherSnapshot Play()
        {
            return LaunchEngine(false);
        }

        // One click opens the current checkout in the manifest's pinned editor.
        // --editor keeps the engine in editor mode instead of running the main
        // scene, and the editor executable (not the game wrapper) is launched.
        public LauncherSnapshot OpenEditor()
        {
            return LaunchEngine(true);
        }

        private LauncherSnapshot LaunchEngine(bool editorMode)
        {
            string step = editorMode ? "open-editor" : "play";
            string actionLabel = editorMode ? "Open Editor" : "Play";
            if (_state != LauncherState.Ready || _facts.IsGameOrEditorRunning)
            {
                return BuildSnapshot();
            }
            if (_manifest == null)
            {
                return FailSetupStep(step,
                    actionLabel + " needs a validated engine manifest. Run Setup first.");
            }
            if (!_facts.ManifestValid || !_facts.EngineInstalled || !_facts.EngineMatchesRequired
                || !EngineVersionsMatch(
                    _facts.InstalledEngineVersion, _manifest.EngineVersion.ToString()))
            {
                return FailSetupStep(step,
                    actionLabel + " needs the verified engine " + _manifest.EngineVersion +
                    ". Run Setup first.");
            }

            string executableName = editorMode
                ? _manifest.EditorExecutable
                : _manifest.ConsoleExecutable;
            string executable;
            try
            {
                // The manifest's executables live in the per-version install
                // folder, not beside the installer's working directory. The
                // folder name comes from a parsed version, never raw text.
                EngineVersion installedVersion = EngineVersion.Parse(
                    _facts.InstalledEngineVersion);
                string versionPath = _ports.FileSystem.EngineInstallPath(
                    installedVersion);
                executable = _ports.FileSystem.EngineExecutablePath(
                    versionPath, executableName);
            }
            catch (Exception ex)
            {
                return FailSetupStep(step, "Could not locate the pinned engine: " + ex.Message);
            }
            if (string.IsNullOrWhiteSpace(executable)
                || !_ports.FileSystem.FileExists(executable))
            {
                return FailSetupStep(step,
                    "The pinned engine executable '" + Display(executable) +
                    "' is missing. Run Setup first.");
            }

            // Re-verify at launch time: a cache folder alone is not proof that
            // this is the engine the manifest pinned. This probe is offline.
            string reported = _ports.Processes.ReadEngineVersion(executable);
            if (!IsExpectedEngineVersion(reported, _manifest.EngineVersion))
            {
                return FailSetupStep(step,
                    "The engine at '" + executable + "' reports version '" + Display(reported) +
                    "' instead of the pinned " + _manifest.EngineVersion +
                    ". It was not launched. Run Setup to install the required engine.");
            }

            string logPath;
            try
            {
                logPath = _ports.FileSystem.CreateGameLogPath();
            }
            catch (Exception ex)
            {
                return FailSetupStep(step,
                    "Could not prepare the launch log: " + ex.Message);
            }
            if (string.IsNullOrWhiteSpace(logPath))
            {
                return FailSetupStep(step, "No per-launch log path was available. Nothing was launched.");
            }

            // Godot runs the checkout directly. --path keeps the working tree
            // authoritative (including a feature branch). Play adds the main
            // scene from project.godot; Open Editor passes --editor so the
            // engine never starts the game. Neither uses an exported build.
            string arguments = "--path " + Quote(_facts.RepositoryPath);
            if (editorMode)
            {
                arguments += " --editor";
            }
            else
            {
                string scene;
                try
                {
                    scene = _ports.FileSystem.ReadMainScene(_facts.RepositoryPath);
                }
                catch (Exception ex)
                {
                    return FailSetupStep(step,
                        "Could not read the checkout's main scene: " + ex.Message);
                }
                if (!IsUsableMainScene(scene))
                {
                    return FailSetupStep(step,
                        "The checkout has no configured main scene (run/main_scene) " +
                        "in project.godot. Nothing was launched.");
                }
                arguments += " " + (scene.IndexOf(' ') >= 0 ? Quote(scene) : scene);
            }
            string command = executable + " " + arguments;
            GameLaunchRequest request = new GameLaunchRequest(
                executable, arguments, _facts.RepositoryPath, logPath, command);

            BeginLaunch();
            _gameCommand = command;
            _gameLogPath = logPath;
            _gameExitCode = null;
            string processLabel = editorMode ? "Editor" : "Game";
            _progressMessage = processLabel + " starting. Output: " + logPath;
            AppendLog(step + ": command -> " + command);
            AppendLog(step + ": log -> " + logPath);

            GameProcessHandle handle;
            try
            {
                handle = _ports.Processes.LaunchGame(request);
            }
            catch (Exception ex)
            {
                return FailSetupStep(step, "Could not start the " +
                    processLabel.ToLowerInvariant() + ": " + ex.Message);
            }
            if (handle == null)
            {
                return FailSetupStep(step, "The process port did not return a " +
                    processLabel.ToLowerInvariant() + " process.");
            }

            _gameHandle = handle;
            _progressMessage = processLabel + " running. Output: " + logPath;
            AppendLog(step + ": started process " + handle.Id.ToString(CultureInfo.InvariantCulture) +
                "; log -> " + logPath);
            MarkRunning();
            return BuildSnapshot();
        }

        // The timer-facing name from the Play ticket. It now polls the one
        // launcher-owned process, whether that process is a game or an editor.
        public LauncherSnapshot RefreshGameProcess()
        {
            return PollTrackedProcess();
        }

        // While the tracked process runs the launcher stays in Running; on exit
        // the code and log path are recorded and the launcher returns to the
        // state its preserved facts support.
        private LauncherSnapshot PollTrackedProcess()
        {
            if (_gameHandle == null || _state != LauncherState.Running)
            {
                return BuildSnapshot();
            }

            GameProcessStatus status;
            try
            {
                status = _ports.Processes.GetGameProcessStatus(_gameHandle);
            }
            catch (Exception ex)
            {
                AppendLog("process: could not check the tracked process: " + ex.Message);
                return BuildSnapshot();
            }
            if (status == null || !status.HasExited)
            {
                return BuildSnapshot();
            }

            _gameHandle = null;
            _gameExitCode = status.ExitCode;
            string code = status.ExitCode.HasValue
                ? status.ExitCode.Value.ToString(CultureInfo.InvariantCulture)
                : "unknown";
            _progressMessage = "Game or editor exited with code " + code + ". Output log: " + _gameLogPath;
            AppendLog("process: exited with code " + code + "; log -> " + _gameLogPath);
            CompleteTransient();
            return BuildSnapshot();
        }

        private static bool IsUsableMainScene(string scene)
        {
            if (string.IsNullOrWhiteSpace(scene))
            {
                return false;
            }
            string value = scene.Trim();
            return value.Length > 6
                && value.StartsWith("res://", StringComparison.OrdinalIgnoreCase)
                && value.IndexOf("..") < 0
                && value.IndexOfAny(new[] { '\0', '\r', '\n' }) < 0;
        }

        private static string Quote(string value)
        {
            string text = (value ?? string.Empty).Trim();
            return "\"" + text.Replace("\"", "\\\"") + "\"";
        }

        // Ends a transient operation and re-assesses from the preserved facts.
        public LauncherSnapshot CompleteTransient()
        {
            if (_state == LauncherState.Running)
            {
                _facts.IsGameOrEditorRunning = false;
            }
            if (StatePolicy.IsTransient(_state))
            {
                _state = AssessState(_facts);
                if (_state != LauncherState.Failed)
                {
                    _failure = null;
                }
            }
            return BuildSnapshot();
        }

        public LauncherSnapshot ReportFailure(string step, string message)
        {
            LauncherFailure failure = new LauncherFailure(step, message);
            if (_state != LauncherState.Failed
                || _failure == null
                || !string.Equals(_failure.Step, failure.Step, StringComparison.Ordinal)
                || !string.Equals(_failure.Message, failure.Message, StringComparison.Ordinal))
            {
                _state = LauncherState.Failed;
                _failure = failure;
            }
            return BuildSnapshot();
        }

        // Resumable recovery: go back to the state the preserved facts support.
        public LauncherSnapshot Retry()
        {
            if (_state == LauncherState.Failed)
            {
                _state = AssessState(_facts);
                if (_state != LauncherState.Failed)
                {
                    _failure = null;
                }
            }
            return BuildSnapshot();
        }

        // -- Diagnostics ----------------------------------------------------

        // The headless diagnose mode and the in-window Copy/Open-log affordance
        // both render this same report. Every section body passes through the
        // redactor, so neither path can leak a credential from an adapter or
        // from the rolling log.
        public DiagnosticsReport BuildDiagnostics()
        {
            List<DiagnosticsSection> sections = new List<DiagnosticsSection>();

            AddSection(sections, "Launcher",
                "Version: " + _launcherVersion + Environment.NewLine +
                "State: " + _state);

            AddSection(sections, "Environment",
                "OS: " + Environment.OSVersion + Environment.NewLine +
                "Architecture: " + (Environment.Is64BitOperatingSystem ? "x64" : "x86") +
                " (process: " + (Environment.Is64BitProcess ? "x64" : "x86") + ")" + Environment.NewLine +
                ".NET: " + DotNetFrameworkDescription());

            GitDiscoveryResult git = _facts.GitDiscovery;
            AddSection(sections, "Git",
                "Discovery: " + git.Summary + Environment.NewLine +
                "Source: " + git.SourceName + Environment.NewLine +
                "Path: " + Display(git.ExecutablePath) + Environment.NewLine +
                "Version: " + Display(git.Version) + Environment.NewLine +
                _ports.Git.Describe());

            AddSection(sections, "Repository",
                "Path: " + Display(_facts.RepositoryPath) + Environment.NewLine +
                "Branch: " + Display(_facts.Branch) + Environment.NewLine +
                "Working tree: " + (_facts.IsWorkingTreeClean ? "clean" : "dirty"));

            AddSection(sections, "Manifest",
                "Status: " + (_facts.ManifestValid ? "valid" : "not validated in this build") + Environment.NewLine +
                "Required engine: " + Display(_facts.RequiredEngineVersion));

            AddSection(sections, "Engine",
                "Installed version: " + Display(_facts.InstalledEngineVersion) + Environment.NewLine +
                "Matches manifest: " + (_facts.EngineMatchesRequired ? "yes" : "no"));

            AddSection(sections, "Network", _ports.Http.Describe());
            AddSection(sections, "Storage", _ports.FileSystem.Describe());
            AddSection(sections, "Processes",
                _ports.Processes.Describe() + Environment.NewLine +
                "Shell: " + _ports.Shell.Describe());

            AddSection(sections, "Log",
                "Log path: " + Display(LogPath) + Environment.NewLine +
                "Recent lines:" + Environment.NewLine +
                ReadRecentLogLines());

            return new DiagnosticsReport(sections);
        }

        private const int RecentLogLineCount = 20;

        // A bounded read keeps a pasted report small; an unreadable rolling log
        // is a documented condition, not a reason to fail diagnostics.
        private string ReadRecentLogLines()
        {
            try
            {
                IReadOnlyList<string> lines = _ports.FileSystem.ReadRecentLogLines(RecentLogLineCount);
                if (lines == null || lines.Count == 0)
                {
                    return "(no log lines yet)";
                }
                return string.Join(Environment.NewLine, lines);
            }
            catch
            {
                return "(log unavailable)";
            }
        }

        private static void AddSection(
            List<DiagnosticsSection> sections, string title, string body)
        {
            sections.Add(new DiagnosticsSection(
                title, DiagnosticsRedactor.Redact(body ?? string.Empty)));
        }

        // On .NET Framework Environment.Version is the CLR 4.0.30319 build, not
        // the 4.8 runtime the launcher targets. Report the assembly's target
        // framework and keep the CLR build in parentheses for troubleshooting.
        private static string DotNetFrameworkDescription()
        {
            string target = null;
            try
            {
                object[] attributes = typeof(LauncherCore).Assembly.GetCustomAttributes(
                    typeof(TargetFrameworkAttribute), false);
                if (attributes.Length > 0)
                {
                    target = ((TargetFrameworkAttribute)attributes[0]).FrameworkName;
                }
            }
            catch
            {
                target = null;
            }

            string clr = Environment.Version.ToString();
            if (string.IsNullOrWhiteSpace(target))
            {
                return "CLR " + clr;
            }

            const string Marker = "Version=v";
            int index = target.IndexOf(Marker, StringComparison.Ordinal);
            string framework = index >= 0
                ? target.Substring(index + Marker.Length)
                : target;
            return framework + " (CLR " + clr + ")";
        }

        // -- Internals ------------------------------------------------------

        private static string Display(string value)
        {
            return string.IsNullOrWhiteSpace(value) ? "unknown" : value;
        }

        private static string ActionLabel(LauncherAction action)
        {
            switch (action)
            {
                case LauncherAction.ChooseFolder: return "Change folder";
                case LauncherAction.Setup: return "Setup";
                case LauncherAction.Play: return "Play";
                case LauncherAction.OpenEditor: return "Open Editor";
                case LauncherAction.Update: return "Update";
                case LauncherAction.OpenFolder: return "Open Folder";
                case LauncherAction.Diagnostics: return "Diagnostics";
                default: return action.ToString();
            }
        }

        private void ReassessIfStable()
        {
            if (!StatePolicy.IsTransient(_state))
            {
                _state = AssessState(_facts);
                if (_state != LauncherState.Failed)
                {
                    _failure = null;
                }
            }
        }

        private LauncherSnapshot Enter(LauncherState state)
        {
            if (_state != state)
            {
                _state = state;
            }
            return BuildSnapshot();
        }

        // No setup step may start until Git discovery has found a usable Git.
        // An in-progress operation is left alone so completion can reassess it.
        private bool CanStartSetup()
        {
            return _facts.PrerequisitesAvailable || StatePolicy.IsTransient(_state);
        }

        private static LauncherState AssessState(LauncherFacts facts)
        {
            if (!facts.PrerequisitesAvailable)
            {
                return LauncherState.PrerequisitesMissing;
            }
            if (!facts.RepositoryReady || !facts.ManifestValid || !facts.EngineInstalled)
            {
                return LauncherState.SetupNeeded;
            }
            if (!facts.EngineMatchesRequired)
            {
                return LauncherState.EngineUpgradeRequired;
            }
            return LauncherState.Ready;
        }

        private LauncherSnapshot BuildSnapshot()
        {
            StatePolicyEntry policy = StatePolicy.For(_state);
            List<LauncherAction> enabled = new List<LauncherAction>(policy.EnabledActions);
            Dictionary<LauncherAction, string> disabled = new Dictionary<LauncherAction, string>();

            // Every action that is not offered still owes the co-developer a
            // sentence explaining why. Update replaces this generic reason with
            // a specific one (branch, dirty tree, operation, running process).
            foreach (LauncherAction action in Enum.GetValues(typeof(LauncherAction)))
            {
                if (!enabled.Contains(action))
                {
                    disabled[action] = ActionLabel(action) + " is disabled. " + policy.Reason;
                }
            }

            // Open Folder is useful while setup is broken, but only once there
            // is a checkout to show. Policy enables it for setup/failed states;
            // this check keeps it disabled before the first clone.
            if (!_facts.RepositoryReady
                && enabled.Remove(LauncherAction.OpenFolder))
            {
                disabled[LauncherAction.OpenFolder] =
                    "Open Folder is disabled until the repository checkout is available. " +
                    policy.Reason;
            }

            // A process the launcher started owns the checkout: no second game
            // or editor may be launched from it until that process exits.
            if (_facts.IsGameOrEditorRunning)
            {
                ApplyRunningProcessGuard(enabled, disabled);
            }
            if (_state == LauncherState.Ready)
            {
                ApplyUpdateGuard(enabled, disabled);
            }

            CheckoutObservation checkout = new CheckoutObservation(
                _facts.RepositoryPath,
                _facts.Branch,
                _facts.IsWorkingTreeClean,
                _facts.AheadBy,
                _facts.BehindBy);
            EngineObservation engine = new EngineObservation(
                _facts.InstalledEngineVersion,
                _facts.RequiredEngineVersion);
            GameProcessObservation process = new GameProcessObservation(
                _facts.IsGameOrEditorRunning,
                _gameCommand,
                _gameLogPath,
                _gameExitCode);
            LauncherStatus status = new LauncherStatus(
                _facts.GitDiscovery, checkout, engine, process);

            ActionAvailability actions = new ActionAvailability(policy.Reason, enabled, disabled);
            PrerequisiteObservation prerequisite = new PrerequisiteObservation(
                policy.PrerequisiteDownloadLabel, policy.PrerequisiteDownloadUrl);
            RepositorySetupObservation setup = new RepositorySetupObservation(
                _repositorySource, _folderIsSuggested, _progressMessage, LogPath);

            return new LauncherSnapshot(
                _state, actions, status, _failure, _launcherVersion, prerequisite, setup);
        }

        // Play and Open Editor share one guard: while a launcher-started game
        // or editor is alive, neither may start another process from the same
        // checkout. This applies in every state, not just Running, so facts
        // arriving from an adapter cannot make a launch look available.
        private static void ApplyRunningProcessGuard(
            List<LauncherAction> enabled, Dictionary<LauncherAction, string> disabled)
        {
            RemoveForRunningProcess(LauncherAction.Play, "Play", enabled, disabled);
            RemoveForRunningProcess(LauncherAction.OpenEditor, "Open Editor", enabled, disabled);
            RemoveForRunningProcess(LauncherAction.Update, "Update", enabled, disabled);
        }

        private static void RemoveForRunningProcess(
            LauncherAction action,
            string label,
            List<LauncherAction> enabled,
            Dictionary<LauncherAction, string> disabled)
        {
            if (!enabled.Contains(action))
            {
                return;
            }
            enabled.Remove(action);
            string suffix = action == LauncherAction.Update
                ? " Wait for it to exit before updating; branches and commits stay in GitHub Desktop."
                : string.Empty;
            disabled[action] = label +
                " is disabled while the game or editor the launcher started is still running." +
                suffix;
        }

        // Update is intentionally conservative: clean main, no in-progress Git
        // operation, and no game/editor started by the launcher.
        private void ApplyUpdateGuard(List<LauncherAction> enabled, Dictionary<LauncherAction, string> disabled)
        {
            string reason = null;
            if (!_facts.IsMainBranch)
            {
                reason = "Update is only available on the main branch. Switch branches in GitHub Desktop.";
            }
            else if (!_facts.IsWorkingTreeClean)
            {
                reason = "Update is disabled while the working tree is not clean. Commit changes in GitHub Desktop.";
            }
            else if (_facts.IsOperationInProgress)
            {
                reason = "Update is disabled while a Git operation is in progress. " +
                    "Finish or abort it in GitHub Desktop first.";
            }
            else if (_facts.IsGameOrEditorRunning)
            {
                reason = "Update is disabled while the game or editor is running.";
            }

            if (reason != null)
            {
                enabled.Remove(LauncherAction.Update);
                disabled[LauncherAction.Update] = reason;
            }
        }
    }
}
