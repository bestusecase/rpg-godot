using System;
using Launcher.Core.Ports;

namespace Launcher.App
{
    // Describes the per-user storage locations for the diagnostics report.
    internal sealed class StorageDiagnosticsPort : IStorageDiagnosticsPort
    {
        public string Describe()
        {
            return "Settings: " + LauncherStorage.SettingsPath() + Environment.NewLine +
                   "Log: " + LauncherStorage.RollingLogPath() + Environment.NewLine +
                   "Engine cache: " + LauncherStorage.EngineCacheRoot();
        }
    }
}
