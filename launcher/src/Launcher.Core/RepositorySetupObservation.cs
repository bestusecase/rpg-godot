namespace Launcher.Core
{
    // Repository setup observations: whether the folder is still the suggested
    // default (so the window shows the one-time picker), whether an existing
    // clone was reused or a fresh one was made, the latest progress line, and
    // the rolling log failures point at.
    public sealed class RepositorySetupObservation
    {
        public RepositorySetupObservation(
            RepositorySource source,
            bool folderIsSuggested,
            string progressMessage,
            string logPath)
        {
            Source = source;
            FolderIsSuggested = folderIsSuggested;
            ProgressMessage = progressMessage ?? string.Empty;
            LogPath = logPath ?? string.Empty;
        }

        public RepositorySource Source { get; private set; }
        public bool FolderIsSuggested { get; private set; }
        public string ProgressMessage { get; private set; }
        public string LogPath { get; private set; }
    }
}
