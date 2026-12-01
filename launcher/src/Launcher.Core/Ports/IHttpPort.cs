using System;
using System.Threading;

namespace Launcher.Core.Ports
{
    // Narrow seam for HTTPS downloads. The core supplies a temporary path and a
    // cancellation token; the adapter streams bytes into it and reports progress.
    public interface IHttpPort
    {
        string Describe();
        OperationOutcome Download(
            string url,
            string temporaryPath,
            IProgress<string> progress,
            CancellationToken cancellationToken);
    }
}
