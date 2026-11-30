using System;
using System.Threading;
using Launcher.Core.Ports;
using Xunit;

namespace Launcher.Core.Tests
{
    // Play is observed only through LauncherCore and fake ports. Each scenario
    // names what the co-developer sees: the exact command, an offline launch
    // from the current checkout, the recorded exit and log, the duplicate-launch
    // guard, and the refusal to run an unverified engine. No WinForms controls,
    // private methods, or real process/OS internals are involved.
    public sealed class PlayScenarioTests
    {
        private const string RepositoryPath = @"C:\Projects\rpg-godot";
        private const string LauncherLogPath =
            @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\launcher.log";
        private const string GameLogPath =
            @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\logs\game-20261130-120000-abcd1234.log";
        private const string ValidUrl =
            "https://github.com/godotengine/godot/releases/download/4.7.2-stable/Godot_v4.7.2-stable_win64.exe.zip";
        private const string ValidSha =
            "731980f9608d61333e5baf54a2ef17210acc7a538446c0cb9969f002aca1e953";
        private const long ValidSize = 86013866;
        private const string EditorExe = "Godot_v4.7.2-stable_win64.exe";
        private const string ConsoleExe = "Godot_v4.7.2-stable_win64_console.exe";
        private const string MainScene = "res://scenes/town.tscn";

        private static string Manifest()
        {
            return string.Format(
                "{{\"schemaVersion\":1,\"engineVersion\":\"4.7.2\",\"download\":" +
                "{{\"url\":\"{0}\",\"sha256\":\"{1}\",\"byteSize\":{2}}}," +
                "\"executables\":{{\"editor\":\"{3}\",\"console\":\"{4}\"}}}}",
                ValidUrl, ValidSha, ValidSize, EditorExe, ConsoleExe);
        }

        private static TestPorts ConfiguredPorts()
        {
            TestPorts ports = new TestPorts();
            ports.Git.Discovery = new GitDiscoveryResult(
                GitDiscoverySource.Path, @"C:\Tools\git.exe", "git version 2.46.0", false);
            ports.FileSystem.LogFilePath = LauncherLogPath;
            ports.FileSystem.ManifestText = Manifest();
            ports.FileSystem.DownloadedLength = ValidSize;
            ports.FileSystem.ComputedSha256 = ValidSha;
            ports.FileSystem.MainScene = MainScene;
            ports.FileSystem.GameLogPathValue = GameLogPath;
            ports.Processes.EngineVersionOutput = "4.7.2.stable.official.[96d4f267e]";
            return ports;
        }

        private static LauncherCore CoreWithCheckout(TestPorts ports)
        {
            LauncherCore core = new LauncherCore(ports.ToPorts(), "0.0.0-test");
            core.DiscoverGit();
            LauncherFacts facts = core.Facts;
            facts.RepositoryReady = true;
            facts.RepositoryPath = RepositoryPath;
            facts.Branch = "main";
            facts.IsMainBranch = true;
            facts.IsWorkingTreeClean = true;
            core.ApplyFacts(facts);
            core.ReadEngineManifest();
            return core;
        }

        // Bring a core to Ready through the real setup sequence (manifest read,
        // engine verified and installed) before pressing Play.
        private static LauncherCore ReadyCore(TestPorts ports)
        {
            LauncherCore core = CoreWithCheckout(ports);
            Assert.Equal(
                LauncherState.Ready,
                core.InstallEngine(new ProgressCapture(), CancellationToken.None).State);
            return core;
        }

        private static string LogText(TestPorts ports)
        {
            return string.Join(" ", ports.FileSystem.LogLines);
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
            Assert.Equal("feat/launcher-play", playing.Status.Branch);
            Assert.True(playing.Status.IsGameOrEditorRunning);
            Assert.Equal(1, ports.Processes.LaunchCalls);

            GameLaunchRequest request = ports.Processes.LastLaunchRequest;
            string console = ports.FileSystem.EngineExecutablePath(
                ports.FileSystem.EngineInstallPath("4.7.2"), ConsoleExe);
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
            string enginePath = ports.FileSystem.EngineInstallPath("4.7.2");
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
            Assert.Equal(ports.Processes.LastLaunchRequest.Command, playing.Status.GameCommand);
            Assert.Equal(GameLogPath, playing.Status.GameLogPath);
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
            Assert.False(exited.Status.IsGameOrEditorRunning);
            Assert.Equal((int?)134, exited.Status.GameExitCode);
            Assert.Equal(command, exited.Status.GameCommand);
            Assert.Equal(GameLogPath, exited.Status.GameLogPath);
            Assert.Contains("134", exited.ProgressMessage);
            Assert.Contains(GameLogPath, exited.ProgressMessage);
            Assert.Contains("134", LogText(ports));
            Assert.Contains("exit", LogText(ports).ToLowerInvariant());
            Assert.True(exited.IsEnabled(LauncherAction.Play));
            Assert.True(exited.IsEnabled(LauncherAction.Update));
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
            Assert.False(duplicate.IsEnabled(LauncherAction.Play));
            Assert.False(duplicate.IsEnabled(LauncherAction.Update));
            Assert.Contains("running", duplicate.WhyDisabled(LauncherAction.Update).ToLowerInvariant());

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
            Assert.False(missing.IsEnabled(LauncherAction.Play));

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
