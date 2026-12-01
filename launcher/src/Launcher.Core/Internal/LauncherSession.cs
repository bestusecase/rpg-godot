using System;
using Launcher.Core.Ports;

namespace Launcher.Core.Internal
{
    // Mutable state shared by the facade and its collaborators, plus the small
    // operations every one of them needs: logging, failure reporting, stable
    // reassessment, and snapshot construction. The facade stays a thin
    // delegation surface while each collaborator owns one seam.
    internal sealed class LauncherSession
    {
        public LauncherSession(LauncherPorts ports, string launcherVersion)
        {
            if (ports == null)
            {
                throw new ArgumentNullException("ports");
            }

            Ports = ports;
            LauncherVersion = string.IsNullOrWhiteSpace(launcherVersion)
                ? global::Launcher.Core.LauncherVersion.Value
                : launcherVersion;
            Facts = new LauncherFacts();
            FolderIsSuggested = true;
            ProgressMessage = string.Empty;
            GameCommand = string.Empty;
            GameLogPath = string.Empty;
            State = StateAssessor.Assess(Facts);
        }

        public LauncherPorts Ports { get; private set; }
        public string LauncherVersion { get; private set; }

        public LauncherFacts Facts { get; set; }
        public LauncherState State { get; set; }
        public LauncherFailure Failure { get; set; }

        public bool FolderIsSuggested { get; set; }
        public RepositorySource RepositorySource { get; set; }
        public string ProgressMessage { get; set; }
        public EngineManifest Manifest { get; set; }

        public GameProcessHandle GameHandle { get; set; }
        public string GameCommand { get; set; }
        public string GameLogPath { get; set; }
        public int? GameExitCode { get; set; }

        public LauncherSnapshot BuildSnapshot()
        {
            return SnapshotProjector.Build(this);
        }

        public void AppendLog(string message)
        {
            try
            {
                Ports.FileSystem.AppendLog(DateTime.Now.ToString("s") + " " + message);
            }
            catch
            {
                // A broken log must never break setup.
            }
        }

        public string LogPath
        {
            get
            {
                try { return Ports.FileSystem.LogPath ?? string.Empty; }
                catch { return string.Empty; }
            }
        }

        public string SafeDefaultFolder()
        {
            string folder = null;
            try
            {
                folder = Ports.FileSystem.GetDefaultRepositoryFolder();
            }
            catch
            {
                folder = null;
            }
            RepositoryFolderPath path;
            return RepositoryFolderPath.TryCreate(folder, out path) ? path.Value : string.Empty;
        }

        // One mapping from a read-only Git inspection to facts, shared by the
        // reuse path in setup and by the status refresh on window activation.
        public void ApplyInspectionFacts(RepositoryInspection inspection)
        {
            Facts.RepositoryReady = true;
            Facts.Branch = inspection.Branch;
            Facts.IsMainBranch = string.Equals(
                inspection.Branch, "main", StringComparison.OrdinalIgnoreCase);
            Facts.IsWorkingTreeClean = inspection.IsWorkingTreeClean;
            Facts.IsOperationInProgress = inspection.IsOperationInProgress;
            Facts.AheadBy = inspection.AheadBy;
            Facts.BehindBy = inspection.BehindBy;
        }

        // A failed step always names itself and points at the rolling log.
        public LauncherSnapshot FailStep(string step, string detail)
        {
            string path = LogPath;
            string message = detail + (string.IsNullOrWhiteSpace(path)
                ? string.Empty
                : " See the log at " + path + ".");
            AppendLog(step + ": " + detail);
            return ReportFailure(step, message);
        }

        public void ReassessIfStable()
        {
            if (!StatePolicy.IsTransient(State))
            {
                State = StateAssessor.Assess(Facts);
                if (State != LauncherState.Failed)
                {
                    Failure = null;
                }
            }
        }

        public LauncherSnapshot Enter(LauncherState state)
        {
            if (State != state)
            {
                State = state;
            }
            return BuildSnapshot();
        }

        // No setup step may start until Git discovery has found a usable Git.
        // An in-progress operation is left alone so completion can reassess it.
        public bool CanStartSetup()
        {
            return Facts.PrerequisitesAvailable || StatePolicy.IsTransient(State);
        }

        // Ends a transient operation and re-assesses from the preserved facts.
        public LauncherSnapshot CompleteTransient()
        {
            if (State == LauncherState.Running)
            {
                Facts.IsGameOrEditorRunning = false;
            }
            if (StatePolicy.IsTransient(State))
            {
                State = StateAssessor.Assess(Facts);
                if (State != LauncherState.Failed)
                {
                    Failure = null;
                }
            }
            return BuildSnapshot();
        }

        public LauncherSnapshot ReportFailure(string step, string message)
        {
            LauncherFailure failure = new LauncherFailure(step, message);
            if (State != LauncherState.Failed
                || Failure == null
                || !string.Equals(Failure.Step, failure.Step, StringComparison.Ordinal)
                || !string.Equals(Failure.Message, failure.Message, StringComparison.Ordinal))
            {
                State = LauncherState.Failed;
                Failure = failure;
            }
            return BuildSnapshot();
        }

        // Resumable recovery: go back to the state the preserved facts support.
        public LauncherSnapshot Retry()
        {
            if (State == LauncherState.Failed)
            {
                State = StateAssessor.Assess(Facts);
                if (State != LauncherState.Failed)
                {
                    Failure = null;
                }
            }
            return BuildSnapshot();
        }

        public static string Display(string value)
        {
            return string.IsNullOrWhiteSpace(value) ? "unknown" : value;
        }
    }
}
