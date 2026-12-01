using System;
using Launcher.Core.Ports;

namespace Launcher.Core
{
    // Aggregates the narrow dependencies so the facade has one constructor
    // dependency and later tickets can swap in real adapters as a unit. The
    // filesystem split keeps each responsibility on its own seam: settings,
    // rolling log, repository reads, engine cache, game-log naming, and the
    // shared existence/deletion primitives.
    public sealed class LauncherPorts
    {
        public LauncherPorts(
            IGitPort git,
            IHttpPort http,
            IFileSystemPort fileSystem,
            ISettingsPort settings,
            IRollingLogPort rollingLog,
            IRepositoryFilesPort repositoryFiles,
            IEngineCachePort engineCache,
            IGameLogPort gameLogs,
            IStorageDiagnosticsPort storageDiagnostics,
            IProcessPort processes,
            IShellPort shell)
        {
            if (git == null) throw new ArgumentNullException("git");
            if (http == null) throw new ArgumentNullException("http");
            if (fileSystem == null) throw new ArgumentNullException("fileSystem");
            if (settings == null) throw new ArgumentNullException("settings");
            if (rollingLog == null) throw new ArgumentNullException("rollingLog");
            if (repositoryFiles == null) throw new ArgumentNullException("repositoryFiles");
            if (engineCache == null) throw new ArgumentNullException("engineCache");
            if (gameLogs == null) throw new ArgumentNullException("gameLogs");
            if (storageDiagnostics == null) throw new ArgumentNullException("storageDiagnostics");
            if (processes == null) throw new ArgumentNullException("processes");
            if (shell == null) throw new ArgumentNullException("shell");

            Git = git;
            Http = http;
            FileSystem = fileSystem;
            Settings = settings;
            RollingLog = rollingLog;
            RepositoryFiles = repositoryFiles;
            EngineCache = engineCache;
            GameLogs = gameLogs;
            StorageDiagnostics = storageDiagnostics;
            Processes = processes;
            Shell = shell;
        }

        public IGitPort Git { get; private set; }
        public IHttpPort Http { get; private set; }
        public IFileSystemPort FileSystem { get; private set; }
        public ISettingsPort Settings { get; private set; }
        public IRollingLogPort RollingLog { get; private set; }
        public IRepositoryFilesPort RepositoryFiles { get; private set; }
        public IEngineCachePort EngineCache { get; private set; }
        public IGameLogPort GameLogs { get; private set; }
        public IStorageDiagnosticsPort StorageDiagnostics { get; private set; }
        public IProcessPort Processes { get; private set; }
        public IShellPort Shell { get; private set; }
    }
}
