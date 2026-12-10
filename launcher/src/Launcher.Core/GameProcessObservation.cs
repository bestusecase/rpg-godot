namespace Launcher.Core
{
    // The last game or editor the launcher started: whether it is still alive,
    // the exact command, its per-launch output log, and the exit code once it
    // has ended. Those details survive the return to Ready so a crash stays
    // diagnosable.
    public sealed class GameProcessObservation
    {
        public GameProcessObservation(
            bool isRunning,
            string command = null,
            string logPath = null,
            int? exitCode = null)
        {
            IsRunning = isRunning;
            Command = command ?? string.Empty;
            LogPath = logPath ?? string.Empty;
            ExitCode = exitCode;
        }

        public bool IsRunning { get; private set; }
        public string Command { get; private set; }
        public string LogPath { get; private set; }
        public int? ExitCode { get; private set; }
    }
}
