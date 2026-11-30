namespace Launcher.Core
{
    // User-visible status fields. Later adapters fill these from the repository
    // and engine cache; the scaffold exposes the shape and safe defaults.
    public sealed class LauncherStatus
    {
        public LauncherStatus(
            string repositoryPath,
            string branch,
            bool isWorkingTreeClean,
            string installedEngineVersion,
            string requiredEngineVersion,
            bool isGameOrEditorRunning,
            GitDiscoveryResult gitDiscovery,
            string gameCommand = null,
            string gameLogPath = null,
            int? gameExitCode = null,
            int? aheadBy = null,
            int? behindBy = null)
        {
            RepositoryPath = repositoryPath ?? string.Empty;
            Branch = branch ?? string.Empty;
            IsWorkingTreeClean = isWorkingTreeClean;
            InstalledEngineVersion = installedEngineVersion ?? string.Empty;
            RequiredEngineVersion = requiredEngineVersion ?? string.Empty;
            IsGameOrEditorRunning = isGameOrEditorRunning;
            GitDiscovery = gitDiscovery ?? GitDiscoveryResult.NotFound(false);
            GameCommand = gameCommand ?? string.Empty;
            GameLogPath = gameLogPath ?? string.Empty;
            GameExitCode = gameExitCode;
            AheadBy = aheadBy;
            BehindBy = behindBy;
        }

        public string RepositoryPath { get; private set; }
        public string Branch { get; private set; }
        public bool IsWorkingTreeClean { get; private set; }
        public string InstalledEngineVersion { get; private set; }
        public string RequiredEngineVersion { get; private set; }
        public bool IsGameOrEditorRunning { get; private set; }
        public GitDiscoveryResult GitDiscovery { get; private set; }

        // Details of the last game or editor the launcher started: the exact
        // command, its per-launch output log, and the exit code once the process
        // has ended. These survive the return to Ready so a crash stays
        // diagnosable.
        public string GameCommand { get; private set; }
        public string GameLogPath { get; private set; }
        public int? GameExitCode { get; private set; }

        // Optional tracking counts: null means Git could not report an upstream
        // on the last inspection. Both counts arrive together or not at all.
        public int? AheadBy { get; private set; }
        public int? BehindBy { get; private set; }
        public bool HasAheadBehind { get { return AheadBy.HasValue && BehindBy.HasValue; } }

        public GitDiscoverySource GitSource { get { return GitDiscovery.Source; } }
        public string GitExecutablePath { get { return GitDiscovery.ExecutablePath; } }
        public string GitVersion { get { return GitDiscovery.Version; } }
        public bool GitHubDesktopInstalled { get { return GitDiscovery.GitHubDesktopInstalled; } }
        public string GitSummary { get { return GitDiscovery.Summary; } }
    }
}
