using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using Launcher.Core;
using Launcher.Core.Ports;

namespace Launcher.App
{
    // Windows Git discovery. The search order is fixed by the launcher spec:
    // PATH, standard Git for Windows locations, then the versioned application
    // directory used by GitHub Desktop. Nothing is bundled or installed here;
    // a candidate only counts when its `git --version` succeeds.
    internal sealed class GitPort : IGitPort
    {
        private const string GitExe = "git.exe";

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

        private static bool TryCandidate(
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

            result = new GitDiscoveryResult(source, executablePath, version, desktopInstalled);
            return true;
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
                        try { process.Kill(); }
                        catch { /* best effort: a hung probe is simply unusable */ }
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
