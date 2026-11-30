namespace Launcher.Core.Ports
{
    // Observation of a tracked game or editor process. A null exit code means the
    // process ended but its code could not be read, which is still recorded so
    // the launcher never sits in Running forever.
    public sealed class GameProcessStatus
    {
        private GameProcessStatus(bool hasExited, int? exitCode)
        {
            HasExited = hasExited;
            ExitCode = exitCode;
        }

        public bool HasExited { get; private set; }
        public int? ExitCode { get; private set; }

        public static GameProcessStatus Running()
        {
            return new GameProcessStatus(false, null);
        }

        public static GameProcessStatus Exited(int? exitCode)
        {
            return new GameProcessStatus(true, exitCode);
        }
    }
}
