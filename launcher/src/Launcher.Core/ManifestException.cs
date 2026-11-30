using System;

namespace Launcher.Core
{
    // A manifest the launcher cannot safely use. IsNewerSchema is singled out
    // so the facade can tell the co-developer to get a newer launcher rather
    // than presenting it as a broken manifest.
    internal sealed class ManifestException : Exception
    {
        public ManifestException(string message, bool isNewerSchema = false)
            : base(message)
        {
            IsNewerSchema = isNewerSchema;
        }

        public bool IsNewerSchema { get; private set; }
    }
}
