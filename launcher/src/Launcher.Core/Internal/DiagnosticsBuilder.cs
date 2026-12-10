using System;
using System.Collections.Generic;
using System.Runtime.Versioning;

namespace Launcher.Core.Internal
{
    // The stable diagnostics report used by both the in-window Copy/Open-log
    // affordance and the headless --diagnose mode. Every section body passes
    // through the redactor, so neither path can leak a credential.
    internal sealed class DiagnosticsBuilder
    {
        private const int RecentLogLineCount = 20;

        private readonly LauncherSession _session;

        public DiagnosticsBuilder(LauncherSession session)
        {
            _session = session;
        }

        public DiagnosticsReport Build()
        {
            List<DiagnosticsSection> sections = new List<DiagnosticsSection>();
            LauncherFacts facts = _session.Facts;

            AddSection(sections, "Launcher",
                "Version: " + _session.LauncherVersion + Environment.NewLine +
                "State: " + _session.State);

            AddSection(sections, "Environment",
                "OS: " + Environment.OSVersion + Environment.NewLine +
                "Architecture: " + (Environment.Is64BitOperatingSystem ? "x64" : "x86") +
                " (process: " + (Environment.Is64BitProcess ? "x64" : "x86") + ")" + Environment.NewLine +
                ".NET: " + DotNetFrameworkDescription());

            GitDiscoveryResult git = facts.GitDiscovery;
            AddSection(sections, "Git",
                "Discovery: " + git.Summary + Environment.NewLine +
                "Source: " + git.SourceName + Environment.NewLine +
                "Path: " + LauncherSession.Display(git.ExecutablePath) + Environment.NewLine +
                "Version: " + LauncherSession.Display(git.Version) + Environment.NewLine +
                _session.Ports.Git.Describe());

            AddSection(sections, "Repository",
                "Path: " + LauncherSession.Display(facts.RepositoryPath) + Environment.NewLine +
                "Branch: " + LauncherSession.Display(facts.Branch) + Environment.NewLine +
                "Working tree: " + (facts.IsWorkingTreeClean ? "clean" : "dirty"));

            AddSection(sections, "Manifest",
                "Status: " + (facts.ManifestValid ? "valid" : "not validated in this build") +
                Environment.NewLine +
                "Required engine: " + LauncherSession.Display(facts.RequiredEngineVersion));

            AddSection(sections, "Engine",
                "Installed version: " + LauncherSession.Display(facts.InstalledEngineVersion) +
                Environment.NewLine +
                "Matches manifest: " + (facts.EngineMatchesRequired ? "yes" : "no"));

            AddSection(sections, "Network", _session.Ports.Http.Describe());
            AddSection(sections, "Storage", _session.Ports.StorageDiagnostics.Describe());
            AddSection(sections, "Processes",
                _session.Ports.Processes.Describe() + Environment.NewLine +
                "Shell: " + _session.Ports.Shell.Describe());

            AddSection(sections, "Log",
                "Log path: " + LauncherSession.Display(_session.LogPath) + Environment.NewLine +
                "Recent lines:" + Environment.NewLine +
                ReadRecentLogLines());

            return new DiagnosticsReport(sections);
        }

        // A bounded read keeps a pasted report small; an unreadable rolling log
        // is a documented condition, not a reason to fail diagnostics.
        private string ReadRecentLogLines()
        {
            try
            {
                IReadOnlyList<string> lines =
                    _session.Ports.RollingLog.ReadRecentLogLines(RecentLogLineCount);
                if (lines == null || lines.Count == 0)
                {
                    return "(no log lines yet)";
                }
                return string.Join(Environment.NewLine, lines);
            }
            catch
            {
                return "(log unavailable)";
            }
        }

        private static void AddSection(
            List<DiagnosticsSection> sections, string title, string body)
        {
            sections.Add(new DiagnosticsSection(
                title, DiagnosticsRedactor.Redact(body ?? string.Empty)));
        }

        // On .NET Framework Environment.Version is the CLR 4.0.30319 build, not
        // the 4.8 runtime the launcher targets. Report the assembly's target
        // framework and keep the CLR build in parentheses for troubleshooting.
        private static string DotNetFrameworkDescription()
        {
            string target = null;
            try
            {
                object[] attributes = typeof(LauncherCore).Assembly.GetCustomAttributes(
                    typeof(TargetFrameworkAttribute), false);
                if (attributes.Length > 0)
                {
                    target = ((TargetFrameworkAttribute)attributes[0]).FrameworkName;
                }
            }
            catch
            {
                target = null;
            }

            string clr = Environment.Version.ToString();
            if (string.IsNullOrWhiteSpace(target))
            {
                return "CLR " + clr;
            }

            const string Marker = "Version=v";
            int index = target.IndexOf(Marker, StringComparison.Ordinal);
            string framework = index >= 0
                ? target.Substring(index + Marker.Length)
                : target;
            return framework + " (CLR " + clr + ")";
        }
    }
}
