using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using Launcher.Core.Ports;

namespace Launcher.App
{
    // Probes a verified executable with --version. Godot prints a line such as
    // "4.7.2.stable.official.[...]"; the core normalizes and compares it with
    // the manifest. Play starts the pinned executable with its output redirected
    // to a per-launch log and keeps the process behind an opaque handle so the
    // core can observe its exit code.
    internal sealed class ProcessPort : IProcessPort
    {
        private const int TimeoutMilliseconds = 30000;

        private readonly object _sync = new object();
        private readonly Dictionary<int, TrackedGame> _games = new Dictionary<int, TrackedGame>();

        public string Describe()
        {
            return "Engine version probe: <executable> --version (" +
                   (TimeoutMilliseconds / 1000) + "s timeout). " +
                   "Game output: per-launch log; process tracking by id.";
        }

        // Opens the chosen checkout in Windows Explorer without a shell menu
        // and without inheriting the launcher's console. The core gates the
        // call; the path is quoted so spaces in the folder are safe.
        public void OpenFolder(string path)
        {
            if (string.IsNullOrWhiteSpace(path))
            {
                return;
            }
            string folder = path.Trim();
            // Windows folder names cannot contain a quote; refusing one keeps a
            // corrupt setting from turning into extra explorer arguments.
            if (folder.IndexOf('"') >= 0)
            {
                throw new ArgumentException("The repository path contains an invalid character.");
            }
            ProcessStartInfo start = new ProcessStartInfo("explorer.exe", "\"" + folder + "\"");
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            Process.Start(start);
        }

        public string ReadEngineVersion(string executablePath)
        {
            try
            {
                if (string.IsNullOrWhiteSpace(executablePath) || !File.Exists(executablePath))
                {
                    return string.Empty;
                }

                ProcessStartInfo start = new ProcessStartInfo(executablePath, "--version");
                start.UseShellExecute = false;
                start.RedirectStandardOutput = true;
                start.RedirectStandardError = true;
                start.CreateNoWindow = true;

                using (Process process = new Process())
                {
                    process.StartInfo = start;
                    if (!process.Start())
                    {
                        return string.Empty;
                    }
                    string output = process.StandardOutput.ReadToEnd();
                    if (!process.WaitForExit(TimeoutMilliseconds))
                    {
                        try { process.Kill(); }
                        catch { }
                        return string.Empty;
                    }
                    return output.Trim();
                }
            }
            catch
            {
                return string.Empty;
            }
        }

        public GameProcessHandle LaunchGame(GameLaunchRequest request)
        {
            if (request == null
                || string.IsNullOrWhiteSpace(request.ExecutablePath)
                || string.IsNullOrWhiteSpace(request.LogPath))
            {
                return null;
            }

            ProcessStartInfo start = new ProcessStartInfo(request.ExecutablePath, request.Arguments);
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            if (!string.IsNullOrWhiteSpace(request.WorkingDirectory))
            {
                start.WorkingDirectory = request.WorkingDirectory;
            }
            // The console wrapper writes to these streams; both are copied into
            // the per-launch log instead of a shared or console-only stream.
            start.RedirectStandardOutput = true;
            start.RedirectStandardError = true;

            Process process = new Process();
            process.StartInfo = start;
            GameLogWriter writer = new GameLogWriter(request.LogPath, request.Command);
            try
            {
                process.OutputDataReceived += delegate(object sender, DataReceivedEventArgs e)
                {
                    if (e.Data != null)
                    {
                        writer.WriteLine("stdout", e.Data);
                    }
                };
                process.ErrorDataReceived += delegate(object sender, DataReceivedEventArgs e)
                {
                    if (e.Data != null)
                    {
                        writer.WriteLine("stderr", e.Data);
                    }
                };

                if (!process.Start())
                {
                    writer.Dispose();
                    process.Dispose();
                    return null;
                }
                process.BeginOutputReadLine();
                process.BeginErrorReadLine();

                int id = process.Id;
                lock (_sync)
                {
                    _games[id] = new TrackedGame(process, writer);
                }
                writer.WriteLine("launcher", "process " + id.ToString(CultureInfo.InvariantCulture) + " started");
                return new GameProcessHandle(id);
            }
            catch
            {
                try
                {
                    if (process.HasExited == false)
                    {
                        process.Kill();
                    }
                }
                catch { }
                writer.Dispose();
                process.Dispose();
                return null;
            }
        }

        public GameProcessStatus GetGameProcessStatus(GameProcessHandle handle)
        {
            if (handle == null)
            {
                return GameProcessStatus.Exited(null);
            }

            TrackedGame tracked;
            lock (_sync)
            {
                if (!_games.TryGetValue(handle.Id, out tracked))
                {
                    // A handle from a previous launcher run cannot stay Running.
                    return GameProcessStatus.Exited(null);
                }
            }

            if (!tracked.Process.HasExited)
            {
                return GameProcessStatus.Running();
            }

            int? exitCode = null;
            try
            {
                // The parameterless overload also drains the asynchronous
                // output handlers, so the launch log contains the last lines.
                tracked.Process.WaitForExit();
                exitCode = tracked.Process.ExitCode;
            }
            catch
            {
                exitCode = null;
            }

            lock (_sync)
            {
                _games.Remove(handle.Id);
            }
            string code = exitCode.HasValue
                ? exitCode.Value.ToString(CultureInfo.InvariantCulture)
                : "unknown";
            tracked.Writer.WriteLine("launcher", "exited with code " + code);
            tracked.Writer.Dispose();
            tracked.Process.Dispose();
            return GameProcessStatus.Exited(exitCode);
        }

        private sealed class TrackedGame
        {
            public TrackedGame(Process process, GameLogWriter writer)
            {
                Process = process;
                Writer = writer;
            }

            public Process Process { get; private set; }
            public GameLogWriter Writer { get; private set; }
        }

        // One file per launch, opened with sharing so the co-developer can read
        // it while the game is still writing. Every line is flushed promptly.
        private sealed class GameLogWriter : IDisposable
        {
            private readonly object _sync = new object();
            private StreamWriter _writer;

            public GameLogWriter(string path, string command)
            {
                string directory = Path.GetDirectoryName(path);
                if (!string.IsNullOrWhiteSpace(directory))
                {
                    Directory.CreateDirectory(directory);
                }
                _writer = new StreamWriter(
                    new FileStream(
                        path, FileMode.CreateNew, FileAccess.Write, FileShare.Read),
                    new UTF8Encoding(false));
                _writer.AutoFlush = true;
                WriteLine("launcher", "command: " + command);
                WriteLine("launcher", "started: " + DateTime.Now.ToString("s"));
            }

            public void WriteLine(string source, string text)
            {
                lock (_sync)
                {
                    if (_writer == null)
                    {
                        return;
                    }
                    try
                    {
                        _writer.WriteLine(
                            DateTime.Now.ToString("s") + " [" + source + "] " + (text ?? string.Empty));
                    }
                    catch
                    {
                        // A broken game log must never break the game or setup.
                    }
                }
            }

            public void Dispose()
            {
                lock (_sync)
                {
                    if (_writer == null)
                    {
                        return;
                    }
                    try
                    {
                        _writer.Flush();
                        _writer.Dispose();
                    }
                    catch { }
                    _writer = null;
                }
            }
        }
    }
}
