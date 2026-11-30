namespace Launcher.Core
{
    // Plain observations supplied to the core by adapters. This ticket owns
    // the assessment of these facts; collecting them from Git/HTTP/disk is the
    // work of later tickets. No UI or IO types live here.
    public sealed class LauncherFacts
    {
        public bool PrerequisitesAvailable { get; set; }
        public string MissingPrerequisiteReason { get; set; } = string.Empty;
        public GitDiscoveryResult GitDiscovery { get; set; } = GitDiscoveryResult.NotFound(false);

        public bool RepositoryReady { get; set; }
        public string RepositoryPath { get; set; } = string.Empty;

        public bool ManifestValid { get; set; }
        public string RequiredEngineVersion { get; set; } = string.Empty;

        public bool EngineInstalled { get; set; }
        public bool EngineMatchesRequired { get; set; }
        public string InstalledEngineVersion { get; set; } = string.Empty;

        public string Branch { get; set; } = string.Empty;
        public bool IsWorkingTreeClean { get; set; }
        public bool IsMainBranch { get; set; }
        public bool IsOperationInProgress { get; set; }
        public int? AheadBy { get; set; }
        public int? BehindBy { get; set; }
        public bool IsGameOrEditorRunning { get; set; }

        public LauncherFacts Copy()
        {
            LauncherFacts copy = new LauncherFacts();
            copy.PrerequisitesAvailable = PrerequisitesAvailable;
            copy.MissingPrerequisiteReason = MissingPrerequisiteReason ?? string.Empty;
            copy.GitDiscovery = GitDiscovery ?? GitDiscoveryResult.NotFound(false);
            copy.RepositoryReady = RepositoryReady;
            copy.RepositoryPath = RepositoryPath ?? string.Empty;
            copy.ManifestValid = ManifestValid;
            copy.RequiredEngineVersion = RequiredEngineVersion ?? string.Empty;
            copy.EngineInstalled = EngineInstalled;
            copy.EngineMatchesRequired = EngineMatchesRequired;
            copy.InstalledEngineVersion = InstalledEngineVersion ?? string.Empty;
            copy.Branch = Branch ?? string.Empty;
            copy.IsWorkingTreeClean = IsWorkingTreeClean;
            copy.IsMainBranch = IsMainBranch;
            copy.IsOperationInProgress = IsOperationInProgress;
            copy.AheadBy = AheadBy;
            copy.BehindBy = BehindBy;
            copy.IsGameOrEditorRunning = IsGameOrEditorRunning;
            return copy;
        }
    }
}
