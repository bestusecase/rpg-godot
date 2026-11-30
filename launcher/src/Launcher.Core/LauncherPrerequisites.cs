namespace Launcher.Core
{
    // The one link offered for a missing prerequisite. Kept in the core so the
    // window and the tests refer to the same destination; the core never opens
    // a browser itself.
    public static class LauncherPrerequisites
    {
        public const string GitHubDesktopDownloadLabel = "Download GitHub Desktop";
        public const string GitHubDesktopDownloadUrl = "https://desktop.github.com/download/";
    }
}
