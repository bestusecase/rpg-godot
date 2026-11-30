using Launcher.Core.Ports;

namespace Launcher.Core.Tests
{
    // Fakes for the four narrow ports. Later tickets add operations to these
    // interfaces; the fakes grow with them. The Git fake now also answers
    // discovery so core scenarios can simulate a machine with or without Git.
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

        public GitDiscoveryResult Discover()
        {
            DiscoverCalls++;
            return Discovery;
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
