using System;
using System.Text.RegularExpressions;
using Newtonsoft.Json;
using Newtonsoft.Json.Linq;

namespace Launcher.Core
{
    // Parses and validates the committed JSON manifest. The launcher refuses a
    // manifest it cannot prove is safe; it never falls back to a hardcoded URL,
    // version, or checksum.
    internal static class EngineManifestReader
    {
        public const int SupportedSchemaVersion = 1;

        private static readonly string[] AllowedHosts = { "github.com" };
        private static readonly Regex VersionShape =
            new Regex(@"^\d+\.\d+\.\d+$", RegexOptions.CultureInvariant);
        private static readonly Regex ChecksumShape =
            new Regex(@"^[0-9a-fA-F]{64}$", RegexOptions.CultureInvariant);
        private static readonly Regex ExecutableShape =
            new Regex(@"^[A-Za-z0-9][A-Za-z0-9._-]*\.exe$", RegexOptions.CultureInvariant);

        public static EngineManifest Parse(string text)
        {
            if (string.IsNullOrWhiteSpace(text))
            {
                throw new ManifestException("The engine manifest is missing.");
            }

            JObject root;
            try
            {
                root = JObject.Parse(text);
            }
            catch (JsonException ex)
            {
                throw new ManifestException(
                    "The engine manifest could not be parsed: " + ex.Message);
            }

            // Check the schema before any other field: a manifest from a newer
            // launcher may legitimately use fields this build does not know.
            long schemaValue = RequiredInteger(root, "schemaVersion");
            if (schemaValue > SupportedSchemaVersion)
            {
                throw new ManifestException(
                    "The engine manifest uses schema version " + schemaValue +
                    ", but this launcher supports version " + SupportedSchemaVersion +
                    ". Download a newer launcher before running Setup.", true);
            }
            if (schemaValue < 1)
            {
                throw new ManifestException(
                    "The engine manifest has an invalid schema version " + schemaValue + ".");
            }
            int schema = (int)schemaValue;

            string version = RequiredString(root, "engineVersion");
            if (!VersionShape.IsMatch(version))
            {
                throw new ManifestException(
                    "The engine manifest has an invalid engine version '" + version +
                    "'. Expected major.minor.patch (for example 4.7.2).");
            }

            JObject download = RequiredObject(root, "download");
            string url = RequiredString(download, "url");
            ValidateUrl(url);
            string sha256 = RequiredString(download, "sha256");
            if (!ChecksumShape.IsMatch(sha256))
            {
                throw new ManifestException(
                    "The engine manifest has an invalid SHA-256 checksum; expected 64 hexadecimal characters.");
            }
            long byteSize = RequiredInteger(download, "byteSize");
            if (byteSize <= 0)
            {
                throw new ManifestException(
                    "The engine manifest has an invalid byte size; it must be greater than zero.");
            }

            JObject executables = RequiredObject(root, "executables");
            string editor = SafeExecutable(RequiredString(executables, "editor"), "editor");
            string console = SafeExecutable(RequiredString(executables, "console"), "console");
            if (string.Equals(editor, console, StringComparison.OrdinalIgnoreCase))
            {
                throw new ManifestException(
                    "The engine manifest declares the same file name for both executables.");
            }

            return new EngineManifest(
                schema, version, url, sha256.ToLowerInvariant(), byteSize, editor, console);
        }

        private static void ValidateUrl(string url)
        {
            Uri uri;
            if (!Uri.TryCreate(url, UriKind.Absolute, out uri))
            {
                throw new ManifestException("The engine manifest download URL is not a valid absolute URL.");
            }
            if (!string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
            {
                throw new ManifestException("The engine manifest download URL must use HTTPS.");
            }
            if (!string.IsNullOrEmpty(uri.UserInfo))
            {
                throw new ManifestException("The engine manifest download URL must not contain credentials.");
            }
            if (uri.Port != 443)
            {
                throw new ManifestException("The engine manifest download URL must use the default HTTPS port.");
            }

            bool allowed = false;
            for (int i = 0; i < AllowedHosts.Length; i++)
            {
                if (string.Equals(uri.Host, AllowedHosts[i], StringComparison.OrdinalIgnoreCase))
                {
                    allowed = true;
                    break;
                }
            }
            if (!allowed)
            {
                throw new ManifestException(
                    "The engine manifest download URL host '" + uri.Host +
                    "' is not an allowed Godot release host.");
            }
        }

        private static string SafeExecutable(string name, string field)
        {
            if (name.Length > 120 || !ExecutableShape.IsMatch(name) || name.IndexOf("..") >= 0)
            {
                throw new ManifestException(
                    "The engine manifest has an unsafe " + field +
                    " file name '" + name + "'; expected a simple .exe file name with no path.");
            }
            return name;
        }

        private static JObject RequiredObject(JObject parent, string name)
        {
            JToken token = parent[name];
            if (token == null || token.Type != JTokenType.Object)
            {
                throw new ManifestException(
                    "The engine manifest is missing the '" + name + "' object.");
            }
            return (JObject)token;
        }

        private static string RequiredString(JObject parent, string name)
        {
            JToken token = parent[name];
            if (token == null || token.Type != JTokenType.String
                || string.IsNullOrWhiteSpace((string)token))
            {
                throw new ManifestException(
                    "The engine manifest is missing a valid '" + name + "' field.");
            }
            return ((string)token).Trim();
        }

        private static long RequiredInteger(JObject parent, string name)
        {
            JToken token = parent[name];
            if (token == null || token.Type != JTokenType.Integer)
            {
                throw new ManifestException(
                    "The engine manifest is missing a valid integer '" + name + "' field.");
            }
            return (long)token;
        }
    }
}
