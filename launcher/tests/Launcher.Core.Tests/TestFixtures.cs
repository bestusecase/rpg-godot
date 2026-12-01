using System;
using System.Threading;
using Launcher.Core.Ports;
using Xunit;

namespace Launcher.Core.Tests
{
    // Fixtures shared by the launcher scenarios. They describe the same pinned
    // engine and checkout so each scenario only states what makes it different.
    internal static class TestFixtures
    {
        public const string RepositoryPath = @"C:\Projects\rpg-godot";
        public const string LauncherLogPath =
            @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\launcher.log";
        public const string EditorLogPath =
            @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\logs\editor-test.log";
        public const string GameLogPath =
            @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\logs\game-20261130-120000-abcd1234.log";
        public const string ValidUrl =
            "https://github.com/godotengine/godot/releases/download/4.7.2-stable/Godot_v4.7.2-stable_win64.exe.zip";
        public const string ValidSha =
            "731980f9608d61333e5baf54a2ef17210acc7a538446c0cb9969f002aca1e953";
        public const long ValidSize = 86013866;
        public const string EditorExe = "Godot_v4.7.2-stable_win64.exe";
        public const string ConsoleExe = "Godot_v4.7.2-stable_win64_console.exe";
        public const string MainScene = "res://scenes/town.tscn";
        public const string EngineVersionOutput = "4.7.2.stable.official.[96d4f267e]";

        // The pinned engine as the core sees it after parsing the manifest.
        public static readonly EngineVersion PinnedEngine = EngineVersion.Parse("4.7.2");

        public static string Manifest(
            int schema = 1,
            string version = "4.7.2",
            string url = ValidUrl,
            string sha = ValidSha,
            long size = ValidSize,
            string editor = EditorExe,
            string consoleExe = ConsoleExe)
        {
            return string.Format(
                "{{\"schemaVersion\":{0},\"engineVersion\":\"{1}\",\"download\":" +
                "{{\"url\":\"{2}\",\"sha256\":\"{3}\",\"byteSize\":{4}}}," +
                "\"executables\":{{\"editor\":\"{5}\",\"console\":\"{6}\"}}}}",
                schema, version, url, sha, size, editor, consoleExe);
        }

        public static GitDiscoveryResult DiscoveredGit()
        {
            return new GitDiscoveryResult(
                GitDiscoverySource.Path, @"C:\Tools\git.exe", "git version 2.46.0", false);
        }

        // A machine with Git, the pinned manifest, and the port readings that
        // make install verification succeed. Scenarios then add the checkout,
        // scene, log path, or cached engine they exercise.
        public static TestPorts ConfiguredPorts()
        {
            TestPorts ports = new TestPorts();
            ports.Git.Discovery = DiscoveredGit();
            ports.FileSystem.LogFilePath = LauncherLogPath;
            ports.FileSystem.ManifestText = Manifest();
            ports.FileSystem.DownloadedLength = ValidSize;
            ports.FileSystem.ComputedSha256 = ValidSha;
            ports.Processes.EngineVersionOutput = EngineVersionOutput;
            return ports;
        }

        public static LauncherCore CoreWithCheckout(TestPorts ports)
        {
            LauncherCore core = new LauncherCore(ports.ToPorts(), "0.0.0-test");
            core.DiscoverGit();
            LauncherFacts facts = core.Facts;
            facts.RepositoryReady = true;
            facts.RepositoryPath = RepositoryPath;
            facts.Branch = "main";
            facts.IsMainBranch = true;
            facts.IsWorkingTreeClean = true;
            core.ApplyFacts(facts);
            core.ReadEngineManifest();
            return core;
        }

        // Bring a core to Ready through the real setup sequence (manifest read,
        // engine verified and installed).
        public static LauncherCore ReadyCore(TestPorts ports)
        {
            LauncherCore core = CoreWithCheckout(ports);
            Assert.Equal(
                LauncherState.Ready,
                core.InstallEngine(new ProgressCapture(), CancellationToken.None).State);
            return core;
        }

        public static string LogText(TestPorts ports)
        {
            return string.Join(" ", ports.FileSystem.LogLines);
        }

        private sealed class ProgressCapture : IProgress<string>
        {
            public void Report(string value)
            {
            }
        }
    }
}
