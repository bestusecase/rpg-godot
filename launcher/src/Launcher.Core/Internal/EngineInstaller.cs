using System;
using System.Threading;
using Launcher.Core.Ports;

namespace Launcher.Core.Internal
{
    // Engine manifest validation and the verified per-version install cache.
    // The manifest is always re-read from the checkout, because an update may
    // have pinned a newer engine since the previous setup.
    internal sealed class EngineInstaller
    {
        private readonly LauncherSession _session;

        public EngineInstaller(LauncherSession session)
        {
            _session = session;
        }

        public LauncherSnapshot BeginEngineInstall()
        {
            if (!_session.CanStartSetup())
            {
                return _session.BuildSnapshot();
            }
            return _session.Enter(LauncherState.InstallingEngine);
        }

        // Reads the manifest from the repository checkout and applies it only
        // after every field has been validated. A manifest from a newer schema
        // gets its own failure step and an explicit "newer launcher" message.
        public LauncherSnapshot ReadEngineManifest()
        {
            string text;
            try
            {
                text = _session.Ports.RepositoryFiles.ReadEngineManifest(
                    _session.Facts.RepositoryPath ?? string.Empty);
            }
            catch (Exception ex)
            {
                return _session.FailStep(
                    "manifest", "Could not read the engine manifest: " + ex.Message);
            }

            if (string.IsNullOrWhiteSpace(text))
            {
                return _session.FailStep("manifest",
                    "The engine manifest is missing from the repository checkout.");
            }

            EngineManifest parsed;
            try
            {
                parsed = EngineManifestReader.Parse(text);
            }
            catch (ManifestException ex)
            {
                _session.Manifest = null;
                _session.Facts.ManifestValid = false;
                return _session.FailStep(
                    ex.IsNewerSchema ? "manifest-schema" : "manifest", ex.Message);
            }

            _session.Manifest = parsed;
            _session.Facts.ManifestValid = true;
            _session.Facts.RequiredEngineVersion = parsed.EngineVersion.ToString();
            // Recompute against the installed version: re-reading after an
            // update must surface a newly pinned engine as an upgrade, even
            // though the previous manifest's version was installed and matched.
            _session.Facts.EngineMatchesRequired =
                EngineAssessment.Evaluate(_session.Facts) == EngineReadiness.Ready;
            _session.AppendLog("manifest: valid schema " + parsed.SchemaVersion +
                ", engine " + parsed.EngineVersion);
            _session.ReassessIfStable();
            return _session.BuildSnapshot();
        }

        // Downloads the pinned archive to a temporary file, checks its byte size
        // and SHA-256 before extracting anything, verifies the executable's
        // version, and only then moves it into a per-version cache. All partial
        // artifacts are discarded, so a retry never needs manual cleanup.
        public LauncherSnapshot InstallEngine(
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            if (!_session.CanStartSetup())
            {
                return _session.BuildSnapshot();
            }
            // Always re-read the checkout's manifest: after an update it may
            // pin a newer engine, and Setup must install that version rather
            // than the manifest object held from the previous setup.
            LauncherSnapshot reading = ReadEngineManifest();
            if (_session.Manifest == null)
            {
                return reading;
            }

            BeginEngineInstall();
            EngineVersion version = _session.Manifest.EngineVersion;
            string tempPath = null;
            string stagingPath = null;
            _session.ProgressMessage = "Preparing Godot " + version;
            _session.AppendLog("engine-install: start -> " + version);

            try
            {
                string versionPath = _session.Ports.EngineCache.EngineInstallPath(version);
                string editorPath = _session.Ports.EngineCache.EngineExecutablePath(
                    versionPath, _session.Manifest.EditorExecutable);

                // Cache versions rather than overwriting: a complete cached
                // version is reused after its executable proves its version.
                // A corrupt or partial cache at the expected version path is
                // discarded, so Retry can recover without manual cleanup.
                if (_session.Ports.FileSystem.DirectoryExists(versionPath))
                {
                    if (cancellationToken.IsCancellationRequested)
                    {
                        return CancelEngineInstall();
                    }
                    string cached = _session.Ports.FileSystem.FileExists(editorPath)
                        ? _session.Ports.Processes.ReadEngineVersion(editorPath)
                        : string.Empty;
                    if (EngineAssessment.IsExpectedVersion(cached, version))
                    {
                        AcceptInstalledEngine(version);
                        _session.ProgressMessage =
                            "Using the verified cached engine " + version + ".";
                        _session.AppendLog("engine-install: reused cached engine at " + versionPath);
                        return _session.CompleteTransient();
                    }

                    _session.AppendLog("engine-install: discarding invalid cached engine at " +
                        versionPath + " (reported '" + LauncherSession.Display(cached) + "')");
                    _session.Ports.FileSystem.DeleteDirectory(versionPath);
                    if (_session.Ports.FileSystem.DirectoryExists(versionPath))
                    {
                        return _session.FailStep("engine-install",
                            "The cached engine at '" + versionPath +
                            "' did not verify and could not be removed. " +
                            "Close any running Godot process and retry.");
                    }
                }

                if (cancellationToken.IsCancellationRequested)
                {
                    return CancelEngineInstall();
                }

                tempPath = _session.Ports.EngineCache.CreateTemporaryFile("godot-" + version + "-");
                _session.ProgressMessage = "Downloading Godot " + version + "...";
                _session.AppendLog("engine-install: downloading " +
                    _session.Manifest.Url + " -> " + tempPath);
                OperationOutcome download = _session.Ports.Http.Download(
                    _session.Manifest.Url,
                    tempPath,
                    new ProgressForwarder(_session, progress, "engine-download"),
                    cancellationToken);

                if (download == null)
                {
                    return _session.FailStep(
                        "engine-install", "The download returned no result.");
                }
                if (download.Canceled || cancellationToken.IsCancellationRequested)
                {
                    return CancelEngineInstall();
                }
                if (!download.Succeeded)
                {
                    return _session.FailStep("engine-install", download.Message);
                }
                if (cancellationToken.IsCancellationRequested)
                {
                    return CancelEngineInstall();
                }

                // Verification happens before extraction. Nothing from the
                // archive is unpacked until both checks pass.
                _session.ProgressMessage = "Verifying the downloaded archive...";
                long actualSize = _session.Ports.EngineCache.FileLength(tempPath);
                if (actualSize != _session.Manifest.ByteSize)
                {
                    return _session.FailStep("engine-install",
                        "The download byte size is " + actualSize + " bytes but the manifest declares " +
                        _session.Manifest.ByteSize + ". The archive was discarded before extraction.");
                }
                string actualHash = _session.Ports.EngineCache.ComputeSha256(tempPath);
                if (!string.Equals(
                    actualHash, _session.Manifest.Sha256, StringComparison.OrdinalIgnoreCase))
                {
                    return _session.FailStep("engine-install",
                        "The download's SHA-256 does not match the manifest checksum. " +
                        "The archive was discarded before extraction.");
                }
                if (cancellationToken.IsCancellationRequested)
                {
                    return CancelEngineInstall();
                }

                stagingPath = _session.Ports.EngineCache.CreateStagingDirectory(
                    "godot-" + version + "-stage-");
                _session.ProgressMessage = "Extracting the verified Godot archive...";
                _session.Ports.EngineCache.ExtractArchive(
                    tempPath, stagingPath, _session.Manifest.ExpectedEntries);

                string stagedEditor = _session.Ports.EngineCache.EngineExecutablePath(
                    stagingPath, _session.Manifest.EditorExecutable);
                string reported = _session.Ports.Processes.ReadEngineVersion(stagedEditor);
                if (!EngineAssessment.IsExpectedVersion(reported, version))
                {
                    return _session.FailStep("engine-install",
                        "The extracted engine reports version '" + LauncherSession.Display(reported) +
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
                _session.ProgressMessage = "Installing Godot " + version + "...";
                if (_session.Ports.FileSystem.DirectoryExists(versionPath))
                {
                    // Another setup run may have finished while this one was
                    // downloading. Verify that cached executable before using it.
                    string existingEditor = _session.Ports.EngineCache.EngineExecutablePath(
                        versionPath, _session.Manifest.EditorExecutable);
                    string existingVersion = _session.Ports.FileSystem.FileExists(existingEditor)
                        ? _session.Ports.Processes.ReadEngineVersion(existingEditor)
                        : string.Empty;
                    if (!EngineAssessment.IsExpectedVersion(existingVersion, version))
                    {
                        return _session.FailStep("engine-install",
                            "A cached folder for " + version +
                            " appeared during setup but did not verify. The staging install was discarded.");
                    }
                    AcceptInstalledEngine(version);
                    _session.ProgressMessage = "Using the verified cached engine " + version + ".";
                    _session.AppendLog(
                        "engine-install: cache appeared during install; staging discarded");
                    return _session.CompleteTransient();
                }
                _session.Ports.EngineCache.CommitInstall(stagingPath, versionPath);
                AcceptInstalledEngine(version);
                _session.ProgressMessage = "Godot " + version + " installed.";
                _session.AppendLog("engine-install: committed " + version + " at " + versionPath);
                return _session.CompleteTransient();
            }
            catch (Exception ex)
            {
                return _session.FailStep("engine-install",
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

        // Re-derives the installed-engine facts from the per-version cache.
        // Cold start has no prior facts, so an existing verified engine must be
        // discovered here. A corrupt cache stays untouched on this read-only
        // path; a later Setup discards and replaces it.
        public void RefreshInstalledEngineFacts()
        {
            LauncherFacts facts = _session.Facts;
            if (_session.Manifest == null || !facts.ManifestValid)
            {
                return;
            }

            EngineVersion version = _session.Manifest.EngineVersion;
            string versionPath;
            string editorPath;
            try
            {
                versionPath = _session.Ports.EngineCache.EngineInstallPath(version);
                editorPath = _session.Ports.EngineCache.EngineExecutablePath(
                    versionPath, _session.Manifest.EditorExecutable);
            }
            catch (Exception ex)
            {
                _session.AppendLog("engine-cache: could not locate the cache: " + ex.Message);
                return;
            }

            if (!_session.Ports.FileSystem.DirectoryExists(versionPath)
                || !_session.Ports.FileSystem.FileExists(editorPath))
            {
                if (EngineAssessment.VersionsMatch(
                    facts.InstalledEngineVersion, version.ToString()))
                {
                    facts.EngineInstalled = false;
                    facts.InstalledEngineVersion = string.Empty;
                }
                facts.EngineMatchesRequired = false;
                return;
            }

            string reported;
            try
            {
                reported = _session.Ports.Processes.ReadEngineVersion(editorPath);
            }
            catch (Exception ex)
            {
                _session.AppendLog(
                    "engine-cache: could not verify " + editorPath + ": " + ex.Message);
                facts.EngineInstalled = false;
                facts.EngineMatchesRequired = false;
                return;
            }

            if (EngineAssessment.IsExpectedVersion(reported, version))
            {
                AcceptInstalledEngine(version);
                _session.AppendLog("engine-cache: verified cached engine " + version);
                return;
            }

            _session.AppendLog("engine-cache: cached " + version + " reports '" +
                LauncherSession.Display(reported) + "'");
            if (string.IsNullOrWhiteSpace(reported))
            {
                facts.EngineInstalled = false;
                facts.InstalledEngineVersion = string.Empty;
            }
            else
            {
                facts.EngineInstalled = true;
                facts.InstalledEngineVersion = reported;
            }
            facts.EngineMatchesRequired = false;
        }

        private void AcceptInstalledEngine(EngineVersion version)
        {
            LauncherFacts facts = _session.Facts;
            facts.ManifestValid = true;
            facts.RequiredEngineVersion = version.ToString();
            facts.EngineInstalled = true;
            facts.EngineMatchesRequired = true;
            facts.InstalledEngineVersion = version.ToString();
        }

        private LauncherSnapshot CancelEngineInstall()
        {
            _session.ProgressMessage = "Engine install canceled. You can retry when you are ready.";
            _session.AppendLog("engine-install: canceled");
            return _session.CompleteTransient();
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
                    _session.Ports.FileSystem.DeleteFile(path);
                }
                else
                {
                    _session.Ports.FileSystem.DeleteDirectory(path);
                }
            }
            catch
            {
                // Cleanup is best effort; a failure is already recorded as the
                // step that caused it and must not mask the original error.
            }
        }
    }
}
