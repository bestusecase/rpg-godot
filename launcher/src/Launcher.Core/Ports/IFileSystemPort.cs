namespace Launcher.Core.Ports
{
    // Narrow seam for filesystem work: the repository folder, per-user
    // settings, and the rolling log. Checksum, extraction, and cache work for
    // the engine arrive on this same interface in a later ticket.
    public interface IFileSystemPort
    {
        string GetDefaultRepositoryFolder();
        string ReadRepositoryFolderSetting();
        void WriteRepositoryFolderSetting(string path);
        bool DirectoryExists(string path);
        bool IsDirectoryEmpty(string path);
        string LogPath { get; }
        void AppendLog(string message);
        string Describe();
    }
}
