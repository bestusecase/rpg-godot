using System.Collections.Generic;
using System.Text;

namespace Launcher.Core
{
    // Plain text report; no UI or IO types. The headless mode prints ToText()
    // and the in-window copy affordance (later ticket) can do the same.
    public sealed class DiagnosticsReport
    {
        // The sections the headless smoke test asserts on. This is the stable
        // contract between the core and packaging checks.
        public static readonly string[] ExpectedSections =
        {
            "Launcher", "Environment", "Git", "Repository", "Manifest", "Engine",
            "Network", "Storage", "Processes", "Log"
        };

        internal DiagnosticsReport(IReadOnlyList<DiagnosticsSection> sections)
        {
            Sections = sections;
        }

        public IReadOnlyList<DiagnosticsSection> Sections { get; private set; }

        public bool ContainsSection(string title)
        {
            for (int i = 0; i < Sections.Count; i++)
            {
                if (string.Equals(Sections[i].Title, title, System.StringComparison.Ordinal))
                {
                    return true;
                }
            }
            return false;
        }

        public string ToText()
        {
            StringBuilder text = new StringBuilder();
            for (int i = 0; i < Sections.Count; i++)
            {
                if (i > 0)
                {
                    text.AppendLine();
                }
                text.Append("== ").Append(Sections[i].Title).AppendLine(" ==");
                text.AppendLine(Sections[i].Body);
            }
            return text.ToString();
        }
    }
}
