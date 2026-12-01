namespace Launcher.Core
{
    // Immutable view of the launcher at a point in time. This is the single
    // thing the window renders and the single thing the tests assert on.
    public sealed class LauncherSnapshot
    {
        internal LauncherSnapshot(
            LauncherState state,
            ActionAvailability actions,
            LauncherStatus status,
            LauncherFailure failure,
            string launcherVersion,
            PrerequisiteObservation prerequisite,
            RepositorySetupObservation setup)
        {
            State = state;
            Actions = actions;
            Status = status;
            Failure = failure;
            LauncherVersion = launcherVersion ?? string.Empty;
            Prerequisite = prerequisite;
            Setup = setup;
        }

        public LauncherState State { get; private set; }
        public ActionAvailability Actions { get; private set; }
        public LauncherStatus Status { get; private set; }
        public LauncherFailure Failure { get; private set; }
        public string LauncherVersion { get; private set; }
        public PrerequisiteObservation Prerequisite { get; private set; }
        public RepositorySetupObservation Setup { get; private set; }
    }
}
