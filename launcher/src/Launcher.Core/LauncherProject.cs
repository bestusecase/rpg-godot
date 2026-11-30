namespace Launcher.Core
{
    // The canonical, public project location. It is the only origin the
    // launcher clones from or reuses, and it is always HTTPS: no SSH, no stored
    // credentials, no fork URLs.
    public static class LauncherProject
    {
        public const string CanonicalOriginUrl = "https://github.com/bestusecase/rpg-godot.git";
        public const string RepositoryFolderName = "rpg-godot";
    }
}
