namespace Launcher.Core.Ports
{
    // Narrow read-only seam for files inside a repository checkout: the
    // committed engine manifest and project.godot's configured main scene.
    public interface IRepositoryFilesPort
    {
        string ReadEngineManifest(string repositoryPath);
        string ReadMainScene(string repositoryPath);
    }
}
