using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Launcher.Core;
using Launcher.Core.Ports;

namespace Launcher.App
{
    // Windows Git discovery, read-only repository inspection, and anonymous
    // HTTPS clone. The search order is fixed by the launcher spec: PATH,
    // standard Git for Windows locations, then the versioned application
    // directory used by GitHub Desktop. Nothing is bundled or installed here;
    // a candidate only counts when its `git --version` succeeds.
    internal sealed class GitPort : IGitPort
    {
        private const string GitExe = "git.exe";
        private string _gitExecutablePath;

        public GitDiscoveryResult Discover()
        {
            bool desktopInstalled = IsGitHubDesktopInstalled();

            foreach (string candidate in PathCandidates())
            {
                GitDiscoveryResult found;
                if (TryCandidate(candidate, GitDiscoverySource.Path, desktopInstalled, out found))
                {
                    return found;
                }
            }

            foreach (string candidate in GitForWindowsCandidates())
            {
                GitDiscoveryResult found;
                if (TryCandidate(candidate, GitDiscoverySource.GitForWindows, desktopInstalled, out found))
                {
                    return found;
                }
            }

            foreach (string candidate in GitHubDesktopCandidates())
            {
                GitDiscoveryResult found;
                if (TryCandidate(candidate, GitDiscoverySource.GitHubDesktop, desktopInstalled, out found))
                {
                    return found;
                }
            }

            return GitDiscoveryResult.NotFound(desktopInstalled);
        }

        public string Describe()
        {
            GitDiscoveryResult result = Discover();
            return "Search order: PATH, standard Git for Windows locations, GitHub Desktop" +
                Environment.NewLine + "Result: " + result.Summary;
        }

        public RepositoryInspection InspectRepository(string path)
        {
            if (string.IsNullOrWhiteSpace(path))
            {
                return RepositoryInspection.NotRepository();
            }
            string git = UsableGit();
            if (git == null)
            {
                return RepositoryInspection.NotRepository();
            }

            string output;
            if (!RunGit(git, GitAtPath(path) + " rev-parse --is-inside-work-tree", out output)
                || !string.Equals(output.Trim(), "true", StringComparison.OrdinalIgnoreCase))
            {
                return RepositoryInspection.NotRepository();
            }

            // A subfolder of somebody else's repository is not a clone at the
            // chosen path; reusing it could overwrite unrelated files.
            if (!RunGit(git, GitAtPath(path) + " rev-parse --show-toplevel", out output)
                || !PathsEqual(output.Trim(), path))
            {
                return RepositoryInspection.NotRepository();
            }

            string origin = string.Empty;
            if (RunGit(git, GitAtPath(path) + " config --get remote.origin.url", out output))
            {
                origin = output.Trim();
            }
            string branch = string.Empty;
            if (RunGit(git, GitAtPath(path) + " symbolic-ref --short HEAD", out output))
            {
                branch = output.Trim();
            }
            bool clean = RunGit(git, GitAtPath(path) + " status --porcelain", out output)
                && string.IsNullOrWhiteSpace(output);

            int? aheadBy;
            int? behindBy;
            ReadAheadBehind(git, path, out aheadBy, out behindBy);
            return RepositoryInspection.Existing(
                origin, branch, clean, IsOperationInProgress(path), aheadBy, behindBy);
        }

        // `git rev-list --left-right --count HEAD...@{upstream}` prints exactly
        // two numbers: commits ahead and commits behind. A checkout without an
        // upstream (or a failing command) reports nothing rather than guessing.
        private static void ReadAheadBehind(
            string git, string path, out int? aheadBy, out int? behindBy)
        {
            aheadBy = null;
            behindBy = null;
            string output;
            if (!RunGit(git, GitAtPath(path) + " rev-list --left-right --count HEAD...@{upstream}", out output))
            {
                return;
            }
            string[] parts = (output ?? string.Empty).Trim().Split(
                new[] { ' ', '\t', '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
            int ahead;
            int behind;
            if (parts.Length >= 2
                && int.TryParse(parts[0], out ahead)
                && int.TryParse(parts[1], out behind))
            {
                aheadBy = ahead;
                behindBy = behind;
            }
        }

        public CloneOutcome Clone(
            GitCloneRequest request,
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            if (request == null)
            {
                return CloneOutcome.Failure("No clone request was supplied.");
            }
            if (cancellationToken.IsCancellationRequested)
            {
                return CloneOutcome.Cancellation();
            }
            string git = UsableGit();
            if (git == null)
            {
                return CloneOutcome.Failure("Git was not found on PATH, under Git for Windows, or under GitHub Desktop.");
            }

            string arguments = CloneArguments(request);
            try
            {
                ProcessStartInfo start = CreateStartInfo(git, arguments);

                using (Process process = new Process())
                {
                    process.StartInfo = start;
                    if (!process.Start())
                    {
                        return CloneOutcome.Failure("Could not start Git at " + git + ".");
                    }

                    Task<string> stdout = process.StandardOutput.ReadToEndAsync();
                    Task<string> stderr = Task.Factory.StartNew<string>(
                        () => ReadProgress(process.StandardError, progress));

                    using (CancellationTokenRegistration registration =
                        cancellationToken.Register(delegate { Kill(process); }))
                    {
                        process.WaitForExit();
                    }

                    string detail = stderr.GetAwaiter().GetResult();
                    string standardOutput = stdout.GetAwaiter().GetResult();
                    if (cancellationToken.IsCancellationRequested)
                    {
                        return CloneOutcome.Cancellation();
                    }
                    if (process.ExitCode != 0)
                    {
                        string error = string.IsNullOrWhiteSpace(detail) ? standardOutput : detail;
                        error = (error ?? string.Empty).Trim();
                        if (error.Length > 2000)
                        {
                            error = error.Substring(error.Length - 2000);
                        }
                        return CloneOutcome.Failure(
                            "git clone failed (exit " + process.ExitCode + "): " + error);
                    }
                    return CloneOutcome.Success("Cloned " + request.Destination);
                }
            }
            catch (Exception ex)
            {
                return CloneOutcome.Failure("git clone could not run: " + ex.Message);
            }
        }

        private bool TryCandidate(
            string executablePath,
            GitDiscoverySource source,
            bool desktopInstalled,
            out GitDiscoveryResult result)
        {
            result = null;
            if (string.IsNullOrWhiteSpace(executablePath) || !File.Exists(executablePath))
            {
                return false;
            }

            string version = ReadVersion(executablePath);
            if (string.IsNullOrWhiteSpace(version))
            {
                return false;
            }

            _gitExecutablePath = executablePath;
            result = new GitDiscoveryResult(source, executablePath, version, desktopInstalled);
            return true;
        }

        private string UsableGit()
        {
            if (!string.IsNullOrWhiteSpace(_gitExecutablePath) && File.Exists(_gitExecutablePath))
            {
                return _gitExecutablePath;
            }
            GitDiscoveryResult discovered = Discover();
            return discovered.Found ? discovered.ExecutablePath : null;
        }

        // Every Git command is non-interactive: anonymous public repository,
        // no terminal prompt, and no credential manager interaction or storage.
        private static ProcessStartInfo CreateStartInfo(string git, string arguments)
        {
            ProcessStartInfo start = new ProcessStartInfo(git, arguments);
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            start.RedirectStandardOutput = true;
            start.RedirectStandardError = true;
            start.EnvironmentVariables["GIT_TERMINAL_PROMPT"] = "0";
            start.EnvironmentVariables["GCM_INTERACTIVE"] = "never";
            return start;
        }

        private static string CloneArguments(GitCloneRequest request)
        {
            StringBuilder arguments = new StringBuilder();
            if (request.DisableLineEndingConversion)
            {
                arguments.Append("-c core.autocrlf=false ");
            }
            if (request.DisableTerminalPrompts)
            {
                arguments.Append("-c credential.helper= ");
            }
            arguments.Append("clone --progress -- ");
            arguments.Append(Quote(request.Origin)).Append(' ').Append(Quote(request.Destination));
            return arguments.ToString();
        }

        // Git writes clone progress to stderr with carriage-return updates, so
        // a line-based read would only report at the end. Read characters and
        // report each carriage-return-delimited update as it arrives.
        private static string ReadProgress(StreamReader reader, IProgress<string> progress)
        {
            StringBuilder line = new StringBuilder();
            StringBuilder all = new StringBuilder();
            int value;
            while ((value = reader.Read()) != -1)
            {
                char character = (char)value;
                all.Append(character);
                if (all.Length > 8192)
                {
                    all.Remove(0, all.Length - 8192);
                }
                if (character == '\r' || character == '\n')
                {
                    string update = line.ToString().Trim();
                    line.Length = 0;
                    if (update.Length > 0 && progress != null && IsProgressLine(update))
                    {
                        progress.Report(update.Length > 200 ? update.Substring(0, 200) : update);
                    }
                }
                else
                {
                    line.Append(character);
                    if (line.Length > 512)
                    {
                        line.Length = 0;
                    }
                }
            }
            return all.ToString();
        }

        private static bool IsProgressLine(string text)
        {
            return text.IndexOf('%') >= 0
                || text.StartsWith("Cloning into", StringComparison.OrdinalIgnoreCase)
                || text.StartsWith("remote:", StringComparison.OrdinalIgnoreCase);
        }

        private static bool IsOperationInProgress(string path)
        {
            try
            {
                string gitDir = Path.Combine(path, ".git");
                if (!Directory.Exists(gitDir))
                {
                    return false;
                }
                string[] markers =
                {
                    "MERGE_HEAD", "CHERRY_PICK_HEAD", "REBASE_HEAD", "BISECT_LOG",
                    Path.Combine("rebase-merge", "interactive"),
                    Path.Combine("rebase-apply", "applying")
                };
                for (int i = 0; i < markers.Length; i++)
                {
                    if (File.Exists(Path.Combine(gitDir, markers[i])))
                    {
                        return true;
                    }
                }
                return false;
            }
            catch
            {
                return false;
            }
        }

        private static bool RunGit(string git, string arguments, out string output)
        {
            output = string.Empty;
            try
            {
                ProcessStartInfo start = CreateStartInfo(git, arguments);

                using (Process process = Process.Start(start))
                {
                    if (process == null)
                    {
                        return false;
                    }
                    Task<string> stdout = process.StandardOutput.ReadToEndAsync();
                    Task<string> stderr = process.StandardError.ReadToEndAsync();
                    if (!process.WaitForExit(5000))
                    {
                        Kill(process);
                        return false;
                    }
                    string text = stdout.GetAwaiter().GetResult();
                    string error = stderr.GetAwaiter().GetResult();
                    if (process.ExitCode != 0)
                    {
                        output = error;
                        return false;
                    }
                    output = text;
                    return true;
                }
            }
            catch
            {
                output = string.Empty;
                return false;
            }
        }

        private static void Kill(Process process)
        {
            try
            {
                if (process != null && !process.HasExited)
                {
                    process.Kill();
                }
            }
            catch
            {
                // Best effort: a process that already exited needs no kill.
            }
        }

        private static string GitAtPath(string path)
        {
            return "-C " + Quote(path);
        }

        private static string Quote(string value)
        {
            return "\"" + (value ?? string.Empty).Replace("\"", "\\\"") + "\"";
        }

        private static bool PathsEqual(string left, string right)
        {
            try
            {
                char[] trim = { Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar };
                return string.Equals(
                    Path.GetFullPath(left).TrimEnd(trim),
                    Path.GetFullPath(right).TrimEnd(trim),
                    StringComparison.OrdinalIgnoreCase);
            }
            catch
            {
                return false;
            }
        }

        // A found file is not enough: an incomplete or unrelated git.exe must
        // not satisfy the prerequisite. Reading the version also gives the
        // window something concrete to show the user.
        private static string ReadVersion(string executablePath)
        {
            try
            {
                ProcessStartInfo start = new ProcessStartInfo(executablePath, "--version");
                start.UseShellExecute = false;
                start.RedirectStandardOutput = true;
                start.CreateNoWindow = true;

                using (Process process = Process.Start(start))
                {
                    if (process == null)
                    {
                        return null;
                    }

                    string output = process.StandardOutput.ReadToEnd();
                    if (!process.WaitForExit(5000))
                    {
                        Kill(process);
                        return null;
                    }
                    if (process.ExitCode != 0 || string.IsNullOrWhiteSpace(output))
                    {
                        return null;
                    }
                    return output.Trim();
                }
            }
            catch
            {
                return null;
            }
        }

        private static IEnumerable<string> PathCandidates()
        {
            string path = Environment.GetEnvironmentVariable("PATH") ?? string.Empty;
            string[] entries = path.Split(Path.PathSeparator);
            for (int i = 0; i < entries.Length; i++)
            {
                string entry = entries[i];
                if (string.IsNullOrWhiteSpace(entry))
                {
                    continue;
                }
                entry = entry.Trim().Trim('"');
                if (entry.Length == 0)
                {
                    continue;
                }
                yield return Path.Combine(entry, GitExe);
            }
        }

        private static IEnumerable<string> GitForWindowsCandidates()
        {
            string programFiles = Environment.GetEnvironmentVariable("ProgramFiles");
            string programFilesX86 = Environment.GetEnvironmentVariable("ProgramFiles(x86)");
            string localAppData = Environment.GetEnvironmentVariable("LOCALAPPDATA");

            if (!string.IsNullOrWhiteSpace(programFiles))
            {
                yield return Combine(programFiles, "Git", "cmd");
                yield return Combine(programFiles, "Git", "bin");
            }
            if (!string.IsNullOrWhiteSpace(programFilesX86))
            {
                yield return Combine(programFilesX86, "Git", "cmd");
                yield return Combine(programFilesX86, "Git", "bin");
            }
            if (!string.IsNullOrWhiteSpace(localAppData))
            {
                yield return Combine(localAppData, "Programs", "Git", "cmd");
                yield return Combine(localAppData, "Programs", "Git", "bin");
            }
        }

        private static IEnumerable<string> GitHubDesktopCandidates()
        {
            string root = DesktopRoot();
            if (string.IsNullOrWhiteSpace(root) || !Directory.Exists(root))
            {
                yield break;
            }

            string[] versionDirs;
            try
            {
                versionDirs = Directory.GetDirectories(root, "app-*");
            }
            catch
            {
                versionDirs = new string[0];
            }

            List<string> ordered = new List<string>(versionDirs);
            ordered.Sort(CompareVersionDirectories);
            ordered.Reverse();

            for (int i = 0; i < ordered.Count; i++)
            {
                string app = Path.Combine(ordered[i], Path.Combine("resources", "app"));
                yield return Combine(app, "git", "cmd");
                yield return Combine(app, "git", "bin");
            }
        }

        private static bool IsGitHubDesktopInstalled()
        {
            string root = DesktopRoot();
            if (string.IsNullOrWhiteSpace(root) || !Directory.Exists(root))
            {
                return false;
            }
            try
            {
                if (Directory.GetDirectories(root, "app-*").Length > 0)
                {
                    return true;
                }
                return File.Exists(Path.Combine(root, "GitHubDesktop.exe"));
            }
            catch
            {
                return false;
            }
        }

        private static string DesktopRoot()
        {
            string localAppData = Environment.GetEnvironmentVariable("LOCALAPPDATA");
            return string.IsNullOrWhiteSpace(localAppData)
                ? string.Empty
                : Path.Combine(localAppData, "GitHubDesktop");
        }

        private static int CompareVersionDirectories(string left, string right)
        {
            Version leftVersion;
            Version rightVersion;
            bool leftParsed = Version.TryParse(VersionSuffix(left), out leftVersion);
            bool rightParsed = Version.TryParse(VersionSuffix(right), out rightVersion);

            if (leftParsed && rightParsed)
            {
                return leftVersion.CompareTo(rightVersion);
            }
            if (leftParsed)
            {
                return 1;
            }
            if (rightParsed)
            {
                return -1;
            }
            return string.Compare(left, right, StringComparison.OrdinalIgnoreCase);
        }

        private static string VersionSuffix(string directory)
        {
            string name = Path.GetFileName(directory) ?? string.Empty;
            const string prefix = "app-";
            return name.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)
                ? name.Substring(prefix.Length)
                : string.Empty;
        }

        private static string Combine(string root, string child1, string child2)
        {
            return Path.Combine(root, Path.Combine(child1, Path.Combine(child2, GitExe)));
        }

        private static string Combine(string root, string child1, string child2, string child3)
        {
            return Path.Combine(root, Combine(child1, child2, child3));
        }
    }
}
