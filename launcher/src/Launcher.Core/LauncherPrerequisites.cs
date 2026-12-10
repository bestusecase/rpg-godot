namespace Launcher.Core
{
    // The one link offered for a missing prerequisite. Kept in the core so the
    // window and the tests refer to the same destination; the shell port opens
    // it only when the user asks.
    public static class LauncherPrerequisites
    {
        public const string GitHubDesktopDownloadLabel = "Download GitHub Desktop";
        public const string GitHubDesktopDownloadUrl = "https://desktop.github.com/download/";

        // Shown before setup starts downloading. The manifest remains the
        // source of truth for the actual artifact; this summary is the
        // user-facing expectation for the current pin and is updated with it.
        public const string PinnedEngineSummary = "Godot 4.7.2 (about 86 MB)";
    }
}
