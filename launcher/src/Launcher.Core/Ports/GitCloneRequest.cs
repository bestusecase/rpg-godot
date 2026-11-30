namespace Launcher.Core.Ports
{
    // What the core asks Git to do. There is deliberately no credential field:
    // the launcher clones the public repository anonymously over HTTPS and
    // never stores or supplies authentication. The two safety flags are always
    // on; the adapter decides the exact command-line spelling.
    public sealed class GitCloneRequest
    {
        public GitCloneRequest(string origin, string destination)
        {
            Origin = origin ?? string.Empty;
            Destination = destination ?? string.Empty;
            DisableTerminalPrompts = true;
            DisableLineEndingConversion = true;
        }

        public string Origin { get; private set; }
        public string Destination { get; private set; }
        public bool DisableTerminalPrompts { get; private set; }
        public bool DisableLineEndingConversion { get; private set; }
    }
}
