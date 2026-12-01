namespace Launcher.Core.Ports
{
    // Narrow seam for the per-user repository folder choice: the safe default
    // for a fresh machine and the saved setting. Corrupt settings are the
    // adapter's problem; the core falls back to the default when a read fails.
    public interface ISettingsPort
    {
        string GetDefaultRepositoryFolder();
        string ReadRepositoryFolderSetting();
        void WriteRepositoryFolderSetting(string path);
    }
}
