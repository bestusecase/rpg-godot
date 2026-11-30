using System;

namespace Launcher.Core.Ports
{
    // A read-only look at a folder that already exists. The core uses it to
    // decide whether to reuse a canonical clone or refuse the folder; no Git
    // command issued here may change the working tree.
    public sealed class RepositoryInspection
    {
        private RepositoryInspection(
            bool isRepository,
            string origin,
            string branch,
            bool isWorkingTreeClean,
            bool isOperationInProgress)
        {
            IsRepository = isRepository;
            Origin = origin ?? string.Empty;
            HasCanonicalOrigin = isRepository
                && string.Equals(
                    Origin.Trim(),
                    LauncherProject.CanonicalOriginUrl,
                    StringComparison.OrdinalIgnoreCase);
            Branch = branch ?? string.Empty;
            IsWorkingTreeClean = isWorkingTreeClean;
            IsOperationInProgress = isOperationInProgress;
        }

        public static RepositoryInspection NotRepository()
        {
            return new RepositoryInspection(false, string.Empty, string.Empty, false, false);
        }

        public static RepositoryInspection Existing(
            string origin,
            string branch,
            bool isWorkingTreeClean,
            bool isOperationInProgress)
        {
            return new RepositoryInspection(
                true, origin, branch, isWorkingTreeClean, isOperationInProgress);
        }

        public bool IsRepository { get; private set; }
        public string Origin { get; private set; }
        public bool HasCanonicalOrigin { get; private set; }
        public string Branch { get; private set; }
        public bool IsWorkingTreeClean { get; private set; }
        public bool IsOperationInProgress { get; private set; }
    }
}
