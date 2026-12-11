# Linux launcher desktop acceptance record (issue #256)

This is the human acceptance record for the installed Linux launcher on real
desktops. It is a template: copy it per desktop, fill in the observed values,
and attach it to issue #256. **Do not tick a box from the automated gate, a
headless run, or a guess.** The automated half is the
`launcher.linux_package_install` integration scenario
([`INTEGRATION.md`](../INTEGRATION.md)); it proves the files, entry keys,
idempotence, upgrade and uninstall in a throwaway prefix, but it cannot show
what a desktop shell does with them. Nothing below has been performed yet.

Run it once on **GNOME** and once on **KDE Plasma**, on both a Wayland and an X11
session if the distribution offers both. Use a real release package
(`RpgGodotLauncher-linux-x86_64-<version>.tar.gz`) verified with
`player-launcher release verify` first, and a normal user account (no root).

## Environment

| Field | GNOME | KDE Plasma |
| --- | --- | --- |
| Date/time (UTC) | | |
| Tester | | |
| Distribution and version | | |
| Desktop version | | |
| Session type (Wayland / X11) | | |
| Release tag and package SHA-256 | | |
| Launcher installed from | `./install.sh --command-link` | `./install.sh --command-link` |

## Checklist

Mark each box only after observing it on that desktop. Write the observation or
attach a screenshot.

| # | Check | GNOME | KDE Plasma |
| --- | --- | --- | --- |
| 1 | **Install.** `./install.sh --command-link` succeeds without root, prints the install location and the uninstall command. | [ ] | [ ] |
| 2 | **Menu.** After install (log out/in only if the entry does not appear), "RPG" appears in the application menu/overview under Games, with the launcher icon, not a generic placeholder. | [ ] | [ ] |
| 3 | **Launch from the menu.** The window opens, with the launcher icon in the title bar, task bar/dock and Alt-Tab. | [ ] | [ ] |
| 4 | **Window grouping.** The running window groups under the menu entry's icon (no second generic icon). This confirms `StartupWMClass=fun.ravine.rpg` matches the window class on this session. Record the session type. | [ ] | [ ] |
| 5 | **Startup feedback.** A busy cursor or launch indicator shows while starting (`StartupNotify=true`) and stops when the window appears. | [ ] | [ ] |
| 6 | **Pin.** Pin the launcher to the task bar/dock/favourites; the pinned icon is the launcher icon at task-bar size and is readable. | [ ] | [ ] |
| 7 | **Relaunch from the pin.** Close the window, click the pin; the launcher starts and the window groups under the pin. | [ ] | [ ] |
| 8 | **Reinstall keeps the pin.** Run `./install.sh --command-link` again. The pin still works and there is one menu entry. | [ ] | [ ] |
| 9 | **Upgrade keeps the pin.** Install a newer package over it. The pin still launches the new version (`player-launcher --version`), the menu entry is unchanged, sign-in state and the installed client are kept. | [ ] | [ ] |
| 10 | **Self-update.** In the window (or with `player-launcher update`) install a newer signed release. The launcher restarts on the same path, and the menu entry and pin still work. `player-launcher rollback` restores the previous build. | [ ] | [ ] |
| 11 | **Command link.** `player-launcher --version` works from a new shell (`~/.local/bin` on `PATH`). | [ ] | [ ] |
| 12 | **Uninstall.** Run the printed uninstall command. The menu entry, icon, pin target and command link are gone; no stale "RPG" remains after the shell refreshes (log out/in if needed). Saves, settings and unrelated files are untouched. The output says the credential store was not touched. | [ ] | [ ] |
| 13 | **Credential store.** A remembered password is still in the Secret Service/KWallet after uninstall unless `player-launcher credential forget` was run first. | [ ] | [ ] |

## Result

| Field | GNOME | KDE Plasma |
| --- | --- | --- |
| Overall | `<PASS / FAIL / partial>` | `<PASS / FAIL / partial>` |
| Failures and screenshots | | |
| Follow-up issues filed | | |

If check 4 or 6 fails on X11, the likely cause is the X11 `WM_CLASS`: Fyne 2.8
sets no class hint, so the launcher sets the class *instance* through
`RESOURCE_NAME=fun.ravine.rpg` and GLFW uses the window title as the class.
Record what `xprop WM_CLASS` shows for the window and file a fix; do not weaken
the entry's `StartupWMClass`.

Report the outcome in issue #256 and leave the issue open until every box above
is genuinely checked.
