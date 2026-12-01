using System;
using System.IO;
using System.Threading;
using Launcher.Core.Ports;
using Xunit;

namespace Launcher.Core.Tests
{
    // Folder choice and clone are observed only through LauncherCore and fake
    // ports. Each test describes what the co-developer sees and which command
    // the core asks Git to run; no WinForms layout or Git adapter internals.
    public sealed class CloneScenarioTests
    {
        private const string DefaultFolder = @"C:\Users\friend\Projects\rpg-godot";
        private const string ChosenFolder = @"D:\Dev\rpg-godot";
        private const string LogPath = @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\launcher.log";

        private static LauncherCore CreateCore(TestPorts ports)
        {
            LauncherCore core = new LauncherCore(ports.ToPorts(), "0.0.0-test");
            // A machine with usable Git: folder/clone scenarios start from
            // prerequisites present rather than the offline constructor state.
            core.DiscoverGit();
            return core;
        }

        private static TestPorts ConfiguredPorts()
        {
            TestPorts ports = new TestPorts();
            ports.Git.Discovery = new GitDiscoveryResult(
                GitDiscoverySource.Path, @"C:\Tools\git.exe", "git version 2.46.0", false);
            ports.FileSystem.DefaultRepositoryFolder = DefaultFolder;
            ports.FileSystem.LogFilePath = LogPath;
            ports.FileSystem.ManifestText = File.ReadAllText(
                Path.Combine(AppContext.BaseDirectory, "engine-manifest.json"));
            return ports;
        }

        [Fact]
        public void FirstRunHappyPath_ShowsSafeDefaultPersistsChoiceAndClonesCanonically()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot firstRun = core.InitializeRepositoryFolder();

            Assert.Equal(LauncherState.SetupNeeded, firstRun.State);
            Assert.Equal(DefaultFolder, firstRun.Status.RepositoryPath);
            Assert.True(firstRun.RepositoryFolderIsSuggested);
            Assert.Equal(RepositorySource.None, firstRun.RepositorySource);
            Assert.True(firstRun.IsEnabled(LauncherAction.ChooseFolder));
            Assert.True(firstRun.IsEnabled(LauncherAction.Setup));
            Assert.False(firstRun.IsEnabled(LauncherAction.Play));

            LauncherSnapshot chosen = core.ChooseRepositoryFolder(ChosenFolder);
            Assert.Equal(ChosenFolder, chosen.Status.RepositoryPath);
            Assert.False(chosen.RepositoryFolderIsSuggested);
            Assert.Equal(ChosenFolder, ports.FileSystem.LastSavedSetting);
            Assert.Equal(1, ports.FileSystem.SaveCalls);

            ProgressCapture progress = new ProgressCapture();
            LauncherSnapshot midClone = null;
            ports.Git.DuringClone = delegate { midClone = core.Snapshot; };

            LauncherSnapshot cloned = core.CloneRepository(ChosenFolder, progress, CancellationToken.None);

            Assert.Equal(LauncherState.Cloning, midClone.State);
            Assert.False(midClone.IsEnabled(LauncherAction.Setup));
            Assert.True(midClone.IsEnabled(LauncherAction.Diagnostics));
            Assert.Contains("Clon", midClone.Reason);

            Assert.Equal(1, ports.Git.CloneCalls);
            GitCloneRequest request = ports.Git.LastCloneRequest;
            Assert.Equal(LauncherProject.CanonicalOriginUrl, request.Origin);
            Assert.Equal(ChosenFolder, request.Destination);
            Assert.True(request.DisableTerminalPrompts);
            Assert.True(request.DisableLineEndingConversion);

            Assert.Contains("Receiving objects", string.Join("|", progress.Messages));
            Assert.Contains("Receiving objects", midClone.ProgressMessage);
            Assert.Equal("Clone complete.", cloned.ProgressMessage);
            Assert.Equal(RepositorySource.Cloned, cloned.RepositorySource);
            Assert.Equal(ChosenFolder, cloned.Status.RepositoryPath);
            Assert.Null(cloned.Failure);
            // The engine is owned by a later ticket: a clean clone still needs setup.
            Assert.Equal(LauncherState.SetupNeeded, cloned.State);
            Assert.True(cloned.IsEnabled(LauncherAction.Setup));
            Assert.Contains("clone", string.Join(" ", ports.FileSystem.LogLines).ToLowerInvariant());
        }

        [Fact]
        public void ExistingCanonicalClone_IsReusedWithoutCloningOrOverwriting()
        {
            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.SettingValue = ChosenFolder;
            ports.FileSystem.ExistingDirectories.Add(ChosenFolder);
            ports.FileSystem.NonEmptyDirectories.Add(ChosenFolder);
            ports.Git.Inspection = RepositoryInspection.Existing(
                LauncherProject.CanonicalOriginUrl, "main", true, false);
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot restored = core.InitializeRepositoryFolder();
            Assert.Equal(ChosenFolder, restored.Status.RepositoryPath);
            Assert.False(restored.RepositoryFolderIsSuggested);

            LauncherSnapshot result = core.CloneRepository(
                ChosenFolder, new ProgressCapture(), CancellationToken.None);

            Assert.Equal(RepositorySource.Reused, result.RepositorySource);
            Assert.Equal(0, ports.Git.CloneCalls);
            Assert.Equal(1, ports.Git.InspectCalls);
            Assert.Equal(ChosenFolder, result.Status.RepositoryPath);
            Assert.Equal("main", result.Status.Branch);
            Assert.Null(result.Failure);
            Assert.Equal(LauncherState.SetupNeeded, result.State);
            Assert.Contains("reused", string.Join(" ", ports.FileSystem.LogLines).ToLowerInvariant());
        }

        [Fact]
        public void ExistingCanonicalCloneWithoutManifest_IsRejectedAsIncomplete()
        {
            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.ManifestText = null;
            ports.FileSystem.ExistingDirectories.Add(ChosenFolder);
            ports.FileSystem.NonEmptyDirectories.Add(ChosenFolder);
            ports.Git.Inspection = RepositoryInspection.Existing(
                LauncherProject.CanonicalOriginUrl, "main", true, false);
            LauncherCore core = CreateCore(ports);
            core.InitializeRepositoryFolder();

            LauncherSnapshot result = core.CloneRepository(
                ChosenFolder, new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Failed, result.State);
            Assert.Equal("repository-check", result.Failure.Step);
            Assert.Contains("incomplete", result.Failure.Message.ToLowerInvariant());
            Assert.Contains("engine-manifest.json", result.Failure.Message);
            Assert.Equal(0, ports.Git.CloneCalls);
            Assert.Equal(RepositorySource.None, result.RepositorySource);
        }

        [Fact]
        public void NonEmptyNonRepositoryFolder_IsRefusedWithoutTouchingUnrelatedFiles()
        {
            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.SettingValue = ChosenFolder;
            ports.FileSystem.ExistingDirectories.Add(ChosenFolder);
            ports.FileSystem.NonEmptyDirectories.Add(ChosenFolder);
            ports.Git.Inspection = RepositoryInspection.NotRepository();
            LauncherCore core = CreateCore(ports);
            core.InitializeRepositoryFolder();

            LauncherSnapshot result = core.CloneRepository(
                ChosenFolder, new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Failed, result.State);
            Assert.Equal("repository-check", result.Failure.Step);
            Assert.Contains("not a Git repository", result.Failure.Message);
            Assert.Contains("unrelated files", result.Failure.Message);
            Assert.Contains(LogPath, result.Failure.Message);
            Assert.Equal(RepositorySource.None, result.RepositorySource);
            Assert.Equal(0, ports.Git.CloneCalls);
            Assert.Equal(0, ports.FileSystem.SaveCalls);
            Assert.False(result.IsEnabled(LauncherAction.Play));
            Assert.True(result.IsEnabled(LauncherAction.Setup));
            Assert.True(result.IsEnabled(LauncherAction.Diagnostics));
            Assert.Contains("Retry", result.Reason);
        }

        [Fact]
        public void ExistingRepositoryWithWrongOrigin_IsRefusedWithoutCloning()
        {
            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.ExistingDirectories.Add(ChosenFolder);
            ports.FileSystem.NonEmptyDirectories.Add(ChosenFolder);
            ports.Git.Inspection = RepositoryInspection.Existing(
                "https://github.com/someone-else/rpg-godot.git", "main", true, false);
            LauncherCore core = CreateCore(ports);
            core.InitializeRepositoryFolder();

            LauncherSnapshot result = core.CloneRepository(
                ChosenFolder, new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Failed, result.State);
            Assert.Equal("repository-check", result.Failure.Step);
            Assert.Contains("origin", result.Failure.Message.ToLowerInvariant());
            Assert.Equal(0, ports.Git.CloneCalls);
        }

        [Fact]
        public void CloneFailure_NamesTheStepPointsToTheLogAndCanBeRetried()
        {
            TestPorts ports = ConfiguredPorts();
            ports.Git.NextCloneOutcome = OperationOutcome.Failure(
                "fatal: unable to access the repository: Could not resolve host");
            LauncherCore core = CreateCore(ports);
            core.InitializeRepositoryFolder();
            ProgressCapture progress = new ProgressCapture();

            LauncherSnapshot failed = core.CloneRepository(
                ChosenFolder, progress, CancellationToken.None);

            Assert.Equal(LauncherState.Failed, failed.State);
            Assert.Equal("clone", failed.Failure.Step);
            Assert.Contains("Could not resolve host", failed.Failure.Message);
            Assert.Contains(LogPath, failed.Failure.Message);
            Assert.Contains("Cloning into", string.Join("|", progress.Messages));
            Assert.False(failed.IsEnabled(LauncherAction.Play));
            Assert.True(failed.IsEnabled(LauncherAction.Setup));
            Assert.Contains("Retry", failed.Reason);
            Assert.Contains(ChosenFolder, ports.FileSystem.DeletedDirectories);
            Assert.Equal(LauncherState.SetupNeeded, core.Retry().State);

            ports.Git.NextCloneOutcome = OperationOutcome.Success("done");
            LauncherSnapshot recovered = core.CloneRepository(
                ChosenFolder, new ProgressCapture(), CancellationToken.None);

            Assert.Equal(RepositorySource.Cloned, recovered.RepositorySource);
            Assert.Null(recovered.Failure);
            Assert.Equal(2, ports.Git.CloneCalls);
        }

        [Fact]
        public void CanceledClone_ReturnsToSetupWithoutLeavingAFailure()
        {
            TestPorts ports = ConfiguredPorts();
            CancellationTokenSource cancellation = new CancellationTokenSource();
            ports.Git.NextCloneOutcome = OperationOutcome.Cancellation("Clone canceled.");
            ports.Git.DuringClone = delegate { cancellation.Cancel(); };
            LauncherCore core = CreateCore(ports);
            core.InitializeRepositoryFolder();

            LauncherSnapshot result = core.CloneRepository(
                ChosenFolder, new ProgressCapture(), cancellation.Token);

            Assert.Equal(LauncherState.SetupNeeded, result.State);
            Assert.Null(result.Failure);
            Assert.Equal(cancellation.Token, ports.Git.LastCloneToken);
            Assert.Contains("cancel", result.ProgressMessage.ToLowerInvariant());
            Assert.Equal(LauncherState.SetupNeeded, core.Snapshot.State);
            Assert.Contains(ChosenFolder, ports.FileSystem.DeletedDirectories);
        }

        [Fact]
        public void CorruptOrMissingSettings_FallBackToTheSafeDefault()
        {
            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.SettingThrows = true;
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot corrupt = core.InitializeRepositoryFolder();

            Assert.Equal(DefaultFolder, corrupt.Status.RepositoryPath);
            Assert.True(corrupt.RepositoryFolderIsSuggested);
            Assert.Null(corrupt.Failure);
            Assert.False(corrupt.IsEnabled(LauncherAction.Play));

            TestPorts other = ConfiguredPorts();
            other.FileSystem.SettingValue = "not-a-path";
            LauncherSnapshot malformed = CreateCore(other).InitializeRepositoryFolder();
            Assert.Equal(DefaultFolder, malformed.Status.RepositoryPath);
            Assert.True(malformed.RepositoryFolderIsSuggested);
        }

        private sealed class ProgressCapture : IProgress<string>
        {
            public readonly System.Collections.Generic.List<string> Messages =
                new System.Collections.Generic.List<string>();

            public void Report(string value)
            {
                Messages.Add(value);
            }
        }
    }
}
