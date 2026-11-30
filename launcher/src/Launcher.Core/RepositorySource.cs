namespace Launcher.Core
{
    // How the repository at the chosen folder became ready. Exposed on the
    // snapshot so tests and the window can tell a fresh clone from a reused
    // checkout without inspecting the filesystem.
    public enum RepositorySource
    {
        None,
        Cloned,
        Reused
    }
}
