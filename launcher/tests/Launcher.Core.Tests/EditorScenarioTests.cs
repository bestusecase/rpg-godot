using System;
using System.Threading;
using Launcher.Core.Ports;
using Xunit;

namespace Launcher.Core.Tests
{
    // Open Editor and launcher-owned process tracking are observed only through
    // LauncherCore and fake ports. Each scenario names what the co-developer
    // sees: the exact editor command, actions blocked while a launcher-started
    // game or editor is alive, and the state after the window is activated. No
    // WinForms controls, private methods, or real OS processes are involved.
    public sealed class EditorScenarioTests
    {
        private const string RepositoryPath = @"C:\Projects\rpg-godot";
        private const string LauncherLogPath =
            @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\launcher.log";
        private const string EditorLogPath =
            @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\logs\editor-test.log";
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
            ports.FileSystem.GameLogPathValue = EditorLogPath;
            ports.Processes.EngineVersionOutput = "4.7.2.stable.official.[96d4f267e]";

            // A verified cached engine keeps these scenarios offline: setup
            // reuses it instead of downloading a second time.
            string enginePath = ports.FileSystem.EngineInstallPath("4.7.2");
            ports.FileSystem.ExistingDirectories.Add(enginePath);
            ports.FileSystem.ExistingFiles.Add(
                ports.FileSystem.EngineExecutablePath("4.7.2", EditorExe));
            ports.FileSystem.ExistingFiles.Add(
                ports.FileSystem.EngineExecutablePath(enginePath, EditorExe));
            ports.FileSystem.ExistingFiles.Add(
                ports.FileSystem.EngineExecutablePath(enginePath, ConsoleExe));
            return ports;
        }

        private static LauncherCore ReadyCore(TestPorts ports)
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
        public void OpenEditor_LaunchesThePinnedEditorAtTheCheckoutInEditorMode()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot opened = core.OpenEditor();

            Assert.Equal(LauncherState.Running, opened.State);
            Assert.True(opened.Status.IsGameOrEditorRunning);
            Assert.Equal(1, ports.Processes.LaunchCalls);

            GameLaunchRequest request = ports.Processes.LastLaunchRequest;
            string editor = ports.FileSystem.EngineExecutablePath(
                ports.FileSystem.EngineInstallPath("4.7.2"), EditorExe);
            Assert.Equal(editor, request.ExecutablePath);
            Assert.Equal("--path \"" + RepositoryPath + "\" --editor", request.Arguments);
            Assert.Equal(RepositoryPath, request.WorkingDirectory);
            Assert.Equal(EditorLogPath, request.LogPath);
            Assert.Equal(editor + " " + request.Arguments, request.Command);

            // The editor executable is verified before it runs, the main scene
            // is never read, and no setup work is repeated on a one-click press.
            Assert.Contains(editor, string.Join("|", ports.Processes.VersionChecks));
            Assert.DoesNotContain("read-main-scene", string.Join("|", ports.Operations));
            Assert.DoesNotContain(MainScene, request.Command);
            Assert.DoesNotContain("download", string.Join("|", ports.Operations));
            Assert.Equal(0, ports.Git.CloneCalls);
            Assert.Equal(request.Command, opened.Status.GameCommand);
            Assert.Equal(EditorLogPath, opened.Status.GameLogPath);
            Assert.Contains(request.Command, LogText(ports));
        }

        [Fact]
        public void WhileTheEditorRuns_PlayEditorAndUpdateAreDisabledAndPressingAgainLaunchesNothing()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot running = core.OpenEditor();
            LauncherSnapshot duplicateEditor = core.OpenEditor();
            LauncherSnapshot duplicatePlay = core.Play();

            Assert.Equal(LauncherState.Running, running.State);
            Assert.Equal(1, ports.Processes.LaunchCalls);
            Assert.Equal(LauncherState.Running, duplicateEditor.State);
            Assert.Equal(LauncherState.Running, duplicatePlay.State);
            Assert.Equal(1, ports.Processes.LaunchCalls);
            Assert.False(duplicateEditor.IsEnabled(LauncherAction.Play));
            Assert.False(duplicateEditor.IsEnabled(LauncherAction.OpenEditor));
            Assert.False(duplicateEditor.IsEnabled(LauncherAction.Update));
            Assert.Contains("running", duplicateEditor.WhyDisabled(LauncherAction.Play).ToLowerInvariant());
            Assert.Contains("running", duplicateEditor.WhyDisabled(LauncherAction.OpenEditor).ToLowerInvariant());
            Assert.Contains("running", duplicateEditor.WhyDisabled(LauncherAction.Update).ToLowerInvariant());
        }

        [Fact]
        public void WhileTheGameRuns_OpenEditorIsDisabledAndPressingItLaunchesNothing()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot playing = core.Play();
            LauncherSnapshot editorPress = core.OpenEditor();

            Assert.Equal(LauncherState.Running, playing.State);
            Assert.Equal(LauncherState.Running, editorPress.State);
            Assert.Equal(1, ports.Processes.LaunchCalls);
            Assert.Contains(ConsoleExe, ports.Processes.LastLaunchRequest.ExecutablePath);
            Assert.DoesNotContain(EditorExe, ports.Processes.LastLaunchRequest.ExecutablePath);
            Assert.False(editorPress.IsEnabled(LauncherAction.OpenEditor));
            Assert.False(editorPress.IsEnabled(LauncherAction.Play));
            Assert.Contains("running", editorPress.WhyDisabled(LauncherAction.OpenEditor).ToLowerInvariant());
        }

        [Fact]
        public void AReportedRunningProcess_DisablesBothLaunchActionsEvenInTheReadyState()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = new LauncherCore(ports.ToPorts(), "0.0.0-test");
            LauncherFacts facts = FactBuilders.Ready();
            facts.IsGameOrEditorRunning = true;

            LauncherSnapshot snapshot = core.ApplyFacts(facts);

            Assert.Equal(LauncherState.Ready, snapshot.State);
            Assert.False(snapshot.IsEnabled(LauncherAction.Play));
            Assert.False(snapshot.IsEnabled(LauncherAction.OpenEditor));
            Assert.Contains("running", snapshot.WhyDisabled(LauncherAction.Play).ToLowerInvariant());
            Assert.Contains("running", snapshot.WhyDisabled(LauncherAction.OpenEditor).ToLowerInvariant());
            Assert.Equal(0, ports.Processes.LaunchCalls);
        }

        [Fact]
        public void ActivationRefresh_AfterTheEditorExits_RecordsTheExitAndReenablesPlayAndEditor()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot opened = core.OpenEditor();
            string command = ports.Processes.LastLaunchRequest.Command;
            ports.Processes.GameHasExited = true;
            ports.Processes.GameExitCode = 7;

            // The window calls RefreshStatus when it is activated; that refresh
            // must observe the tracked process, not just Git state.
            LauncherSnapshot activated = core.RefreshStatus();

            Assert.Equal(LauncherState.Running, opened.State);
            Assert.Equal(LauncherState.Ready, activated.State);
            Assert.False(activated.Status.IsGameOrEditorRunning);
            Assert.Equal((int?)7, activated.Status.GameExitCode);
            Assert.Equal(command, activated.Status.GameCommand);
            Assert.Equal(EditorLogPath, activated.Status.GameLogPath);
            Assert.Equal(1, ports.Processes.StatusChecks);
            Assert.Contains("7", activated.ProgressMessage);
            Assert.True(activated.IsEnabled(LauncherAction.Play));
            Assert.True(activated.IsEnabled(LauncherAction.OpenEditor));
            Assert.True(activated.IsEnabled(LauncherAction.Update));
            Assert.Contains("7", LogText(ports));
        }

        [Fact]
        public void ActivationRefresh_WhileTheEditorStillRuns_KeepsBothLaunchActionsDisabled()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = ReadyCore(ports);
            core.OpenEditor();

            LauncherSnapshot activated = core.RefreshStatus();

            Assert.Equal(LauncherState.Running, activated.State);
            Assert.True(activated.Status.IsGameOrEditorRunning);
            Assert.Equal(1, ports.Processes.StatusChecks);
            Assert.Equal(1, ports.Processes.LaunchCalls);
            Assert.False(activated.IsEnabled(LauncherAction.Play));
            Assert.False(activated.IsEnabled(LauncherAction.OpenEditor));
        }

        [Fact]
        public void ActivationRefresh_WithNoLauncherOwnedProcess_DoesNotPollProcessesOrStartOne()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot activated = core.RefreshStatus();

            Assert.Equal(LauncherState.Ready, activated.State);
            Assert.Equal(0, ports.Processes.StatusChecks);
            Assert.Equal(0, ports.Processes.LaunchCalls);
        }

        private sealed class ProgressCapture : IProgress<string>
        {
            public void Report(string value)
            {
            }
        }
    }
}
