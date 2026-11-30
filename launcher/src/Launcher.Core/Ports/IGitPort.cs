namespace Launcher.Core.Ports
{
    // Narrow seam for everything Git-related. Discovery is a port operation so
    // the facade can assess prerequisites without touching PATH or the
    // filesystem. Clone and fast-forward come later on this same interface.
    public interface IGitPort
    {
        GitDiscoveryResult Discover();
        string Describe();
    }
}
