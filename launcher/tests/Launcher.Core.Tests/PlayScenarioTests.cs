using System;
using System.Threading;
using Launcher.Core.Ports;
using Xunit;
using static Launcher.Core.Tests.TestFixtures;

namespace Launcher.Core.Tests
{
    // Play is observed only through LauncherCore and fake ports. Each scenario
    // names what the co-developer sees: the exact command, an offline launch
    // from the current checkout, the recorded exit and log, the duplicate-launch
    // guard, and the refusal to run an unverified engine. No WinForms controls,
    // private methods, or real process/OS internals are involved.
    public sealed class PlayScenarioTests
    {
        private static TestPorts ConfiguredPorts()
        {
            TestPorts ports = TestFixtures.ConfiguredPorts();
            ports.FileSystem.MainScene = MainScene;
            ports.FileSystem.GameLogPathValue = GameLogPath;
            return ports;
        }

        [Fact]
        public void PlayOnFeatureBranch_UsesTheVerifiedConsoleEngineAndTheCheckoutsMainScene()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = ReadyCore(ports);

            LauncherFacts feature = core.Facts;
            feature.Branch = "feat/launcher-play";
            feature.IsMainBranch = false;
            core.ApplyFacts(feature);

            LauncherSnapshot playing = core.Play();

            Assert.Equal(LauncherState.Running, playing.State);
            Assert.Equal("feat/launcher-play", playing.Status.Checkout.Branch);
            Assert.True(playing.Status.Process.IsRunning);
            Assert.Equal(1, ports.Processes.LaunchCalls);

            GameLaunchRequest request = ports.Processes.LastLaunchRequest;
            string console = ports.FileSystem.EngineExecutablePath(
                ports.FileSystem.EngineInstallPath(PinnedEngine), ConsoleExe);
            Assert.Equal(console, request.ExecutablePath);
            Assert.Equal("--path \"" + RepositoryPath + "\" " + MainScene, request.Arguments);
            Assert.Equal(RepositoryPath, request.WorkingDirectory);
            Assert.Equal(GameLogPath, request.LogPath);
            Assert.Equal(console + " " + request.Arguments, request.Command);

            // The scene comes from the checkout's project.godot, and no export
            // build is involved: only the pinned engine executable is launched.
            Assert.Equal(RepositoryPath, ports.FileSystem.LastMainScenePath);
            Assert.Contains(ConsoleExe, string.Join("|", ports.Processes.VersionChecks));
            Assert.DoesNotContain(EditorExe + " --path", request.Command);
        }

        [Fact]
        public void PlayAfterSetup_WorksWithoutAnyNetworkOrCloneAndWritesToAPerLaunchLog()
        {
            TestPorts ports = ConfiguredPorts();
            string enginePath = ports.FileSystem.EngineInstallPath(PinnedEngine);
            ports.FileSystem.ExistingDirectories.Add(enginePath);
            // Setup's cache probe uses the version key; Play uses the resolved
            // install folder, so both point at verified executables here.
            ports.FileSystem.ExistingFiles.Add(
                ports.FileSystem.EngineExecutablePath("4.7.2", EditorExe));
            ports.FileSystem.ExistingFiles.Add(
                ports.FileSystem.EngineExecutablePath(enginePath, EditorExe));
            ports.FileSystem.ExistingFiles.Add(
                ports.FileSystem.EngineExecutablePath(enginePath, ConsoleExe));

            LauncherCore core = CoreWithCheckout(ports);
            LauncherSnapshot ready = core.InstallEngine(new ProgressCapture(), CancellationToken.None);
            Assert.Equal(LauncherState.Ready, ready.State);
            Assert.Equal(0, ports.Http.DownloadCalls);

            LauncherSnapshot playing = core.Play();

            Assert.Equal(LauncherState.Running, playing.State);
            Assert.Equal(0, ports.Http.DownloadCalls);
            Assert.Equal(0, ports.Git.CloneCalls);
            Assert.DoesNotContain("download", string.Join("|", ports.Operations));
            Assert.Equal(1, ports.Processes.LaunchCalls);
            Assert.Equal(GameLogPath, ports.Processes.LastLaunchRequest.LogPath);

            // The exact command is recorded in the launcher log for diagnosis,
            // and the engine's own output is redirected to the per-launch log.
            Assert.Contains(ports.Processes.LastLaunchRequest.Command, LogText(ports));
            Assert.Contains(GameLogPath, LogText(ports));
            Assert.Equal(ports.Processes.LastLaunchRequest.Command, playing.Status.Process.Command);
            Assert.Equal(GameLogPath, playing.Status.Process.LogPath);
        }

        [Fact]
        public void GameExit_IsRecordedWithItsCodeAndLogPathAndReturnsTheLauncherToReady()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot playing = core.Play();
            string command = ports.Processes.LastLaunchRequest.Command;

            LauncherSnapshot stillRunning = core.RefreshGameProcess();
            Assert.Equal(LauncherState.Running, stillRunning.State);
            Assert.Equal(1, ports.Processes.StatusChecks);

            ports.Processes.GameHasExited = true;
            ports.Processes.GameExitCode = 134;

            LauncherSnapshot exited = core.RefreshGameProcess();

            Assert.Equal(LauncherState.Ready, exited.State);
            Assert.False(exited.Status.Process.IsRunning);
            Assert.Equal((int?)134, exited.Status.Process.ExitCode);
            Assert.Equal(command, exited.Status.Process.Command);
            Assert.Equal(GameLogPath, exited.Status.Process.LogPath);
            Assert.Contains("134", exited.Setup.ProgressMessage);
            Assert.Contains(GameLogPath, exited.Setup.ProgressMessage);
            Assert.Contains("134", LogText(ports));
            Assert.Contains("exit", LogText(ports).ToLowerInvariant());
            Assert.True(exited.Actions.IsEnabled(LauncherAction.Play));
            Assert.True(exited.Actions.IsEnabled(LauncherAction.Update));
        }

        [Fact]
        public void WhileTheGameRuns_DuplicatePlayAndUpdateAreDisabledUntilItExits()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot first = core.Play();
            LauncherSnapshot duplicate = core.Play();

            Assert.Equal(LauncherState.Running, first.State);
            Assert.Equal(LauncherState.Running, duplicate.State);
            Assert.Equal(1, ports.Processes.LaunchCalls);
            Assert.False(duplicate.Actions.IsEnabled(LauncherAction.Play));
            Assert.False(duplicate.Actions.IsEnabled(LauncherAction.Update));
            Assert.Contains("running", duplicate.Actions.WhyDisabled(LauncherAction.Update).ToLowerInvariant());

            ports.Processes.GameHasExited = true;
            ports.Processes.GameExitCode = 0;
            Assert.Equal(LauncherState.Ready, core.RefreshGameProcess().State);

            LauncherSnapshot second = core.Play();
            Assert.Equal(LauncherState.Running, second.State);
            Assert.Equal(2, ports.Processes.LaunchCalls);
        }

        [Fact]
        public void AnUnverifiedEngine_IsNeverLaunched()
        {
            // Facts alone cannot authorize Play: the manifest must have been
            // read and validated by this core before an engine can be trusted.
            TestPorts noManifest = ConfiguredPorts();
            LauncherCore factsOnly = new LauncherCore(noManifest.ToPorts(), "0.0.0-test");
            factsOnly.ApplyFacts(FactBuilders.Ready());

            LauncherSnapshot missing = factsOnly.Play();

            Assert.Equal(LauncherState.Failed, missing.State);
            Assert.Equal("play", missing.Failure.Step);
            Assert.Contains("Setup", missing.Failure.Message);
            Assert.Contains(LauncherLogPath, missing.Failure.Message);
            Assert.Equal(0, noManifest.Processes.LaunchCalls);
            Assert.False(missing.Actions.IsEnabled(LauncherAction.Play));

            // An engine that no longer reports the pinned version is refused
            // even when setup previously completed.
            TestPorts mismatched = ConfiguredPorts();
            LauncherCore core = ReadyCore(mismatched);
            mismatched.Processes.EngineVersionOutput = "4.8.0.stable.official.[0000000]";

            LauncherSnapshot wrongVersion = core.Play();

            Assert.Equal(LauncherState.Failed, wrongVersion.State);
            Assert.Equal("play", wrongVersion.Failure.Step);
            Assert.Contains("version", wrongVersion.Failure.Message.ToLowerInvariant());
            Assert.Equal(0, mismatched.Processes.LaunchCalls);

            // A checkout without a configured main scene is not guessed at.
            TestPorts noScene = ConfiguredPorts();
            noScene.FileSystem.MainScene = string.Empty;
            LauncherCore withoutScene = ReadyCore(noScene);

            LauncherSnapshot sceneFailure = withoutScene.Play();

            Assert.Equal(LauncherState.Failed, sceneFailure.State);
            Assert.Contains("main scene", sceneFailure.Failure.Message.ToLowerInvariant());
            Assert.Equal(0, noScene.Processes.LaunchCalls);
        }

        private sealed class ProgressCapture : IProgress<string>
        {
            public void Report(string value)
            {
            }
        }
    }
}
