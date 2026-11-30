namespace Launcher.Core
{
    // A failed step plus its user-facing message. Kept separate from the state
    // so completed work (facts) survives a failure and can be resumed.
    public sealed class LauncherFailure
    {
        public LauncherFailure(string step, string message)
        {
            Step = step ?? string.Empty;
            Message = message ?? string.Empty;
        }

        public string Step { get; private set; }
        public string Message { get; private set; }
    }
}
