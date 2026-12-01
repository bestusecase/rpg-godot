namespace Launcher.Core
{
    // The engine versions the launcher currently observes: what is installed in
    // the per-version cache and what the committed manifest requires.
    public sealed class EngineObservation
    {
        public EngineObservation(string installedVersion, string requiredVersion)
        {
            InstalledVersion = installedVersion ?? string.Empty;
            RequiredVersion = requiredVersion ?? string.Empty;
        }

        public string InstalledVersion { get; private set; }
        public string RequiredVersion { get; private set; }
    }
}
