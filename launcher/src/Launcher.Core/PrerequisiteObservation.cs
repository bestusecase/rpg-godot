namespace Launcher.Core
{
    // The optional download offer shown while a prerequisite is missing. The
    // window renders the label as a link and asks the core to open the URL
    // through the shell port.
    public sealed class PrerequisiteObservation
    {
        public PrerequisiteObservation(string downloadLabel, string downloadUrl)
        {
            DownloadLabel = downloadLabel ?? string.Empty;
            DownloadUrl = downloadUrl ?? string.Empty;
        }

        public string DownloadLabel { get; private set; }
        public string DownloadUrl { get; private set; }
    }
}
