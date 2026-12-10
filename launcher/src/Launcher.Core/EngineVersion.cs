using System;
using System.Globalization;
using System.Text.RegularExpressions;

namespace Launcher.Core
{
    // An immutable major.minor.patch engine version. Instances exist only after
    // parsing validated text, so a raw manifest field or process output can
    // never become an install folder name with separators, traversal, or a
    // relative path. Comparison is numeric per component, not textual, so
    // 4.7.10 sorts after 4.7.2.
    public sealed class EngineVersion : IEquatable<EngineVersion>, IComparable<EngineVersion>
    {
        private static readonly Regex Shape = new Regex(
            @"^\d+\.\d+\.\d+$", RegexOptions.CultureInvariant);
        private static readonly Regex ToolOutputShape = new Regex(
            @"\b(\d+)\.(\d+)\.(\d+)\b", RegexOptions.CultureInvariant);

        private EngineVersion(int major, int minor, int patch)
        {
            Major = major;
            Minor = minor;
            Patch = patch;
        }

        public int Major { get; private set; }
        public int Minor { get; private set; }
        public int Patch { get; private set; }

        // Strict manifest shape: exactly major.minor.patch. Used wherever the
        // launcher owns the syntax (the committed manifest and its facts).
        public static EngineVersion Parse(string text)
        {
            EngineVersion version;
            if (!TryParse(text, out version))
            {
                throw new FormatException(
                    "'" + (text ?? string.Empty) + "' is not a major.minor.patch engine version.");
            }
            return version;
        }

        public static bool TryParse(string text, out EngineVersion version)
        {
            version = null;
            if (string.IsNullOrWhiteSpace(text))
            {
                return false;
            }

            string value = text.Trim();
            if (!Shape.IsMatch(value))
            {
                return false;
            }

            string[] parts = value.Split('.');
            int major;
            int minor;
            int patch;
            if (!TryComponent(parts[0], out major)
                || !TryComponent(parts[1], out minor)
                || !TryComponent(parts[2], out patch))
            {
                return false;
            }

            version = new EngineVersion(major, minor, patch);
            return true;
        }

        // Engine --version output embeds the version in a longer banner such as
        // "4.7.2.stable.official.[96d4f267e]". This extracts the first version
        // token from that output instead of trusting the whole string.
        public static bool TryParseToolOutput(string output, out EngineVersion version)
        {
            version = null;
            if (string.IsNullOrWhiteSpace(output))
            {
                return false;
            }

            Match match = ToolOutputShape.Match(output);
            if (!match.Success)
            {
                return false;
            }

            int major;
            int minor;
            int patch;
            if (!TryComponent(match.Groups[1].Value, out major)
                || !TryComponent(match.Groups[2].Value, out minor)
                || !TryComponent(match.Groups[3].Value, out patch))
            {
                return false;
            }

            version = new EngineVersion(major, minor, patch);
            return true;
        }

        private static bool TryComponent(string value, out int component)
        {
            return int.TryParse(
                value, NumberStyles.None, CultureInfo.InvariantCulture, out component);
        }

        public int CompareTo(EngineVersion other)
        {
            if (ReferenceEquals(other, null))
            {
                return 1;
            }
            int result = Major.CompareTo(other.Major);
            if (result != 0)
            {
                return result;
            }
            result = Minor.CompareTo(other.Minor);
            if (result != 0)
            {
                return result;
            }
            return Patch.CompareTo(other.Patch);
        }

        public bool Equals(EngineVersion other)
        {
            if (ReferenceEquals(other, null))
            {
                return false;
            }
            return Major == other.Major
                && Minor == other.Minor
                && Patch == other.Patch;
        }

        public override bool Equals(object obj)
        {
            return Equals(obj as EngineVersion);
        }

        public override int GetHashCode()
        {
            unchecked
            {
                int hash = 17;
                hash = (hash * 31) + Major;
                hash = (hash * 31) + Minor;
                hash = (hash * 31) + Patch;
                return hash;
            }
        }

        // Serialization and display stay exactly the manifest's
        // major.minor.patch text.
        public override string ToString()
        {
            return Major.ToString(CultureInfo.InvariantCulture) + "." +
                Minor.ToString(CultureInfo.InvariantCulture) + "." +
                Patch.ToString(CultureInfo.InvariantCulture);
        }

        public static bool operator ==(EngineVersion left, EngineVersion right)
        {
            if (ReferenceEquals(left, null))
            {
                return ReferenceEquals(right, null);
            }
            return left.Equals(right);
        }

        public static bool operator !=(EngineVersion left, EngineVersion right)
        {
            return !(left == right);
        }

        public static bool operator <(EngineVersion left, EngineVersion right)
        {
            return Compare(left, right) < 0;
        }

        public static bool operator >(EngineVersion left, EngineVersion right)
        {
            return Compare(left, right) > 0;
        }

        public static bool operator <=(EngineVersion left, EngineVersion right)
        {
            return Compare(left, right) <= 0;
        }

        public static bool operator >=(EngineVersion left, EngineVersion right)
        {
            return Compare(left, right) >= 0;
        }

        private static int Compare(EngineVersion left, EngineVersion right)
        {
            if (ReferenceEquals(left, null))
            {
                return ReferenceEquals(right, null) ? 0 : -1;
            }
            return left.CompareTo(right);
        }
    }
}
