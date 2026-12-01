using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;
using Launcher.Core;
using Launcher.Core.Ports;

namespace Launcher.Core.Tests
{
    // Fakes for the narrow ports. The filesystem fakes are one test double
    // implementing every split seam (settings, rolling log, repository files,
    // engine cache, game-log naming, shared primitives, storage diagnostics),
    // so scenarios keep the familiar ports.FileSystem surface while the core
    // depends on the narrow interfaces. The Git fake also answers discovery,
    // inspection, and clone so scenarios can simulate a machine with or without
    // Git and every folder/clone outcome without real IO.
    internal sealed class TestPorts
    {
        public readonly List<string> Operations = new List<string>();
        public readonly FakeGitPort Git = new FakeGitPort();
        public readonly FakeHttpPort Http = new FakeHttpPort();
        public readonly FakeFileSystemPort FileSystem = new FakeFileSystemPort();
        public readonly FakeProcessPort Processes = new FakeProcessPort();
        public readonly FakeShellPort Shell = new FakeShellPort();

        public TestPorts()
        {
            // All fakes write to one ordered trace so tests can assert safety
            // order across ports (for example: hash before extract).
            Git.Operations = Operations;
            Http.Operations = Operations;
            FileSystem.Operations = Operations;
            Processes.Operations = Operations;
            Shell.Operations = Operations;
        }

        public LauncherPorts ToPorts()
        {
            // The one filesystem double satisfies every split seam, so the
            // aggregate wires the same instance into each narrow port.
            return new LauncherPorts(
                Git,
                Http,
                FileSystem,
                FileSystem,
                FileSystem,
                FileSystem,
                FileSystem,
                FileSystem,
                FileSystem,
                Processes,
                Shell);
        }
    }

    internal sealed class FakeGitPort : IGitPort
    {
        public List<string> Operations { get; set; } = new List<string>();
        public int DescribeCalls { get; private set; }
        public string Description { get; set; } = "DIAG-GIT: fake git probe";
        public GitDiscoveryResult Discovery { get; set; } = GitDiscoveryResult.NotFound(false);
        public int DiscoverCalls { get; private set; }
        public RepositoryInspection Inspection { get; set; } = RepositoryInspection.NotRepository();
        public OperationOutcome NextCloneOutcome { get; set; } = OperationOutcome.Success("done");
        public Action DuringClone { get; set; }
        public bool EmitProgress { get; set; } = true;
        public int CloneCalls { get; private set; }
        public int InspectCalls { get; private set; }
        public GitCloneRequest LastCloneRequest { get; private set; }
        public CancellationToken LastCloneToken { get; private set; }
        public string LastInspectedPath { get; private set; }

        public GitDiscoveryResult Discover()
        {
            DiscoverCalls++;
            return Discovery;
        }

        public RepositoryInspection InspectRepository(string path)
        {
            Operations.Add("repository-inspect");
            InspectCalls++;
            LastInspectedPath = path;
            return Inspection;
        }

        public OperationOutcome Clone(
            GitCloneRequest request,
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            CloneCalls++;
            LastCloneRequest = request;
            LastCloneToken = cancellationToken;
            if (EmitProgress && progress != null)
            {
                progress.Report("Cloning into 'rpg-godot'...");
                progress.Report("Receiving objects: 42%");
            }
            if (DuringClone != null)
            {
                DuringClone();
            }
            return NextCloneOutcome;
        }

        public UpdateOutcome NextUpdateOutcome { get; set; } =
            UpdateOutcome.UpToDate("main is already up to date.");
        public Action DuringFastForward { get; set; }
        public bool EmitUpdateProgress { get; set; } = true;
        public int FastForwardCalls { get; private set; }
        public string LastFastForwardPath { get; private set; }
        public CancellationToken LastFastForwardToken { get; private set; }

        public UpdateOutcome FastForward(
            string path,
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            Operations.Add("git-fast-forward");
            FastForwardCalls++;
            LastFastForwardPath = path;
            LastFastForwardToken = cancellationToken;
            if (EmitUpdateProgress && progress != null)
            {
                progress.Report("Fetching origin...");
                progress.Report("Fast-forwarding main...");
            }
            if (DuringFastForward != null)
            {
                DuringFastForward();
            }
            return NextUpdateOutcome;
        }

        public string Describe()
        {
            DescribeCalls++;
            return Description;
        }
    }

    internal sealed class FakeHttpPort : IHttpPort
    {
        public List<string> Operations { get; set; } = new List<string>();
        public int DescribeCalls { get; private set; }
        public string Description { get; set; } = "DIAG-HTTP: fake http probe";
        public OperationOutcome NextDownloadOutcome { get; set; } = OperationOutcome.Success("downloaded");
        public string LastUrl { get; private set; }
        public string LastDestination { get; private set; }
        public CancellationToken LastToken { get; private set; }
        public Action DuringDownload { get; set; }
        public bool EmitProgress { get; set; } = true;
        public int DownloadCalls { get; private set; }

        public OperationOutcome Download(
            string url,
            string temporaryPath,
            IProgress<string> progress,
            CancellationToken cancellationToken)
        {
            Operations.Add("download");
            DownloadCalls++;
            LastUrl = url;
            LastDestination = temporaryPath;
            LastToken = cancellationToken;
            if (EmitProgress && progress != null)
            {
                progress.Report("Downloading 25%");
                progress.Report("Downloading 100%");
            }
            if (DuringDownload != null)
            {
                DuringDownload();
            }
            return NextDownloadOutcome;
        }

        public string Describe()
        {
            DescribeCalls++;
            return Description;
        }
    }

    internal sealed class FakeFileSystemPort :
        IFileSystemPort,
        ISettingsPort,
        IRollingLogPort,
        IRepositoryFilesPort,
        IEngineCachePort,
        IGameLogPort,
        IStorageDiagnosticsPort
    {
        public int DescribeCalls { get; private set; }
        public string Description { get; set; } = "DIAG-FS: fake filesystem probe";
        public string DefaultRepositoryFolder { get; set; } = @"C:\Users\friend\Projects\rpg-godot";
        public string LogFilePath { get; set; } = @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\launcher.log";
        public string SettingValue { get; set; }
        public bool SettingThrows { get; set; }
        public readonly HashSet<string> ExistingDirectories =
            new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        public readonly HashSet<string> NonEmptyDirectories =
            new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        public readonly List<string> SavedSettings = new List<string>();
        public readonly List<string> LogLines = new List<string>();

        // Engine-cache observations. Operations is the shared ordered trace so
        // safety ordering (check-size, hash, extract, verify-version, commit)
        // is observable without reaching into private methods.
        public List<string> Operations { get; set; } = new List<string>();
        public readonly List<string> DeletedFiles = new List<string>();
        public readonly List<string> DeletedDirectories = new List<string>();
        public readonly List<string> LastExtractedEntries = new List<string>();
        public string ManifestText { get; set; }
        public string NextTemporaryFile { get; set; } =
            @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\engines\godot-4.7.2.tmp";
        public string NextStagingPath { get; set; } =
            @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\engines\.stage-4.7.2";
        public long DownloadedLength { get; set; }
        public string ComputedSha256 { get; set; } = string.Empty;
        public bool ExtractThrows { get; set; }
        public string LastCommitStaging { get; private set; }
        public string LastCommitVersion { get; private set; }
        public string LastManifestPath { get; private set; }
        public readonly HashSet<string> ExistingFiles =
            new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        public string MainScene { get; set; } = string.Empty;
        public string GameLogPathValue { get; set; } =
            @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\logs\game-test.log";
        public string LastMainScenePath { get; private set; }
        public readonly List<string> CreatedGameLogPaths = new List<string>();

        public string LastSavedSetting
        {
            get { return SavedSettings.Count == 0 ? null : SavedSettings[SavedSettings.Count - 1]; }
        }

        public int SaveCalls { get { return SavedSettings.Count; } }

        public string GetDefaultRepositoryFolder()
        {
            return DefaultRepositoryFolder;
        }

        public string ReadRepositoryFolderSetting()
        {
            if (SettingThrows)
            {
                throw new InvalidDataException("corrupt settings");
            }
            return SettingValue;
        }

        public void WriteRepositoryFolderSetting(string path)
        {
            SavedSettings.Add(path);
            SettingValue = path;
        }

        public bool DirectoryExists(string path)
        {
            return ExistingDirectories.Contains(path);
        }

        public bool IsDirectoryEmpty(string path)
        {
            return !NonEmptyDirectories.Contains(path);
        }

        public string LogPath { get { return LogFilePath; } }

        public int ReadRecentLogLinesCalls { get; private set; }
        public int LastRecentLogLineCount { get; private set; }
        public bool ReadRecentLogLinesThrows { get; set; }

        public IReadOnlyList<string> ReadRecentLogLines(int count)
        {
            ReadRecentLogLinesCalls++;
            LastRecentLogLineCount = count;
            if (ReadRecentLogLinesThrows)
            {
                throw new IOException("corrupt log");
            }
            List<string> recent = new List<string>();
            for (int i = System.Math.Max(0, LogLines.Count - count); i < LogLines.Count; i++)
            {
                recent.Add(LogLines[i]);
            }
            return recent;
        }

        public void AppendLog(string line)
        {
            LogLines.Add(line);
        }

        public string ReadEngineManifest(string repositoryPath)
        {
            LastManifestPath = repositoryPath;
            return ManifestText;
        }

        public string ReadMainScene(string repositoryPath)
        {
            Operations.Add("read-main-scene");
            LastMainScenePath = repositoryPath;
            return MainScene;
        }

        public string CreateGameLogPath()
        {
            Operations.Add("create-game-log");
            CreatedGameLogPaths.Add(GameLogPathValue);
            return GameLogPathValue;
        }

        public string EngineInstallPath(EngineVersion version)
        {
            return System.IO.Path.Combine(
                @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\engines",
                version.ToString());
        }

        public string EngineExecutablePath(string versionOrStagingPath, string executableName)
        {
            return System.IO.Path.Combine(versionOrStagingPath, executableName);
        }

        public string CreateTemporaryFile(string prefix)
        {
            Operations.Add("create-temp");
            return NextTemporaryFile;
        }

        public string CreateStagingDirectory(string prefix)
        {
            Operations.Add("create-staging");
            return NextStagingPath;
        }

        public bool FileExists(string path)
        {
            return ExistingFiles.Contains(path);
        }

        public long FileLength(string path)
        {
            Operations.Add("check-size");
            return DownloadedLength;
        }

        public string ComputeSha256(string path)
        {
            Operations.Add("hash");
            return ComputedSha256;
        }

        public IReadOnlyList<string> ExtractArchive(
            string archivePath, string destination, IReadOnlyList<string> expectedEntries)
        {
            Operations.Add("extract");
            LastExtractedEntries.Clear();
            for (int i = 0; i < expectedEntries.Count; i++)
            {
                LastExtractedEntries.Add(expectedEntries[i]);
            }
            if (ExtractThrows)
            {
                throw new IOException("simulated partial extraction");
            }
            return LastExtractedEntries;
        }

        public void CommitInstall(string stagingPath, string versionPath)
        {
            Operations.Add("commit");
            LastCommitStaging = stagingPath;
            LastCommitVersion = versionPath;
            ExistingDirectories.Add(versionPath);
            // A committed install carries the verified executables with it.
            for (int i = 0; i < LastExtractedEntries.Count; i++)
            {
                ExistingFiles.Add(EngineExecutablePath(versionPath, LastExtractedEntries[i]));
            }
        }

        public void DeleteFile(string path)
        {
            Operations.Add("delete-file");
            DeletedFiles.Add(path);
        }

        public void DeleteDirectory(string path)
        {
            Operations.Add("delete-dir");
            DeletedDirectories.Add(path);
            ExistingDirectories.Remove(path);
            NonEmptyDirectories.Remove(path);
            ExistingFiles.RemoveWhere(delegate(string file)
            {
                return file.StartsWith(path + "\\", StringComparison.OrdinalIgnoreCase)
                    || file.StartsWith(path + "/", StringComparison.OrdinalIgnoreCase);
            });
        }

        public string Describe()
        {
            DescribeCalls++;
            return Description;
        }
    }

    internal sealed class FakeProcessPort : IProcessPort
    {
        public List<string> Operations { get; set; } = new List<string>();
        public int DescribeCalls { get; private set; }
        public string Description { get; set; } = "DIAG-PROC: fake process probe";
        public string EngineVersionOutput { get; set; } = "4.7.2.stable.official.[96d4f267e]";
        public readonly List<string> VersionChecks = new List<string>();
        public int LaunchCalls { get; private set; }
        public GameLaunchRequest LastLaunchRequest { get; private set; }
        public GameProcessHandle LastHandle { get; private set; }
        public int StatusChecks { get; private set; }
        public bool GameHasExited { get; set; }
        public int GameExitCode { get; set; }

        public string ReadEngineVersion(string executablePath)
        {
            Operations.Add("verify-version");
            VersionChecks.Add(executablePath);
            return EngineVersionOutput;
        }

        public GameProcessHandle LaunchGame(GameLaunchRequest request)
        {
            Operations.Add("launch-game");
            LaunchCalls++;
            LastLaunchRequest = request;
            LastHandle = new GameProcessHandle(4242 + LaunchCalls);
            return LastHandle;
        }

        public GameProcessStatus GetGameProcessStatus(GameProcessHandle handle)
        {
            Operations.Add("check-game-process");
            StatusChecks++;
            if (handle == null)
            {
                return GameProcessStatus.Exited(null);
            }
            return GameHasExited
                ? GameProcessStatus.Exited(GameExitCode)
                : GameProcessStatus.Running();
        }

        public string Describe()
        {
            DescribeCalls++;
            return Description;
        }
    }

    internal sealed class FakeShellPort : IShellPort
    {
        public List<string> Operations { get; set; } = new List<string>();
        public int DescribeCalls { get; private set; }
        public string Description { get; set; } = "DIAG-SHELL: fake shell probe";
        public int OpenFolderCalls { get; private set; }
        public string LastOpenedFolder { get; private set; }
        public bool OpenFolderThrows { get; set; }
        public int OpenUrlCalls { get; private set; }
        public string LastOpenedUrl { get; private set; }
        public bool OpenUrlThrows { get; set; }
        public int OpenFileCalls { get; private set; }
        public string LastOpenedFile { get; private set; }
        public bool OpenFileThrows { get; set; }

        public void OpenFolder(string path)
        {
            Operations.Add("open-folder");
            OpenFolderCalls++;
            LastOpenedFolder = path;
            if (OpenFolderThrows)
            {
                throw new InvalidOperationException("simulated explorer failure");
            }
        }

        public void OpenUrl(string url)
        {
            Operations.Add("open-url");
            OpenUrlCalls++;
            LastOpenedUrl = url;
            if (OpenUrlThrows)
            {
                throw new InvalidOperationException("simulated browser failure");
            }
        }

        public void OpenFile(string path)
        {
            Operations.Add("open-file");
            OpenFileCalls++;
            LastOpenedFile = path;
            if (OpenFileThrows)
            {
                throw new InvalidOperationException("simulated file handler failure");
            }
        }

        public string Describe()
        {
            DescribeCalls++;
            return Description;
        }
    }
}
