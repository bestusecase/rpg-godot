using System.Collections.Generic;

namespace Launcher.Core.Ports
{
    // Narrow seam for the rolling launcher log. Appends are best effort and
    // diagnostics asks for a bounded recent window, oldest first.
    public interface IRollingLogPort
    {
        string LogPath { get; }
        void AppendLog(string message);
        IReadOnlyList<string> ReadRecentLogLines(int count);
    }
}
