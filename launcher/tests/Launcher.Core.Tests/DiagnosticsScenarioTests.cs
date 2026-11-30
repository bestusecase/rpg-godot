using Xunit;

namespace Launcher.Core.Tests
{
    public sealed class DiagnosticsScenarioTests
    {
        private static readonly string[] ExpectedSections =
        {
            "Launcher", "Environment", "Git", "Repository", "Manifest", "Engine",
            "Network", "Storage", "Processes", "Log"
        };

        private static LauncherCore CreateCore(TestPorts ports)
        {
            return new LauncherCore(ports.ToPorts(), "0.0.0-test");
        }

        [Fact]
        public void HeadlessDiagnose_ReportsEveryExpectedSection()
        {
            TestPorts ports = new TestPorts();
            LauncherCore core = CreateCore(ports);
            core.ApplyFacts(FactBuilders.Ready());

            DiagnosticsReport report = core.BuildDiagnostics();

            foreach (string title in ExpectedSections)
            {
                Assert.True(report.ContainsSection(title), "Missing diagnostics section: " + title);
            }
            Assert.Contains("== Git ==", report.ToText());
        }

        [Fact]
        public void Diagnostics_UsesPortDescriptionsWithoutReachingIntoAdapters()
        {
            TestPorts ports = new TestPorts();
            ports.Git.Description = "git DIAG-MARKER-GIT";
            ports.Http.Description = "http DIAG-MARKER-HTTP";
            ports.FileSystem.Description = "fs DIAG-MARKER-FS";
            ports.Processes.Description = "proc DIAG-MARKER-PROC";
            LauncherCore core = CreateCore(ports);

            string text = core.BuildDiagnostics().ToText();

            Assert.Contains("DIAG-MARKER-GIT", text);
            Assert.Contains("DIAG-MARKER-HTTP", text);
            Assert.Contains("DIAG-MARKER-FS", text);
            Assert.Contains("DIAG-MARKER-PROC", text);
            Assert.Equal(1, ports.Git.DescribeCalls);
        }

        [Fact]
        public void Diagnostics_ReportsRepositoryFactsButNeverCredentials()
        {
            TestPorts ports = new TestPorts();
            LauncherCore core = CreateCore(ports);
            LauncherFacts facts = FactBuilders.Ready();
            facts.Branch = "feat/demo";
            facts.IsWorkingTreeClean = false;
            core.ApplyFacts(facts);

            string text = core.BuildDiagnostics().ToText();

            Assert.Contains(@"C:\Projects\rpg-godot", text);
            Assert.Contains("feat/demo", text);
            Assert.Contains("4.7.2", text);
            Assert.DoesNotContain("ghp_", text);
            Assert.DoesNotContain("password", text.ToLowerInvariant());
            Assert.DoesNotContain("token", text.ToLowerInvariant());
        }
    }
}
