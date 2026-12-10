using Launcher.Core.Internal;
using Xunit;

namespace Launcher.Core.Tests
{
    // The setup/upgrade decision is now made once, in EngineAssessment. These
    // pin that decision and the state it produces so the update path and the
    // stable assessment cannot drift apart again.
    public sealed class EngineAssessmentTests
    {
        [Fact]
        public void InstalledMatchingEngine_IsReady()
        {
            LauncherFacts facts = FactBuilders.Ready();

            Assert.Equal(EngineReadiness.Ready, EngineAssessment.Evaluate(facts));
            Assert.Equal(LauncherState.Ready, StateAssessor.Assess(facts));
        }

        [Fact]
        public void MissingEngine_NeedsSetupRatherThanUpgrade()
        {
            LauncherFacts facts = FactBuilders.Ready();
            facts.EngineInstalled = false;
            facts.InstalledEngineVersion = string.Empty;
            facts.EngineMatchesRequired = false;

            Assert.Equal(EngineReadiness.Unavailable, EngineAssessment.Evaluate(facts));
            Assert.Equal(LauncherState.SetupNeeded, StateAssessor.Assess(facts));
        }

        [Fact]
        public void UnvalidatedManifest_NeedsSetup()
        {
            LauncherFacts facts = FactBuilders.Ready();
            facts.ManifestValid = false;

            Assert.Equal(EngineReadiness.Unavailable, EngineAssessment.Evaluate(facts));
            Assert.Equal(LauncherState.SetupNeeded, StateAssessor.Assess(facts));
        }

        [Fact]
        public void DifferentInstalledVersion_RequiresAnUpgrade()
        {
            LauncherFacts facts = FactBuilders.NewerEngineRequired();

            Assert.Equal(EngineReadiness.VersionMismatch, EngineAssessment.Evaluate(facts));
            Assert.Equal(LauncherState.EngineUpgradeRequired, StateAssessor.Assess(facts));
        }

        [Fact]
        public void MissingCheckout_StillNeedsSetupFirst()
        {
            LauncherFacts facts = FactBuilders.SetupNeeded();

            Assert.Equal(LauncherState.SetupNeeded, StateAssessor.Assess(facts));
        }

        [Fact]
        public void VersionsCompareNumericallyWhenBothParseAndByTextOtherwise()
        {
            Assert.True(EngineAssessment.VersionsMatch("4.7.2", "4.7.2"));
            Assert.True(EngineAssessment.VersionsMatch("4.07.2", "4.7.2"));
            Assert.False(EngineAssessment.VersionsMatch("4.7.10", "4.7.9"));

            // Facts can carry a raw banner, so the fallback stays the exact
            // text comparison the launcher used before the value objects.
            Assert.True(EngineAssessment.VersionsMatch("raw banner", "raw banner"));
            Assert.False(EngineAssessment.VersionsMatch("raw banner", "other banner"));
        }
    }
}
