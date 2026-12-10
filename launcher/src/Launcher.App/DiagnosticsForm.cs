using System;
using System.Drawing;
using System.Windows.Forms;
using Launcher.Core;

namespace Launcher.App
{
    // In-window affordance for the diagnostics report: read it, copy it into an
    // issue, or open the rolling log the report points at. The text comes from
    // LauncherCore.BuildDiagnostics(), which has already redacted it, so neither
    // this dialog nor the headless --diagnose path can leak a credential.
    internal sealed class DiagnosticsForm : Form
    {
        private readonly string _logPath;
        private readonly Action _openLog;
        private readonly TextBox _report;

        public DiagnosticsForm(DiagnosticsReport report, string logPath, Action openLogAction)
        {
            if (report == null)
            {
                throw new ArgumentNullException("report");
            }
            _logPath = logPath ?? string.Empty;
            _openLog = openLogAction;

            Text = "Diagnostics";
            ClientSize = new Size(720, 450);
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = FormStartPosition.CenterParent;

            _report = new TextBox();
            _report.Location = new Point(12, 12);
            _report.Size = new Size(696, 376);
            _report.Multiline = true;
            _report.ReadOnly = true;
            _report.ScrollBars = ScrollBars.Both;
            _report.WordWrap = false;
            _report.Font = new Font(FontFamily.GenericMonospace, 9f);
            _report.Text = report.ToText();
            Controls.Add(_report);

            Button copy = new Button();
            copy.Text = "Copy report";
            copy.Location = new Point(12, 400);
            copy.Size = new Size(150, 32);
            copy.Click += CopyClicked;
            Controls.Add(copy);

            Button openLog = new Button();
            openLog.Text = "Open log";
            openLog.Location = new Point(170, 400);
            openLog.Size = new Size(150, 32);
            openLog.Enabled = !string.IsNullOrWhiteSpace(_logPath) && _openLog != null;
            openLog.Click += OpenLogClicked;
            Controls.Add(openLog);

            Button close = new Button();
            close.Text = "Close";
            close.Location = new Point(558, 400);
            close.Size = new Size(150, 32);
            close.DialogResult = DialogResult.Cancel;
            Controls.Add(close);
            CancelButton = close;
        }

        private void CopyClicked(object sender, EventArgs e)
        {
            try
            {
                Clipboard.SetText(_report.Text);
            }
            catch (Exception ex)
            {
                MessageBox.Show(this,
                    "Could not copy the report: " + ex.Message,
                    "RPG Godot Launcher", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            }
        }

        private void OpenLogClicked(object sender, EventArgs e)
        {
            if (string.IsNullOrWhiteSpace(_logPath) || _openLog == null)
            {
                return;
            }
            try
            {
                _openLog();
            }
            catch (Exception ex)
            {
                MessageBox.Show(this,
                    "Could not open the log: " + ex.Message + Environment.NewLine + _logPath,
                    "RPG Godot Launcher", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            }
        }
    }
}
