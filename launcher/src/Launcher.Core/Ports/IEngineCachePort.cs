using System.Collections.Generic;

namespace Launcher.Core.Ports
{
    // Narrow seam for the verified per-version engine cache: cache and
    // executable paths, temporary/staging creation, archive verification and
    // extraction, and the atomic publish. Install paths are derived only from a
    // parsed EngineVersion; the safety decisions stay in the core.
    public interface IEngineCachePort
    {
        string EngineInstallPath(EngineVersion version);
        string EngineExecutablePath(string versionOrStagingPath, string executableName);
        string CreateTemporaryFile(string prefix);
        string CreateStagingDirectory(string prefix);
        long FileLength(string path);
        string ComputeSha256(string path);
        IReadOnlyList<string> ExtractArchive(
            string archivePath, string destination, IReadOnlyList<string> expectedEntries);
        void CommitInstall(string stagingPath, string versionPath);
    }
}
