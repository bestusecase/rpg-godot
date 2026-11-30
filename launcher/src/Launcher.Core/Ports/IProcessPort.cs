namespace Launcher.Core.Ports
{
    // Narrow seam for launching and tracking game/editor processes. The
    // scaffold only needs a diagnostic description; launch wiring comes later.
    public interface IProcessPort
    {
        string Describe();
    }
}
