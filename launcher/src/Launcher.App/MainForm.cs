using System;
using System.Diagnostics;
using System.Drawing;
using System.Windows.Forms;
using Launcher.Core;

namespace Launcher.App
{
    // One window, built entirely in code (no designer file). It renders the
    // core snapshot; wiring the four primary actions is deliberately left to
    // later tickets.
    public sealed class MainForm : Form
    {
        private readonly LauncherCore _core;
        private readonly Label _stateLabel;
        private readonly Label _reasonLabel;
        private readonly Label _statusLabel;
        private readonly LinkLabel _downloadLink;
        private readonly Label _versionLabel;
        private readonly Button _setupButton;
        private readonly Button _playButton;
        private readonly Button _editorButton;
        private readonly Button _updateButton;
        private readonly Button _folderButton;
        private readonly Button _diagnosticsButton;
        private string _downloadUrl = string.Empty;

        public MainForm(LauncherCore core)
        {
            if (core == null)
            {
                throw new ArgumentNullException("core");
            }
            _core = core;

            Text = "RPG Godot Launcher";
            ClientSize = new Size(520, 360);
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;

            _stateLabel = AddLabel("Status", 16, 12, 488, 24, true);
            _reasonLabel = AddLabel("", 16, 38, 488, 56, false);
            _statusLabel = AddLabel("", 16, 96, 488, 76, false);

            _downloadLink = new LinkLabel();
            _downloadLink.Location = new Point(16, 174);
            _downloadLink.Size = new Size(488, 22);
            _downloadLink.Visible = false;
            _downloadLink.LinkClicked += DownloadLinkClicked;
            Controls.Add(_downloadLink);

            _playButton = AddButton("Play", 16, 204, 116);
            _editorButton = AddButton("Open Editor", 140, 204, 116);
            _updateButton = AddButton("Update", 264, 204, 116);
            _folderButton = AddButton("Open Folder", 388, 204, 116);
            _setupButton = AddButton("Setup", 16, 244, 116);
            _diagnosticsButton = AddButton("Diagnostics", 140, 244, 116);

            _versionLabel = AddLabel("Launcher " + core.LauncherVersion, 16, 292, 488, 22, false);
            AddLabel("Branches, commits, and pull requests stay in GitHub Desktop.", 16, 318, 488, 22, false);

            // Later tickets will also re-collect repository facts here before
            // refreshing. Git discovery is safe to repeat and stays offline.
            Activated += delegate { RefreshState(); };

            _core.DiscoverGit();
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

        private void DownloadLinkClicked(object sender, LinkLabelLinkClickedEventArgs e)
        {
            if (string.IsNullOrWhiteSpace(_downloadUrl))
            {
                return;
            }
            try
            {
                Process.Start(new ProcessStartInfo(_downloadUrl) { UseShellExecute = true });
            }
            catch (Exception ex)
            {
                MessageBox.Show(this,
                    "Could not open the download link: " + ex.Message + Environment.NewLine + _downloadUrl,
                    "RPG Godot Launcher", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            }
        }

        private void RefreshState()
        {
            LauncherSnapshot snapshot = _core.Snapshot;
            LauncherStatus status = snapshot.Status;

            _stateLabel.Text = "Status: " + snapshot.State;
            _reasonLabel.Text = snapshot.Reason;
            _statusLabel.Text =
                "Git: " + status.GitSummary + Environment.NewLine +
                "Repository: " + Display(status.RepositoryPath) + Environment.NewLine +
                "Branch: " + Display(status.Branch) +
                (status.IsWorkingTreeClean ? " (clean)" : " (dirty)") + Environment.NewLine +
                "Engine: " + Display(status.InstalledEngineVersion) +
                " (required: " + Display(status.RequiredEngineVersion) + ")";
            _versionLabel.Text = "Launcher " + snapshot.LauncherVersion;

            _downloadUrl = snapshot.PrerequisiteDownloadUrl;
            _downloadLink.Visible = !string.IsNullOrWhiteSpace(_downloadUrl);
            _downloadLink.Text = string.IsNullOrWhiteSpace(snapshot.PrerequisiteDownloadLabel)
                ? _downloadUrl
                : snapshot.PrerequisiteDownloadLabel;

            _setupButton.Enabled = snapshot.IsEnabled(LauncherAction.Setup);
            _playButton.Enabled = snapshot.IsEnabled(LauncherAction.Play);
            _editorButton.Enabled = snapshot.IsEnabled(LauncherAction.OpenEditor);
            _updateButton.Enabled = snapshot.IsEnabled(LauncherAction.Update);
            _folderButton.Enabled = snapshot.IsEnabled(LauncherAction.OpenFolder);
            _diagnosticsButton.Enabled = snapshot.IsEnabled(LauncherAction.Diagnostics);
        }

        private static string Display(string value)
        {
            return string.IsNullOrWhiteSpace(value) ? "unknown" : value;
        }
    }
}
