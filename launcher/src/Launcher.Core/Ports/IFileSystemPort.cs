using System.Collections.Generic;

namespace Launcher.Core.Ports
{
    // Narrow seam for filesystem work: the repository folder, per-user settings,
    // the rolling log, and the per-version engine cache. Checksum, extraction,
    // and atomic install stay behind this interface so the core makes safety
    // decisions without touching the disk itself.
    public interface IFileSystemPort
    {
        string GetDefaultRepositoryFolder();
        string ReadRepositoryFolderSetting();
        void WriteRepositoryFolderSetting(string path);
        bool DirectoryExists(string path);
        bool IsDirectoryEmpty(string path);
        string LogPath { get; }
        void AppendLog(string message);

        // The last `count` lines of the rolling log, oldest first. Diagnostics
        // includes these so a report sent by the co-developer carries context
        // about the failed step; the core bounds the request and redacts them.
        IReadOnlyList<string> ReadRecentLogLines(int count);

        string Describe();

        // Play reads the configured main scene from the checkout and asks for a
        // fresh per-launch log under per-user application data.
        string ReadMainScene(string repositoryPath);
        string CreateGameLogPath();

        // Engine manifest and cache. The manifest is read from the repository
        // checkout; every cache path is under per-user application data and
        // the install folder is named only from a parsed engine version.
        string ReadEngineManifest(string repositoryPath);
        string EngineInstallPath(EngineVersion version);
        string EngineExecutablePath(string version, string executableName);
        string CreateTemporaryFile(string prefix);
        string CreateStagingDirectory(string prefix);
        bool FileExists(string path);
        long FileLength(string path);
        string ComputeSha256(string path);
        IReadOnlyList<string> ExtractArchive(
            string archivePath, string destination, IReadOnlyList<string> expectedEntries);
        void CommitInstall(string stagingPath, string versionPath);
        void DeleteFile(string path);
        void DeleteDirectory(string path);
    }
}
