using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Launcher.Core.Ports;

namespace Launcher.App
{
    // Per-user filesystem work: a safe repository default, the saved folder
    // choice, and the rolling log. No registry writes and no administrator
    // rights. Corrupt settings are simply ignored; LauncherCore supplies the
    // default in that case.
    internal sealed class FileSystemPort : IFileSystemPort
    {
        private const string AppFolderName = "RPG.Godot.Launcher";
        private const string SettingsFileName = "settings.txt";
        private const string LogFileName = "launcher.log";
        private const string SettingPrefix = "repository-folder=";
        private const long MaxLogBytes = 256L * 1024;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetShortPathName(
            string longPath, StringBuilder buffer, uint bufferSize);

        public string GetDefaultRepositoryFolder()
        {
            string profile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (string.IsNullOrWhiteSpace(profile))
            {
                profile = Environment.GetEnvironmentVariable("USERPROFILE") ?? string.Empty;
            }
            if (string.IsNullOrWhiteSpace(profile))
            {
                return string.Empty;
            }

            string[] roots = { "OneDrive", "OneDriveCommercial" };
            string[] leaves =
            {
                Path.Combine("Projects", Launcher.Core.LauncherProject.RepositoryFolderName),
                Path.Combine("Source", Launcher.Core.LauncherProject.RepositoryFolderName),
                Launcher.Core.LauncherProject.RepositoryFolderName
            };

            for (int i = 0; i < leaves.Length; i++)
            {
                string candidate = Path.Combine(profile, leaves[i]);
                candidate = ShortPathWithoutSpaces(candidate);
                if (HasSpaces(candidate) || IsUnderOneDrive(candidate, roots))
                {
                    continue;
                }
                return candidate;
            }

            // No space-free, non-synced location under this profile. The window
            // still shows a picker; the co-developer can choose a suitable drive.
            return string.Empty;
        }

        public string ReadRepositoryFolderSetting()
        {
            try
            {
                string path = SettingsPath();
                if (!File.Exists(path))
                {
                    return null;
                }
                string[] lines = File.ReadAllLines(path);
                for (int i = 0; i < lines.Length; i++)
                {
                    string line = lines[i] ?? string.Empty;
                    if (line.StartsWith(SettingPrefix, StringComparison.OrdinalIgnoreCase))
                    {
                        return line.Substring(SettingPrefix.Length).Trim();
                    }
                }
                return null;
            }
            catch
            {
                return null;
            }
        }

        public void WriteRepositoryFolderSetting(string path)
        {
            if (string.IsNullOrWhiteSpace(path))
            {
                return;
            }
            // Any failure propagates to LauncherCore, which logs it and keeps
            // the in-memory choice for this run.
            Directory.CreateDirectory(AppDataRoot());
            File.WriteAllText(
                SettingsPath(),
                SettingPrefix + path + Environment.NewLine,
                new UTF8Encoding(false));
        }

        public bool DirectoryExists(string path)
        {
            try
            {
                return !string.IsNullOrWhiteSpace(path) && Directory.Exists(path);
            }
            catch
            {
                return false;
            }
        }

        public bool IsDirectoryEmpty(string path)
        {
            try
            {
                if (!Directory.Exists(path))
                {
                    return true;
                }
                // Includes hidden files: a folder with unrelated data is never
                // treated as an empty clone target.
                return Directory.GetFileSystemEntries(path).Length == 0;
            }
            catch
            {
                // If the folder cannot be read, treat it as occupied so the
                // launcher refuses instead of overwriting anything.
                return false;
            }
        }

        public string LogPath
        {
            get { return Path.Combine(AppDataRoot(), LogFileName); }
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

        public string Describe()
        {
            return "Settings: " + SettingsPath() + Environment.NewLine +
                   "Log: " + LogPath;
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

        private static string AppDataRoot()
        {
            string local = Environment.GetEnvironmentVariable("LOCALAPPDATA");
            if (!string.IsNullOrWhiteSpace(local))
            {
                return Path.Combine(local, AppFolderName);
            }
            string profile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (string.IsNullOrWhiteSpace(profile))
            {
                profile = Environment.GetEnvironmentVariable("USERPROFILE") ?? string.Empty;
            }
            return Path.Combine(profile, "AppData", "Local", AppFolderName);
        }

        private static string SettingsPath()
        {
            return Path.Combine(AppDataRoot(), SettingsFileName);
        }

        private static bool HasSpaces(string path)
        {
            if (string.IsNullOrEmpty(path))
            {
                return false;
            }
            for (int i = 0; i < path.Length; i++)
            {
                if (char.IsWhiteSpace(path[i]))
                {
                    return true;
                }
            }
            return false;
        }

        private static string ShortPathWithoutSpaces(string path)
        {
            if (!HasSpaces(path))
            {
                return path;
            }
            try
            {
                StringBuilder buffer = new StringBuilder(260);
                uint result = GetShortPathName(path, buffer, (uint)buffer.Capacity);
                if (result > (uint)buffer.Capacity)
                {
                    buffer = new StringBuilder((int)result);
                    result = GetShortPathName(path, buffer, (uint)buffer.Capacity);
                }
                return result == 0 || result > (uint)buffer.Capacity ? path : buffer.ToString();
            }
            catch
            {
                return path;
            }
        }

        private static bool IsUnderOneDrive(string candidate, string[] roots)
        {
            if (string.IsNullOrWhiteSpace(candidate))
            {
                return true;
            }
            string full;
            try
            {
                full = Path.GetFullPath(candidate);
            }
            catch
            {
                return true;
            }

            for (int i = 0; i < roots.Length; i++)
            {
                string root = Environment.GetEnvironmentVariable(roots[i]);
                if (string.IsNullOrWhiteSpace(root))
                {
                    continue;
                }
                string fullRoot;
                try
                {
                    fullRoot = Path.GetFullPath(root);
                }
                catch
                {
                    fullRoot = root;
                }
                if (string.Equals(full, fullRoot, StringComparison.OrdinalIgnoreCase)
                    || full.StartsWith(fullRoot.TrimEnd(Path.DirectorySeparatorChar)
                        + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }

            string[] segments = full.Split(Path.DirectorySeparatorChar);
            for (int i = 0; i < segments.Length; i++)
            {
                if (segments[i].StartsWith("OneDrive", StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            return false;
        }
    }
}
