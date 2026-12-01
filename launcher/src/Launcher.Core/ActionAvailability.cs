using System.Collections.Generic;

namespace Launcher.Core
{
    // The action half of a snapshot: the state's general reason, the actions it
    // enables, and a specific explanation for every action it disables.
    public sealed class ActionAvailability
    {
        private readonly IReadOnlyDictionary<LauncherAction, string> _disabledReasons;

        internal ActionAvailability(
            string reason,
            IReadOnlyList<LauncherAction> enabledActions,
            IReadOnlyDictionary<LauncherAction, string> disabledReasons)
        {
            Reason = reason ?? string.Empty;
            EnabledActions = enabledActions;
            _disabledReasons = disabledReasons;
        }

        public string Reason { get; private set; }
        public IReadOnlyList<LauncherAction> EnabledActions { get; private set; }

        public bool IsEnabled(LauncherAction action)
        {
            for (int i = 0; i < EnabledActions.Count; i++)
            {
                if (EnabledActions[i] == action)
                {
                    return true;
                }
            }
            return false;
        }

        // A specific explanation when one exists (for example, why Update is
        // disabled on a dirty tree); otherwise the state's general reason.
        public string WhyDisabled(LauncherAction action)
        {
            if (IsEnabled(action))
            {
                return null;
            }

            string specific;
            if (_disabledReasons.TryGetValue(action, out specific) && !string.IsNullOrWhiteSpace(specific))
            {
                return specific;
            }
            return Reason;
        }
    }
}
