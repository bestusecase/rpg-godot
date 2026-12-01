using System;

namespace Launcher.Core.Internal
{
    // How the installed engine relates to the manifest the checkout pins.
    internal enum EngineReadiness
    {
        // No validated manifest, or nothing installed yet: Setup is the action.
        Unavailable,

        // An engine is installed but it is not the pinned version.
        VersionMismatch,

        // The installed engine satisfies the committed manifest.
        Ready
    }

    // The one place that compares the engine versions. Update's upgrade
    // message, ReadEngineManifest's EngineMatchesRequired fact, and
    // AssessState's SetupNeeded/EngineUpgradeRequired split all read this
    // decision instead of comparing version text themselves.
    internal static class EngineAssessment
    {
        public static EngineReadiness Evaluate(LauncherFacts facts)
        {
            if (!facts.ManifestValid || !facts.EngineInstalled)
            {
                return EngineReadiness.Unavailable;
            }
            return VersionsMatch(facts.RequiredEngineVersion, facts.InstalledEngineVersion)
                ? EngineReadiness.Ready
                : EngineReadiness.VersionMismatch;
        }

        public static bool IsExpectedVersion(string reported, EngineVersion expected)
        {
            EngineVersion reportedVersion;
            return EngineVersion.TryParseToolOutput(reported, out reportedVersion)
                && reportedVersion.Equals(expected);
        }

        // Facts keep their user-visible text (a mismatch can carry the raw
        // engine banner, which the window still shows). Compare the parsed
        // versions when both are clean; fall back to the exact text comparison
        // the launcher used before so display and status never disagree.
        public static bool VersionsMatch(string required, string installed)
        {
            EngineVersion requiredVersion;
            EngineVersion installedVersion;
            if (EngineVersion.TryParse(required, out requiredVersion)
                && EngineVersion.TryParse(installed, out installedVersion))
            {
                return requiredVersion.Equals(installedVersion);
            }
            return string.Equals(required, installed, StringComparison.Ordinal);
        }
    }
}
