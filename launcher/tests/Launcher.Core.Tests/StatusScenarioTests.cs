using System;
using System.IO;
using Launcher.Core.Ports;
using Xunit;

namespace Launcher.Core.Tests
{
    // Status, disabled reasons, Open Folder, and reactivation refresh are
    // observed only through LauncherCore and fake ports. Each scenario names a
    // user-visible situation; no WinForms layout, private method, or adapter
    // internals are involved.
    public sealed class StatusScenarioTests
    {
        private const string RepositoryPath = @"C:\Projects\rpg-godot";

        private static LauncherCore CreateCore(TestPorts ports)
        {
            return new LauncherCore(ports.ToPorts(), "0.0.0-test");
        }

        private static string CommittedManifest()
        {
            return File.ReadAllText(
                Path.Combine(AppContext.BaseDirectory, "engine-manifest.json"));
        }

        private static string Label(LauncherAction action)
        {
            switch (action)
            {
                case LauncherAction.ChooseFolder: return "Change folder";
                case LauncherAction.Setup: return "Setup";
                case LauncherAction.Play: return "Play";
                case LauncherAction.OpenEditor: return "Open Editor";
                case LauncherAction.Update: return "Update";
                case LauncherAction.OpenFolder: return "Open Folder";
                case LauncherAction.Diagnostics: return "Diagnostics";
                default: return action.ToString();
            }
        }

        private static void AssertEveryDisabledActionExplainsItself(LauncherSnapshot snapshot)
        {
            foreach (LauncherAction action in Enum.GetValues(typeof(LauncherAction)))
            {
                if (snapshot.Actions.IsEnabled(action))
                {
                    Assert.Null(snapshot.Actions.WhyDisabled(action));
                    continue;
                }

                string reason = snapshot.Actions.WhyDisabled(action);
                Assert.False(string.IsNullOrWhiteSpace(reason),
                    "No reason for disabled action " + action + " in " + snapshot.State);
                Assert.Contains(Label(action), reason);
            }
        }

        [Fact]
        public void ReadyStatus_ShowsBranchDirtyStateTrackingEngineVersionsPathAndLauncherVersion()
        {
            LauncherFacts facts = FactBuilders.Ready();
            facts.Branch = "feat/coastal-town";
            facts.IsMainBranch = false;
            facts.IsWorkingTreeClean = false;
            facts.AheadBy = 2;
            facts.BehindBy = 1;
            facts.RepositoryPath = RepositoryPath;
            facts.InstalledEngineVersion = "4.7.2";
            facts.RequiredEngineVersion = "4.7.2";

            LauncherSnapshot snapshot = CreateCore(new TestPorts()).ApplyFacts(facts);

            Assert.Equal(LauncherState.Ready, snapshot.State);
            Assert.Equal("feat/coastal-town", snapshot.Status.Checkout.Branch);
            Assert.False(snapshot.Status.Checkout.IsWorkingTreeClean);
            Assert.True(snapshot.Status.Checkout.HasAheadBehind);
            Assert.Equal(2, snapshot.Status.Checkout.AheadBy.Value);
            Assert.Equal(1, snapshot.Status.Checkout.BehindBy.Value);
            Assert.Equal("4.7.2", snapshot.Status.Engine.InstalledVersion);
            Assert.Equal("4.7.2", snapshot.Status.Engine.RequiredVersion);
            Assert.Equal(RepositoryPath, snapshot.Status.Checkout.RepositoryPath);
            Assert.Equal("0.0.0-test", snapshot.LauncherVersion);
        }

        [Fact]
        public void NoUpstreamStatus_ReportsTrackingAsUnavailable()
        {
            LauncherFacts facts = FactBuilders.Ready();
            facts.AheadBy = null;
            facts.BehindBy = null;
            LauncherCore core = CreateCore(new TestPorts());

            LauncherSnapshot snapshot = core.ApplyFacts(facts);

            Assert.False(snapshot.Status.Checkout.HasAheadBehind);
            Assert.Null(snapshot.Status.Checkout.AheadBy);
            Assert.Null(snapshot.Status.Checkout.BehindBy);
        }

        [Fact]
        public void EveryDisabledAction_HasAUserFacingReasonInEveryState()
        {
            LauncherCore core = CreateCore(new TestPorts());

            AssertEveryDisabledActionExplainsItself(core.ApplyFacts(FactBuilders.MissingPrerequisites()));
            AssertEveryDisabledActionExplainsItself(core.ApplyFacts(FactBuilders.SetupNeeded()));
            AssertEveryDisabledActionExplainsItself(core.ApplyFacts(FactBuilders.Ready()));
            AssertEveryDisabledActionExplainsItself(core.ApplyFacts(FactBuilders.NewerEngineRequired()));

            core.ApplyFacts(FactBuilders.SetupNeeded());
            AssertEveryDisabledActionExplainsItself(core.BeginClone());
            AssertEveryDisabledActionExplainsItself(core.BeginEngineInstall());
            core.ApplyFacts(FactBuilders.Ready());
            AssertEveryDisabledActionExplainsItself(core.BeginUpdateCheck());
            AssertEveryDisabledActionExplainsItself(core.BeginLaunch());
            AssertEveryDisabledActionExplainsItself(core.MarkRunning());
            AssertEveryDisabledActionExplainsItself(core.ReportFailure("clone", "network unavailable"));
        }

        [Fact]
        public void DirtyMain_KeepsTheSpecificUpdateReasonInsteadOfTheGenericStateReason()
        {
            LauncherFacts facts = FactBuilders.Ready();
            facts.IsWorkingTreeClean = false;
            LauncherCore core = CreateCore(new TestPorts());

            LauncherSnapshot snapshot = core.ApplyFacts(facts);

            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Update));
            string reason = snapshot.Actions.WhyDisabled(LauncherAction.Update);
            Assert.Contains("Update", reason);
            Assert.Contains("clean", reason.ToLowerInvariant());
            Assert.DoesNotContain("Update is disabled. The project is ready", reason);
        }

        [Fact]
        public void OpenFolder_OpensTheRepositoryPathOnlyWhileTheActionIsEnabled()
        {
            TestPorts ports = new TestPorts();
            LauncherCore core = CreateCore(ports);
            core.ApplyFacts(FactBuilders.Ready());

            LauncherSnapshot opened = core.OpenFolder();

            Assert.Equal(1, ports.Shell.OpenFolderCalls);
            Assert.Equal(RepositoryPath, ports.Shell.LastOpenedFolder);
            Assert.Equal(LauncherState.Ready, opened.State);
            Assert.Null(opened.Failure);
            Assert.Contains("open-folder", string.Join("|", ports.Operations));

            core.ApplyFacts(FactBuilders.SetupNeeded());
            LauncherSnapshot blocked = core.OpenFolder();

            Assert.Equal(1, ports.Shell.OpenFolderCalls);
            Assert.False(blocked.Actions.IsEnabled(LauncherAction.OpenFolder));
            Assert.False(string.IsNullOrWhiteSpace(blocked.Actions.WhyDisabled(LauncherAction.OpenFolder)));
        }

        [Fact]
        public void OpenFolderFailure_NamesTheStepAndKeepsTheStatusVisible()
        {
            TestPorts ports = new TestPorts();
            ports.Shell.OpenFolderThrows = true;
            LauncherCore core = CreateCore(ports);
            core.ApplyFacts(FactBuilders.Ready());

            LauncherSnapshot failed = core.OpenFolder();

            Assert.Equal(LauncherState.Failed, failed.State);
            Assert.Equal("open-folder", failed.Failure.Step);
            Assert.Contains("Could not open", failed.Failure.Message);
            Assert.Equal(RepositoryPath, failed.Status.Checkout.RepositoryPath);
            Assert.True(failed.Actions.IsEnabled(LauncherAction.Diagnostics));
        }

        [Fact]
        public void ReactivationRefresh_ReadsBranchDirtyStateAndTrackingFromTheGitPort()
        {
            TestPorts ports = new TestPorts();
            LauncherCore core = CreateCore(ports);
            LauncherFacts facts = FactBuilders.Ready();
            facts.AheadBy = null;
            facts.BehindBy = null;
            core.ApplyFacts(facts);
            ports.FileSystem.ManifestText = CommittedManifest();
            ports.Git.Inspection = RepositoryInspection.Existing(
                LauncherProject.CanonicalOriginUrl, "feat/coastal-town", false, false, 3, 2);

            LauncherSnapshot refreshed = core.RefreshStatus();

            Assert.Equal(LauncherState.Ready, refreshed.State);
            Assert.Equal("feat/coastal-town", refreshed.Status.Checkout.Branch);
            Assert.False(refreshed.Status.Checkout.IsWorkingTreeClean);
            Assert.Equal(3, refreshed.Status.Checkout.AheadBy.Value);
            Assert.Equal(2, refreshed.Status.Checkout.BehindBy.Value);
            Assert.Equal(1, ports.Git.InspectCalls);
            Assert.Equal(RepositoryPath, ports.Git.LastInspectedPath);
            Assert.Equal(0, ports.Git.CloneCalls);
            Assert.Equal(0, ports.Http.DownloadCalls);
            Assert.Contains("repository-inspect", string.Join("|", ports.Operations));
            Assert.False(refreshed.Actions.IsEnabled(LauncherAction.Update));
            Assert.Contains("main", refreshed.Actions.WhyDisabled(LauncherAction.Update));
        }

        [Fact]
        public void ReactivationRefresh_RereadsManifestAndSurfacesNewEnginePin()
        {
            TestPorts ports = new TestPorts();
            LauncherCore core = CreateCore(ports);
            core.ApplyFacts(FactBuilders.Ready());
            ports.FileSystem.ManifestText = CommittedManifest().Replace(
                "\"engineVersion\": \"4.7.2\"",
                "\"engineVersion\": \"4.8.0\"");
            ports.Git.Inspection = RepositoryInspection.Existing(
                LauncherProject.CanonicalOriginUrl, "main", true, false, 0, 0);

            LauncherSnapshot refreshed = core.RefreshStatus();

            Assert.Equal(LauncherState.EngineUpgradeRequired, refreshed.State);
            Assert.Equal("4.8.0", refreshed.Status.Engine.RequiredVersion);
            Assert.Equal("4.7.2", refreshed.Status.Engine.InstalledVersion);
            Assert.True(refreshed.Actions.IsEnabled(LauncherAction.Setup));
            Assert.False(refreshed.Actions.IsEnabled(LauncherAction.Play));
            Assert.Contains("newer", refreshed.Actions.Reason.ToLowerInvariant());
        }

        [Fact]
        public void SetupNeededWithExistingCheckout_StillOffersOpenFolder()
        {
            LauncherFacts facts = FactBuilders.SetupNeeded();
            facts.RepositoryReady = true;
            facts.RepositoryPath = RepositoryPath;
            LauncherCore core = CreateCore(new TestPorts());

            LauncherSnapshot snapshot = core.ApplyFacts(facts);

            Assert.Equal(LauncherState.SetupNeeded, snapshot.State);
            Assert.True(snapshot.Actions.IsEnabled(LauncherAction.OpenFolder));
            Assert.True(snapshot.Actions.IsEnabled(LauncherAction.Setup));
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Play));
        }

        [Fact]
        public void ReactivationRefresh_WithNoUsableRepository_DoesNotProbeGitOrChangeStatus()
        {
            TestPorts ports = new TestPorts();
            LauncherCore core = CreateCore(ports);
            LauncherSnapshot before = core.ApplyFacts(FactBuilders.SetupNeeded());

            LauncherSnapshot after = core.RefreshStatus();

            Assert.Equal(0, ports.Git.InspectCalls);
            Assert.Equal(before.State, after.State);
            Assert.Equal(before.Status.Checkout.RepositoryPath, after.Status.Checkout.RepositoryPath);
        }

        [Fact]
        public void ReactivationRefresh_KeepsInstalledEngineAndDoesNotClearAFailure()
        {
            TestPorts ports = new TestPorts();
            LauncherCore core = CreateCore(ports);
            core.ApplyFacts(FactBuilders.Ready());
            core.ReportFailure("open-folder", "explorer could not start");
            ports.Git.Inspection = RepositoryInspection.Existing(
                LauncherProject.CanonicalOriginUrl, "main", true, false, 0, 4);

            LauncherSnapshot refreshed = core.RefreshStatus();

            Assert.Equal(LauncherState.Failed, refreshed.State);
            Assert.Equal("open-folder", refreshed.Failure.Step);
            Assert.Equal("4.7.2", refreshed.Status.Engine.InstalledVersion);
            Assert.Equal("4.7.2", refreshed.Status.Engine.RequiredVersion);
            Assert.Equal(4, refreshed.Status.Checkout.BehindBy.Value);
        }
    }
}
