namespace Launcher.Core
{
    // The actions the launcher window can offer. This ticket defines which
    // states enable which actions; later tickets wire the behaviour.
    public enum LauncherAction
    {
        Setup,
        Play,
        OpenEditor,
        Update,
        OpenFolder,
        Diagnostics
    }
}
