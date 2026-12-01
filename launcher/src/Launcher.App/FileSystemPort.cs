using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Launcher.Core;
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

        // -- Engine manifest and per-version cache ---------------------------

        public string ReadEngineManifest(string repositoryPath)
        {
            try
            {
                if (string.IsNullOrWhiteSpace(repositoryPath))
                {
                    return null;
                }
                string path = Path.Combine(repositoryPath, "launcher", "engine-manifest.json");
                return File.Exists(path) ? File.ReadAllText(path) : null;
            }
            catch
            {
                return null;
            }
        }

        // Reads run/main_scene from the checkout's project.godot so Play runs
        // whatever branch is checked out rather than a frozen scene path. An
        // absent or malformed value is reported as empty for the core to refuse.
        public string ReadMainScene(string repositoryPath)
        {
            try
            {
                if (string.IsNullOrWhiteSpace(repositoryPath))
                {
                    return string.Empty;
                }
                string path = Path.Combine(repositoryPath, "project.godot");
                if (!File.Exists(path))
                {
                    return string.Empty;
                }
                string[] lines = File.ReadAllLines(path);
                const string Key = "run/main_scene=";
                for (int i = 0; i < lines.Length; i++)
                {
                    string line = (lines[i] ?? string.Empty).Trim();
                    if (!line.StartsWith(Key, StringComparison.OrdinalIgnoreCase))
                    {
                        continue;
                    }
                    string value = line.Substring(Key.Length).Trim();
                    if (value.Length >= 2 && value[0] == '"' && value[value.Length - 1] == '"')
                    {
                        value = value.Substring(1, value.Length - 2).Trim();
                    }
                    return value;
                }
                return string.Empty;
            }
            catch
            {
                return string.Empty;
            }
        }

        // A fresh file per Play, under per-user application data. The process
        // adapter opens it and redirects both engine streams into it.
        public string CreateGameLogPath()
        {
            string directory = LogsRoot();
            Directory.CreateDirectory(directory);
            string name = "game-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + "-" +
                          Guid.NewGuid().ToString("N").Substring(0, 8) + ".log";
            return Path.Combine(directory, name);
        }

        public string EngineInstallPath(EngineVersion version)
        {
            if (version == null)
            {
                throw new ArgumentNullException("version");
            }
            return Path.Combine(EngineCacheRoot(), version.ToString());
        }

        public string EngineExecutablePath(string versionOrStagingPath, string executableName)
        {
            return Path.Combine(versionOrStagingPath, executableName);
        }

        public string CreateTemporaryFile(string prefix)
        {
            Directory.CreateDirectory(EngineCacheRoot());
            string path = Path.Combine(
                EngineCacheRoot(), prefix + Guid.NewGuid().ToString("N") + ".tmp");
            using (FileStream stream = new FileStream(
                path, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
            }
            return path;
        }

        public string CreateStagingDirectory(string prefix)
        {
            Directory.CreateDirectory(EngineCacheRoot());
            string path = Path.Combine(
                EngineCacheRoot(), prefix + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(path);
            return path;
        }

        public bool FileExists(string path)
        {
            try
            {
                return !string.IsNullOrWhiteSpace(path) && File.Exists(path);
            }
            catch
            {
                return false;
            }
        }

        public long FileLength(string path)
        {
            return new FileInfo(path).Length;
        }

        public string ComputeSha256(string path)
        {
            using (FileStream stream = new FileStream(
                path, FileMode.Open, FileAccess.Read, FileShare.Read))
            using (SHA256 sha = SHA256.Create())
            {
                byte[] hash = sha.ComputeHash(stream);
                StringBuilder text = new StringBuilder(hash.Length * 2);
                for (int i = 0; i < hash.Length; i++)
                {
                    text.Append(hash[i].ToString("x2"));
                }
                return text.ToString();
            }
        }

        public IReadOnlyList<string> ExtractArchive(
            string archivePath, string destination, IReadOnlyList<string> expectedEntries)
        {
            List<string> extracted = new List<string>();
            using (FileStream stream = new FileStream(
                archivePath, FileMode.Open, FileAccess.Read, FileShare.Read))
            using (ZipArchive archive = new ZipArchive(stream, ZipArchiveMode.Read))
            {
                for (int i = 0; i < expectedEntries.Count; i++)
                {
                    string name = expectedEntries[i];
                    // Only simple file names from the validated manifest may be
                    // unpacked; no archive entry may escape the staging folder.
                    if (string.IsNullOrWhiteSpace(name)
                        || !string.Equals(Path.GetFileName(name), name, StringComparison.Ordinal)
                        || name.IndexOf("..") >= 0)
                    {
                        throw new InvalidDataException("Unsafe archive entry name: " + name);
                    }
                    ZipArchiveEntry entry = archive.GetEntry(name);
                    if (entry == null)
                    {
                        throw new InvalidDataException("The verified archive is missing " + name + ".");
                    }
                    string target = Path.Combine(destination, name);
                    using (Stream source = entry.Open())
                    using (FileStream output = new FileStream(
                        target, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                    {
                        source.CopyTo(output);
                    }
                    extracted.Add(name);
                }
            }
            return extracted;
        }

        public void CommitInstall(string stagingPath, string versionPath)
        {
            // Same-volume directory rename: atomic on NTFS. The destination is
            // checked by the core first, so an existing cached version is kept.
            Directory.Move(stagingPath, versionPath);
        }

        public void DeleteFile(string path)
        {
            try
            {
                if (!string.IsNullOrWhiteSpace(path) && File.Exists(path))
                {
                    File.Delete(path);
                }
            }
            catch
            {
                // Cleanup is best effort; the original failure is already logged.
            }
        }

        public void DeleteDirectory(string path)
        {
            try
            {
                if (!string.IsNullOrWhiteSpace(path) && Directory.Exists(path))
                {
                    Directory.Delete(path, true);
                }
            }
            catch
            {
                // Cleanup is best effort; the original failure is already logged.
            }
        }

        public string Describe()
        {
            return "Settings: " + SettingsPath() + Environment.NewLine +
                   "Log: " + LogPath + Environment.NewLine +
                   "Engine cache: " + EngineCacheRoot();
        }

        private static string EngineCacheRoot()
        {
            return Path.Combine(AppDataRoot(), "engines");
        }

        private static string LogsRoot()
        {
            return Path.Combine(AppDataRoot(), "logs");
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
