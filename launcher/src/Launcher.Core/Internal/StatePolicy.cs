using System.Collections.Generic;

namespace Launcher.Core.Internal
{
    internal sealed class StatePolicyEntry
    {
        public StatePolicyEntry(string reason, params LauncherAction[] enabledActions)
            : this(reason, string.Empty, string.Empty, enabledActions)
        {
        }

        public StatePolicyEntry(
            string reason,
            string prerequisiteDownloadLabel,
            string prerequisiteDownloadUrl,
            params LauncherAction[] enabledActions)
        {
            Reason = reason;
            PrerequisiteDownloadLabel = prerequisiteDownloadLabel ?? string.Empty;
            PrerequisiteDownloadUrl = prerequisiteDownloadUrl ?? string.Empty;
            EnabledActions = enabledActions;
        }

        public string Reason { get; private set; }
        public string PrerequisiteDownloadLabel { get; private set; }
        public string PrerequisiteDownloadUrl { get; private set; }
        public IReadOnlyList<LauncherAction> EnabledActions { get; private set; }
    }

    // The one table that answers "what can the user do here, and why?".
    // Diagnostics stays available in every state so a broken launcher is
    // always reportable.
    internal static class StatePolicy
    {
        public static StatePolicyEntry For(LauncherState state)
        {
            switch (state)
            {
                case LauncherState.PrerequisitesMissing:
                    return new StatePolicyEntry(
                        "Git is required to clone the project repository. Nothing has been downloaded yet. " +
                        "Install Git for Windows, or use the GitHub Desktop link below; setup stays blocked until Git is found. " +
                        "After Git is installed, Setup clones the repository and downloads the pinned engine, " +
                        LauncherPrerequisites.PinnedEngineSummary + ".",
                        LauncherPrerequisites.GitHubDesktopDownloadLabel,
                        LauncherPrerequisites.GitHubDesktopDownloadUrl,
                        LauncherAction.Diagnostics);
                case LauncherState.SetupNeeded:
                    return new StatePolicyEntry(
                        "Choose where the project lives if you have not already, then run Setup to clone or reuse the repository. " +
                        "Setup then downloads and verifies the pinned engine, " +
                        LauncherPrerequisites.PinnedEngineSummary + ", before Play is available. " +
                        "Open Folder is available whenever a checkout already exists.",
                        LauncherAction.ChooseFolder, LauncherAction.Setup,
                        LauncherAction.OpenFolder, LauncherAction.Diagnostics);
                case LauncherState.Cloning:
                    return new StatePolicyEntry(
                        "Cloning the project repository...",
                        LauncherAction.Diagnostics);
                case LauncherState.InstallingEngine:
                    return new StatePolicyEntry(
                        "Downloading, verifying, and installing the pinned Godot engine...",
                        LauncherAction.Diagnostics);
                case LauncherState.Ready:
                    return new StatePolicyEntry(
                        "The project is ready. Play runs the current checkout from source.",
                        LauncherAction.Play, LauncherAction.OpenEditor, LauncherAction.Update,
                        LauncherAction.OpenFolder, LauncherAction.Diagnostics);
                case LauncherState.CheckingForUpdates:
                    return new StatePolicyEntry(
                        "Checking the main branch for updates...",
                        LauncherAction.Diagnostics);
                case LauncherState.EngineUpgradeRequired:
                    return new StatePolicyEntry(
                        "The engine manifest requires a newer Godot version. Run Setup before playing.",
                        LauncherAction.Setup, LauncherAction.OpenFolder, LauncherAction.Diagnostics);
                case LauncherState.Launching:
                    return new StatePolicyEntry(
                        "Starting the pinned Godot engine...",
                        LauncherAction.Diagnostics);
                case LauncherState.Running:
                    return new StatePolicyEntry(
                        "The game or editor is running. Update stays disabled until it exits; " +
                        "branches and commits stay in GitHub Desktop.",
                        LauncherAction.Diagnostics);
                case LauncherState.Failed:
                    return new StatePolicyEntry(
                        "A step failed. Retry it, change the folder, or open diagnostics for details.",
                        LauncherAction.ChooseFolder, LauncherAction.Setup,
                        LauncherAction.OpenFolder, LauncherAction.Diagnostics);
                default:
                    return new StatePolicyEntry(
                        "The launcher is in an unknown state. Open diagnostics for details.",
                        LauncherAction.Diagnostics);
            }
        }

        public static bool IsTransient(LauncherState state)
        {
            switch (state)
            {
                case LauncherState.Cloning:
                case LauncherState.InstallingEngine:
                case LauncherState.CheckingForUpdates:
                case LauncherState.Launching:
                case LauncherState.Running:
                    return true;
                default:
                    return false;
            }
        }
    }
}
