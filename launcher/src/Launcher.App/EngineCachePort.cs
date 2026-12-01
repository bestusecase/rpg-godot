using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using Launcher.Core;
using Launcher.Core.Ports;

namespace Launcher.App
{
    // The verified per-version engine cache. Downloads land in a temporary file
    // under the cache root, extraction goes to a staging directory, and the
    // final publish is a same-volume directory rename so a version folder only
    // appears when it is complete. Paths come only from parsed versions.
    internal sealed class EngineCachePort : IEngineCachePort
    {
        public string EngineInstallPath(EngineVersion version)
        {
            if (version == null)
            {
                throw new ArgumentNullException("version");
            }
            return Path.Combine(LauncherStorage.EngineCacheRoot(), version.ToString());
        }

        public string EngineExecutablePath(string versionOrStagingPath, string executableName)
        {
            return Path.Combine(versionOrStagingPath, executableName);
        }

        public string CreateTemporaryFile(string prefix)
        {
            Directory.CreateDirectory(LauncherStorage.EngineCacheRoot());
            string path = Path.Combine(
                LauncherStorage.EngineCacheRoot(), prefix + Guid.NewGuid().ToString("N") + ".tmp");
            using (FileStream stream = new FileStream(
                path, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
            }
            return path;
        }

        public string CreateStagingDirectory(string prefix)
        {
            Directory.CreateDirectory(LauncherStorage.EngineCacheRoot());
            string path = Path.Combine(
                LauncherStorage.EngineCacheRoot(), prefix + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(path);
            return path;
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
    }
}
