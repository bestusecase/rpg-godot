using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;
using Launcher.Core.Ports;

namespace Launcher.Core.Tests
{
    // Fakes for the four narrow ports. Later tickets add operations to these
    // interfaces; the fakes grow with them. The Git fake now also answers
    // discovery, inspection, and clone so core scenarios can simulate a machine
    // with or without Git and every folder/clone outcome without real IO.
    internal sealed class TestPorts
    {
        public readonly FakeGitPort Git = new FakeGitPort();
        public readonly FakeHttpPort Http = new FakeHttpPort();
        public readonly FakeFileSystemPort FileSystem = new FakeFileSystemPort();
        public readonly FakeProcessPort Processes = new FakeProcessPort();

        public LauncherPorts ToPorts()
        {
            return new LauncherPorts(Git, Http, FileSystem, Processes);
        }
    }

    internal sealed class FakeGitPort : IGitPort
    {
        public int DescribeCalls { get; private set; }
        public string Description { get; set; } = "DIAG-GIT: fake git probe";
        public GitDiscoveryResult Discovery { get; set; } = GitDiscoveryResult.NotFound(false);
        public int DiscoverCalls { get; private set; }
        public RepositoryInspection Inspection { get; set; } = RepositoryInspection.NotRepository();
        public CloneOutcome NextCloneOutcome { get; set; } = CloneOutcome.Success("done");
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
            InspectCalls++;
            LastInspectedPath = path;
            return Inspection;
        }

        public CloneOutcome Clone(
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

        public string Describe()
        {
            DescribeCalls++;
            return Description;
        }
    }

    internal sealed class FakeHttpPort : IHttpPort
    {
        public int DescribeCalls { get; private set; }
        public string Description { get; set; } = "DIAG-HTTP: fake http probe";

        public string Describe()
        {
            DescribeCalls++;
            return Description;
        }
    }

    internal sealed class FakeFileSystemPort : IFileSystemPort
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

        public void AppendLog(string line)
        {
            LogLines.Add(line);
        }

        public string Describe()
        {
            DescribeCalls++;
            return Description;
        }
    }

    internal sealed class FakeProcessPort : IProcessPort
    {
        public int DescribeCalls { get; private set; }
        public string Description { get; set; } = "DIAG-PROC: fake process probe";

        public string Describe()
        {
            DescribeCalls++;
            return Description;
        }
    }
}
