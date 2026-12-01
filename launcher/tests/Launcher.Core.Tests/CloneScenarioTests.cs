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
            Assert.Equal(DefaultFolder, firstRun.Status.Checkout.RepositoryPath);
            Assert.True(firstRun.Setup.FolderIsSuggested);
            Assert.Equal(RepositorySource.None, firstRun.Setup.Source);
            Assert.True(firstRun.Actions.IsEnabled(LauncherAction.ChooseFolder));
            Assert.True(firstRun.Actions.IsEnabled(LauncherAction.Setup));
            Assert.False(firstRun.Actions.IsEnabled(LauncherAction.Play));

            LauncherSnapshot chosen = core.ChooseRepositoryFolder(ChosenFolder);
            Assert.Equal(ChosenFolder, chosen.Status.Checkout.RepositoryPath);
            Assert.False(chosen.Setup.FolderIsSuggested);
            Assert.Equal(ChosenFolder, ports.FileSystem.LastSavedSetting);
            Assert.Equal(1, ports.FileSystem.SaveCalls);

            ProgressCapture progress = new ProgressCapture();
            LauncherSnapshot midClone = null;
            ports.Git.DuringClone = delegate { midClone = core.Snapshot; };

            LauncherSnapshot cloned = core.CloneRepository(ChosenFolder, progress, CancellationToken.None);

            Assert.Equal(LauncherState.Cloning, midClone.State);
            Assert.False(midClone.Actions.IsEnabled(LauncherAction.Setup));
            Assert.True(midClone.Actions.IsEnabled(LauncherAction.Diagnostics));
            Assert.Contains("Clon", midClone.Actions.Reason);

            Assert.Equal(1, ports.Git.CloneCalls);
            GitCloneRequest request = ports.Git.LastCloneRequest;
            Assert.Equal(LauncherProject.CanonicalOriginUrl, request.Origin);
            Assert.Equal(ChosenFolder, request.Destination);
            Assert.True(request.DisableTerminalPrompts);
            Assert.True(request.DisableLineEndingConversion);

            Assert.Contains("Receiving objects", string.Join("|", progress.Messages));
            Assert.Contains("Receiving objects", midClone.Setup.ProgressMessage);
            Assert.Equal("Clone complete.", cloned.Setup.ProgressMessage);
            Assert.Equal(RepositorySource.Cloned, cloned.Setup.Source);
            Assert.Equal(ChosenFolder, cloned.Status.Checkout.RepositoryPath);
            Assert.Null(cloned.Failure);
            // The engine is owned by a later ticket: a clean clone still needs setup.
            Assert.Equal(LauncherState.SetupNeeded, cloned.State);
            Assert.True(cloned.Actions.IsEnabled(LauncherAction.Setup));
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
            Assert.Equal(ChosenFolder, restored.Status.Checkout.RepositoryPath);
            Assert.False(restored.Setup.FolderIsSuggested);

            LauncherSnapshot result = core.CloneRepository(
                ChosenFolder, new ProgressCapture(), CancellationToken.None);

            Assert.Equal(RepositorySource.Reused, result.Setup.Source);
            Assert.Equal(0, ports.Git.CloneCalls);
            Assert.Equal(1, ports.Git.InspectCalls);
            Assert.Equal(ChosenFolder, result.Status.Checkout.RepositoryPath);
            Assert.Equal("main", result.Status.Checkout.Branch);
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
            Assert.Equal(RepositorySource.None, result.Setup.Source);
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
            Assert.Equal(RepositorySource.None, result.Setup.Source);
            Assert.Equal(0, ports.Git.CloneCalls);
            Assert.Equal(0, ports.FileSystem.SaveCalls);
            Assert.False(result.Actions.IsEnabled(LauncherAction.Play));
            Assert.True(result.Actions.IsEnabled(LauncherAction.Setup));
            Assert.True(result.Actions.IsEnabled(LauncherAction.Diagnostics));
            Assert.Contains("Retry", result.Actions.Reason);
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
            Assert.False(failed.Actions.IsEnabled(LauncherAction.Play));
            Assert.True(failed.Actions.IsEnabled(LauncherAction.Setup));
            Assert.Contains("Retry", failed.Actions.Reason);
            Assert.Contains(ChosenFolder, ports.FileSystem.DeletedDirectories);
            Assert.Equal(LauncherState.SetupNeeded, core.Retry().State);

            ports.Git.NextCloneOutcome = OperationOutcome.Success("done");
            LauncherSnapshot recovered = core.CloneRepository(
                ChosenFolder, new ProgressCapture(), CancellationToken.None);

            Assert.Equal(RepositorySource.Cloned, recovered.Setup.Source);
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
            Assert.Contains("cancel", result.Setup.ProgressMessage.ToLowerInvariant());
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

            Assert.Equal(DefaultFolder, corrupt.Status.Checkout.RepositoryPath);
            Assert.True(corrupt.Setup.FolderIsSuggested);
            Assert.Null(corrupt.Failure);
            Assert.False(corrupt.Actions.IsEnabled(LauncherAction.Play));

            TestPorts other = ConfiguredPorts();
            other.FileSystem.SettingValue = "not-a-path";
            LauncherSnapshot malformed = CreateCore(other).InitializeRepositoryFolder();
            Assert.Equal(DefaultFolder, malformed.Status.Checkout.RepositoryPath);
            Assert.True(malformed.Setup.FolderIsSuggested);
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
