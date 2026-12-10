using System;
using System.IO;
using Launcher.Core.Ports;

namespace Launcher.App
{
    // Read-only repository files: the committed engine manifest and the main
    // scene configured in project.godot. Both return null/empty instead of
    // throwing so the core can make the user-facing decision.
    internal sealed class RepositoryFilesPort : IRepositoryFilesPort
    {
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
    }
}
