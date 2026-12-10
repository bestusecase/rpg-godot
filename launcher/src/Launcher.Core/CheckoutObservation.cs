namespace Launcher.Core
{
    // Everything the launcher knows about the checkout on disk. Grouping these
    // keeps the snapshot and status shapes from repeating five loose fields.
    public sealed class CheckoutObservation
    {
        public CheckoutObservation(
            string repositoryPath,
            string branch,
            bool isWorkingTreeClean,
            int? aheadBy = null,
            int? behindBy = null)
        {
            RepositoryPath = repositoryPath ?? string.Empty;
            Branch = branch ?? string.Empty;
            IsWorkingTreeClean = isWorkingTreeClean;
            AheadBy = aheadBy;
            BehindBy = behindBy;
        }

        public string RepositoryPath { get; private set; }
        public string Branch { get; private set; }
        public bool IsWorkingTreeClean { get; private set; }

        // Optional tracking counts: null means Git could not report an upstream
        // on the last inspection. Both counts arrive together or not at all.
        public int? AheadBy { get; private set; }
        public int? BehindBy { get; private set; }
        public bool HasAheadBehind { get { return AheadBy.HasValue && BehindBy.HasValue; } }
    }
}
