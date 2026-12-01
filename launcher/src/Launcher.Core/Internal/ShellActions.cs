using System;

namespace Launcher.Core.Internal
{
    // The three OS shell routes the window offers. Each gate lives here so the
    // window never needs to know when the action is allowed.
    internal sealed class ShellActions
    {
        private readonly LauncherSession _session;

        public ShellActions(LauncherSession session)
        {
            _session = session;
        }

        // Opens the repository in the OS file explorer. A blocked or invalid
        // path is a no-op, and a failed launch names its step.
        public LauncherSnapshot OpenFolder()
        {
            LauncherSnapshot snapshot = _session.BuildSnapshot();
            RepositoryFolderPath path;
            if (!snapshot.Actions.IsEnabled(LauncherAction.OpenFolder)
                || !RepositoryFolderPath.TryCreate(_session.Facts.RepositoryPath, out path))
            {
                return snapshot;
            }

            try
            {
                _session.Ports.Shell.OpenFolder(path.Value);
            }
            catch (Exception ex)
            {
                return _session.ReportFailure(
                    "open-folder", "Could not open the repository folder: " + ex.Message);
            }
            return snapshot;
        }

        // Opens the prerequisite download link in the OS browser. An empty link
        // is a no-op; the window owns the warning when the shell rejects the
        // launch, matching the previous direct call from the link handler.
        public void OpenDownloadUrl()
        {
            string url = _session.BuildSnapshot().Prerequisite.DownloadUrl;
            if (string.IsNullOrWhiteSpace(url))
            {
                return;
            }
            _session.Ports.Shell.OpenUrl(url);
        }

        // Opens the rolling launcher log with the OS default handler. An empty
        // path is a no-op; the window owns the warning when the shell rejects
        // the launch, matching the previous direct call from DiagnosticsForm.
        public void OpenLog()
        {
            string path = _session.LogPath;
            if (string.IsNullOrWhiteSpace(path))
            {
                return;
            }
            _session.Ports.Shell.OpenFile(path);
        }
    }
}
