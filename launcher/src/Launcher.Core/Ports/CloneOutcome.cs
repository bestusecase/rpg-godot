namespace Launcher.Core.Ports
{
    // The result of one clone attempt. Cancellation is distinct from failure so
    // a user-initiated stop returns to setup instead of showing an error.
    public sealed class CloneOutcome
    {
        private CloneOutcome(bool succeeded, bool canceled, string message)
        {
            Succeeded = succeeded;
            Canceled = canceled;
            Message = message ?? string.Empty;
        }

        public static CloneOutcome Success(string message)
        {
            return new CloneOutcome(true, false, message);
        }

        public static CloneOutcome Failure(string message)
        {
            return new CloneOutcome(false, false, message);
        }

        public static CloneOutcome Cancellation()
        {
            return new CloneOutcome(false, true, "Clone canceled.");
        }

        public bool Succeeded { get; private set; }
        public bool Canceled { get; private set; }
        public string Message { get; private set; }
    }
}
