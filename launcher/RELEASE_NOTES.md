# RPG Godot Windows launcher

This release publishes the unsigned Windows launcher for the coastal town demo
and co-development. Download `RpgGodotLauncher.exe` and verify it against the
published `RpgGodotLauncher.exe.sha256` before running it.

## Requirements

- Windows 10 or 11, x64, with a Vulkan-capable GPU.
- Git for Windows, or GitHub Desktop (the launcher can find GitHub Desktop's
  bundled Git).

The launcher installs the pinned Godot engine per user; no administrator rights
are needed. First setup downloads about 86 MB of Godot engine files. It stores
no GitHub credentials and sends no telemetry.

## Windows SmartScreen warning

The launcher is not code-signed, so Windows may show **"Windows protected your
PC"** the first time it runs. That warning is expected for an unsigned build
distributed directly from this repository.

1. Click **More info**.
2. Confirm that the app is `RpgGodotLauncher.exe` from this release.
3. Click **Run anyway**.

Verify the SHA-256 first if you want extra confidence:

```powershell
Get-FileHash .\RpgGodotLauncher.exe -Algorithm SHA256
Get-Content .\RpgGodotLauncher.exe.sha256
```

The two hashes must match. If they do not, delete the download and get it again
from this release.

## Manual fallback

If the launcher cannot run, the project still works manually:

1. Install GitHub Desktop and sign in.
2. Clone `https://github.com/bestusecase/rpg-godot` through GitHub Desktop.
3. Download the pinned Godot 4.7.2 Windows x64 editor from
   <https://godotengine.org/download/windows/> and extract it.
4. Open `project.godot` in that Godot editor, or run the editor with
   `--path <checkout>`.
5. Use GitHub Desktop for branches, commits, pushes, and pull requests.

## Notes

- Play runs the current checkout from source; no exported game build is
  published.
- The launcher never stores credentials and never performs a destructive Git
  operation. Update only fast-forwards a clean `main`.
- Launcher self-update is not part of v1.
