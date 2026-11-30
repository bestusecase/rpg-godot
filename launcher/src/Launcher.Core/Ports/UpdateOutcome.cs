namespace Launcher.Core.Ports
{
    // The result of one safe update. Cancellation is distinct from failure so
    // a user-initiated stop returns to Ready instead of showing an error, and
    // an already-current checkout is distinct from a successful fetch so the
    // window can say so without implying anything changed.
    public sealed class UpdateOutcome
    {
        private UpdateOutcome(bool succeeded, bool canceled, bool changed, string message)
        {
            Succeeded = succeeded;
            Canceled = canceled;
            Changed = changed;
            Message = message ?? string.Empty;
        }

        public static UpdateOutcome Updated(string message)
        {
            return new UpdateOutcome(true, false, true, message);
        }

        public static UpdateOutcome UpToDate(string message)
        {
            return new UpdateOutcome(true, false, false, message);
        }

        public static UpdateOutcome Failure(string message)
        {
            return new UpdateOutcome(false, false, false, message);
        }

        public static UpdateOutcome Cancellation()
        {
            return new UpdateOutcome(false, true, false, "Update canceled.");
        }

        public bool Succeeded { get; private set; }
        public bool Canceled { get; private set; }
        public bool Changed { get; private set; }
        public string Message { get; private set; }
    }
}
