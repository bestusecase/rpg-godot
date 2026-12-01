using System;
using System.Diagnostics;
using Launcher.Core.Ports;

namespace Launcher.App
{
    // The OS shell adapter: Explorer for folders and the default handler for
    // URLs and files. Every user-facing open goes through this port so the
    // core and the window never call Process.Start themselves.
    internal sealed class ShellPort : IShellPort
    {
        public string Describe()
        {
            return "Folders open in Explorer; URLs and files use the OS default handler.";
        }

        // Opens the chosen checkout in Windows Explorer without a shell menu
        // and without inheriting the launcher's console. The path is quoted so
        // spaces in the folder are safe.
        public void OpenFolder(string path)
        {
            if (string.IsNullOrWhiteSpace(path))
            {
                return;
            }
            string folder = path.Trim();
            // Windows folder names cannot contain a quote; refusing one keeps a
            // corrupt setting from turning into extra explorer arguments.
            if (folder.IndexOf('"') >= 0)
            {
                throw new ArgumentException("The repository path contains an invalid character.");
            }
            ProcessStartInfo start = new ProcessStartInfo("explorer.exe", "\"" + folder + "\"");
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            Process.Start(start);
        }

        public void OpenUrl(string url)
        {
            OpenWithShell(url);
        }

        public void OpenFile(string path)
        {
            OpenWithShell(path);
        }

        private static void OpenWithShell(string target)
        {
            if (string.IsNullOrWhiteSpace(target))
            {
                return;
            }
            Process.Start(new ProcessStartInfo(target) { UseShellExecute = true });
        }
    }
}
