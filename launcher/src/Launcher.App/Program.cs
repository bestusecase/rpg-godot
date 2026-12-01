using System;
using System.Runtime.CompilerServices;
using System.Windows.Forms;
using Launcher.Core;

namespace Launcher.App
{
    internal static class Program
    {
        [STAThread]
        private static int Main(string[] args)
        {
            if (HasFlag(args, "--self-test") || HasFlag(args, "--diagnose"))
            {
                return RunHeadless(HasFlag(args, "--diagnose"));
            }

            RunGui();
            return 0;
        }

        private static bool HasFlag(string[] args, string flag)
        {
            if (args == null)
            {
                return false;
            }
            for (int i = 0; i < args.Length; i++)
            {
                if (string.Equals(args[i], flag, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            return false;
        }

        // Kept in its own no-inline method so the headless path never needs to
        // load WinForms. CI runs this as the packaging smoke test.
        [MethodImpl(MethodImplOptions.NoInlining)]
        private static int RunHeadless(bool discoverGit)
        {
            LauncherCore core = new LauncherCore(CreatePorts());
            if (discoverGit)
            {
                // Diagnostics reports the real Git discovery. The packaging
                // self-test intentionally keeps the offline initial state.
                core.DiscoverGit();
            }
            LauncherSnapshot snapshot = core.Snapshot;

            Console.WriteLine("RPG Godot Launcher " + core.LauncherVersion);
            Console.WriteLine("State: " + snapshot.State);

            bool ok = true;
            if (!discoverGit)
            {
                // Self-test starts offline; diagnose probes the real machine
                // and therefore cannot assert the missing-Git state.
                ok &= Check("core reports a state", snapshot.State == LauncherState.PrerequisitesMissing);
                ok &= Check("prerequisites gate offers only diagnostics",
                    snapshot.Actions.EnabledActions.Count == 1
                    && snapshot.Actions.IsEnabled(LauncherAction.Diagnostics));
            }
            ok &= Check("state has a user-facing reason", !string.IsNullOrWhiteSpace(snapshot.Actions.Reason));
            ok &= Check("launcher version is embedded", !string.IsNullOrWhiteSpace(core.LauncherVersion));

            DiagnosticsReport report = core.BuildDiagnostics();
            string text = report.ToText();
            for (int i = 0; i < DiagnosticsReport.ExpectedSections.Length; i++)
            {
                string section = DiagnosticsReport.ExpectedSections[i];
                ok &= Check("diagnostics section: " + section, report.ContainsSection(section));
            }
            // The Log section always shows the bounded recent-line view, even
            // when the rolling log does not exist yet.
            ok &= Check("diagnostics includes recent log lines", text.Contains("Recent lines:"));

            Console.WriteLine();
            Console.WriteLine(text);
            Console.WriteLine(ok ? "SELF-TEST PASS" : "SELF-TEST FAIL");
            return ok ? 0 : 1;
        }

        private static bool Check(string name, bool condition)
        {
            Console.WriteLine((condition ? "PASS " : "FAIL ") + name);
            return condition;
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        private static void RunGui()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new MainForm(new LauncherCore(CreatePorts())));
        }

        private static LauncherPorts CreatePorts()
        {
            return new LauncherPorts(
                new GitPort(),
                new HttpPort(),
                new FileSystemPort(),
                new SettingsPort(),
                new RollingLogPort(),
                new RepositoryFilesPort(),
                new EngineCachePort(),
                new GameLogPort(),
                new StorageDiagnosticsPort(),
                new ProcessPort(),
                new ShellPort());
        }
    }
}
