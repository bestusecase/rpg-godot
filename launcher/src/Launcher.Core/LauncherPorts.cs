using System;
using Launcher.Core.Ports;

namespace Launcher.Core
{
    // Aggregates the narrow dependencies so the facade has one constructor
    // dependency and later tickets can swap in real adapters as a unit.
    public sealed class LauncherPorts
    {
        public LauncherPorts(
            IGitPort git,
            IHttpPort http,
            IFileSystemPort fileSystem,
            IProcessPort processes,
            IShellPort shell)
        {
            if (git == null) throw new ArgumentNullException("git");
            if (http == null) throw new ArgumentNullException("http");
            if (fileSystem == null) throw new ArgumentNullException("fileSystem");
            if (processes == null) throw new ArgumentNullException("processes");
            if (shell == null) throw new ArgumentNullException("shell");

            Git = git;
            Http = http;
            FileSystem = fileSystem;
            Processes = processes;
            Shell = shell;
        }

        public IGitPort Git { get; private set; }
        public IHttpPort Http { get; private set; }
        public IFileSystemPort FileSystem { get; private set; }
        public IProcessPort Processes { get; private set; }
        public IShellPort Shell { get; private set; }
    }
}
