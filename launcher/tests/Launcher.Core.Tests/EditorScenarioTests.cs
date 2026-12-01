using Launcher.Core.Ports;
using Xunit;
using static Launcher.Core.Tests.TestFixtures;

namespace Launcher.Core.Tests
{
    // Open Editor and launcher-owned process tracking are observed only through
    // LauncherCore and fake ports. Each scenario names what the co-developer
    // sees: the exact editor command, actions blocked while a launcher-started
    // game or editor is alive, and the state after the window is activated. No
    // WinForms controls, private methods, or real OS processes are involved.
    public sealed class EditorScenarioTests
    {
        private static TestPorts ConfiguredPorts()
        {
            TestPorts ports = TestFixtures.ConfiguredPorts();
            ports.FileSystem.MainScene = MainScene;
            ports.FileSystem.GameLogPathValue = EditorLogPath;

            // A verified cached engine keeps these scenarios offline: setup
            // reuses it instead of downloading a second time.
            string enginePath = ports.FileSystem.EngineInstallPath(PinnedEngine);
            ports.FileSystem.ExistingDirectories.Add(enginePath);
            ports.FileSystem.ExistingFiles.Add(
                ports.FileSystem.EngineExecutablePath("4.7.2", EditorExe));
            ports.FileSystem.ExistingFiles.Add(
                ports.FileSystem.EngineExecutablePath(enginePath, EditorExe));
            ports.FileSystem.ExistingFiles.Add(
                ports.FileSystem.EngineExecutablePath(enginePath, ConsoleExe));
            return ports;
        }

        [Fact]
        public void OpenEditor_LaunchesThePinnedEditorAtTheCheckoutInEditorMode()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot opened = core.OpenEditor();

            Assert.Equal(LauncherState.Running, opened.State);
            Assert.True(opened.Status.Process.IsRunning);
            Assert.Equal(1, ports.Processes.LaunchCalls);

            GameLaunchRequest request = ports.Processes.LastLaunchRequest;
            string editor = ports.FileSystem.EngineExecutablePath(
                ports.FileSystem.EngineInstallPath(PinnedEngine), EditorExe);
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
            Assert.Equal(request.Command, opened.Status.Process.Command);
            Assert.Equal(EditorLogPath, opened.Status.Process.LogPath);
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
            Assert.False(duplicateEditor.Actions.IsEnabled(LauncherAction.Play));
            Assert.False(duplicateEditor.Actions.IsEnabled(LauncherAction.OpenEditor));
            Assert.False(duplicateEditor.Actions.IsEnabled(LauncherAction.Update));
            Assert.Contains("running", duplicateEditor.Actions.WhyDisabled(LauncherAction.Play).ToLowerInvariant());
            Assert.Contains("running", duplicateEditor.Actions.WhyDisabled(LauncherAction.OpenEditor).ToLowerInvariant());
            Assert.Contains("running", duplicateEditor.Actions.WhyDisabled(LauncherAction.Update).ToLowerInvariant());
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
            Assert.False(editorPress.Actions.IsEnabled(LauncherAction.OpenEditor));
            Assert.False(editorPress.Actions.IsEnabled(LauncherAction.Play));
            Assert.Contains("running", editorPress.Actions.WhyDisabled(LauncherAction.OpenEditor).ToLowerInvariant());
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
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Play));
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.OpenEditor));
            Assert.Contains("running", snapshot.Actions.WhyDisabled(LauncherAction.Play).ToLowerInvariant());
            Assert.Contains("running", snapshot.Actions.WhyDisabled(LauncherAction.OpenEditor).ToLowerInvariant());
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
            Assert.False(activated.Status.Process.IsRunning);
            Assert.Equal((int?)7, activated.Status.Process.ExitCode);
            Assert.Equal(command, activated.Status.Process.Command);
            Assert.Equal(EditorLogPath, activated.Status.Process.LogPath);
            Assert.Equal(1, ports.Processes.StatusChecks);
            Assert.Contains("7", activated.Setup.ProgressMessage);
            Assert.True(activated.Actions.IsEnabled(LauncherAction.Play));
            Assert.True(activated.Actions.IsEnabled(LauncherAction.OpenEditor));
            Assert.True(activated.Actions.IsEnabled(LauncherAction.Update));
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
            Assert.True(activated.Status.Process.IsRunning);
            Assert.Equal(1, ports.Processes.StatusChecks);
            Assert.Equal(1, ports.Processes.LaunchCalls);
            Assert.False(activated.Actions.IsEnabled(LauncherAction.Play));
            Assert.False(activated.Actions.IsEnabled(LauncherAction.OpenEditor));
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
    }
}
