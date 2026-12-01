using System;
using Xunit;

namespace Launcher.Core.Tests
{
    // Every user-facing open - the repository folder, the prerequisite download
    // link, and the diagnostics log - goes through LauncherPorts.Shell. These
    // scenarios keep the shell seam the only route, so process launching stays
    // limited to game/editor processes.
    public sealed class ShellScenarioTests
    {
        private static LauncherCore CreateCore(TestPorts ports)
        {
            return new LauncherCore(ports.ToPorts(), "0.0.0-test");
        }

        [Fact]
        public void OpenDownloadUrl_OpensThePrerequisiteLinkThroughTheShellPort()
        {
            TestPorts ports = new TestPorts();
            LauncherCore core = CreateCore(ports);
            core.ApplyFacts(FactBuilders.MissingPrerequisites());

            core.OpenDownloadUrl();

            Assert.Equal(1, ports.Shell.OpenUrlCalls);
            Assert.Equal(
                LauncherPrerequisites.GitHubDesktopDownloadUrl,
                ports.Shell.LastOpenedUrl);
            Assert.Contains("open-url", string.Join("|", ports.Operations));
        }

        [Fact]
        public void OpenDownloadUrl_WithNoLink_DoesNotTouchTheShell()
        {
            TestPorts ports = new TestPorts();
            LauncherCore core = CreateCore(ports);
            core.ApplyFacts(FactBuilders.Ready());

            core.OpenDownloadUrl();

            Assert.Equal(0, ports.Shell.OpenUrlCalls);
        }

        [Fact]
        public void OpenLog_OpensTheRollingLogThroughTheShellPort()
        {
            TestPorts ports = new TestPorts();
            ports.FileSystem.LogFilePath = TestFixtures.LauncherLogPath;
            LauncherCore core = CreateCore(ports);

            core.OpenLog();

            Assert.Equal(1, ports.Shell.OpenFileCalls);
            Assert.Equal(TestFixtures.LauncherLogPath, ports.Shell.LastOpenedFile);
            Assert.Contains("open-file", string.Join("|", ports.Operations));
        }

        [Fact]
        public void OpenLog_WithNoPath_DoesNotTouchTheShell()
        {
            TestPorts ports = new TestPorts();
            ports.FileSystem.LogFilePath = string.Empty;
            LauncherCore core = CreateCore(ports);

            core.OpenLog();

            Assert.Equal(0, ports.Shell.OpenFileCalls);
        }

        [Fact]
        public void OpenLogFailure_ReachesTheWindowWarningHandler()
        {
            TestPorts ports = new TestPorts();
            ports.FileSystem.LogFilePath = TestFixtures.LauncherLogPath;
            ports.Shell.OpenFileThrows = true;
            LauncherCore core = CreateCore(ports);

            Assert.Throws<InvalidOperationException>(() => core.OpenLog());
        }
    }
}
