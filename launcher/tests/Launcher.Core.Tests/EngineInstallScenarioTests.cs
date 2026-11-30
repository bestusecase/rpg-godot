using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;
using Launcher.Core.Ports;
using Xunit;

namespace Launcher.Core.Tests
{
    // Engine setup is observed only through LauncherCore and fake ports. Each
    // scenario names what the co-developer sees; assertions cover state, actions,
    // reasons, and safety (nothing extracted before verification, nothing
    // committed before the engine version is checked). No WinForms layout and no
    // private methods are involved.
    public sealed class EngineInstallScenarioTests
    {
        private const string ValidUrl =
            "https://github.com/godotengine/godot/releases/download/4.7.2-stable/Godot_v4.7.2-stable_win64.exe.zip";
        private const string ValidSha =
            "731980f9608d61333e5baf54a2ef17210acc7a538446c0cb9969f002aca1e953";
        private const long ValidSize = 86013866;
        private const string EditorExe = "Godot_v4.7.2-stable_win64.exe";
        private const string ConsoleExe = "Godot_v4.7.2-stable_win64_console.exe";
        private const string RepositoryPath = @"C:\Projects\rpg-godot";
        private const string LogPath = @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\launcher.log";

        private static string Manifest(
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

        private static TestPorts ConfiguredPorts()
        {
            TestPorts ports = new TestPorts();
            ports.Git.Discovery = new GitDiscoveryResult(
                GitDiscoverySource.Path, @"C:\Tools\git.exe", "git version 2.46.0", false);
            ports.FileSystem.LogFilePath = LogPath;
            ports.FileSystem.ManifestText = Manifest();
            ports.FileSystem.DownloadedLength = ValidSize;
            ports.FileSystem.ComputedSha256 = ValidSha;
            ports.Processes.EngineVersionOutput = "4.7.2.stable.official.[96d4f267e]";
            return ports;
        }

        private static LauncherCore CreateCore(TestPorts ports)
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
            return core;
        }

        private static string Operations(TestPorts ports)
        {
            return string.Join("|", ports.Operations);
        }

        [Fact]
        public void ValidManifest_DownloadsVerifiesAndInstallsEngineUntilSetupIsReady()
        {
            TestPorts ports = ConfiguredPorts();
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot reading = core.ReadEngineManifest();

            Assert.Equal(LauncherState.SetupNeeded, reading.State);
            Assert.True(core.Facts.ManifestValid);
            Assert.Equal("4.7.2", reading.Status.RequiredEngineVersion);
            Assert.False(reading.IsEnabled(LauncherAction.Play));

            ProgressCapture progress = new ProgressCapture();
            LauncherSnapshot installing = null;
            ports.Http.DuringDownload = delegate { installing = core.Snapshot; };

            LauncherSnapshot ready = core.InstallEngine(progress, CancellationToken.None);

            Assert.Equal(LauncherState.InstallingEngine, installing.State);
            Assert.False(installing.IsEnabled(LauncherAction.Play));
            Assert.True(installing.IsEnabled(LauncherAction.Diagnostics));
            Assert.Contains("engine", installing.Reason.ToLowerInvariant());

            Assert.Equal(LauncherState.Ready, ready.State);
            Assert.True(ready.IsEnabled(LauncherAction.Play));
            Assert.True(ready.IsEnabled(LauncherAction.OpenEditor));
            Assert.True(ready.IsEnabled(LauncherAction.Update));
            Assert.True(ready.IsEnabled(LauncherAction.OpenFolder));
            Assert.Equal("4.7.2", ready.Status.InstalledEngineVersion);
            Assert.Equal("4.7.2", ready.Status.RequiredEngineVersion);
            Assert.True(core.Facts.EngineInstalled);
            Assert.True(core.Facts.EngineMatchesRequired);
            Assert.Null(ready.Failure);

            Assert.Equal(1, ports.Http.DownloadCalls);
            Assert.Equal(ValidUrl, ports.Http.LastUrl);
            Assert.Equal(ports.FileSystem.NextTemporaryFile, ports.Http.LastDestination);
            Assert.Equal(CancellationToken.None, ports.Http.LastToken);
            Assert.Contains("Downloading", string.Join("|", progress.Messages));
            Assert.Contains("download", Operations(ports));

            // Safety order: hash and size are checked before extraction, and the
            // engine version is checked before anything is committed to the cache.
            int size = ports.Operations.IndexOf("check-size");
            int hash = ports.Operations.IndexOf("hash");
            int extract = ports.Operations.IndexOf("extract");
            int verify = ports.Operations.IndexOf("verify-version");
            int commit = ports.Operations.IndexOf("commit");
            Assert.True(size >= 0 && hash > size && extract > hash && verify > extract && commit > verify,
                "Unexpected safety order: " + Operations(ports));

            Assert.Equal(2, ports.FileSystem.LastExtractedEntries.Count);
            Assert.Contains(EditorExe, ports.FileSystem.LastExtractedEntries);
            Assert.Contains(ConsoleExe, ports.FileSystem.LastExtractedEntries);
            Assert.Equal(ports.FileSystem.NextStagingPath, ports.FileSystem.LastCommitStaging);
            Assert.Equal(ports.FileSystem.EngineInstallPath("4.7.2"), ports.FileSystem.LastCommitVersion);
            Assert.Contains("delete-file", Operations(ports));
            Assert.Contains("delete-dir", Operations(ports));
            Assert.Contains("engine-install", string.Join(" ", ports.FileSystem.LogLines).ToLowerInvariant());
            Assert.Contains("installed", ready.ProgressMessage.ToLowerInvariant());
        }

        [Fact]
        public void MissingManifest_FailsWithAClearStepAndCanBeRetried()
        {
            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.ManifestText = null;
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot failed = core.ReadEngineManifest();

            Assert.Equal(LauncherState.Failed, failed.State);
            Assert.Equal("manifest", failed.Failure.Step);
            Assert.Contains("missing", failed.Failure.Message.ToLowerInvariant());
            Assert.Contains(LogPath, failed.Failure.Message);
            Assert.False(failed.IsEnabled(LauncherAction.Play));
            Assert.True(failed.IsEnabled(LauncherAction.Setup));
            Assert.Contains("Retry", failed.Reason);
            Assert.Equal(0, ports.Http.DownloadCalls);
            Assert.DoesNotContain("extract", Operations(ports));

            ports.FileSystem.ManifestText = Manifest();
            Assert.Equal(LauncherState.SetupNeeded, core.Retry().State);
            Assert.Null(core.Snapshot.Failure);
        }

        [Fact]
        public void MalformedManifest_IsRejectedBeforeAnyDownload()
        {
            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.ManifestText = "{ this is not json";
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot failed = core.ReadEngineManifest();

            Assert.Equal(LauncherState.Failed, failed.State);
            Assert.Equal("manifest", failed.Failure.Step);
            Assert.Contains("parse", failed.Failure.Message.ToLowerInvariant());
            Assert.Equal(0, ports.Http.DownloadCalls);

            TestPorts missingField = ConfiguredPorts();
            missingField.FileSystem.ManifestText =
                Manifest().Replace("\"engineVersion\":\"4.7.2\",", string.Empty);
            LauncherSnapshot incomplete = CreateCore(missingField).ReadEngineManifest();

            Assert.Equal(LauncherState.Failed, incomplete.State);
            Assert.Equal("manifest", incomplete.Failure.Step);
            Assert.Contains("engineVersion", incomplete.Failure.Message);
            Assert.Equal(0, missingField.Http.DownloadCalls);
        }

        [Fact]
        public void NonHttpsUrlOrDisallowedHost_IsRejectedBeforeAnyDownload()
        {
            TestPorts insecure = ConfiguredPorts();
            insecure.FileSystem.ManifestText = Manifest(url: ValidUrl.Replace("https://", "http://"));
            LauncherSnapshot nonHttps = CreateCore(insecure).ReadEngineManifest();

            Assert.Equal("manifest", nonHttps.Failure.Step);
            Assert.Contains("HTTPS", nonHttps.Failure.Message);
            Assert.Equal(0, insecure.Http.DownloadCalls);

            TestPorts wrongHost = ConfiguredPorts();
            wrongHost.FileSystem.ManifestText =
                Manifest(url: "https://evil.example.net/godot/Godot_v4.7.2-stable_win64.exe.zip");
            LauncherSnapshot host = CreateCore(wrongHost).ReadEngineManifest();

            Assert.Equal("manifest", host.Failure.Step);
            Assert.Contains("host", host.Failure.Message.ToLowerInvariant());
            Assert.Equal(0, wrongHost.Http.DownloadCalls);
        }

        [Fact]
        public void UnsafeManifestFields_BadChecksumShapeVersionShapeAndFileNames_AreRejected()
        {
            TestPorts badHash = ConfiguredPorts();
            badHash.FileSystem.ManifestText = Manifest(sha: "not-a-sha256");
            Assert.Contains("SHA-256", CreateCore(badHash).ReadEngineManifest().Failure.Message);

            TestPorts badVersion = ConfiguredPorts();
            badVersion.FileSystem.ManifestText = Manifest(version: "latest");
            Assert.Contains("version", CreateCore(badVersion).ReadEngineManifest().Failure.Message.ToLowerInvariant());

            TestPorts traversal = ConfiguredPorts();
            traversal.FileSystem.ManifestText = Manifest(editor: "../evil.exe");
            Assert.Contains("file name", CreateCore(traversal).ReadEngineManifest().Failure.Message.ToLowerInvariant());

            TestPorts badSize = ConfiguredPorts();
            badSize.FileSystem.ManifestText = Manifest(size: 0);
            Assert.Contains("byte", CreateCore(badSize).ReadEngineManifest().Failure.Message.ToLowerInvariant());
        }

        [Fact]
        public void BadChecksum_RejectsTheDownloadBeforeExtractionAndDeletesTheTemporaryFile()
        {
            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.ComputedSha256 = new string('0', 64);
            LauncherCore core = CreateCore(ports);
            core.ReadEngineManifest();

            LauncherSnapshot failed = core.InstallEngine(new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Failed, failed.State);
            Assert.Equal("engine-install", failed.Failure.Step);
            Assert.Contains("checksum", failed.Failure.Message.ToLowerInvariant());
            Assert.Contains(LogPath, failed.Failure.Message);
            Assert.False(failed.IsEnabled(LauncherAction.Play));
            Assert.True(failed.IsEnabled(LauncherAction.Setup));
            Assert.Equal(1, ports.Http.DownloadCalls);
            Assert.DoesNotContain("extract", Operations(ports));
            Assert.DoesNotContain("verify-version", Operations(ports));
            Assert.DoesNotContain("commit", Operations(ports));
            Assert.Contains(ports.FileSystem.NextTemporaryFile, string.Join("|", ports.FileSystem.DeletedFiles));
        }

        [Fact]
        public void DownloadedByteSizeMismatch_IsRejectedBeforeHashingOrExtraction()
        {
            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.DownloadedLength = 12345;
            LauncherCore core = CreateCore(ports);
            core.ReadEngineManifest();

            LauncherSnapshot failed = core.InstallEngine(new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Failed, failed.State);
            Assert.Equal("engine-install", failed.Failure.Step);
            Assert.Contains("size", failed.Failure.Message.ToLowerInvariant());
            Assert.DoesNotContain("hash", Operations(ports));
            Assert.DoesNotContain("extract", Operations(ports));
            Assert.DoesNotContain("commit", Operations(ports));
        }

        [Fact]
        public void DownloadFailure_NamesTheStepPointsAtTheLogAndIsRetryable()
        {
            TestPorts ports = ConfiguredPorts();
            ports.Http.NextDownloadOutcome = DownloadOutcome.Failure("HTTP 503 while fetching Godot");
            LauncherCore core = CreateCore(ports);
            core.ReadEngineManifest();

            LauncherSnapshot failed = core.InstallEngine(new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Failed, failed.State);
            Assert.Equal("engine-install", failed.Failure.Step);
            Assert.Contains("HTTP 503", failed.Failure.Message);
            Assert.Contains(LogPath, failed.Failure.Message);
            Assert.Equal(0, CountOperations(ports, "extract"));
            Assert.DoesNotContain("commit", Operations(ports));
            Assert.Contains(ports.FileSystem.NextTemporaryFile, string.Join("|", ports.FileSystem.DeletedFiles));
            Assert.Equal(LauncherState.SetupNeeded, core.Retry().State);

            ports.Http.NextDownloadOutcome = DownloadOutcome.Success("Download complete.");
            LauncherSnapshot recovered = core.InstallEngine(new ProgressCapture(), CancellationToken.None);
            Assert.Equal(LauncherState.Ready, recovered.State);
            Assert.Equal(2, ports.Http.DownloadCalls);
        }

        [Fact]
        public void EngineVersionMismatch_IsDiscardedWithoutCommittingAnInstall()
        {
            TestPorts ports = ConfiguredPorts();
            ports.Processes.EngineVersionOutput = "4.8.0.stable.official.[0000000]";
            LauncherCore core = CreateCore(ports);
            core.ReadEngineManifest();

            LauncherSnapshot failed = core.InstallEngine(new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Failed, failed.State);
            Assert.Equal("engine-install", failed.Failure.Step);
            Assert.Contains("version", failed.Failure.Message.ToLowerInvariant());
            Assert.DoesNotContain("commit", Operations(ports));
            Assert.False(core.Facts.EngineInstalled);
            Assert.Contains(ports.FileSystem.NextStagingPath, string.Join("|", ports.FileSystem.DeletedDirectories));
        }

        [Fact]
        public void PartialInstall_DiscardsStagingAndSucceedsOnRetryWithoutManualCleanup()
        {
            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.ExtractThrows = true;
            LauncherCore core = CreateCore(ports);
            core.ReadEngineManifest();

            LauncherSnapshot failed = core.InstallEngine(new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Failed, failed.State);
            Assert.Equal("engine-install", failed.Failure.Step);
            Assert.DoesNotContain("commit", Operations(ports));
            Assert.Contains(ports.FileSystem.NextStagingPath, string.Join("|", ports.FileSystem.DeletedDirectories));
            Assert.Contains(ports.FileSystem.NextTemporaryFile, string.Join("|", ports.FileSystem.DeletedFiles));

            ports.FileSystem.ExtractThrows = false;
            Assert.Equal(LauncherState.SetupNeeded, core.Retry().State);
            LauncherSnapshot recovered = core.InstallEngine(new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Ready, recovered.State);
            Assert.NotNull(ports.FileSystem.LastCommitVersion);
            Assert.Null(recovered.Failure);
        }

        [Fact]
        public void NewerManifestSchema_AsksForANewerLauncherAndDownloadsNothing()
        {
            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.ManifestText = Manifest(schema: 7);
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot failed = core.ReadEngineManifest();

            Assert.Equal(LauncherState.Failed, failed.State);
            Assert.Equal("manifest-schema", failed.Failure.Step);
            Assert.Contains("newer launcher", failed.Failure.Message.ToLowerInvariant());
            Assert.Contains("7", failed.Failure.Message);
            Assert.Contains("1", failed.Failure.Message);
            Assert.False(failed.IsEnabled(LauncherAction.Play));
            Assert.Equal(0, ports.Http.DownloadCalls);
            Assert.DoesNotContain("extract", Operations(ports));
        }

        [Fact]
        public void CanceledDownload_ReturnsToSetupAndCleansTemporaryFiles()
        {
            TestPorts ports = ConfiguredPorts();
            CancellationTokenSource cancellation = new CancellationTokenSource();
            ports.Http.DuringDownload = delegate { cancellation.Cancel(); };
            ports.Http.NextDownloadOutcome = DownloadOutcome.Cancellation();
            LauncherCore core = CreateCore(ports);
            core.ReadEngineManifest();

            LauncherSnapshot canceled = core.InstallEngine(new ProgressCapture(), cancellation.Token);

            Assert.Equal(LauncherState.SetupNeeded, canceled.State);
            Assert.Null(canceled.Failure);
            Assert.Equal(cancellation.Token, ports.Http.LastToken);
            Assert.Contains("cancel", canceled.ProgressMessage.ToLowerInvariant());
            Assert.Contains(ports.FileSystem.NextTemporaryFile, string.Join("|", ports.FileSystem.DeletedFiles));
            Assert.DoesNotContain("extract", Operations(ports));
            Assert.DoesNotContain("commit", Operations(ports));
        }

        [Fact]
        public void CachedEngineVersion_IsVerifiedAndReusedWithoutDownloadingOrOverwriting()
        {
            TestPorts ports = ConfiguredPorts();
            string versionPath = ports.FileSystem.EngineInstallPath("4.7.2");
            ports.FileSystem.ExistingDirectories.Add(versionPath);
            ports.FileSystem.ExistingFiles.Add(
                ports.FileSystem.EngineExecutablePath(versionPath, EditorExe));
            LauncherCore core = CreateCore(ports);
            core.ReadEngineManifest();

            LauncherSnapshot ready = core.InstallEngine(new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Ready, ready.State);
            Assert.True(ready.IsEnabled(LauncherAction.Play));
            Assert.Equal(0, ports.Http.DownloadCalls);
            Assert.Contains("verify-version", Operations(ports));
            Assert.DoesNotContain("extract", Operations(ports));
            Assert.DoesNotContain("commit", Operations(ports));
            Assert.DoesNotContain(versionPath, string.Join("|", ports.FileSystem.DeletedDirectories));
        }

        [Fact]
        public void CorruptCachedEngine_IsDiscardedAndReinstalledWithoutManualCleanup()
        {
            TestPorts ports = ConfiguredPorts();
            string versionPath = ports.FileSystem.EngineInstallPath("4.7.2");
            ports.FileSystem.ExistingDirectories.Add(versionPath);
            ports.FileSystem.ExistingFiles.Add(
                ports.FileSystem.EngineExecutablePath(versionPath, EditorExe));
            ports.Processes.EngineVersionOutput = "4.8.0.stable.official.[0000000]";
            LauncherCore core = CreateCore(ports);
            core.ReadEngineManifest();

            ports.Http.DuringDownload = delegate
            {
                ports.Processes.EngineVersionOutput = "4.7.2.stable.official.[96d4f267e]";
            };

            LauncherSnapshot ready = core.InstallEngine(
                new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Ready, ready.State);
            Assert.Equal(1, ports.Http.DownloadCalls);
            Assert.Contains(versionPath, ports.FileSystem.DeletedDirectories);
            Assert.Equal(ports.FileSystem.NextStagingPath, ports.FileSystem.LastCommitStaging);
            Assert.Equal(versionPath, ports.FileSystem.LastCommitVersion);
        }

        [Fact]
        public void PartialCachedEngineWithoutExecutable_IsDiscardedAndReinstalled()
        {
            TestPorts ports = ConfiguredPorts();
            string versionPath = ports.FileSystem.EngineInstallPath("4.7.2");
            ports.FileSystem.ExistingDirectories.Add(versionPath);
            LauncherCore core = CreateCore(ports);
            core.ReadEngineManifest();

            LauncherSnapshot ready = core.InstallEngine(
                new ProgressCapture(), CancellationToken.None);

            Assert.Equal(LauncherState.Ready, ready.State);
            Assert.Equal(1, ports.Http.DownloadCalls);
            Assert.Contains(versionPath, ports.FileSystem.DeletedDirectories);
            Assert.Equal(versionPath, ports.FileSystem.LastCommitVersion);
        }

        [Fact]
        public void CommittedManifest_IsAcceptedByTheLauncherAndMatchesTheOfficialArtifact()
        {
            string text = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "engine-manifest.json"));
            Assert.Contains(ValidSha, text);
            Assert.Contains("86013866", text);

            TestPorts ports = ConfiguredPorts();
            ports.FileSystem.ManifestText = text;
            LauncherCore core = CreateCore(ports);

            LauncherSnapshot reading = core.ReadEngineManifest();

            Assert.Equal(LauncherState.SetupNeeded, reading.State);
            Assert.Equal("4.7.2", reading.Status.RequiredEngineVersion);
            Assert.True(core.Facts.ManifestValid);
            Assert.Null(reading.Failure);
            Assert.Equal(LauncherState.Ready, core.InstallEngine(new ProgressCapture(), CancellationToken.None).State);
        }

        private static int CountOperations(TestPorts ports, string operation)
        {
            int count = 0;
            for (int i = 0; i < ports.Operations.Count; i++)
            {
                if (string.Equals(ports.Operations[i], operation, StringComparison.Ordinal))
                {
                    count++;
                }
            }
            return count;
        }

        private sealed class ProgressCapture : IProgress<string>
        {
            public readonly List<string> Messages = new List<string>();

            public void Report(string value)
            {
                Messages.Add(value);
            }
        }
    }
}
