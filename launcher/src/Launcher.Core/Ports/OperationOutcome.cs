namespace Launcher.Core.Ports
{
    // The result of one cancellable port operation, such as a clone or an
    // engine download. Cancellation is distinct from failure so a
    // user-initiated stop returns to setup instead of showing an error.
    public sealed class OperationOutcome
    {
        private OperationOutcome(bool succeeded, bool canceled, string message)
        {
            Succeeded = succeeded;
            Canceled = canceled;
            Message = message ?? string.Empty;
        }

        public static OperationOutcome Success(string message)
        {
            return new OperationOutcome(true, false, message);
        }

        public static OperationOutcome Failure(string message)
        {
            return new OperationOutcome(false, false, message);
        }

        public static OperationOutcome Cancellation(string message)
        {
            return new OperationOutcome(false, true, message);
        }

        public bool Succeeded { get; private set; }
        public bool Canceled { get; private set; }
        public string Message { get; private set; }
    }
}
