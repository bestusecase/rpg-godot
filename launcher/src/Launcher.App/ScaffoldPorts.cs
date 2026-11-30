namespace Launcher.App
{
    // Placeholder adapters for the operations later tickets own. Git discovery
    // is real (see GitPort); HTTP, filesystem, and process work is still wired
    // through these placeholders behind the same narrow interfaces.
    internal sealed class ScaffoldHttpPort : Launcher.Core.Ports.IHttpPort
    {
        public string Describe()
        {
            return "HTTP downloads are not wired in this scaffold build.";
        }
    }

    internal sealed class ScaffoldFileSystemPort : Launcher.Core.Ports.IFileSystemPort
    {
        public string Describe()
        {
            return "Filesystem install/checksum work is not wired in this scaffold build.";
        }
    }

    internal sealed class ScaffoldProcessPort : Launcher.Core.Ports.IProcessPort
    {
        public string Describe()
        {
            return "Game/editor process tracking is not wired in this scaffold build.";
        }
    }
}
