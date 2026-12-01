using Xunit;

namespace Launcher.Core.Tests
{
    // Scenario-style tests: each name states a user-visible situation, and each
    // assertion goes through the LauncherCore facade with fake ports. No WinForms
    // layout, no private methods, no adapter internals.
    public sealed class LauncherCoreScenarioTests
    {
        private static LauncherCore CreateCore()
        {
            return new LauncherCore(new TestPorts().ToPorts(), "0.0.0-test");
        }

        private static string ActionNames(LauncherSnapshot snapshot)
        {
            string[] names = new string[snapshot.Actions.EnabledActions.Count];
            for (int i = 0; i < names.Length; i++)
            {
                names[i] = snapshot.Actions.EnabledActions[i].ToString();
            }
            return string.Join(",", names);
        }

        [Fact]
        public void FirstRunWithoutGit_ReportsPrerequisitesMissingAndOnlyOffersDiagnostics()
        {
            LauncherCore core = CreateCore();

            LauncherSnapshot snapshot = core.ApplyFacts(FactBuilders.MissingPrerequisites());

            Assert.Equal(LauncherState.PrerequisitesMissing, snapshot.State);
            Assert.Equal("Diagnostics", ActionNames(snapshot));
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Setup));
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Play));
            Assert.Contains("Git", snapshot.Actions.Reason);
            Assert.Contains("Godot 4.7.2", snapshot.Actions.Reason);
            Assert.Contains("86 MB", snapshot.Actions.Reason);
        }

        [Fact]
        public void GitPresentButNoCheckout_EnablesSetupAndBlocksPlay()
        {
            LauncherCore core = CreateCore();

            LauncherSnapshot snapshot = core.ApplyFacts(FactBuilders.SetupNeeded());

            Assert.Equal(LauncherState.SetupNeeded, snapshot.State);
            Assert.True(snapshot.Actions.IsEnabled(LauncherAction.Setup));
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Play));
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Update));
            Assert.Contains("Setup", snapshot.Actions.Reason);
        }

        [Fact]
        public void CheckoutPresentButEngineNotInstalled_StillRequiresSetup()
        {
            LauncherFacts facts = FactBuilders.Ready();
            facts.EngineInstalled = false;
            facts.EngineMatchesRequired = false;
            facts.InstalledEngineVersion = string.Empty;
            LauncherCore core = CreateCore();

            LauncherSnapshot snapshot = core.ApplyFacts(facts);

            Assert.Equal(LauncherState.SetupNeeded, snapshot.State);
            Assert.True(snapshot.Actions.IsEnabled(LauncherAction.Setup));
        }

        [Fact]
        public void ManifestRequiresNewerEngine_ReportsUpgradeRequiredAndBlocksPlay()
        {
            LauncherCore core = CreateCore();

            LauncherSnapshot snapshot = core.ApplyFacts(FactBuilders.NewerEngineRequired());

            Assert.Equal(LauncherState.EngineUpgradeRequired, snapshot.State);
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Play));
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.OpenEditor));
            Assert.True(snapshot.Actions.IsEnabled(LauncherAction.Setup));
            Assert.Contains("newer", snapshot.Actions.Reason.ToLowerInvariant());
        }

        [Fact]
        public void ReadyCleanMain_EnablesAllFourPrimaryActions()
        {
            LauncherCore core = CreateCore();

            LauncherSnapshot snapshot = core.ApplyFacts(FactBuilders.Ready());

            Assert.Equal(LauncherState.Ready, snapshot.State);
            Assert.True(snapshot.Actions.IsEnabled(LauncherAction.Play));
            Assert.True(snapshot.Actions.IsEnabled(LauncherAction.OpenEditor));
            Assert.True(snapshot.Actions.IsEnabled(LauncherAction.Update));
            Assert.True(snapshot.Actions.IsEnabled(LauncherAction.OpenFolder));
            Assert.Equal("main", snapshot.Status.Checkout.Branch);
            Assert.Equal("4.7.2", snapshot.Status.Engine.InstalledVersion);
        }

        [Fact]
        public void DirtyWorkingTree_DisablesUpdateAndExplainsWhy()
        {
            LauncherFacts facts = FactBuilders.Ready();
            facts.IsWorkingTreeClean = false;
            LauncherCore core = CreateCore();
            core.ApplyFacts(facts);

            LauncherSnapshot snapshot = core.Snapshot;

            Assert.Equal(LauncherState.Ready, snapshot.State);
            Assert.True(snapshot.Actions.IsEnabled(LauncherAction.Play));
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Update));
            Assert.Contains("clean", snapshot.Actions.WhyDisabled(LauncherAction.Update).ToLowerInvariant());
        }

        [Fact]
        public void FeatureBranch_DisablesUpdateAndPointsAtMain()
        {
            LauncherFacts facts = FactBuilders.Ready();
            facts.IsMainBranch = false;
            facts.Branch = "feat/my-change";
            LauncherCore core = CreateCore();
            core.ApplyFacts(facts);

            LauncherSnapshot snapshot = core.Snapshot;

            Assert.Equal(LauncherState.Ready, snapshot.State);
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Update));
            Assert.Contains("main", snapshot.Actions.WhyDisabled(LauncherAction.Update));
        }

        [Fact]
        public void GitOperationInProgress_DisablesUpdate()
        {
            LauncherFacts facts = FactBuilders.Ready();
            facts.IsOperationInProgress = true;
            LauncherCore core = CreateCore();
            core.ApplyFacts(facts);

            LauncherSnapshot snapshot = core.Snapshot;

            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Update));
            Assert.Contains("operation", snapshot.Actions.WhyDisabled(LauncherAction.Update).ToLowerInvariant());
            Assert.Contains("GitHub Desktop", snapshot.Actions.WhyDisabled(LauncherAction.Update));
        }

        [Fact]
        public void CloneInProgress_ReportsCloningAndWithholdsPrimaryActions()
        {
            LauncherCore core = CreateCore();
            core.ApplyFacts(FactBuilders.SetupNeeded());

            LauncherSnapshot snapshot = core.BeginClone();

            Assert.Equal(LauncherState.Cloning, snapshot.State);
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Play));
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Setup));
            Assert.True(snapshot.Actions.IsEnabled(LauncherAction.Diagnostics));
            Assert.Contains("Clon", snapshot.Actions.Reason);
        }

        [Fact]
        public void EngineInstallInProgress_ReportsInstallingEngine()
        {
            LauncherCore core = CreateCore();
            core.ApplyFacts(FactBuilders.SetupNeeded());

            LauncherSnapshot snapshot = core.BeginEngineInstall();

            Assert.Equal(LauncherState.InstallingEngine, snapshot.State);
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Play));
            Assert.Contains("engine", snapshot.Actions.Reason.ToLowerInvariant());
        }

        [Fact]
        public void UpdateCheckInProgress_ReportsCheckingForUpdates()
        {
            LauncherCore core = CreateCore();
            core.ApplyFacts(FactBuilders.Ready());

            LauncherSnapshot snapshot = core.BeginUpdateCheck();

            Assert.Equal(LauncherState.CheckingForUpdates, snapshot.State);
            Assert.False(snapshot.Actions.IsEnabled(LauncherAction.Update));
            Assert.Contains("update", snapshot.Actions.Reason.ToLowerInvariant());
        }

        [Fact]
        public void LaunchThenRun_TracksProcessBlocksUpdateAndRefusesDuplicateLaunch()
        {
            LauncherCore core = CreateCore();
            core.ApplyFacts(FactBuilders.Ready());

            Assert.Equal(LauncherState.Launching, core.BeginLaunch().State);
            LauncherSnapshot running = core.MarkRunning();

            Assert.Equal(LauncherState.Running, running.State);
            Assert.False(running.Actions.IsEnabled(LauncherAction.Update));
            Assert.False(running.Actions.IsEnabled(LauncherAction.Play));
            Assert.Contains("GitHub Desktop", running.Actions.WhyDisabled(LauncherAction.Update));
            Assert.Equal(LauncherState.Running, core.BeginLaunch().State);

            LauncherSnapshot readyAgain = core.CompleteTransient();
            Assert.Equal(LauncherState.Ready, readyAgain.State);
            Assert.True(readyAgain.Actions.IsEnabled(LauncherAction.Update));
        }

        [Fact]
        public void FactsArrivingDuringAnOperation_DoNotOverwriteTheOperationState()
        {
            LauncherCore core = CreateCore();
            core.ApplyFacts(FactBuilders.SetupNeeded());
            core.BeginClone();

            LauncherSnapshot snapshot = core.ApplyFacts(FactBuilders.Ready());

            Assert.Equal(LauncherState.Cloning, snapshot.State);
            Assert.Equal(LauncherState.Ready, core.CompleteTransient().State);
        }

        [Fact]
        public void FailedStep_KeepsCompletedFactsAndCanResumeAfterFactsChange()
        {
            LauncherCore core = CreateCore();
            core.ApplyFacts(FactBuilders.Ready());

            LauncherSnapshot failed = core.ReportFailure("engine-install", "checksum mismatch");

            Assert.Equal(LauncherState.Failed, failed.State);
            Assert.Equal("4.7.2", failed.Status.Engine.InstalledVersion);
            Assert.Equal("engine-install", failed.Failure.Step);
            Assert.False(failed.Actions.IsEnabled(LauncherAction.Play));
            Assert.True(failed.Actions.IsEnabled(LauncherAction.Setup));
            Assert.True(failed.Actions.IsEnabled(LauncherAction.Diagnostics));

            LauncherSnapshot resumed = core.ApplyFacts(FactBuilders.Ready());
            Assert.Equal(LauncherState.Ready, resumed.State);
            Assert.Null(resumed.Failure);
            Assert.True(resumed.Actions.IsEnabled(LauncherAction.Play));
        }

        [Fact]
        public void RepeatedTransitionsAndAssessments_AreIdempotent()
        {
            LauncherCore core = CreateCore();
            LauncherFacts facts = FactBuilders.Ready();
            core.ApplyFacts(facts);

            LauncherSnapshot first = core.Assess();
            LauncherSnapshot second = core.Assess();
            Assert.Equal(first.State, second.State);
            Assert.Equal(first.Actions.Reason, second.Actions.Reason);
            Assert.Equal(ActionNames(first), ActionNames(second));

            LauncherSnapshot clone1 = core.BeginClone();
            LauncherSnapshot clone2 = core.BeginClone();
            Assert.Equal(clone1.State, clone2.State);
            Assert.Equal(clone1.Actions.Reason, clone2.Actions.Reason);
            Assert.Equal(ActionNames(clone1), ActionNames(clone2));
        }

        [Fact]
        public void RetryAfterFailure_ReassessesFromPreservedFacts()
        {
            LauncherCore core = CreateCore();
            core.ApplyFacts(FactBuilders.Ready());
            core.ReportFailure("clone", "network unavailable");

            LauncherSnapshot retried = core.Retry();

            Assert.Equal(LauncherState.Ready, retried.State);
            Assert.Null(retried.Failure);
        }

        [Fact]
        public void EmbeddedVersion_IsVisibleOnTheSnapshot()
        {
            LauncherCore core = CreateCore();

            Assert.Equal("0.0.0-test", core.Snapshot.LauncherVersion);
            Assert.False(string.IsNullOrWhiteSpace(core.LauncherVersion));
            Assert.False(string.IsNullOrWhiteSpace(global::Launcher.Core.LauncherVersion.Value));
        }
    }
}
