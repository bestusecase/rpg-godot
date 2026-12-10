namespace Launcher.Core
{
    // User-visible status grouped by what it observes: the Git installation,
    // the checkout, the engine cache, and the launcher-owned process. Later
    // adapters fill those groups from the repository and engine cache.
    public sealed class LauncherStatus
    {
        public LauncherStatus(
            GitDiscoveryResult gitDiscovery,
            CheckoutObservation checkout,
            EngineObservation engine,
            GameProcessObservation process)
        {
            GitDiscovery = gitDiscovery ?? GitDiscoveryResult.NotFound(false);
            Checkout = checkout;
            Engine = engine;
            Process = process;
        }

        public GitDiscoveryResult GitDiscovery { get; private set; }
        public CheckoutObservation Checkout { get; private set; }
        public EngineObservation Engine { get; private set; }
        public GameProcessObservation Process { get; private set; }
    }
}
