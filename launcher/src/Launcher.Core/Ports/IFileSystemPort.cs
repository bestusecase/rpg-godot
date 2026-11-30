namespace Launcher.Core.Ports
{
    // Narrow seam for filesystem work (paths, checksum, extraction, cache).
    // The scaffold only needs a diagnostic description for its report.
    public interface IFileSystemPort
    {
        string Describe();
    }
}
