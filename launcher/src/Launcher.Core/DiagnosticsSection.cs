namespace Launcher.Core
{
    public sealed class DiagnosticsSection
    {
        public DiagnosticsSection(string title, string body)
        {
            Title = title ?? string.Empty;
            Body = body ?? string.Empty;
        }

        public string Title { get; private set; }
        public string Body { get; private set; }
    }
}
