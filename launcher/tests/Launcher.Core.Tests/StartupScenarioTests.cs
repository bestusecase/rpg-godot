using System;
using System.IO;
using Launcher.Core.Ports;
using Xunit;

namespace Launcher.Core.Tests
{
    // Cold start is the path a co-developer takes every time the launcher is
    // reopened. These scenarios seed only the saved folder and on-disk ports,
    // then assert the facade recovers the same ready state without another
    // Setup or download.
    public sealed class StartupScenarioTests
    {
        private const string RepositoryPath = @"C:\Projects\rpg-godot";
        private const string EditorExe = "Godot_v4.7.2-stable_win64.exe";

        private static string CommittedManifest()
        {
            return File.ReadAllText(
                Path.Combine(AppContext.BaseDirectory, "engine-manifest.json"));
        }

        private static TestPorts ConfiguredPorts()
        {
            TestPorts ports = new TestPorts();
            ports.Git.Discovery = new GitDiscoveryResult(
                GitDiscoverySource.Path, @"C:\Tools\git.exe", "git version 2.46.0", false);
            ports.FileSystem.SettingValue = RepositoryPath;
            ports.FileSystem.ManifestText = CommittedManifest();
            ports.Git.Inspection = RepositoryInspection.Existing(
                LauncherProject.CanonicalOriginUrl, "main", true, false, 0, 0);
            return ports;
        }

        private static LauncherCore CreateCore(TestPorts ports)
        {
            LauncherCore core = new LauncherCore(ports.ToPorts(), "0.0.0-test");
            core.DiscoverGit();
            core.InitializeRepositoryFolder();
            return core;
        }

        private static void AddVerifiedEngine(TestPorts ports, EngineVersion version)
        {
            string versionPath = ports.FileSystem.EngineInstallPath(version);
            ports.FileSystem.ExistingDirectories.Add(versionPath);
            ports.FileSystem.ExistingFiles.Add(
                ports.FileSystem.EngineExecutablePath(versionPath, EditorExe));
        }

        [Fact]
        public void ColdStart_RehydratesSavedCheckoutManifestAndVerifiedEngine()
        {
            TestPorts ports = ConfiguredPorts();
            AddVerifiedEngine(ports, EngineVersion.Parse("4.7.2"));
            LauncherCore core = CreateCore(ports);
            Assert.Equal(LauncherState.SetupNeeded, core.Snapshot.State);

            LauncherSnapshot restored = core.Rehydrate();

            Assert.Equal(LauncherState.Ready, restored.State);
            Assert.True(restored.Actions.IsEnabled(LauncherAction.Play));
            Assert.True(restored.Actions.IsEnabled(LauncherAction.OpenEditor));
            Assert.True(restored.Actions.IsEnabled(LauncherAction.Update));
            Assert.True(restored.Actions.IsEnabled(LauncherAction.OpenFolder));
            Assert.Equal("4.7.2", restored.Status.Engine.RequiredVersion);
            Assert.Equal("4.7.2", restored.Status.Engine.InstalledVersion);
            Assert.Equal(1, ports.Git.InspectCalls);
            Assert.Equal(0, ports.Http.DownloadCalls);
            Assert.Contains("verify-version", string.Join("|", ports.Operations));
        }

        [Fact]
        public void ColdStart_WithCheckoutButNoEngine_RestoresManifestAndKeepsSetup()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot restored = core.Rehydrate();

            Assert.Equal(LauncherState.SetupNeeded, restored.State);
            Assert.Equal("4.7.2", restored.Status.Engine.RequiredVersion);
            Assert.True(restored.Actions.IsEnabled(LauncherAction.Setup));
            Assert.True(restored.Actions.IsEnabled(LauncherAction.OpenFolder));
            Assert.False(restored.Actions.IsEnabled(LauncherAction.Play));
            Assert.Equal(0, ports.Http.DownloadCalls);
        }

        [Fact]
        public void ColdStart_WithNoCheckout_StaysSetupNeededAndReadsNoManifest()
        {
            TestPorts ports = ConfiguredPorts();
            ports.Git.Inspection = RepositoryInspection.NotRepository();
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot restored = core.Rehydrate();

            Assert.Equal(LauncherState.SetupNeeded, restored.State);
            Assert.Null(restored.Failure);
            Assert.True(string.IsNullOrEmpty(restored.Status.Engine.RequiredVersion));
            Assert.False(restored.Actions.IsEnabled(LauncherAction.OpenFolder));
            Assert.Null(ports.FileSystem.LastManifestPath);
            Assert.Equal(0, ports.Http.DownloadCalls);
        }
    }
}
