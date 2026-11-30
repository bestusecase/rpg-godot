namespace Launcher.Core
{
    // Where a usable Git executable was found. The order is the discovery
    // order: PATH, then standard Git for Windows locations, then the versioned
    // GitHub Desktop application directory. None means no usable Git was found.
    public enum GitDiscoverySource
    {
        None,
        Path,
        GitForWindows,
        GitHubDesktop
    }
}
