namespace Launcher.Core.Ports
{
    // Narrow seam for the OS shell. Explorer, the default browser, and the
    // default file handler live here so the process-launch seam stays about
    // game/editor processes and the core never starts a shell itself.
    public interface IShellPort
    {
        string Describe();

        // Opens a folder in the OS file explorer. The core decides whether the
        // action is allowed; the adapter owns the platform-specific launch.
        void OpenFolder(string path);

        // Opens a URL in the OS default browser.
        void OpenUrl(string url);

        // Opens a file with the OS default handler.
        void OpenFile(string path);
    }
}
