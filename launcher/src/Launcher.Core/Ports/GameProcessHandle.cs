namespace Launcher.Core.Ports
{
    // Opaque identity of a launcher-started game or editor process. The adapter
    // keeps the real process behind this id so the core can track it without
    // depending on System.Diagnostics or any UI type.
    public sealed class GameProcessHandle
    {
        public GameProcessHandle(int id)
        {
            Id = id;
        }

        public int Id { get; private set; }
    }
}
