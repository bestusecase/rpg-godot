using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using Launcher.Core.Ports;

namespace Launcher.App
{
    // The rolling launcher log: append-only, trimmed when it grows past the
    // bound, and read back in a bounded recent window for diagnostics. A
    // broken log is best effort and never breaks setup.
    internal sealed class RollingLogPort : IRollingLogPort
    {
        private const long MaxLogBytes = 256L * 1024;

        public string LogPath
        {
            get { return LauncherStorage.RollingLogPath(); }
        }

        public void AppendLog(string message)
        {
            try
            {
                string path = LogPath;
                string directory = Path.GetDirectoryName(path);
                if (!string.IsNullOrWhiteSpace(directory))
                {
                    Directory.CreateDirectory(directory);
                }
                FileInfo info = new FileInfo(path);
                if (info.Exists && info.Length > MaxLogBytes)
                {
                    TrimLog(path);
                }
                File.AppendAllText(path, message + Environment.NewLine, new UTF8Encoding(false));
            }
            catch
            {
                // Logging is best effort; setup and diagnostics still work.
            }
        }

        public IReadOnlyList<string> ReadRecentLogLines(int count)
        {
            List<string> recent = new List<string>();
            if (count <= 0)
            {
                return recent;
            }
            try
            {
                string path = LogPath;
                if (!File.Exists(path))
                {
                    return recent;
                }
                string[] lines = File.ReadAllLines(path);
                for (int i = System.Math.Max(0, lines.Length - count); i < lines.Length; i++)
                {
                    recent.Add(lines[i]);
                }
            }
            catch
            {
                // A missing or unreadable log must not break diagnostics.
            }
            return recent;
        }

        private static void TrimLog(string path)
        {
            string text = File.ReadAllText(path);
            int keep = (int)(MaxLogBytes / 2);
            if (text.Length > keep)
            {
                text = text.Substring(text.Length - keep);
            }
            File.WriteAllText(path, text, new UTF8Encoding(false));
        }
    }
}
