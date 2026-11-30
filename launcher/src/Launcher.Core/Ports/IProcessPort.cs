namespace Launcher.Core.Ports
{
    // Narrow seam for launching and tracking game/editor processes. The engine
    // version probe runs the verified executable with --version and returns its
    // raw output; the core decides whether it matches the manifest. LaunchGame
    // redirects output to the per-launch log and returns a handle the core polls
    // with GetGameProcessStatus so it can record the exit code.
    public interface IProcessPort
    {
        string Describe();
        string ReadEngineVersion(string executablePath);
        GameProcessHandle LaunchGame(GameLaunchRequest request);
        GameProcessStatus GetGameProcessStatus(GameProcessHandle handle);

        // Opens a folder in the OS file explorer. The core decides whether the
        // action is allowed; the adapter owns the platform-specific launch.
        void OpenFolder(string path);
    }
}
