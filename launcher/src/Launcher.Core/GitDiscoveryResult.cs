namespace Launcher.Core
{
    // What the Git port observed on this machine. It is a plain value object so
    // facts can carry it through the facade and tests can fake it without any
    // filesystem or process access.
    public sealed class GitDiscoveryResult
    {
        public GitDiscoveryResult(
            GitDiscoverySource source,
            string executablePath,
            string version,
            bool gitHubDesktopInstalled)
        {
            Source = source;
            ExecutablePath = executablePath ?? string.Empty;
            Version = version ?? string.Empty;
            GitHubDesktopInstalled = gitHubDesktopInstalled;
        }

        public static GitDiscoveryResult NotFound(bool gitHubDesktopInstalled)
        {
            return new GitDiscoveryResult(
                GitDiscoverySource.None, string.Empty, string.Empty, gitHubDesktopInstalled);
        }

        public GitDiscoverySource Source { get; private set; }
        public string ExecutablePath { get; private set; }
        public string Version { get; private set; }
        public bool GitHubDesktopInstalled { get; private set; }

        public bool Found
        {
            get { return Source != GitDiscoverySource.None && !string.IsNullOrWhiteSpace(ExecutablePath); }
        }

        // User-facing name with spaces; enum.ToString() alone reads poorly.
        public string SourceName
        {
            get
            {
                switch (Source)
                {
                    case GitDiscoverySource.Path:
                        return "PATH";
                    case GitDiscoverySource.GitForWindows:
                        return "Git for Windows";
                    case GitDiscoverySource.GitHubDesktop:
                        return "GitHub Desktop";
                    default:
                        return "none";
                }
            }
        }

        public string Summary
        {
            get
            {
                if (!Found)
                {
                    string text = "not found (searched PATH, Git for Windows, GitHub Desktop)";
                    if (GitHubDesktopInstalled)
                    {
                        text += "; GitHub Desktop is installed but its Git was not usable";
                    }
                    return text;
                }

                string summary = ExecutablePath + " [" + SourceName + "]";
                if (!string.IsNullOrWhiteSpace(Version))
                {
                    summary += " - " + Version;
                }
                return summary;
            }
        }
    }
}
