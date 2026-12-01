using System.Collections.Generic;

namespace Launcher.Core
{
    // Immutable view of the launcher at a point in time. This is the single
    // thing the window renders and the single thing the tests assert on.
    public sealed class LauncherSnapshot
    {
        private readonly IReadOnlyDictionary<LauncherAction, string> _disabledReasons;

        internal LauncherSnapshot(
            LauncherState state,
            string reason,
            IReadOnlyList<LauncherAction> enabledActions,
            IReadOnlyDictionary<LauncherAction, string> disabledReasons,
            LauncherStatus status,
            LauncherFailure failure,
            string launcherVersion,
            string prerequisiteDownloadLabel,
            string prerequisiteDownloadUrl,
            RepositorySource repositorySource,
            bool repositoryFolderIsSuggested,
            string logPath,
            string progressMessage)
        {
            State = state;
            Reason = reason ?? string.Empty;
            EnabledActions = enabledActions;
            _disabledReasons = disabledReasons;
            Status = status;
            Failure = failure;
            LauncherVersion = launcherVersion ?? string.Empty;
            PrerequisiteDownloadLabel = prerequisiteDownloadLabel ?? string.Empty;
            PrerequisiteDownloadUrl = prerequisiteDownloadUrl ?? string.Empty;
            RepositorySource = repositorySource;
            RepositoryFolderIsSuggested = repositoryFolderIsSuggested;
            LogPath = logPath ?? string.Empty;
            ProgressMessage = progressMessage ?? string.Empty;
        }

        public LauncherState State { get; private set; }
        public string Reason { get; private set; }
        public IReadOnlyList<LauncherAction> EnabledActions { get; private set; }
        public LauncherStatus Status { get; private set; }
        public LauncherFailure Failure { get; private set; }
        public string LauncherVersion { get; private set; }

        // Only populated while a prerequisite is missing. The window renders
        // this as a link and asks the core to open it through the shell port.
        public string PrerequisiteDownloadLabel { get; private set; }
        public string PrerequisiteDownloadUrl { get; private set; }

        // Repository setup observations: whether the folder is still the
        // suggested default (so the window shows the one-time picker), whether
        // an existing clone was reused or a fresh one was made, the latest
        // progress line, and the rolling log failures point at.
        public RepositorySource RepositorySource { get; private set; }
        public bool RepositoryFolderIsSuggested { get; private set; }
        public string LogPath { get; private set; }
        public string ProgressMessage { get; private set; }

        public bool IsEnabled(LauncherAction action)
        {
            for (int i = 0; i < EnabledActions.Count; i++)
            {
                if (EnabledActions[i] == action)
                {
                    return true;
                }
            }
            return false;
        }

        // A specific explanation when one exists (for example, why Update is
        // disabled on a dirty tree); otherwise the state's general reason.
        public string WhyDisabled(LauncherAction action)
        {
            if (IsEnabled(action))
            {
                return null;
            }

            string specific;
            if (_disabledReasons.TryGetValue(action, out specific) && !string.IsNullOrWhiteSpace(specific))
            {
                return specific;
            }
            return Reason;
        }
    }
}
