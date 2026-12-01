using System.Collections.Generic;

namespace Launcher.Core.Internal
{
    internal sealed class StatePolicyEntry
    {
        public StatePolicyEntry(
            string reason,
            bool isTransient,
            params LauncherAction[] enabledActions)
            : this(reason, isTransient, string.Empty, string.Empty, enabledActions)
        {
        }

        public StatePolicyEntry(
            string reason,
            bool isTransient,
            string prerequisiteDownloadLabel,
            string prerequisiteDownloadUrl,
            params LauncherAction[] enabledActions)
        {
            Reason = reason;
            IsTransient = isTransient;
            PrerequisiteDownloadLabel = prerequisiteDownloadLabel ?? string.Empty;
            PrerequisiteDownloadUrl = prerequisiteDownloadUrl ?? string.Empty;
            EnabledActions = enabledActions;
        }

        public string Reason { get; private set; }
        public bool IsTransient { get; private set; }
        public string PrerequisiteDownloadLabel { get; private set; }
        public string PrerequisiteDownloadUrl { get; private set; }
        public IReadOnlyList<LauncherAction> EnabledActions { get; private set; }
    }

    // The one table that answers "what can the user do here, and why?".
    // Diagnostics stays available in every state so a broken launcher is
    // always reportable. For and IsTransient both read this single row per
    // state, so adding a state only needs one new entry here.
    internal static class StatePolicy
    {
        private static readonly IReadOnlyDictionary<LauncherState, StatePolicyEntry> Entries =
            new Dictionary<LauncherState, StatePolicyEntry>
            {
                { LauncherState.PrerequisitesMissing, new StatePolicyEntry(
                    "Git is required to clone the project repository. Nothing has been downloaded yet. " +
                    "Install Git for Windows, or use the GitHub Desktop link below; setup stays blocked until Git is found. " +
                    "After Git is installed, Setup clones the repository and downloads the pinned engine, " +
                    LauncherPrerequisites.PinnedEngineSummary + ".",
                    false,
                    LauncherPrerequisites.GitHubDesktopDownloadLabel,
                    LauncherPrerequisites.GitHubDesktopDownloadUrl,
                    LauncherAction.Diagnostics) },
                { LauncherState.SetupNeeded, new StatePolicyEntry(
                    "Choose where the project lives if you have not already, then run Setup to clone or reuse the repository. " +
                    "Setup then downloads and verifies the pinned engine, " +
                    LauncherPrerequisites.PinnedEngineSummary + ", before Play is available. " +
                    "Open Folder is available whenever a checkout already exists.",
                    false,
                    LauncherAction.ChooseFolder, LauncherAction.Setup,
                    LauncherAction.OpenFolder, LauncherAction.Diagnostics) },
                { LauncherState.Cloning, new StatePolicyEntry(
                    "Cloning the project repository...",
                    true,
                    LauncherAction.Diagnostics) },
                { LauncherState.InstallingEngine, new StatePolicyEntry(
                    "Downloading, verifying, and installing the pinned Godot engine...",
                    true,
                    LauncherAction.Diagnostics) },
                { LauncherState.Ready, new StatePolicyEntry(
                    "The project is ready. Play runs the current checkout from source.",
                    false,
                    LauncherAction.Play, LauncherAction.OpenEditor, LauncherAction.Update,
                    LauncherAction.OpenFolder, LauncherAction.Diagnostics) },
                { LauncherState.CheckingForUpdates, new StatePolicyEntry(
                    "Checking the main branch for updates...",
                    true,
                    LauncherAction.Diagnostics) },
                { LauncherState.EngineUpgradeRequired, new StatePolicyEntry(
                    "The engine manifest requires a newer Godot version. Run Setup before playing.",
                    false,
                    LauncherAction.Setup, LauncherAction.OpenFolder, LauncherAction.Diagnostics) },
                { LauncherState.Launching, new StatePolicyEntry(
                    "Starting the pinned Godot engine...",
                    true,
                    LauncherAction.Diagnostics) },
                { LauncherState.Running, new StatePolicyEntry(
                    "The game or editor is running. Update stays disabled until it exits; " +
                    "branches and commits stay in GitHub Desktop.",
                    true,
                    LauncherAction.Diagnostics) },
                { LauncherState.Failed, new StatePolicyEntry(
                    "A step failed. Retry it, change the folder, or open diagnostics for details.",
                    false,
                    LauncherAction.ChooseFolder, LauncherAction.Setup,
                    LauncherAction.OpenFolder, LauncherAction.Diagnostics) }
            };

        // An out-of-range state is not a known launchable situation. Keep the
        // old switch's default: explain that it is unknown, offer diagnostics,
        // and never treat it as transient.
        private static readonly StatePolicyEntry UnknownState = new StatePolicyEntry(
            "The launcher is in an unknown state. Open diagnostics for details.",
            false,
            LauncherAction.Diagnostics);

        public static StatePolicyEntry For(LauncherState state)
        {
            StatePolicyEntry entry;
            return Entries.TryGetValue(state, out entry) ? entry : UnknownState;
        }

        // Read from the same row as For, so an entry cannot disagree about
        // whether its state is transient.
        public static bool IsTransient(LauncherState state)
        {
            StatePolicyEntry entry;
            return Entries.TryGetValue(state, out entry) && entry.IsTransient;
        }

        // Exposed internally so tests can prove the table has exactly one row
        // per LauncherState and that both accessors read it.
        internal static IReadOnlyDictionary<LauncherState, StatePolicyEntry> Table
        {
            get { return Entries; }
        }
    }
}
