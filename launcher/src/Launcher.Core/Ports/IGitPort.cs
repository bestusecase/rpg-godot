using System;

namespace Launcher.Core.Ports
{
    // Narrow seam for everything Git-related. Discovery, inspection, clone, and
    // the guarded fast-forward are port operations so the facade can make safety
    // decisions without touching PATH or the filesystem. FastForward is the only
    // mutating operation and may only move main forward from the canonical
    // origin; there is deliberately no reset, clean, stash, rebase, or
    // force-checkout operation on this seam.
    public interface IGitPort
    {
        GitDiscoveryResult Discover();
        RepositoryInspection InspectRepository(string path);
        OperationOutcome Clone(
            GitCloneRequest request,
            IProgress<string> progress,
            System.Threading.CancellationToken cancellationToken);
        UpdateOutcome FastForward(
            string path,
            IProgress<string> progress,
            System.Threading.CancellationToken cancellationToken);
        string Describe();
    }
}
