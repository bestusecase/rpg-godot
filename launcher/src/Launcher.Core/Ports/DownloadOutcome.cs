namespace Launcher.Core.Ports
{
    // The result of one engine download. Cancellation is distinct from failure
    // so a user-initiated stop returns to setup instead of showing an error.
    public sealed class DownloadOutcome
    {
        private DownloadOutcome(bool succeeded, bool canceled, string message)
        {
            Succeeded = succeeded;
            Canceled = canceled;
            Message = message ?? string.Empty;
        }

        public static DownloadOutcome Success(string message)
        {
            return new DownloadOutcome(true, false, message);
        }

        public static DownloadOutcome Failure(string message)
        {
            return new DownloadOutcome(false, false, message);
        }

        public static DownloadOutcome Cancellation()
        {
            return new DownloadOutcome(false, true, "Download canceled.");
        }

        public bool Succeeded { get; private set; }
        public bool Canceled { get; private set; }
        public string Message { get; private set; }
    }
}
