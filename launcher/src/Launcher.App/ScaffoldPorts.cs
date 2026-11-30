namespace Launcher.App
{
    // Placeholder adapters for the operations later tickets own. Git and the
    // filesystem (folder/settings/log) are real; HTTP engine downloads and
    // process launch/tracking are still placeholders behind narrow interfaces.
    internal sealed class ScaffoldHttpPort : Launcher.Core.Ports.IHttpPort
    {
        public string Describe()
        {
            return "HTTP downloads are not wired in this scaffold build.";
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
