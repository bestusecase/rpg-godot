using System;
using System.Drawing;
using System.IO;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using Launcher.Core;

namespace Launcher.App
{
    // One window, built entirely in code (no designer file). It renders the
    // core snapshot and drives repository setup: choose a folder, clone or
    // reuse a canonical checkout, then download, verify, and install the pinned
    // engine. Progress, cancel, and retry cover both setup steps. Play runs the
    // current checkout with the pinned engine and tracks the launched process;
    // the other primary actions stay inert until later tickets wire them.
    public sealed class MainForm : Form
    {
        private readonly LauncherCore _core;
        private readonly Label _stateLabel;
        private readonly Label _reasonLabel;
        private readonly Label _disabledLabel;
        private readonly Label _statusLabel;
        private readonly Label _folderLabel;
        private readonly Label _progressLabel;
        private readonly Label _errorLabel;
        private readonly LinkLabel _downloadLink;
        private readonly Label _versionLabel;
        private readonly Button _changeFolderButton;
        private readonly Button _setupButton;
        private readonly Button _cancelButton;
        private readonly Button _retryButton;
        private readonly Button _playButton;
        private readonly Button _editorButton;
        private readonly Button _updateButton;
        private readonly Button _folderButton;
        private readonly Button _diagnosticsButton;
        private readonly System.Windows.Forms.Timer _processTimer;
        private string _downloadUrl = string.Empty;
        private CancellationTokenSource _cancellation;
        private bool _busy;

        public MainForm(LauncherCore core)
        {
            if (core == null)
            {
                throw new ArgumentNullException("core");
            }
            _core = core;

            Text = "RPG Godot Launcher";
            try
            {
                // ApplicationIcon in the project embeds the project icon; the
                // form picks it up from the executable so the title bar and
                // taskbar match the downloaded file.
                Icon = System.Drawing.Icon.ExtractAssociatedIcon(Application.ExecutablePath);
            }
            catch
            {
                // A missing or unreadable icon must never block startup.
            }
            ClientSize = new Size(520, 510);
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;

            _stateLabel = AddLabel("Status", 16, 12, 488, 24, true);
            _reasonLabel = AddLabel("", 16, 38, 488, 40, false);
            _disabledLabel = AddLabel("", 16, 80, 488, 80, false);
            _statusLabel = AddLabel("", 16, 164, 488, 68, false);
            _folderLabel = AddLabel("", 16, 236, 488, 40, false);

            _changeFolderButton = AddButton("Change folder", 16, 280, 124);
            _changeFolderButton.Click += ChangeFolderClicked;

            _progressLabel = AddLabel("", 16, 316, 488, 22, false);
            _errorLabel = AddLabel("", 16, 340, 488, 40, false);

            _playButton = AddButton("Play", 16, 384, 116);
            _editorButton = AddButton("Open Editor", 140, 384, 116);
            _updateButton = AddButton("Update", 264, 384, 116);
            _folderButton = AddButton("Open Folder", 388, 384, 116);
            _setupButton = AddButton("Setup", 16, 420, 116);
            _cancelButton = AddButton("Cancel", 140, 420, 116);
            _retryButton = AddButton("Retry", 264, 420, 116);
            _diagnosticsButton = AddButton("Diagnostics", 388, 420, 116);

            _downloadLink = new LinkLabel();
            _downloadLink.Location = new Point(16, 456);
            _downloadLink.Size = new Size(488, 22);
            _downloadLink.Visible = false;
            _downloadLink.LinkClicked += DownloadLinkClicked;
            Controls.Add(_downloadLink);

            _versionLabel = AddLabel("Launcher " + core.LauncherVersion, 16, 482, 488, 22, false);

            _setupButton.Click += SetupClicked;
            _cancelButton.Click += CancelClicked;
            _retryButton.Click += RetryClicked;
            _playButton.Click += PlayClicked;
            _editorButton.Click += EditorClicked;
            _updateButton.Click += UpdateClicked;
            _folderButton.Click += OpenFolderClicked;
            _diagnosticsButton.Click += DiagnosticsClicked;

            // Polls only while the launcher owns a game or editor process, so
            // the exit code and log appear promptly and duplicate launches stay
            // disabled. Activation refresh also observes the same process.
            _processTimer = new System.Windows.Forms.Timer();
            _processTimer.Interval = 1000;
            _processTimer.Tick += ProcessTimerTick;

            // Returning from GitHub Desktop can change the branch and working
            // tree. The core re-reads the checkout (read-only) on activation;
            // an in-progress setup is left alone because it owns the worker.
            Activated += delegate { RefreshFromDesktop(); };

            _core.DiscoverGit();
            LauncherSnapshot initial = _core.InitializeRepositoryFolder();
            if (initial.Setup.FolderIsSuggested)
            {
                // First run: show the picker once, pre-selected at the safe
                // default. Cancel keeps the visible default until Setup.
                PickFolder();
            }
            // Restore an existing checkout, manifest, and verified engine after
            // a restart. Without this a finished setup reopens as SetupNeeded.
            _core.Rehydrate();
            RefreshState();
        }

        private Label AddLabel(string text, int x, int y, int width, int height, bool bold)
        {
            Label label = new Label();
            label.Text = text;
            label.Location = new Point(x, y);
            label.Size = new Size(width, height);
            label.Font = bold
                ? new Font(Font.FontFamily, 11f, FontStyle.Bold)
                : label.Font;
            Controls.Add(label);
            return label;
        }

        private Button AddButton(string text, int x, int y, int width)
        {
            Button button = new Button();
            button.Text = text;
            button.Location = new Point(x, y);
            button.Size = new Size(width, 32);
            button.Enabled = false;
            Controls.Add(button);
            return button;
        }

        // Available in every state: the report is built by the same core path
        // as headless --diagnose, with credentials already redacted. It offers
        // Copy (paste into an issue) and Open log (the rolling log it cites).
        private void DiagnosticsClicked(object sender, EventArgs e)
        {
            DiagnosticsReport report = _core.BuildDiagnostics();
            using (DiagnosticsForm dialog =
                new DiagnosticsForm(report, _core.Snapshot.Setup.LogPath, _core.OpenLog))
            {
                dialog.ShowDialog(this);
            }
        }

        private void DownloadLinkClicked(object sender, LinkLabelLinkClickedEventArgs e)
        {
            if (string.IsNullOrWhiteSpace(_downloadUrl))
            {
                return;
            }
            try
            {
                _core.OpenDownloadUrl();
            }
            catch (Exception ex)
            {
                MessageBox.Show(this,
                    "Could not open the download link: " + ex.Message + Environment.NewLine + _downloadUrl,
                    "RPG Godot Launcher", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            }
        }

        private void ChangeFolderClicked(object sender, EventArgs e)
        {
            PickFolder();
        }

        private bool PickFolder()
        {
            FolderBrowserDialog dialog = new FolderBrowserDialog();
            dialog.Description = "Choose an empty folder, or an existing clone of the canonical project";
            string existing = ExistingFolder(_core.Snapshot.Status.Checkout.RepositoryPath);
            if (!string.IsNullOrWhiteSpace(existing))
            {
                dialog.SelectedPath = existing;
            }
            if (dialog.ShowDialog(this) != DialogResult.OK)
            {
                return false;
            }

            _core.ChooseRepositoryFolder(dialog.SelectedPath);
            RefreshState();
            return true;
        }

        private static string ExistingFolder(string path)
        {
            try
            {
                string candidate = string.IsNullOrWhiteSpace(path)
                    ? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)
                    : path;
                while (!Directory.Exists(candidate))
                {
                    string parent = Path.GetDirectoryName(candidate);
                    if (string.IsNullOrWhiteSpace(parent) || parent == candidate)
                    {
                        return Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                    }
                    candidate = parent;
                }
                return candidate;
            }
            catch
            {
                return Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            }
        }

        private void SetupClicked(object sender, EventArgs e)
        {
            if (_core.Snapshot.Setup.FolderIsSuggested && !PickFolder())
            {
                return;
            }
            StartSetup();
        }

        private void RetryClicked(object sender, EventArgs e)
        {
            LauncherSnapshot retried = _core.Retry();
            Render(retried);

            // Retry only the setup steps when setup is what remains. An Update,
            // Play, or Open Editor failure returns to Ready and must not silently
            // clone or reinstall the engine.
            if (retried.State == LauncherState.SetupNeeded
                || retried.State == LauncherState.EngineUpgradeRequired)
            {
                StartSetup();
            }
        }

        private async void PlayClicked(object sender, EventArgs e)
        {
            await LaunchAsync("play", _core.Play, _playButton);
        }

        private async void EditorClicked(object sender, EventArgs e)
        {
            await LaunchAsync("open-editor", _core.OpenEditor, _editorButton);
        }

        private async void UpdateClicked(object sender, EventArgs e)
        {
            _updateButton.Enabled = false;
            _progressLabel.Text = "Checking for updates...";
            IProgress<string> reporter = new Progress<string>(
                delegate(string text) { _progressLabel.Text = text; });
            try
            {
                LauncherSnapshot snapshot = await Task.Run(
                    () => _core.Update(reporter, CancellationToken.None));
                Render(snapshot);
            }
            catch (Exception ex)
            {
                Render(_core.ReportFailure("update", ex.Message));
            }
        }

        // Play and Open Editor share this launch path: the engine version
        // re-check happens off the UI thread, the pressed action stays disabled
        // until the snapshot renders again, the core refuses a second launch
        // while one is starting or running, and any failure names the mode's
        // own step ("play" or "open-editor").
        private async Task LaunchAsync(
            string step, Func<LauncherSnapshot> launch, Button button)
        {
            button.Enabled = false;
            try
            {
                LauncherSnapshot snapshot = await Task.Run(launch);
                if (snapshot.State == LauncherState.Running && !_processTimer.Enabled)
                {
                    _processTimer.Start();
                }
                Render(snapshot);
            }
            catch (Exception ex)
            {
                Render(_core.ReportFailure(step, ex.Message));
            }
        }

        private void ProcessTimerTick(object sender, EventArgs e)
        {
            LauncherSnapshot snapshot = _core.RefreshGameProcess();
            Render(snapshot);
            if (snapshot.State != LauncherState.Running && _processTimer.Enabled)
            {
                _processTimer.Stop();
            }
        }

        private void CancelClicked(object sender, EventArgs e)
        {
            if (_cancellation != null)
            {
                _cancellation.Cancel();
                _progressLabel.Text = "Canceling setup...";
                _cancelButton.Enabled = false;
            }
        }

        private async void StartSetup()
        {
            string folder = _core.Snapshot.Status.Checkout.RepositoryPath;
            _busy = true;
            _errorLabel.Text = string.Empty;
            _progressLabel.Text = "Starting repository setup...";
            _setupButton.Enabled = false;
            _changeFolderButton.Enabled = false;
            _retryButton.Enabled = false;
            _cancelButton.Enabled = true;

            _cancellation = new CancellationTokenSource();
            IProgress<string> reporter = new Progress<string>(
                delegate(string text) { _progressLabel.Text = text; });

            try
            {
                LauncherSnapshot cloneResult = await Task.Run(
                    () => _core.CloneRepository(folder, reporter, _cancellation.Token));
                if (cloneResult.Failure != null
                    || _cancellation.IsCancellationRequested
                    || !_core.Facts.RepositoryReady)
                {
                    _busy = false;
                    Render(cloneResult);
                    return;
                }

                // The manifest lives in the checkout, so it can only be read
                // after the clone/reuse step succeeded. The core reads and
                // validates it before any download and installs atomically.
                LauncherSnapshot installResult = await Task.Run(
                    () => _core.InstallEngine(reporter, _cancellation.Token));
                _busy = false;
                Render(installResult);
            }
            catch (Exception ex)
            {
                _busy = false;
                Render(_core.ReportFailure("setup", ex.Message));
            }
        }

        private void OpenFolderClicked(object sender, EventArgs e)
        {
            Render(_core.OpenFolder());
        }

        private void RefreshFromDesktop()
        {
            if (_busy)
            {
                return;
            }
            LauncherSnapshot refreshed = _core.RefreshStatus();
            if (refreshed.State != LauncherState.Running && _processTimer.Enabled)
            {
                _processTimer.Stop();
            }
            RefreshState();
        }

        private void RefreshState()
        {
            Render(_core.Snapshot);
        }

        private static string DisabledReasons(LauncherSnapshot snapshot)
        {
            StringBuilder text = new StringBuilder();
            AppendDisabled(text, snapshot, LauncherAction.Play);
            AppendDisabled(text, snapshot, LauncherAction.OpenEditor);
            AppendDisabled(text, snapshot, LauncherAction.Update);
            AppendDisabled(text, snapshot, LauncherAction.OpenFolder);
            AppendDisabled(text, snapshot, LauncherAction.Setup);
            AppendDisabled(text, snapshot, LauncherAction.ChooseFolder);
            return text.ToString();
        }

        private static void AppendDisabled(
            StringBuilder text, LauncherSnapshot snapshot, LauncherAction action)
        {
            if (snapshot.Actions.IsEnabled(action))
            {
                return;
            }
            string reason = snapshot.Actions.WhyDisabled(action);
            if (string.IsNullOrWhiteSpace(reason))
            {
                return;
            }
            if (text.Length > 0)
            {
                text.AppendLine();
            }
            text.Append(reason);
        }

        private void Render(LauncherSnapshot snapshot)
        {
            LauncherStatus status = snapshot.Status;
            CheckoutObservation checkout = status.Checkout;
            EngineObservation engine = status.Engine;

            _stateLabel.Text = "Status: " + snapshot.State;
            _reasonLabel.Text = snapshot.Actions.Reason;
            _disabledLabel.Text = DisabledReasons(snapshot);
            string tracking = checkout.HasAheadBehind
                ? ", " + checkout.AheadBy.Value + " ahead / " + checkout.BehindBy.Value + " behind"
                : string.Empty;
            _statusLabel.Text =
                "Git: " + status.GitDiscovery.Summary + Environment.NewLine +
                "Repository: " + Display(checkout.RepositoryPath) +
                (snapshot.Setup.Source == RepositorySource.Cloned ? " (cloned)" :
                 snapshot.Setup.Source == RepositorySource.Reused ? " (reused)" : "") + Environment.NewLine +
                "Branch: " + Display(checkout.Branch) +
                (checkout.IsWorkingTreeClean ? " (clean" : " (dirty") + tracking + ")" + Environment.NewLine +
                "Engine: " + Display(engine.InstalledVersion) +
                " (required: " + Display(engine.RequiredVersion) + ")";
            _folderLabel.Text = "Repository folder" +
                (snapshot.Setup.FolderIsSuggested ? " (suggested - change before Setup)" : "") +
                ": " + Display(checkout.RepositoryPath);
            _versionLabel.Text = "Launcher " + snapshot.LauncherVersion;

            if (!string.IsNullOrWhiteSpace(snapshot.Setup.ProgressMessage))
            {
                _progressLabel.Text = snapshot.Setup.ProgressMessage;
            }
            _errorLabel.Text = snapshot.Failure == null
                ? string.Empty
                : snapshot.Failure.Step + ": " + snapshot.Failure.Message;

            _downloadUrl = snapshot.Prerequisite.DownloadUrl;
            _downloadLink.Visible = !string.IsNullOrWhiteSpace(_downloadUrl);
            _downloadLink.Text = string.IsNullOrWhiteSpace(snapshot.Prerequisite.DownloadLabel)
                ? _downloadUrl
                : snapshot.Prerequisite.DownloadLabel;

            if (!_busy)
            {
                _changeFolderButton.Enabled = snapshot.Actions.IsEnabled(LauncherAction.ChooseFolder);
                _setupButton.Enabled = snapshot.Actions.IsEnabled(LauncherAction.Setup);
                _retryButton.Enabled = snapshot.State == LauncherState.Failed;
            }
            _cancelButton.Enabled = _busy
                || snapshot.State == LauncherState.Cloning
                || snapshot.State == LauncherState.InstallingEngine;
            _playButton.Enabled = snapshot.Actions.IsEnabled(LauncherAction.Play);
            _editorButton.Enabled = snapshot.Actions.IsEnabled(LauncherAction.OpenEditor);
            _updateButton.Enabled = snapshot.Actions.IsEnabled(LauncherAction.Update);
            _folderButton.Enabled = snapshot.Actions.IsEnabled(LauncherAction.OpenFolder);
            _diagnosticsButton.Enabled = snapshot.Actions.IsEnabled(LauncherAction.Diagnostics);
        }

        private static string Display(string value)
        {
            return string.IsNullOrWhiteSpace(value) ? "unknown" : value;
        }
    }
}
