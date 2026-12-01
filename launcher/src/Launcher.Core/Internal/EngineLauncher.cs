using System;
using System.Globalization;
using Launcher.Core.Ports;

namespace Launcher.Core.Internal
{
    // Play, Open Editor, and the launcher-owned process. Runs the pinned engine
    // against the current checkout from source, offline, and keeps one handle so
    // a duplicate press cannot start a second game or editor.
    internal sealed class EngineLauncher
    {
        private readonly LauncherSession _session;

        public EngineLauncher(LauncherSession session)
        {
            _session = session;
        }

        public LauncherSnapshot BeginLaunch()
        {
            if (_session.State != LauncherState.Launching
                && _session.State != LauncherState.Running)
            {
                _session.State = LauncherState.Launching;
            }
            return _session.BuildSnapshot();
        }

        public LauncherSnapshot MarkRunning()
        {
            if (!_session.Facts.IsGameOrEditorRunning)
            {
                _session.Facts.IsGameOrEditorRunning = true;
            }
            _session.State = LauncherState.Running;
            return _session.BuildSnapshot();
        }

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
            if (_session.State != LauncherState.Ready || _session.Facts.IsGameOrEditorRunning)
            {
                return _session.BuildSnapshot();
            }
            if (_session.Manifest == null)
            {
                return _session.FailStep(step,
                    actionLabel + " needs a validated engine manifest. Run Setup first.");
            }
            if (!_session.Facts.ManifestValid
                || !_session.Facts.EngineInstalled
                || !_session.Facts.EngineMatchesRequired
                || !EngineAssessment.VersionsMatch(
                    _session.Facts.InstalledEngineVersion,
                    _session.Manifest.EngineVersion.ToString()))
            {
                return _session.FailStep(step,
                    actionLabel + " needs the verified engine " +
                    _session.Manifest.EngineVersion + ". Run Setup first.");
            }

            string executableName = editorMode
                ? _session.Manifest.EditorExecutable
                : _session.Manifest.ConsoleExecutable;
            string executable;
            try
            {
                // The manifest's executables live in the per-version install
                // folder, not beside the installer's working directory. The
                // folder name comes from a parsed version, never raw text.
                EngineVersion installedVersion = EngineVersion.Parse(
                    _session.Facts.InstalledEngineVersion);
                string versionPath = _session.Ports.EngineCache.EngineInstallPath(
                    installedVersion);
                executable = _session.Ports.EngineCache.EngineExecutablePath(
                    versionPath, executableName);
            }
            catch (Exception ex)
            {
                return _session.FailStep(
                    step, "Could not locate the pinned engine: " + ex.Message);
            }
            if (string.IsNullOrWhiteSpace(executable)
                || !_session.Ports.FileSystem.FileExists(executable))
            {
                return _session.FailStep(step,
                    "The pinned engine executable '" + LauncherSession.Display(executable) +
                    "' is missing. Run Setup first.");
            }

            // Re-verify at launch time: a cache folder alone is not proof that
            // this is the engine the manifest pinned. This probe is offline.
            string reported = _session.Ports.Processes.ReadEngineVersion(executable);
            if (!EngineAssessment.IsExpectedVersion(reported, _session.Manifest.EngineVersion))
            {
                return _session.FailStep(step,
                    "The engine at '" + executable + "' reports version '" +
                    LauncherSession.Display(reported) +
                    "' instead of the pinned " + _session.Manifest.EngineVersion +
                    ". It was not launched. Run Setup to install the required engine.");
            }

            string logPath;
            try
            {
                logPath = _session.Ports.GameLogs.CreateGameLogPath();
            }
            catch (Exception ex)
            {
                return _session.FailStep(step,
                    "Could not prepare the launch log: " + ex.Message);
            }
            if (string.IsNullOrWhiteSpace(logPath))
            {
                return _session.FailStep(
                    step, "No per-launch log path was available. Nothing was launched.");
            }

            // Godot runs the checkout directly. --path keeps the working tree
            // authoritative (including a feature branch). Play adds the main
            // scene from project.godot; Open Editor passes --editor so the
            // engine never starts the game. Neither uses an exported build.
            string arguments = "--path " + Quote(_session.Facts.RepositoryPath);
            if (editorMode)
            {
                arguments += " --editor";
            }
            else
            {
                string scene;
                try
                {
                    scene = _session.Ports.RepositoryFiles.ReadMainScene(
                        _session.Facts.RepositoryPath);
                }
                catch (Exception ex)
                {
                    return _session.FailStep(step,
                        "Could not read the checkout's main scene: " + ex.Message);
                }
                if (!IsUsableMainScene(scene))
                {
                    return _session.FailStep(step,
                        "The checkout has no configured main scene (run/main_scene) " +
                        "in project.godot. Nothing was launched.");
                }
                arguments += " " + (scene.IndexOf(' ') >= 0 ? Quote(scene) : scene);
            }
            string command = executable + " " + arguments;
            GameLaunchRequest request = new GameLaunchRequest(
                executable, arguments, _session.Facts.RepositoryPath, logPath, command);

            BeginLaunch();
            _session.GameCommand = command;
            _session.GameLogPath = logPath;
            _session.GameExitCode = null;
            string processLabel = editorMode ? "Editor" : "Game";
            _session.ProgressMessage = processLabel + " starting. Output: " + logPath;
            _session.AppendLog(step + ": command -> " + command);
            _session.AppendLog(step + ": log -> " + logPath);

            GameProcessHandle handle;
            try
            {
                handle = _session.Ports.Processes.LaunchGame(request);
            }
            catch (Exception ex)
            {
                return _session.FailStep(step, "Could not start the " +
                    processLabel.ToLowerInvariant() + ": " + ex.Message);
            }
            if (handle == null)
            {
                return _session.FailStep(step, "The process port did not return a " +
                    processLabel.ToLowerInvariant() + " process.");
            }

            _session.GameHandle = handle;
            _session.ProgressMessage = processLabel + " running. Output: " + logPath;
            _session.AppendLog(step + ": started process " +
                handle.Id.ToString(CultureInfo.InvariantCulture) + "; log -> " + logPath);
            MarkRunning();
            return _session.BuildSnapshot();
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
        public LauncherSnapshot PollTrackedProcess()
        {
            if (_session.GameHandle == null || _session.State != LauncherState.Running)
            {
                return _session.BuildSnapshot();
            }

            GameProcessStatus status;
            try
            {
                status = _session.Ports.Processes.GetGameProcessStatus(_session.GameHandle);
            }
            catch (Exception ex)
            {
                _session.AppendLog(
                    "process: could not check the tracked process: " + ex.Message);
                return _session.BuildSnapshot();
            }
            if (status == null || !status.HasExited)
            {
                return _session.BuildSnapshot();
            }

            _session.GameHandle = null;
            _session.GameExitCode = status.ExitCode;
            string code = status.ExitCode.HasValue
                ? status.ExitCode.Value.ToString(CultureInfo.InvariantCulture)
                : "unknown";
            _session.ProgressMessage = "Game or editor exited with code " + code +
                ". Output log: " + _session.GameLogPath;
            _session.AppendLog(
                "process: exited with code " + code + "; log -> " + _session.GameLogPath);
            _session.CompleteTransient();
            return _session.BuildSnapshot();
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
    }
}
