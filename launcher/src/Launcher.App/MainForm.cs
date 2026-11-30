using System;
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
        private readonly Label _versionLabel;
        private readonly Button _setupButton;
        private readonly Button _playButton;
        private readonly Button _editorButton;
        private readonly Button _updateButton;
        private readonly Button _folderButton;
        private readonly Button _diagnosticsButton;

        public MainForm(LauncherCore core)
        {
            if (core == null)
            {
                throw new ArgumentNullException("core");
            }
            _core = core;

            Text = "RPG Godot Launcher";
            ClientSize = new Size(520, 330);
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;

            _stateLabel = AddLabel("Status", 16, 16, 488, 24, true);
            _reasonLabel = AddLabel("", 16, 44, 488, 42, false);
            _statusLabel = AddLabel("", 16, 92, 488, 58, false);

            _playButton = AddButton("Play", 16, 168, 116);
            _editorButton = AddButton("Open Editor", 140, 168, 116);
            _updateButton = AddButton("Update", 264, 168, 116);
            _folderButton = AddButton("Open Folder", 388, 168, 116);
            _setupButton = AddButton("Setup", 16, 208, 116);
            _diagnosticsButton = AddButton("Diagnostics", 140, 208, 116);

            _versionLabel = AddLabel("Launcher " + core.LauncherVersion, 16, 258, 488, 22, false);
            AddLabel("Branches, commits, and pull requests stay in GitHub Desktop.", 16, 286, 488, 22, false);

            // Later tickets will also re-collect facts here before refreshing.
            Activated += delegate { RefreshState(); };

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

        private void RefreshState()
        {
            LauncherSnapshot snapshot = _core.Snapshot;
            LauncherStatus status = snapshot.Status;

            _stateLabel.Text = "Status: " + snapshot.State;
            _reasonLabel.Text = snapshot.Reason;
            _statusLabel.Text =
                "Repository: " + Display(status.RepositoryPath) + Environment.NewLine +
                "Branch: " + Display(status.Branch) +
                (status.IsWorkingTreeClean ? " (clean)" : " (dirty)") + Environment.NewLine +
                "Engine: " + Display(status.InstalledEngineVersion) +
                " (required: " + Display(status.RequiredEngineVersion) + ")";
            _versionLabel.Text = "Launcher " + snapshot.LauncherVersion;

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
