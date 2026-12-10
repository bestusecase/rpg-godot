using System.Threading;
using Launcher.Core.Ports;
using Xunit;

namespace Launcher.Core.Tests
{
    public sealed class DiagnosticsScenarioTests
    {
        private const string ChosenFolder = @"D:\Dev\rpg-godot";
        private const string LogPath = @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\launcher.log";

        private static readonly string[] ExpectedSections =
        {
            "Launcher", "Environment", "Git", "Repository", "Manifest", "Engine",
            "Network", "Storage", "Processes", "Log"
        };

        private static LauncherCore CreateCore(TestPorts ports)
        {
            return new LauncherCore(ports.ToPorts(), "0.0.0-test");
        }

        private static TestPorts ConfiguredPorts()
        {
            TestPorts ports = new TestPorts();
            ports.Git.Discovery = new GitDiscoveryResult(
                GitDiscoverySource.Path, @"C:\Tools\git.exe", "git version 2.46.0", false);
            ports.FileSystem.LogFilePath = LogPath;
            return ports;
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
            ports.Shell.Description = "shell DIAG-MARKER-SHELL";
            LauncherCore core = CreateCore(ports);

            string text = core.BuildDiagnostics().ToText();

            Assert.Contains("DIAG-MARKER-GIT", text);
            Assert.Contains("DIAG-MARKER-HTTP", text);
            Assert.Contains("DIAG-MARKER-FS", text);
            Assert.Contains("DIAG-MARKER-PROC", text);
            Assert.Contains("DIAG-MARKER-SHELL", text);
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

        [Fact]
        public void DiagnoseReport_CoversVersionEnvironmentGitRepositoryManifestEngineAndRecentLogLines()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = CreateCore(ports);
            core.ApplyFacts(FactBuilders.Ready());
            core.DiscoverGit();
            ports.FileSystem.LogLines.Add("2026-11-30T12:00:00 setup: DIAG-RECENT-LINE-MARKER");

            string text = core.BuildDiagnostics().ToText();

            Assert.Contains("Version: 0.0.0-test", text);
            Assert.Contains("OS:", text);
            Assert.Contains("Architecture:", text);
            Assert.Contains(".NET: 4.8", text);
            Assert.Contains("CLR", text);
            Assert.Contains(@"C:\Tools\git.exe", text);
            Assert.Contains("git version 2.46.0", text);
            Assert.Contains(@"C:\Projects\rpg-godot", text);
            Assert.Contains("main", text);
            Assert.Contains("clean", text);
            Assert.Contains("4.7.2", text);
            Assert.Contains("Log path: " + LogPath, text);
            Assert.Contains("Recent lines:", text);
            Assert.Contains("DIAG-RECENT-LINE-MARKER", text);
            Assert.True(ports.FileSystem.ReadRecentLogLinesCalls >= 1);
            Assert.Equal(20, ports.FileSystem.LastRecentLogLineCount);
        }

        [Fact]
        public void DiagnoseReport_RedactsSecretsFromPortsDiscoveryAndLogWithoutDroppingSafeContext()
        {
            TestPorts ports = ConfiguredPorts();
            ports.Git.Discovery = new GitDiscoveryResult(
                GitDiscoverySource.Path, @"C:\Tools\git.exe?token=GH-TOKEN-SECRET",
                "git version 2.46.0", false);
            ports.Git.Description = "git probe token=GH-DESC-SECRET";
            ports.Http.Description = "download https://friend:GH-URL-SECRET@github.com/rpg-godot.git";
            ports.FileSystem.Description = "settings https://host/path?api_key=GH-QUERY-SECRET&x=1";
            ports.FileSystem.LogLines.Add(
                "2026-11-30T12:00:00 auth Authorization: Bearer GH-BEARER-SECRET");
            ports.FileSystem.LogLines.Add(
                "2026-11-30T12:00:00 clone: ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789");
            ports.FileSystem.LogLines.Add(
                "2026-11-30T12:00:00 git clone --password GH-FLAG-SECRET https://host/rpg.git");
            ports.FileSystem.LogLines.Add(
                "2026-11-30T12:00:00 http Authorization: Basic QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo=");
            LauncherCore core = CreateCore(ports);
            core.DiscoverGit();

            string text = core.BuildDiagnostics().ToText();

            Assert.DoesNotContain("GH-TOKEN-SECRET", text);
            Assert.DoesNotContain("GH-DESC-SECRET", text);
            Assert.DoesNotContain("GH-URL-SECRET", text);
            Assert.DoesNotContain("GH-QUERY-SECRET", text);
            Assert.DoesNotContain("GH-BEARER-SECRET", text);
            Assert.DoesNotContain("ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", text);
            Assert.DoesNotContain("GH-FLAG-SECRET", text);
            Assert.DoesNotContain("QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo=", text);
            Assert.Contains("git probe", text);
            Assert.Contains("github.com", text);
            Assert.Contains("***", text);
        }

        [Fact]
        public void CorruptSettingsAndUnreadableLog_FallBackToDefaultsWithoutBreakingDiagnostics()
        {
            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.SettingThrows = true;
            ports.FileSystem.ReadRecentLogLinesThrows = true;
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot initialized = core.InitializeRepositoryFolder();
            string text = core.BuildDiagnostics().ToText();

            Assert.Null(initialized.Failure);
            Assert.Equal(ports.FileSystem.DefaultRepositoryFolder, initialized.Status.Checkout.RepositoryPath);
            Assert.True(initialized.Setup.FolderIsSuggested);
            Assert.Contains(ports.FileSystem.DefaultRepositoryFolder, text);
            Assert.Contains("== Log ==", text);
            Assert.Contains("log unavailable", text);
        }

        [Fact]
        public void FailedStep_IsNamedInDiagnosticsKeepsWorkAndCanBeRetriedOrCanceled()
        {
            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.SettingValue = ChosenFolder;
            ports.Git.NextCloneOutcome = OperationOutcome.Failure("fatal: Could not resolve host");
            LauncherCore core = CreateCore(ports);
            core.DiscoverGit();
            core.InitializeRepositoryFolder();

            LauncherSnapshot failed = core.CloneRepository(ChosenFolder, null, CancellationToken.None);

            Assert.Equal(LauncherState.Failed, failed.State);
            Assert.Equal("clone", failed.Failure.Step);
            Assert.Contains(LogPath, failed.Failure.Message);
            Assert.Equal(ChosenFolder, core.Facts.RepositoryPath);

            string text = core.BuildDiagnostics().ToText();
            Assert.Contains("State: Failed", text);
            Assert.Contains("clone: fatal", text);
            Assert.Contains(LogPath, text);

            Assert.Equal(LauncherState.SetupNeeded, core.Retry().State);

            CancellationTokenSource cancellation = new CancellationTokenSource();
            ports.Git.NextCloneOutcome = OperationOutcome.Cancellation("Clone canceled.");
            ports.Git.DuringClone = delegate { cancellation.Cancel(); };
            LauncherSnapshot canceled = core.CloneRepository(ChosenFolder, null, cancellation.Token);
            Assert.Equal(LauncherState.SetupNeeded, canceled.State);
            Assert.Null(canceled.Failure);
        }
    }
}
