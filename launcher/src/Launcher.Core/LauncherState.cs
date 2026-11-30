namespace Launcher.Core
{
    // Explicit launcher states from the parent spec. Stable states are derived
    // from facts by Assess(); transient states are entered by Begin*/Mark*
    // transitions as a later orchestration layer drives an operation.
    public enum LauncherState
    {
        PrerequisitesMissing,
        SetupNeeded,
        Cloning,
        InstallingEngine,
        Ready,
        CheckingForUpdates,
        EngineUpgradeRequired,
        Launching,
        Running,
        Failed
    }
}
