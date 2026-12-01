using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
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
        // Git writes the useful part of a failure last. Keeping the tail stops
        // clone progress from pushing the actual error out of the message.
        private const int MaxErrorCharacters = 2000;
        // Network operations may take a while, but a stalled Git must not hang
        // the launcher forever. Cancellation still ends them immediately.
        private const int GitCommandTimeoutMilliseconds = 10 * 60 * 1000;
        private const int TaskkillTimeoutMilliseconds = 2000;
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

        public OperationOutcome Clone(
            GitCloneRequest request,
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            if (request == null)
            {
                return OperationOutcome.Failure("No clone request was supplied.");
            }
            if (cancellationToken.IsCancellationRequested)
            {
                return OperationOutcome.Cancellation("Clone canceled.");
            }
            string git = UsableGit();
            if (git == null)
            {
                return OperationOutcome.Failure("Git was not found on PATH, under Git for Windows, or under GitHub Desktop.");
            }

            string arguments = CloneArguments(request);
            GitCommandResult result = RunGitCommand(
                git, arguments, progress, cancellationToken);
            if (result.Canceled)
            {
                return OperationOutcome.Cancellation("Clone canceled.");
            }
            if (result.Status == GitCommandStatus.StartFailed)
            {
                return OperationOutcome.Failure("Could not start Git at " + git + ".");
            }
            if (result.Status == GitCommandStatus.Crashed)
            {
                return OperationOutcome.Failure("git clone could not run: " + result.StandardError);
            }
            if (result.Status == GitCommandStatus.TimedOut)
            {
                return OperationOutcome.Failure(TimeoutMessage("git clone"));
            }
            if (result.ExitCode != 0)
            {
                return OperationOutcome.Failure(
                    "git clone failed (exit " + result.ExitCode + "): " + ErrorText(result));
            }
            return OperationOutcome.Success("Cloned " + request.Destination);
        }

        // The only mutating Git operation the launcher offers. It re-checks the
        // checkout immediately before acting, fetches from the canonical origin
        // without terminal prompts, and moves main only when Git can do so as a
        // fast-forward. It never stashes, resets, cleans, rebases, force-checks
        // out, or creates a merge commit.
        public UpdateOutcome FastForward(
            string path,
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            if (string.IsNullOrWhiteSpace(path))
            {
                return UpdateOutcome.Failure("No repository path was supplied.");
            }
            if (cancellationToken.IsCancellationRequested)
            {
                return UpdateOutcome.Cancellation();
            }
            string git = UsableGit();
            if (git == null)
            {
                return UpdateOutcome.Failure(
                    "Git was not found on PATH, under Git for Windows, or under GitHub Desktop.");
            }

            RepositoryInspection inspection = InspectRepository(path);
            if (!inspection.IsRepository)
            {
                return UpdateOutcome.Failure("The chosen folder is not a Git repository.");
            }
            if (!inspection.HasCanonicalOrigin)
            {
                return UpdateOutcome.Failure("The repository origin is not the canonical project.");
            }
            if (!string.Equals(inspection.Branch, "main", StringComparison.OrdinalIgnoreCase))
            {
                return UpdateOutcome.Failure(
                    "Update only fast-forwards main. Switch branches in GitHub Desktop.");
            }
            if (!inspection.IsWorkingTreeClean)
            {
                return UpdateOutcome.Failure(
                    "The working tree is not clean. Commit or discard changes in GitHub Desktop.");
            }
            if (inspection.IsOperationInProgress)
            {
                return UpdateOutcome.Failure(
                    "A Git operation is in progress. Finish it in GitHub Desktop first.");
            }

            string atPath = GitAtPath(path);
            if (progress != null)
            {
                progress.Report("Fetching origin...");
            }
            GitCommandResult fetch = RunGitCommand(
                git,
                atPath + " -c credential.helper= -c core.autocrlf=false fetch origin",
                progress,
                cancellationToken);
            if (fetch.Canceled)
            {
                return UpdateOutcome.Cancellation();
            }
            if (fetch.Status == GitCommandStatus.TimedOut)
            {
                return UpdateOutcome.Failure(TimeoutMessage("git fetch"));
            }
            if (fetch.ExitCode != 0)
            {
                return UpdateOutcome.Failure(
                    "git fetch failed (exit " + fetch.ExitCode + "): " + GitError(fetch));
            }

            if (progress != null)
            {
                progress.Report("Fast-forwarding main...");
            }
            // --ff-only is Git's fast-forward primitive: it refuses rather than
            // creating a merge commit. The launcher never performs a real
            // merge, rebase, reset, stash, clean, or force-checkout.
            GitCommandResult merge = RunGitCommand(
                git,
                atPath + " -c core.autocrlf=false merge --ff-only origin/main",
                progress,
                cancellationToken);
            if (merge.Canceled)
            {
                return UpdateOutcome.Cancellation();
            }
            if (merge.Status == GitCommandStatus.TimedOut)
            {
                return UpdateOutcome.Failure(TimeoutMessage("git merge --ff-only"));
            }
            if (merge.ExitCode != 0)
            {
                return UpdateOutcome.Failure(
                    "git merge --ff-only failed (exit " + merge.ExitCode + "): " + GitError(merge));
            }

            string combined = (merge.StandardOutput ?? string.Empty) + "\n" + (merge.StandardError ?? string.Empty);
            if (combined.IndexOf("Already up to date", StringComparison.OrdinalIgnoreCase) >= 0
                || combined.IndexOf("Already up-to-date", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                return UpdateOutcome.UpToDate("main is already up to date.");
            }
            return UpdateOutcome.Updated("Fast-forwarded main from origin.");
        }

        private enum GitCommandStatus
        {
            Completed,
            Canceled,
            StartFailed,
            TimedOut,
            Crashed
        }

        private sealed class GitCommandResult
        {
            public GitCommandResult(
                GitCommandStatus status,
                int exitCode,
                string standardOutput,
                string standardError)
            {
                Status = status;
                ExitCode = exitCode;
                StandardOutput = standardOutput ?? string.Empty;
                StandardError = standardError ?? string.Empty;
            }

            public GitCommandStatus Status { get; private set; }
            public int ExitCode { get; private set; }
            public string StandardOutput { get; private set; }
            public string StandardError { get; private set; }
            public bool Canceled { get { return Status == GitCommandStatus.Canceled; } }
        }

        // The single process runner for clone, fetch, and merge. It captures both
        // streams, forwards progress, kills Git (and its helper processes) on
        // cancellation or timeout, and reports why a run did not complete so the
        // callers can keep their existing messages.
        private static GitCommandResult RunGitCommand(
            string git,
            string arguments,
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                return new GitCommandResult(
                    GitCommandStatus.Canceled, -1, string.Empty, string.Empty);
            }
            try
            {
                ProcessStartInfo start = CreateStartInfo(git, arguments);

                using (Process process = new Process())
                {
                    process.StartInfo = start;
                    if (!process.Start())
                    {
                        return new GitCommandResult(
                            GitCommandStatus.StartFailed,
                            -1,
                            string.Empty,
                            "Could not start Git at " + git + ".");
                    }

                    Task<string> stdout = process.StandardOutput.ReadToEndAsync();
                    Task<string> stderr = progress == null
                        ? process.StandardError.ReadToEndAsync()
                        : Task.Factory.StartNew<string>(
                            () => ReadProgress(process.StandardError, progress));

                    bool exited;
                    using (CancellationTokenRegistration registration =
                        cancellationToken.Register(delegate { Kill(process); }))
                    {
                        exited = process.WaitForExit(GitCommandTimeoutMilliseconds);
                    }
                    if (!exited)
                    {
                        Kill(process);
                        process.WaitForExit();
                    }

                    string error = stderr.GetAwaiter().GetResult();
                    string output = stdout.GetAwaiter().GetResult();
                    GitCommandStatus status = !exited
                        ? GitCommandStatus.TimedOut
                        : cancellationToken.IsCancellationRequested
                            ? GitCommandStatus.Canceled
                            : GitCommandStatus.Completed;
                    return new GitCommandResult(status, process.ExitCode, output, error);
                }
            }
            catch (Exception ex)
            {
                return new GitCommandResult(
                    cancellationToken.IsCancellationRequested
                        ? GitCommandStatus.Canceled
                        : GitCommandStatus.Crashed,
                    -1,
                    string.Empty,
                    ex.Message);
            }
        }

        private static string TimeoutMessage(string operation)
        {
            return operation + " timed out after " +
                (GitCommandTimeoutMilliseconds / 60000).ToString(CultureInfo.InvariantCulture) +
                " minutes.";
        }

        private static string GitError(GitCommandResult result)
        {
            string text = ErrorText(result);
            return text.Length == 0 ? "(no Git output)" : text;
        }

        // Error text prefers stderr (where Git reports failures) and keeps only
        // the tail so progress lines cannot crowd out the actual cause.
        private static string ErrorText(GitCommandResult result)
        {
            string text = string.IsNullOrWhiteSpace(result.StandardError)
                ? result.StandardOutput
                : result.StandardError;
            text = (text ?? string.Empty).Trim();
            if (text.Length > MaxErrorCharacters)
            {
                text = text.Substring(text.Length - MaxErrorCharacters);
            }
            return text;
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
            if (process == null)
            {
                return;
            }

            try
            {
                if (process.HasExited)
                {
                    return;
                }
            }
            catch
            {
                return;
            }

            // Git starts transport and index helpers as child processes. Killing
            // only git.exe would leave them holding the redirected pipes, so ask
            // Windows to end the whole tree first and fall back to the direct
            // kill when taskkill is unavailable.
            try
            {
                ProcessStartInfo start = new ProcessStartInfo(
                    "taskkill.exe",
                    "/PID " + process.Id.ToString(CultureInfo.InvariantCulture) + " /T /F");
                start.UseShellExecute = false;
                start.CreateNoWindow = true;
                using (Process taskkill = Process.Start(start))
                {
                    if (taskkill != null)
                    {
                        taskkill.WaitForExit(TaskkillTimeoutMilliseconds);
                    }
                }
            }
            catch
            {
                // Fall through to the direct kill.
            }

            try
            {
                if (!process.HasExited)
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
