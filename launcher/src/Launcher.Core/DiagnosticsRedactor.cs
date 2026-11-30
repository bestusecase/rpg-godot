using System.Text.RegularExpressions;

namespace Launcher.Core
{
    // Last line of defence for diagnostics. Adapters, repository facts, and the
    // rolling log can all legally contain URLs or command output that embeds a
    // credential; nothing like that may leave the process in a report. The mask
    // is deliberately free of words like "token" or "password" so the report
    // stays safe to paste into an issue.
    internal static class DiagnosticsRedactor
    {
        private const string Mask = "***";

        // https://user:secret@host/path -> https://***@host/path
        private static readonly Regex UrlCredentials = new Regex(
            @"(https?://)[^/@\s:]+(?::[^/@\s]*)?@",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        // ?token=abc&x=1 -> ?token=***&x=1 (the parameter name is kept)
        private static readonly Regex QueryCredentials = new Regex(
            @"([?&](?:access[_-]?token|refresh[_-]?token|client[_-]?secret|api[_-]?key|password|passwd|pwd|secret|token|signature|sig|auth|key)=)[^&\s""'<>]+",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        // Authorization: Bearer abc -> Bearer ***
        private static readonly Regex BearerCredentials = new Regex(
            @"\bBearer\s+[A-Za-z0-9._\-]+",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        // Authorization: Basic QUJD... -> Basic ***
        private static readonly Regex BasicCredentials = new Regex(
            @"\bBasic\s+[A-Za-z0-9+/]{16,}={0,2}",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        // git clone --password abc / -token abc -> flag ***
        private static readonly Regex FlagCredentials = new Regex(
            @"(--?(?:password|passwd|pwd|token|secret|api[_-]?key|access[_-]?token|client[_-]?secret))(\s+)(?:""[^""]*""|'[^']*'|[^\s]+)",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        // token=abc, password: abc, api_key = abc -> key=***
        private static readonly Regex AssignedCredentials = new Regex(
            @"\b(access[_-]?token|refresh[_-]?token|client[_-]?secret|api[_-]?key|password|passwd|pwd|secret|token|authorization|auth)\b(\s*[:=]\s*)(?!Bearer\b|Basic\b)[^\s,;""'<>]+",
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        // Standalone provider tokens (GitHub personal/BURST tokens, AWS keys).
        private static readonly Regex KnownTokenShapes = new Regex(
            @"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16})\b",
            RegexOptions.CultureInvariant);

        public static string Redact(string value)
        {
            if (string.IsNullOrEmpty(value))
            {
                return string.Empty;
            }

            string text = value;
            text = UrlCredentials.Replace(text, "$1" + Mask + "@");
            text = QueryCredentials.Replace(text, "$1" + Mask);
            text = BearerCredentials.Replace(text, "Bearer " + Mask);
            text = BasicCredentials.Replace(text, "Basic " + Mask);
            text = FlagCredentials.Replace(text, "$1$2" + Mask);
            text = AssignedCredentials.Replace(text, "$1$2" + Mask);
            text = KnownTokenShapes.Replace(text, Mask);
            return text;
        }
    }
}
