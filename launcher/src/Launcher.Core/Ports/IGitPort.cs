using System;

namespace Launcher.Core.Ports
{
    // Narrow seam for everything Git-related. Discovery, inspection, and clone
    // are port operations so the facade can make safety decisions without
    // touching PATH or the filesystem. Fast-forward comes later here too.
    public interface IGitPort
    {
        GitDiscoveryResult Discover();
        RepositoryInspection InspectRepository(string path);
        CloneOutcome Clone(
            GitCloneRequest request,
            IProgress<string> progress,
            System.Threading.CancellationToken cancellationToken);
        string Describe();
    }
}
