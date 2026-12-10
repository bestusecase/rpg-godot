using System;
using System.IO;

namespace Launcher.App
{
    // Per-user storage locations shared by the split filesystem adapters. The
    // app-data root, settings file, rolling log, game-log folder, and engine
    // cache are named in one place so the seams agree without one grab-bag
    // adapter owning every path.
    internal static class LauncherStorage
    {
        private const string AppFolderName = "RPG.Godot.Launcher";
        private const string SettingsFileName = "settings.txt";
        private const string LogFileName = "launcher.log";

        public static string AppDataRoot()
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

        public static string SettingsPath()
        {
            return Path.Combine(AppDataRoot(), SettingsFileName);
        }

        public static string RollingLogPath()
        {
            return Path.Combine(AppDataRoot(), LogFileName);
        }

        public static string EngineCacheRoot()
        {
            return Path.Combine(AppDataRoot(), "engines");
        }

        public static string LogsRoot()
        {
            return Path.Combine(AppDataRoot(), "logs");
        }
    }
}
