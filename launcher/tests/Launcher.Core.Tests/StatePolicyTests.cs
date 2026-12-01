using System;
using System.Collections.Generic;
using Launcher.Core.Internal;
using Xunit;

namespace Launcher.Core.Tests
{
    // StatePolicy is the single table of per-state reasons and actionability.
    // These tests pin every LauncherState to the policy the old switch
    // statements produced, so a missing or changed row fails loudly.
    public sealed class StatePolicyTests
    {
        // The exact pre-refactor action sets, written independently of the
        // production table so this is a real oracle rather than a mirror.
        private static readonly Dictionary<LauncherState, LauncherAction[]> ExpectedActions =
            new Dictionary<LauncherState, LauncherAction[]>
            {
                { LauncherState.PrerequisitesMissing, new[] { LauncherAction.Diagnostics } },
                { LauncherState.SetupNeeded, new[]
                    {
                        LauncherAction.ChooseFolder, LauncherAction.Setup,
                        LauncherAction.OpenFolder, LauncherAction.Diagnostics
                    } },
                { LauncherState.Cloning, new[] { LauncherAction.Diagnostics } },
                { LauncherState.InstallingEngine, new[] { LauncherAction.Diagnostics } },
                { LauncherState.Ready, new[]
                    {
                        LauncherAction.Play, LauncherAction.OpenEditor, LauncherAction.Update,
                        LauncherAction.OpenFolder, LauncherAction.Diagnostics
                    } },
                { LauncherState.CheckingForUpdates, new[] { LauncherAction.Diagnostics } },
                { LauncherState.EngineUpgradeRequired, new[]
                    {
                        LauncherAction.Setup, LauncherAction.OpenFolder, LauncherAction.Diagnostics
                    } },
                { LauncherState.Launching, new[] { LauncherAction.Diagnostics } },
                { LauncherState.Running, new[] { LauncherAction.Diagnostics } },
                { LauncherState.Failed, new[]
                    {
                        LauncherAction.ChooseFolder, LauncherAction.Setup,
                        LauncherAction.OpenFolder, LauncherAction.Diagnostics
                    } }
            };

        private static readonly HashSet<LauncherState> ExpectedTransient =
            new HashSet<LauncherState>
            {
                LauncherState.Cloning,
                LauncherState.InstallingEngine,
                LauncherState.CheckingForUpdates,
                LauncherState.Launching,
                LauncherState.Running
            };

        private static string ActionNames(IEnumerable<LauncherAction> actions)
        {
            List<string> names = new List<string>();
            foreach (LauncherAction action in actions)
            {
                names.Add(action.ToString());
            }
            return string.Join(",", names.ToArray());
        }

        [Fact]
        public void EveryState_HasOneRowMatchingThePreRefactorPolicy()
        {
            LauncherState[] states = (LauncherState[])Enum.GetValues(typeof(LauncherState));

            // One row per state, with no missing or extra rows.
            Assert.Equal(states.Length, ExpectedActions.Count);
            Assert.Equal(states.Length, StatePolicy.Table.Count);

            foreach (LauncherState state in states)
            {
                Assert.True(StatePolicy.Table.ContainsKey(state),
                    "No state policy row for " + state);

                StatePolicyEntry entry = StatePolicy.For(state);

                // For and IsTransient must read the same row.
                Assert.Same(StatePolicy.Table[state], entry);
                Assert.Equal(entry.IsTransient, StatePolicy.IsTransient(state));

                Assert.Equal(ActionNames(ExpectedActions[state]), ActionNames(entry.EnabledActions));
                Assert.Equal(ExpectedTransient.Contains(state), entry.IsTransient);
                Assert.Contains(LauncherAction.Diagnostics, entry.EnabledActions);
                Assert.False(string.IsNullOrWhiteSpace(entry.Reason));
            }
        }

        [Fact]
        public void OnlyPrerequisitesMissing_CarriesThePrerequisiteDownloadLink()
        {
            foreach (LauncherState state in Enum.GetValues(typeof(LauncherState)))
            {
                StatePolicyEntry entry = StatePolicy.For(state);

                if (state == LauncherState.PrerequisitesMissing)
                {
                    Assert.Equal(
                        LauncherPrerequisites.GitHubDesktopDownloadLabel,
                        entry.PrerequisiteDownloadLabel);
                    Assert.Equal(
                        LauncherPrerequisites.GitHubDesktopDownloadUrl,
                        entry.PrerequisiteDownloadUrl);
                }
                else
                {
                    Assert.Equal(string.Empty, entry.PrerequisiteDownloadLabel);
                    Assert.Equal(string.Empty, entry.PrerequisiteDownloadUrl);
                }
            }
        }

        [Fact]
        public void UnknownState_FallsBackToDiagnosticsOnlyAndIsNotTransient()
        {
            LauncherState unknown = (LauncherState)int.MaxValue;

            StatePolicyEntry entry = StatePolicy.For(unknown);

            Assert.Equal("Diagnostics", ActionNames(entry.EnabledActions));
            Assert.False(entry.IsTransient);
            Assert.False(StatePolicy.IsTransient(unknown));
            Assert.Contains("unknown", entry.Reason.ToLowerInvariant());
        }
    }
}
