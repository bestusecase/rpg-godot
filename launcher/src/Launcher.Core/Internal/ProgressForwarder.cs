using System;

namespace Launcher.Core.Internal
{
    // Forwards an adapter's progress to the window and into the rolling log
    // while keeping the latest line on the snapshot for assertions.
    internal sealed class ProgressForwarder : IProgress<string>
    {
        private readonly LauncherSession _session;
        private readonly IProgress<string> _inner;
        private readonly string _step;

        public ProgressForwarder(LauncherSession session, IProgress<string> inner)
            : this(session, inner, "clone")
        {
        }

        public ProgressForwarder(LauncherSession session, IProgress<string> inner, string step)
        {
            _session = session;
            _inner = inner;
            _step = step;
        }

        public void Report(string value)
        {
            string text = value ?? string.Empty;
            _session.ProgressMessage = text;
            _session.AppendLog(_step + "-progress: " + text);
            if (_inner != null)
            {
                _inner.Report(text);
            }
        }
    }
}
