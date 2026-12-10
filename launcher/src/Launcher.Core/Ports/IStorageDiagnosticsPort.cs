namespace Launcher.Core.Ports
{
    // Narrow seam for the storage-location summary in diagnostics. Kept
    // separate so the filesystem seams do not each grow a reporting method.
    public interface IStorageDiagnosticsPort
    {
        string Describe();
    }
}
