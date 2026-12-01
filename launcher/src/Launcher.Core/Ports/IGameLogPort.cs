namespace Launcher.Core.Ports
{
    // Narrow seam for the fresh per-launch game/editor log path under per-user
    // application data. The process adapter opens the file and redirects both
    // engine streams into it.
    public interface IGameLogPort
    {
        string CreateGameLogPath();
    }
}
