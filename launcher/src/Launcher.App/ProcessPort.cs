using System;
using System.Diagnostics;
using System.IO;
using Launcher.Core.Ports;

namespace Launcher.App
{
    // Probes a verified executable with --version. Godot prints a line such as
    // "4.7.2.stable.official.[...]"; the core normalizes and compares it with
    // the manifest. Game/editor launching remains a later ticket.
    internal sealed class ProcessPort : IProcessPort
    {
        private const int TimeoutMilliseconds = 30000;

        public string Describe()
        {
            return "Engine version probe: <executable> --version (" +
                   (TimeoutMilliseconds / 1000) + "s timeout).";
        }

        // Opens the chosen checkout in Windows Explorer without a shell menu
        // and without inheriting the launcher's console. The core gates the
        // call; the path is quoted so spaces in the folder are safe.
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

        public string ReadEngineVersion(string executablePath)
        {
            try
            {
                if (string.IsNullOrWhiteSpace(executablePath) || !File.Exists(executablePath))
                {
                    return string.Empty;
                }

                ProcessStartInfo start = new ProcessStartInfo(executablePath, "--version");
                start.UseShellExecute = false;
                start.RedirectStandardOutput = true;
                start.RedirectStandardError = true;
                start.CreateNoWindow = true;

                using (Process process = new Process())
                {
                    process.StartInfo = start;
                    if (!process.Start())
                    {
                        return string.Empty;
                    }
                    string output = process.StandardOutput.ReadToEnd();
                    if (!process.WaitForExit(TimeoutMilliseconds))
                    {
                        try { process.Kill(); }
                        catch { }
                        return string.Empty;
                    }
                    return output.Trim();
                }
            }
            catch
            {
                return string.Empty;
            }
        }
    }
}
