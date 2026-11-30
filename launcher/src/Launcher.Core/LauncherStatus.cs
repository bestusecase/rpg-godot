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
            GitDiscoveryResult gitDiscovery)
        {
            RepositoryPath = repositoryPath ?? string.Empty;
            Branch = branch ?? string.Empty;
            IsWorkingTreeClean = isWorkingTreeClean;
            InstalledEngineVersion = installedEngineVersion ?? string.Empty;
            RequiredEngineVersion = requiredEngineVersion ?? string.Empty;
            IsGameOrEditorRunning = isGameOrEditorRunning;
            GitDiscovery = gitDiscovery ?? GitDiscoveryResult.NotFound(false);
        }

        public string RepositoryPath { get; private set; }
        public string Branch { get; private set; }
        public bool IsWorkingTreeClean { get; private set; }
        public string InstalledEngineVersion { get; private set; }
        public string RequiredEngineVersion { get; private set; }
        public bool IsGameOrEditorRunning { get; private set; }
        public GitDiscoveryResult GitDiscovery { get; private set; }

        public GitDiscoverySource GitSource { get { return GitDiscovery.Source; } }
        public string GitExecutablePath { get { return GitDiscovery.ExecutablePath; } }
        public string GitVersion { get { return GitDiscovery.Version; } }
        public bool GitHubDesktopInstalled { get { return GitDiscovery.GitHubDesktopInstalled; } }
        public string GitSummary { get { return GitDiscovery.Summary; } }
    }
}
