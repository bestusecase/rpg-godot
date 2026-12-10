namespace Launcher.Core.Ports
{
    // The genuinely shared filesystem primitives: existence checks and
    // best-effort deletion used by both the repository and engine-cache seams.
    // Each higher-level responsibility has its own narrow port next to this
    // one, so the core no longer depends on one grab-bag filesystem interface.
    public interface IFileSystemPort
    {
        bool DirectoryExists(string path);
        bool IsDirectoryEmpty(string path);
        bool FileExists(string path);
        void DeleteFile(string path);
        void DeleteDirectory(string path);
    }
}
