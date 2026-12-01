using System;

namespace Launcher.Core
{
    // An absolute checkout folder supplied by the saved setting, the folder
    // picker, or the adapter's safe default. Empty, whitespace, relative, and
    // control-character values are rejected once here instead of being
    // rechecked at every clone, open, update, and status call site.
    public sealed class RepositoryFolderPath : IEquatable<RepositoryFolderPath>
    {
        private RepositoryFolderPath(string value)
        {
            Value = value;
        }

        public string Value { get; private set; }

        public static RepositoryFolderPath Parse(string value)
        {
            RepositoryFolderPath path;
            if (!TryCreate(value, out path))
            {
                throw new FormatException(
                    "'" + (value ?? string.Empty) + "' is not an absolute repository folder.");
            }
            return path;
        }

        // Mirrors the previous ad-hoc predicate exactly: trimmed, at least
        // three characters, no NUL/CR/LF, and rooted by a drive letter or a
        // leading separator. That preserves which user choices are accepted.
        public static bool TryCreate(string value, out RepositoryFolderPath path)
        {
            path = null;
            if (string.IsNullOrWhiteSpace(value))
            {
                return false;
            }

            string candidate = value.Trim();
            if (candidate.Length < 3
                || candidate.IndexOf('\0') >= 0
                || candidate.IndexOf('\r') >= 0
                || candidate.IndexOf('\n') >= 0)
            {
                return false;
            }
            if (candidate[1] != ':' && candidate[0] != '\\' && candidate[0] != '/')
            {
                return false;
            }

            path = new RepositoryFolderPath(candidate);
            return true;
        }

        public override string ToString()
        {
            return Value;
        }

        public bool Equals(RepositoryFolderPath other)
        {
            if (ReferenceEquals(other, null))
            {
                return false;
            }
            return string.Equals(Value, other.Value, StringComparison.OrdinalIgnoreCase);
        }

        public override bool Equals(object obj)
        {
            return Equals(obj as RepositoryFolderPath);
        }

        public override int GetHashCode()
        {
            return StringComparer.OrdinalIgnoreCase.GetHashCode(Value);
        }

        public static bool operator ==(RepositoryFolderPath left, RepositoryFolderPath right)
        {
            if (ReferenceEquals(left, null))
            {
                return ReferenceEquals(right, null);
            }
            return left.Equals(right);
        }

        public static bool operator !=(RepositoryFolderPath left, RepositoryFolderPath right)
        {
            return !(left == right);
        }
    }
}
