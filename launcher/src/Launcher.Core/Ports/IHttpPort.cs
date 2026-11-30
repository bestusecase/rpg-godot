namespace Launcher.Core.Ports
{
    // Narrow seam for HTTPS downloads. Later tickets add verified, cancellable
    // engine downloads here; the scaffold only needs a diagnostic description.
    public interface IHttpPort
    {
        string Describe();
    }
}
