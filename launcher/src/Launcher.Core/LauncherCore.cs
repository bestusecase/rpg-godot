using System;
using System.Collections.Generic;
using Launcher.Core.Internal;

namespace Launcher.Core
{
    // The single facade the window and the headless modes talk to. It owns
    // assessment, state transitions, and diagnostics; it never references a
    // UI type and never performs IO itself. Git/HTTP/filesystem/process work
    // arrives later through LauncherPorts.
    public sealed class LauncherCore
    {
        private readonly LauncherPorts _ports;
        private readonly string _launcherVersion;
        private LauncherFacts _facts;
        private LauncherState _state;
        private LauncherFailure _failure;

        public LauncherCore(LauncherPorts ports)
            : this(ports, null)
        {
        }

        public LauncherCore(LauncherPorts ports, string launcherVersion)
        {
            if (ports == null)
            {
                throw new ArgumentNullException("ports");
            }

            _ports = ports;
            _launcherVersion = string.IsNullOrWhiteSpace(launcherVersion)
                ? global::Launcher.Core.LauncherVersion.Value
                : launcherVersion;
            _facts = new LauncherFacts();
            _state = AssessState(_facts);
        }

        public string LauncherVersion
        {
            get { return _launcherVersion; }
        }

        public LauncherSnapshot Snapshot
        {
            get { return BuildSnapshot(); }
        }

        public LauncherFacts Facts
        {
            get { return _facts.Copy(); }
        }

        // -- Assessment -----------------------------------------------------

        // Re-derives a stable state from the latest facts. Idempotent: a second
        // call with the same facts returns the same state. It never overwrites
        // an in-progress transient operation.
        public LauncherSnapshot Assess()
        {
            ReassessIfStable();
            return BuildSnapshot();
        }

        // Supplies observations from adapters. If an operation is in flight,
        // the facts are kept for when it completes but the state is unchanged.
        public LauncherSnapshot ApplyFacts(LauncherFacts facts)
        {
            if (facts == null)
            {
                throw new ArgumentNullException("facts");
            }

            _facts = facts.Copy();
            ReassessIfStable();
            return BuildSnapshot();
        }

        // Asks the Git port where a usable Git came from and re-derives the
        // prerequisite state from that answer. The caller (window or headless
        // diagnose mode) decides when to probe; construction stays offline.
        public LauncherSnapshot DiscoverGit()
        {
            GitDiscoveryResult discovery = _ports.Git.Discover();
            if (discovery == null)
            {
                discovery = GitDiscoveryResult.NotFound(false);
            }

            _facts.GitDiscovery = discovery;
            _facts.PrerequisitesAvailable = discovery.Found;
            _facts.MissingPrerequisiteReason = discovery.Found
                ? string.Empty
                : discovery.Summary;
            ReassessIfStable();
            return BuildSnapshot();
        }

        // -- Transitions ----------------------------------------------------

        public LauncherSnapshot BeginClone()
        {
            if (!CanStartSetup())
            {
                return BuildSnapshot();
            }
            return Enter(LauncherState.Cloning);
        }

        public LauncherSnapshot BeginEngineInstall()
        {
            if (!CanStartSetup())
            {
                return BuildSnapshot();
            }
            return Enter(LauncherState.InstallingEngine);
        }

        public LauncherSnapshot BeginUpdateCheck()
        {
            return Enter(LauncherState.CheckingForUpdates);
        }

        // A duplicate launch while already launching/running is a no-op: it
        // refuses to start a second game/editor process.
        public LauncherSnapshot BeginLaunch()
        {
            if (_state != LauncherState.Launching && _state != LauncherState.Running)
            {
                _state = LauncherState.Launching;
            }
            return BuildSnapshot();
        }

        public LauncherSnapshot MarkRunning()
        {
            if (!_facts.IsGameOrEditorRunning)
            {
                _facts.IsGameOrEditorRunning = true;
            }
            _state = LauncherState.Running;
            return BuildSnapshot();
        }

        // Ends a transient operation and re-assesses from the preserved facts.
        public LauncherSnapshot CompleteTransient()
        {
            if (_state == LauncherState.Running)
            {
                _facts.IsGameOrEditorRunning = false;
            }
            if (StatePolicy.IsTransient(_state))
            {
                _state = AssessState(_facts);
                if (_state != LauncherState.Failed)
                {
                    _failure = null;
                }
            }
            return BuildSnapshot();
        }

        public LauncherSnapshot ReportFailure(string step, string message)
        {
            LauncherFailure failure = new LauncherFailure(step, message);
            if (_state != LauncherState.Failed
                || _failure == null
                || !string.Equals(_failure.Step, failure.Step, StringComparison.Ordinal)
                || !string.Equals(_failure.Message, failure.Message, StringComparison.Ordinal))
            {
                _state = LauncherState.Failed;
                _failure = failure;
            }
            return BuildSnapshot();
        }

        // Resumable recovery: go back to the state the preserved facts support.
        public LauncherSnapshot Retry()
        {
            if (_state == LauncherState.Failed)
            {
                _state = AssessState(_facts);
                if (_state != LauncherState.Failed)
                {
                    _failure = null;
                }
            }
            return BuildSnapshot();
        }

        // -- Diagnostics ----------------------------------------------------

        public DiagnosticsReport BuildDiagnostics()
        {
            List<DiagnosticsSection> sections = new List<DiagnosticsSection>();

            sections.Add(new DiagnosticsSection("Launcher",
                "Version: " + _launcherVersion + Environment.NewLine +
                "State: " + _state));

            sections.Add(new DiagnosticsSection("Environment",
                "OS: " + Environment.OSVersion + Environment.NewLine +
                "Architecture: " + (Environment.Is64BitOperatingSystem ? "x64" : "x86") +
                " (process: " + (Environment.Is64BitProcess ? "x64" : "x86") + ")" + Environment.NewLine +
                ".NET: " + Environment.Version));

            GitDiscoveryResult git = _facts.GitDiscovery;
            sections.Add(new DiagnosticsSection("Git",
                "Discovery: " + git.Summary + Environment.NewLine +
                "Source: " + git.SourceName + Environment.NewLine +
                "Path: " + Display(git.ExecutablePath) + Environment.NewLine +
                "Version: " + Display(git.Version) + Environment.NewLine +
                _ports.Git.Describe()));

            sections.Add(new DiagnosticsSection("Repository",
                "Path: " + Display(_facts.RepositoryPath) + Environment.NewLine +
                "Branch: " + Display(_facts.Branch) + Environment.NewLine +
                "Working tree: " + (_facts.IsWorkingTreeClean ? "clean" : "dirty")));

            sections.Add(new DiagnosticsSection("Manifest",
                "Status: " + (_facts.ManifestValid ? "valid" : "not validated in this build") + Environment.NewLine +
                "Required engine: " + Display(_facts.RequiredEngineVersion)));

            sections.Add(new DiagnosticsSection("Engine",
                "Installed version: " + Display(_facts.InstalledEngineVersion) + Environment.NewLine +
                "Matches manifest: " + (_facts.EngineMatchesRequired ? "yes" : "no")));

            sections.Add(new DiagnosticsSection("Network", _ports.Http.Describe()));
            sections.Add(new DiagnosticsSection("Storage", _ports.FileSystem.Describe()));
            sections.Add(new DiagnosticsSection("Processes", _ports.Processes.Describe()));

            sections.Add(new DiagnosticsSection("Log",
                "No launch log entries in this scaffold build."));

            return new DiagnosticsReport(sections);
        }

        // -- Internals ------------------------------------------------------

        private static string Display(string value)
        {
            return string.IsNullOrWhiteSpace(value) ? "unknown" : value;
        }

        private void ReassessIfStable()
        {
            if (!StatePolicy.IsTransient(_state))
            {
                _state = AssessState(_facts);
                if (_state != LauncherState.Failed)
                {
                    _failure = null;
                }
            }
        }

        private LauncherSnapshot Enter(LauncherState state)
        {
            if (_state != state)
            {
                _state = state;
            }
            return BuildSnapshot();
        }

        // No setup step may start until Git discovery has found a usable Git.
        // An in-progress operation is left alone so completion can reassess it.
        private bool CanStartSetup()
        {
            return _facts.PrerequisitesAvailable || StatePolicy.IsTransient(_state);
        }

        private static LauncherState AssessState(LauncherFacts facts)
        {
            if (!facts.PrerequisitesAvailable)
            {
                return LauncherState.PrerequisitesMissing;
            }
            if (!facts.RepositoryReady || !facts.ManifestValid)
            {
                return LauncherState.SetupNeeded;
            }
            if (!facts.EngineInstalled)
            {
                return LauncherState.SetupNeeded;
            }
            if (!facts.EngineMatchesRequired)
            {
                return LauncherState.EngineUpgradeRequired;
            }
            return LauncherState.Ready;
        }

        private LauncherSnapshot BuildSnapshot()
        {
            StatePolicyEntry policy = StatePolicy.For(_state);
            List<LauncherAction> enabled = new List<LauncherAction>(policy.EnabledActions);
            Dictionary<LauncherAction, string> disabled = new Dictionary<LauncherAction, string>();

            if (_state == LauncherState.Ready)
            {
                ApplyUpdateGuard(enabled, disabled);
            }

            LauncherStatus status = new LauncherStatus(
                _facts.RepositoryPath,
                _facts.Branch,
                _facts.IsWorkingTreeClean,
                _facts.InstalledEngineVersion,
                _facts.RequiredEngineVersion,
                _facts.IsGameOrEditorRunning,
                _facts.GitDiscovery);

            return new LauncherSnapshot(
                _state, policy.Reason, enabled, disabled, status, _failure, _launcherVersion,
                policy.PrerequisiteDownloadLabel, policy.PrerequisiteDownloadUrl);
        }

        // Update is intentionally conservative: clean main, no in-progress Git
        // operation, and no game/editor started by the launcher.
        private void ApplyUpdateGuard(List<LauncherAction> enabled, Dictionary<LauncherAction, string> disabled)
        {
            string reason = null;
            if (!_facts.IsMainBranch)
            {
                reason = "Update is only available on the main branch. Switch branches in GitHub Desktop.";
            }
            else if (!_facts.IsWorkingTreeClean)
            {
                reason = "Update is disabled while the working tree is not clean. Commit changes in GitHub Desktop.";
            }
            else if (_facts.IsOperationInProgress)
            {
                reason = "Update is disabled while a Git operation is in progress.";
            }
            else if (_facts.IsGameOrEditorRunning)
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
