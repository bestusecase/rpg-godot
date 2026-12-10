namespace Launcher.Core.Internal
{
    // Stable-state assessment from facts. The engine half is expressed as one
    // EngineAssessment decision, so "needs Setup" and "needs an upgrade" can
    // never drift apart from the update path's judgement.
    internal static class StateAssessor
    {
        public static LauncherState Assess(LauncherFacts facts)
        {
            if (!facts.PrerequisitesAvailable)
            {
                return LauncherState.PrerequisitesMissing;
            }
            if (!facts.RepositoryReady)
            {
                return LauncherState.SetupNeeded;
            }

            switch (EngineAssessment.Evaluate(facts))
            {
                case EngineReadiness.VersionMismatch:
                    return LauncherState.EngineUpgradeRequired;
                case EngineReadiness.Ready:
                    return LauncherState.Ready;
                default:
                    return LauncherState.SetupNeeded;
            }
        }
    }
}
