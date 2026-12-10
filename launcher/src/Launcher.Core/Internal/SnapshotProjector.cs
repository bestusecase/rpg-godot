using System;
using System.Collections.Generic;

namespace Launcher.Core.Internal
{
    // Turns the session's facts and state into the immutable snapshot the
    // window renders. This is the only place that applies the per-state action
    // policy and the Update/running-process guards.
    internal static class SnapshotProjector
    {
        public static LauncherSnapshot Build(LauncherSession session)
        {
            StatePolicyEntry policy = StatePolicy.For(session.State);
            List<LauncherAction> enabled = new List<LauncherAction>(policy.EnabledActions);
            Dictionary<LauncherAction, string> disabled = new Dictionary<LauncherAction, string>();

            // Every action that is not offered still owes the co-developer a
            // sentence explaining why. Update replaces this generic reason with
            // a specific one (branch, dirty tree, operation, running process).
            foreach (LauncherAction action in Enum.GetValues(typeof(LauncherAction)))
            {
                if (!enabled.Contains(action))
                {
                    disabled[action] = ActionLabel(action) + " is disabled. " + policy.Reason;
                }
            }

            // Open Folder is useful while setup is broken, but only once there
            // is a checkout to show. Policy enables it for setup/failed states;
            // this check keeps it disabled before the first clone.
            if (!session.Facts.RepositoryReady
                && enabled.Remove(LauncherAction.OpenFolder))
            {
                disabled[LauncherAction.OpenFolder] =
                    "Open Folder is disabled until the repository checkout is available. " +
                    policy.Reason;
            }

            // A process the launcher started owns the checkout: no second game
            // or editor may be launched from it until that process exits.
            if (session.Facts.IsGameOrEditorRunning)
            {
                ApplyRunningProcessGuard(enabled, disabled);
            }
            if (session.State == LauncherState.Ready)
            {
                ApplyUpdateGuard(session.Facts, enabled, disabled);
            }

            CheckoutObservation checkout = new CheckoutObservation(
                session.Facts.RepositoryPath,
                session.Facts.Branch,
                session.Facts.IsWorkingTreeClean,
                session.Facts.AheadBy,
                session.Facts.BehindBy);
            EngineObservation engine = new EngineObservation(
                session.Facts.InstalledEngineVersion,
                session.Facts.RequiredEngineVersion);
            GameProcessObservation process = new GameProcessObservation(
                session.Facts.IsGameOrEditorRunning,
                session.GameCommand,
                session.GameLogPath,
                session.GameExitCode);
            LauncherStatus status = new LauncherStatus(
                session.Facts.GitDiscovery, checkout, engine, process);

            ActionAvailability actions = new ActionAvailability(policy.Reason, enabled, disabled);
            PrerequisiteObservation prerequisite = new PrerequisiteObservation(
                policy.PrerequisiteDownloadLabel, policy.PrerequisiteDownloadUrl);
            RepositorySetupObservation setup = new RepositorySetupObservation(
                session.RepositorySource, session.FolderIsSuggested,
                session.ProgressMessage, session.LogPath);

            return new LauncherSnapshot(
                session.State, actions, status, session.Failure, session.LauncherVersion,
                prerequisite, setup);
        }

        private static string ActionLabel(LauncherAction action)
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

        // Play and Open Editor share one guard: while a launcher-started game
        // or editor is alive, neither may start another process from the same
        // checkout. This applies in every state, not just Running, so facts
        // arriving from an adapter cannot make a launch look available.
        private static void ApplyRunningProcessGuard(
            List<LauncherAction> enabled, Dictionary<LauncherAction, string> disabled)
        {
            RemoveForRunningProcess(LauncherAction.Play, "Play", enabled, disabled);
            RemoveForRunningProcess(LauncherAction.OpenEditor, "Open Editor", enabled, disabled);
            RemoveForRunningProcess(LauncherAction.Update, "Update", enabled, disabled);
        }

        private static void RemoveForRunningProcess(
            LauncherAction action,
            string label,
            List<LauncherAction> enabled,
            Dictionary<LauncherAction, string> disabled)
        {
            if (!enabled.Contains(action))
            {
                return;
            }
            enabled.Remove(action);
            string suffix = action == LauncherAction.Update
                ? " Wait for it to exit before updating; branches and commits stay in GitHub Desktop."
                : string.Empty;
            disabled[action] = label +
                " is disabled while the game or editor the launcher started is still running." +
                suffix;
        }

        // Update is intentionally conservative: clean main, no in-progress Git
        // operation, and no game/editor started by the launcher.
        private static void ApplyUpdateGuard(
            LauncherFacts facts,
            List<LauncherAction> enabled,
            Dictionary<LauncherAction, string> disabled)
        {
            string reason = null;
            if (!facts.IsMainBranch)
            {
                reason = "Update is only available on the main branch. Switch branches in GitHub Desktop.";
            }
            else if (!facts.IsWorkingTreeClean)
            {
                reason = "Update is disabled while the working tree is not clean. Commit changes in GitHub Desktop.";
            }
            else if (facts.IsOperationInProgress)
            {
                reason = "Update is disabled while a Git operation is in progress. " +
                    "Finish or abort it in GitHub Desktop first.";
            }
            else if (facts.IsGameOrEditorRunning)
            {
                reason = "Update is disabled while the game or editor is running.";
            }

            if (reason != null)
            {
                enabled.Remove(LauncherAction.Update);
                disabled[LauncherAction.Update] = reason;
            }
        }
    }
}
