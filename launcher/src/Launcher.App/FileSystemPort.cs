using System.IO;
using Launcher.Core.Ports;

namespace Launcher.App
{
    // Shared filesystem primitives used by both the repository and engine-cache
    // seams. Existence checks and best-effort deletion live here; higher-level
    // responsibilities have their own adapters.
    internal sealed class FileSystemPort : IFileSystemPort
    {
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
    }
}
