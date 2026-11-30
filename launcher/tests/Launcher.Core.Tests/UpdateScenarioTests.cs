using System;
using System.Collections.Generic;
using System.Threading;
using Launcher.Core.Ports;
using Xunit;

namespace Launcher.Core.Tests
{
    // Safe update is observed only through LauncherCore and fake ports. Each
    // scenario names the co-developer's situation and asserts which actions are
    // enabled, what the window reports, and whether the one mutating Git port
    // operation was reached. No WinForms layout or private methods are involved.
    public sealed class UpdateScenarioTests
    {
        private const string RepositoryPath = @"C:\Projects\rpg-godot";
        private const string LogPath =
            @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\launcher.log";
        private const string ValidUrl =
            "https://github.com/godotengine/godot/releases/download/4.7.2-stable/Godot_v4.7.2-stable_win64.exe.zip";
        private const string ValidSha =
            "731980f9608d61333e5baf54a2ef17210acc7a538446c0cb9969f002aca1e953";
        private const long ValidSize = 86013866;
        private const string EditorExe = "Godot_v4.7.2-stable_win64.exe";
        private const string ConsoleExe = "Godot_v4.7.2-stable_win64_console.exe";

        private static string Manifest(string version)
        {
            return string.Format(
                "{{\"schemaVersion\":1,\"engineVersion\":\"{0}\",\"download\":" +
                "{{\"url\":\"{1}\",\"sha256\":\"{2}\",\"byteSize\":{3}}}," +
                "\"executables\":{{\"editor\":\"{4}\",\"console\":\"{5}\"}}}}",
                version, ValidUrl, ValidSha, ValidSize, EditorExe, ConsoleExe);
        }

        private static RepositoryInspection CleanMain()
        {
            return RepositoryInspection.Existing(
                LauncherProject.CanonicalOriginUrl, "main", true, false, 0, 1);
        }

        private static TestPorts Ports(RepositoryInspection inspection)
        {
            TestPorts ports = new TestPorts();
            ports.Git.Discovery = new GitDiscoveryResult(
                GitDiscoverySource.Path, @"C:\Tools\git.exe", "git version 2.46.0", false);
            ports.Git.Inspection = inspection;
            ports.FileSystem.LogFilePath = LogPath;
            ports.FileSystem.ManifestText = Manifest("4.7.2");
            return ports;
        }

        private static LauncherCore ReadyCore(TestPorts ports)
        {
            LauncherCore core = new LauncherCore(ports.ToPorts(), "0.0.0-test");
            core.DiscoverGit();
            LauncherFacts facts = FactBuilders.Ready();
            facts.RepositoryPath = RepositoryPath;
            facts.Branch = "main";
            facts.IsMainBranch = true;
            facts.IsWorkingTreeClean = true;
            facts.AheadBy = 0;
            facts.BehindBy = 1;
            core.ApplyFacts(facts);
            return core;
        }

        private static string LogText(TestPorts ports)
        {
            return string.Join(" ", ports.FileSystem.LogLines);
        }

        private static void AssertNoDestructiveGitOperation(TestPorts ports)
        {
            // The port exposes FastForward only, so this trace is the complete
            // set of Git commands the core could ask for. Keep the assertion
            // explicit: a future destructive operation would have to appear here.
            string trace = string.Join("|", ports.Operations);
            Assert.DoesNotContain("git-reset", trace);
            Assert.DoesNotContain("git-clean", trace);
            Assert.DoesNotContain("git-stash", trace);
            Assert.DoesNotContain("git-rebase", trace);
            Assert.DoesNotContain("git-checkout", trace);
            Assert.DoesNotContain("git-merge-commit", trace);
            Assert.DoesNotContain("force", trace);
        }

        [Fact]
        public void CleanMain_UpdateFastForwardsAndRefreshesTheStatus()
        {
            TestPorts ports = Ports(CleanMain());
            ports.Git.NextUpdateOutcome = UpdateOutcome.Updated("Fast-forwarded main from origin.");
            ports.Git.DuringFastForward = delegate
            {
                // The checkout now matches origin: nothing behind, nothing ahead.
                ports.Git.Inspection = RepositoryInspection.Existing(
                    LauncherProject.CanonicalOriginUrl, "main", true, false, 0, 0);
            };
            LauncherCore core = ReadyCore(ports);
            ProgressCapture progress = new ProgressCapture();

            LauncherSnapshot updated = core.Update(progress, CancellationToken.None);

            Assert.Equal(LauncherState.Ready, updated.State);
            Assert.Equal(1, ports.Git.FastForwardCalls);
            Assert.Equal(RepositoryPath, ports.Git.LastFastForwardPath);
            Assert.Equal((int?)0, updated.Status.BehindBy);
            Assert.Contains("Fast-forwarded main", updated.ProgressMessage);
            Assert.Contains("Fetching origin", string.Join("|", progress.Values));
            Assert.Contains("update:", LogText(ports));
            Assert.True(updated.IsEnabled(LauncherAction.Play));
            Assert.True(updated.IsEnabled(LauncherAction.Update));
            AssertNoDestructiveGitOperation(ports);
        }

        [Fact]
        public void DirtyWorkingTree_UpdateIsDisabledAndNothingIsFetched()
        {
            TestPorts ports = Ports(RepositoryInspection.Existing(
                LauncherProject.CanonicalOriginUrl, "main", false, false, 0, 1));
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot snapshot = core.Update(
                new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Ready, snapshot.State);
            Assert.Equal(0, ports.Git.FastForwardCalls);
            Assert.False(snapshot.IsEnabled(LauncherAction.Update));
            string reason = snapshot.WhyDisabled(LauncherAction.Update);
            Assert.Contains("clean", reason.ToLowerInvariant());
            Assert.Contains("GitHub Desktop", reason);
            AssertNoDestructiveGitOperation(ports);
        }

        [Fact]
        public void FeatureBranch_UpdateIsDisabledAndNothingIsFetched()
        {
            TestPorts ports = Ports(RepositoryInspection.Existing(
                LauncherProject.CanonicalOriginUrl, "feat/coastal-town", true, false, 0, 1));
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot snapshot = core.Update(
                new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Ready, snapshot.State);
            Assert.Equal(0, ports.Git.FastForwardCalls);
            Assert.False(snapshot.IsEnabled(LauncherAction.Update));
            string reason = snapshot.WhyDisabled(LauncherAction.Update);
            Assert.Contains("main branch", reason);
            Assert.Contains("GitHub Desktop", reason);
        }

        [Fact]
        public void DetachedHead_UpdateIsDisabledAndNothingIsFetched()
        {
            TestPorts ports = Ports(RepositoryInspection.Existing(
                LauncherProject.CanonicalOriginUrl, string.Empty, true, false, null, null));
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot snapshot = core.Update(
                new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Ready, snapshot.State);
            Assert.Equal(0, ports.Git.FastForwardCalls);
            Assert.False(snapshot.IsEnabled(LauncherAction.Update));
            Assert.Contains("main branch", snapshot.WhyDisabled(LauncherAction.Update));
        }

        [Fact]
        public void InProgressMerge_UpdateIsDisabledAndNothingIsFetched()
        {
            TestPorts ports = Ports(RepositoryInspection.Existing(
                LauncherProject.CanonicalOriginUrl, "main", true, true, 0, 1));
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot snapshot = core.Update(
                new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Ready, snapshot.State);
            Assert.Equal(0, ports.Git.FastForwardCalls);
            Assert.False(snapshot.IsEnabled(LauncherAction.Update));
            Assert.Contains("Git operation", snapshot.WhyDisabled(LauncherAction.Update));
        }

        [Fact]
        public void RunningGameOrEditor_UpdateIsDisabledAndNothingIsFetched()
        {
            TestPorts ports = Ports(CleanMain());
            LauncherFacts facts = FactBuilders.Ready();
            facts.RepositoryPath = RepositoryPath;
            facts.IsGameOrEditorRunning = true;
            LauncherCore core = new LauncherCore(ports.ToPorts(), "0.0.0-test");
            core.DiscoverGit();
            core.ApplyFacts(facts);

            LauncherSnapshot snapshot = core.Update(
                new ProgressCapture(), CancellationToken.None);

            Assert.Equal(0, ports.Git.FastForwardCalls);
            Assert.False(snapshot.IsEnabled(LauncherAction.Update));
            Assert.Contains("running", snapshot.WhyDisabled(LauncherAction.Update).ToLowerInvariant());
        }

        [Fact]
        public void AlreadyUpToDate_ReturnsReadyAndSaysSo()
        {
            TestPorts ports = Ports(CleanMain());
            ports.Git.NextUpdateOutcome = UpdateOutcome.UpToDate("main is already up to date.");
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot snapshot = core.Update(
                new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Ready, snapshot.State);
            Assert.Null(snapshot.Failure);
            Assert.Equal(1, ports.Git.FastForwardCalls);
            Assert.Contains("already up to date", snapshot.ProgressMessage.ToLowerInvariant());
        }

        [Fact]
        public void FailedUpdate_NamesTheStepAndPreservesTheCheckoutForRetry()
        {
            TestPorts ports = Ports(CleanMain());
            ports.Git.NextUpdateOutcome = UpdateOutcome.Failure(
                "git fetch failed (exit 128): unable to access origin");
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot failed = core.Update(
                new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Failed, failed.State);
            Assert.NotNull(failed.Failure);
            Assert.Equal("update", failed.Failure.Step);
            Assert.Contains("git fetch failed", failed.Failure.Message);
            Assert.Contains(LogPath, failed.Failure.Message);
            Assert.Contains("update:", LogText(ports));

            LauncherSnapshot retried = core.Retry();

            Assert.Equal(LauncherState.Ready, retried.State);
            Assert.Null(retried.Failure);
            Assert.Equal(RepositoryPath, retried.Status.RepositoryPath);
            Assert.Equal("main", retried.Status.Branch);
        }

        [Fact]
        public void CanceledUpdate_ReturnsToReadyWithoutAFailure()
        {
            TestPorts ports = Ports(CleanMain());
            ports.Git.NextUpdateOutcome = UpdateOutcome.Cancellation();
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot snapshot = core.Update(
                new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Ready, snapshot.State);
            Assert.Null(snapshot.Failure);
            Assert.Contains("canceled", snapshot.ProgressMessage.ToLowerInvariant());
            Assert.Contains("update: canceled", LogText(ports));
        }

        [Fact]
        public void WrongOrigin_UpdateIsRefusedBeforeAnyFetch()
        {
            TestPorts ports = Ports(RepositoryInspection.Existing(
                "https://github.com/someone/fork.git", "main", true, false, 0, 1));
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot snapshot = core.Update(
                new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Failed, snapshot.State);
            Assert.Equal("update", snapshot.Failure.Step);
            Assert.Contains("canonical", snapshot.Failure.Message);
            Assert.Equal(0, ports.Git.FastForwardCalls);
        }

        [Fact]
        public void UpdateThatPinsANewerEngine_RequiresUpgradeAndBlocksPlay()
        {
            TestPorts ports = Ports(CleanMain());
            ports.Git.NextUpdateOutcome = UpdateOutcome.Updated("Fast-forwarded main from origin.");
            ports.Git.DuringFastForward = delegate
            {
                // The updated checkout now pins Godot 4.8.0 while 4.7.2 remains
                // installed. The launcher must not launch the old runtime.
                ports.FileSystem.ManifestText = Manifest("4.8.0");
            };
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot updated = core.Update(
                new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.EngineUpgradeRequired, updated.State);
            Assert.Equal("4.8.0", updated.Status.RequiredEngineVersion);
            Assert.Equal("4.7.2", updated.Status.InstalledEngineVersion);
            Assert.False(updated.IsEnabled(LauncherAction.Play));
            Assert.False(updated.IsEnabled(LauncherAction.OpenEditor));
            Assert.True(updated.IsEnabled(LauncherAction.Setup));
            Assert.Contains("4.8.0", updated.ProgressMessage);

            LauncherSnapshot playPressed = core.Play();

            Assert.Equal(LauncherState.EngineUpgradeRequired, playPressed.State);
            Assert.Equal(0, ports.Processes.LaunchCalls);
        }

        [Fact]
        public void InstallingTheNewlyPinnedEngine_ReenablesPlayAndKeepsTheOldVersionCached()
        {
            TestPorts ports = Ports(CleanMain());
            ports.Git.NextUpdateOutcome = UpdateOutcome.Updated("Fast-forwarded main from origin.");
            ports.Git.DuringFastForward = delegate
            {
                ports.FileSystem.ManifestText = Manifest("4.8.0");
            };
            ports.Processes.EngineVersionOutput = "4.8.0.stable.official.[96d4f267e]";
            string newEnginePath = ports.FileSystem.EngineInstallPath("4.8.0");
            ports.FileSystem.ExistingDirectories.Add(newEnginePath);
            ports.FileSystem.ExistingFiles.Add(
                ports.FileSystem.EngineExecutablePath(newEnginePath, EditorExe));
            string oldEnginePath = ports.FileSystem.EngineInstallPath("4.7.2");
            LauncherCore core = ReadyCore(ports);

            LauncherSnapshot updated = core.Update(
                new ProgressCapture(), CancellationToken.None);
            Assert.Equal(LauncherState.EngineUpgradeRequired, updated.State);

            LauncherSnapshot installed = core.InstallEngine(
                new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Ready, installed.State);
            Assert.Equal("4.8.0", installed.Status.InstalledEngineVersion);
            Assert.True(installed.IsEnabled(LauncherAction.Play));
            Assert.True(installed.IsEnabled(LauncherAction.OpenEditor));
            Assert.Equal(0, ports.Http.DownloadCalls);
            Assert.DoesNotContain(oldEnginePath, string.Join("|", ports.FileSystem.DeletedDirectories));
        }

        private sealed class ProgressCapture : IProgress<string>
        {
            public readonly List<string> Values = new List<string>();

            public void Report(string value)
            {
                Values.Add(value ?? string.Empty);
            }
        }
    }
}
