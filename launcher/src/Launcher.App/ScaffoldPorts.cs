namespace Launcher.App
{
    // Placeholder adapters so the executable can start in headless mode before
    // real Git/HTTP/filesystem/process adapters exist. Later tickets replace
    // these with implementations behind the same narrow interfaces.
    internal sealed class ScaffoldGitPort : Launcher.Core.Ports.IGitPort
    {
        public string Describe()
        {
            return "Git discovery is not wired in this scaffold build.";
        }
    }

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
