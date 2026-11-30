namespace Launcher.Core.Ports
{
    // The exact command a Play or Open Editor press asks the process port to
    // run. The core builds it from the validated manifest and the current
    // checkout; the adapter only starts it and redirects its output. No UI or
    // process types cross here.
    public sealed class GameLaunchRequest
    {
        public GameLaunchRequest(
            string executablePath,
            string arguments,
            string workingDirectory,
            string logPath,
            string command)
        {
            ExecutablePath = executablePath ?? string.Empty;
            Arguments = arguments ?? string.Empty;
            WorkingDirectory = workingDirectory ?? string.Empty;
            LogPath = logPath ?? string.Empty;
            Command = command ?? string.Empty;
        }

        public string ExecutablePath { get; private set; }
        public string Arguments { get; private set; }
        public string WorkingDirectory { get; private set; }
        public string LogPath { get; private set; }
        public string Command { get; private set; }
    }
}
