namespace Launcher.Core.Tests
{
    // Reusable observation sets. They describe what the adapters would have
    // discovered; this ticket supplies the assessment logic, not the discovery.
    internal static class FactBuilders
    {
        public static LauncherFacts MissingPrerequisites()
        {
            LauncherFacts facts = new LauncherFacts();
            facts.PrerequisitesAvailable = false;
            facts.MissingPrerequisiteReason = "Git was not found on PATH or under GitHub Desktop.";
            return facts;
        }

        public static LauncherFacts SetupNeeded()
        {
            LauncherFacts facts = Ready();
            facts.RepositoryReady = false;
            facts.ManifestValid = false;
            facts.EngineInstalled = false;
            facts.EngineMatchesRequired = false;
            facts.InstalledEngineVersion = string.Empty;
            facts.RequiredEngineVersion = string.Empty;
            facts.RepositoryPath = string.Empty;
            facts.Branch = string.Empty;
            return facts;
        }

        public static LauncherFacts NewerEngineRequired()
        {
            LauncherFacts facts = Ready();
            facts.RequiredEngineVersion = "4.8.0";
            facts.InstalledEngineVersion = "4.7.2";
            facts.EngineMatchesRequired = false;
            return facts;
        }

        public static LauncherFacts Ready()
        {
            LauncherFacts facts = new LauncherFacts();
            facts.PrerequisitesAvailable = true;
            facts.MissingPrerequisiteReason = string.Empty;
            facts.RepositoryReady = true;
            facts.RepositoryPath = @"C:\Projects\rpg-godot";
            facts.ManifestValid = true;
            facts.RequiredEngineVersion = "4.7.2";
            facts.EngineInstalled = true;
            facts.EngineMatchesRequired = true;
            facts.InstalledEngineVersion = "4.7.2";
            facts.Branch = "main";
            facts.IsWorkingTreeClean = true;
            facts.IsMainBranch = true;
            facts.IsOperationInProgress = false;
            facts.IsGameOrEditorRunning = false;
            return facts;
        }
    }
}
