namespace Launcher.Core.Ports
{
    // Narrow seam for everything Git-related. The launcher scaffold only asks
    // for a diagnostic description; later tickets add discovery, clone, and
    // fast-forward operations here and fake them in tests.
    public interface IGitPort
    {
        string Describe();
    }
}
