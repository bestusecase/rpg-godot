using System;
using System.IO;
using Launcher.Core.Ports;

namespace Launcher.App
{
    // A fresh game/editor log path per launch under per-user application data.
    internal sealed class GameLogPort : IGameLogPort
    {
        public string CreateGameLogPath()
        {
            string directory = LauncherStorage.LogsRoot();
            Directory.CreateDirectory(directory);
            string name = "game-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + "-" +
                          Guid.NewGuid().ToString("N").Substring(0, 8) + ".log";
            return Path.Combine(directory, name);
        }
    }
}
