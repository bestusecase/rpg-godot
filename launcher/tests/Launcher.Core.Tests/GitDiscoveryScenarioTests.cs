using Xunit;

namespace Launcher.Core.Tests
{
    // Git discovery is observed only through LauncherCore and its fake Git
    // port. These tests describe what the user sees; the real PATH/filesystem
    // search lives in the app adapter and is not reached from here.
    public sealed class GitDiscoveryScenarioTests
    {
        private const string DesktopGitPath =
            @"C:\Users\friend\AppData\Local\GitHubDesktop\app-1.17.0\resources\app\git\cmd\git.exe";

        private static LauncherCore CreateCore(TestPorts ports)
        {
            return new LauncherCore(ports.ToPorts(), "0.0.0-test");
        }

        [Fact]
        public void NeitherGitNorDesktopInstalled_ExplainsPrerequisitesOffersLinkAndBlocksSetup()
        {
            TestPorts ports = new TestPorts();
            ports.Git.Discovery = GitDiscoveryResult.NotFound(false);
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot snapshot = core.DiscoverGit();

            Assert.Equal(LauncherState.PrerequisitesMissing, snapshot.State);
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Setup));
            Assert.Contains("Git", snapshot.Actions.WhyDisabled(LauncherAction.Setup));
            Assert.Contains("GitHub Desktop", snapshot.Actions.Reason);
            Assert.Contains("download", snapshot.Actions.Reason.ToLowerInvariant());
            Assert.Contains("desktop.github.com", snapshot.Prerequisite.DownloadUrl);
            Assert.Equal("Download GitHub Desktop", snapshot.Prerequisite.DownloadLabel);
            Assert.Equal(GitDiscoverySource.None, snapshot.Status.GitDiscovery.Source);
            Assert.False(snapshot.Status.GitDiscovery.GitHubDesktopInstalled);
            Assert.Contains("not found", snapshot.Status.GitDiscovery.Summary.ToLowerInvariant());
            Assert.Equal(1, ports.Git.DiscoverCalls);

            // Blocking setup is more than a disabled button: no setup step may
            // start while the prerequisite is missing.
            Assert.Equal(LauncherState.PrerequisitesMissing, core.BeginClone().State);
            Assert.Equal(LauncherState.PrerequisitesMissing, core.BeginEngineInstall().State);
        }

        [Fact]
        public void GitFoundThroughGitHubDesktop_ShowsWhereItCameFromAndAllowsSetup()
        {
            TestPorts ports = new TestPorts();
            ports.Git.Discovery = new GitDiscoveryResult(
                GitDiscoverySource.GitHubDesktop,
                DesktopGitPath,
                "git version 2.45.0.windows.1",
                true);
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot snapshot = core.DiscoverGit();

            Assert.Equal(LauncherState.SetupNeeded, snapshot.State);
            Assert.True(snapshot.Actions.IsEnabled(LauncherAction.Setup));
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Play));
            Assert.Equal(GitDiscoverySource.GitHubDesktop, snapshot.Status.GitDiscovery.Source);
            Assert.Equal(DesktopGitPath, snapshot.Status.GitDiscovery.ExecutablePath);
            Assert.Equal("git version 2.45.0.windows.1", snapshot.Status.GitDiscovery.Version);
            Assert.True(snapshot.Status.GitDiscovery.GitHubDesktopInstalled);
            Assert.Contains("GitHub Desktop", snapshot.Status.GitDiscovery.Summary);
            Assert.Contains(DesktopGitPath, snapshot.Status.GitDiscovery.Summary);
            Assert.True(string.IsNullOrWhiteSpace(snapshot.Prerequisite.DownloadUrl));

            string diagnostics = core.BuildDiagnostics().ToText();
            Assert.Contains("GitHub Desktop", diagnostics);
            Assert.Contains(DesktopGitPath, diagnostics);
        }

        [Fact]
        public void GitFoundOnPath_ReportsPathAsTheSource()
        {
            TestPorts ports = new TestPorts();
            ports.Git.Discovery = new GitDiscoveryResult(
                GitDiscoverySource.Path, @"C:\Tools\git.exe", "git version 2.46.0", false);
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot snapshot = core.DiscoverGit();

            Assert.Equal(LauncherState.SetupNeeded, snapshot.State);
            Assert.Equal(GitDiscoverySource.Path, snapshot.Status.GitDiscovery.Source);
            Assert.Contains(@"C:\Tools\git.exe", snapshot.Status.GitDiscovery.Summary);
        }

        [Fact]
        public void GitFoundInStandardGitForWindowsLocation_ReportsThatSource()
        {
            TestPorts ports = new TestPorts();
            ports.Git.Discovery = new GitDiscoveryResult(
                GitDiscoverySource.GitForWindows,
                @"C:\Program Files\Git\cmd\git.exe",
                "git version 2.46.0",
                false);
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot snapshot = core.DiscoverGit();

            Assert.Equal(GitDiscoverySource.GitForWindows, snapshot.Status.GitDiscovery.Source);
            Assert.Contains(@"C:\Program Files\Git\cmd\git.exe", snapshot.Status.GitDiscovery.Summary);
        }

        [Fact]
        public void DiscoveryFindsGit_AfterAnEarlierMissingResult()
        {
            TestPorts ports = new TestPorts();
            ports.Git.Discovery = GitDiscoveryResult.NotFound(true);
            LauncherCore core = CreateCore(ports);

            Assert.Equal(LauncherState.PrerequisitesMissing, core.DiscoverGit().State);

            ports.Git.Discovery = new GitDiscoveryResult(
                GitDiscoverySource.GitHubDesktop, DesktopGitPath, "git version 2.45.0", true);
            LauncherSnapshot snapshot = core.DiscoverGit();

            Assert.Equal(LauncherState.SetupNeeded, snapshot.State);
            Assert.True(snapshot.Actions.IsEnabled(LauncherAction.Setup));
            Assert.Equal(2, ports.Git.DiscoverCalls);
        }
    }
}
