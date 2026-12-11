# Player launcher (Go)

The native player launcher is a standard-library Go shell that ships as a
single executable for Windows and Linux. It owns the player-facing navigation
scaffold, registration/verification/resend, password reset, and login/logout
against the auth API, the private local session file, and the token handoff that
starts Godot. Remembered passwords are opt-in and live only in the operating
system credential store. Signed self-update and rollback live in
`internal/update`: the launcher verifies a release manifest, downloads the
matching launcher and optional client, checks every size and SHA-256, installs
atomically, and retains the previous build.

The existing C# launcher under `launcher/` remains active and untouched. This
document covers only `player-launcher/`.

## Architecture

```text
player-launcher (Go)
  internal/shell      GUI-independent screen and transition model
  internal/auth       HTTP client for accounts, login, sessions, game tokens
  internal/session    private per-user opaque session file (0600)
  internal/credential opt-in OS credential store (Credential Manager / Secret Service)
  internal/handoff    random token, private descriptor, loopback TCP server
  internal/launcher   starts Godot, waits for the handoff, reaps the child
  internal/offline    isolated local auth + authoritative server lifecycle
  internal/release    signed release manifest parsing, ed25519 verification, artifact hashes
  internal/update     signed discovery, verified download, atomic install, rollback
  internal/app        CLI rendering, account/session commands, self-test, `run`, `release`, `update`, `rollback`
  packaging/linux     Linux desktop identity (app ID, icon), install.sh, desktop entry template
  cmd/player-launcher main entry point
  cmd/release-tool    CI/operator tool to sign, verify, and inspect release manifests
```

The shell has no GUI dependency yet. A future native toolkit or web view can
render `shell.State` and dispatch `shell.Action` values without changing the
navigation rules. The CLI exposes the same model for smoke tests and headless
diagnostics.

## Screens and navigation

| Screen        | Available actions                                  | Purpose |
| ------------- | -------------------------------------------------- | ------- |
| `account`     | `continue`, `diagnostics`                          | Login/logout and registration commands live in the CLI. |
| `character`   | `online`, `offline`, `back`, `diagnostics`         | Choose play mode after character selection. |
| `online`      | `start`, `back`, `diagnostics`                     | Start online co-op; the account and diagnostics screens point at `update`/`rollback`. |
| `offline`     | `start`, `back`, `diagnostics`                     | Start the isolated local service stack. |
| `diagnostics` | `back`                                             | Environment, protocol, and support information. |

`diagnostics` remembers the screen that opened it and returns there. Starting
online or offline records the selected mode. Registration and verification are
separate CLI commands until the GUI renders the account screens.

```sh
player-launcher --screen account
player-launcher --screen account --action continue --action online --action start
player-launcher --screen diagnostics
player-launcher --self-test
player-launcher --version
```

## Account commands

The launcher talks to the auth/portal account API. Registration, verification,
and resend are CLI commands now; a future GUI can call the same `internal/auth`
client without changing the server contract.

```sh
# Offline service defaults to http://127.0.0.1:8091.
printf '%s\n' "$PASSWORD" | player-launcher register \
  --email player@example.com

# Online registration requires the private join code and the public HTTPS URL.
printf '%s\n' "$PASSWORD" | player-launcher register \
  --auth-url https://auth.example.com \
  --email player@example.com \
  --join-code "$JOIN_CODE"

# Verify with the code from the email.
player-launcher verify --token "$CODE"
# When the portal sets AUTH_PUBLIC_URL, the same email also carries a
# click-to-verify link; opening it verifies the account without the CLI.

# Ask for a fresh code; the previous unused code stops working.
player-launcher resend --email player@example.com

# Forgotten password: request a one-hour single-use reset code.
player-launcher forgot-password --email player@example.com

# Set a new password with the reset code from the email (stdin).
printf '%s\n' "$NEW_PASSWORD" | player-launcher reset-password \
  --token "$RESET_CODE"

# Login reads the password from stdin and saves the opaque session.
# --remember-password is opt-in; it also stores the login in the OS credential
# store after a successful sign-in.
printf '%s\n' "$PASSWORD" | player-launcher login \
  --auth-url https://auth.example.com \
  --email player@example.com \
  --remember-password

# Forget the remembered password. The action is idempotent.
player-launcher credential forget

# Logout revokes the session, removes the local session file, and forgets any
# remembered password.
player-launcher logout
```

`register`, `login`, and `reset-password` read the password from standard input
so it never appears in `argv`, shell history, or the launcher log. The join code is a flag
because it is a shared invitation secret, not the player's password; pass it
through an environment variable in scripts so it stays out of shell history.
The client never follows HTTP redirects, so credentials cannot be replayed to
another host. Only the request body carries the password; the URL contains just
the endpoint.

### Saved session

A successful login stores the opaque session token, its absolute expiry, the
auth base URL, and the account identity in a per-user session file:

- Linux/macOS: `<user config dir>/rpg-godot/session.json`
- Windows: the equivalent per-user config directory
- `RPG_GODOT_SESSION_FILE` or `--session-file <path>` overrides the location.

The file is written atomically with mode `0600` inside a directory created with
`0700`. It never contains the password. Logout calls the service, revokes the
session, then removes the file. A second login while the account is already
online prints a clear already-online message and leaves any existing local
session untouched. Logout is idempotent: with no saved file it reports
`Already logged out.` without calling the service.

A successful password reset revokes every session for the account on the
server. The launcher also treats a saved session as invalid when its local
expiry has passed, when the file is malformed, or when the service answers the
game-token exchange with HTTP 401 or 403. In each case it deletes the local
session file and prints a `login required` prompt instead of retrying a dead
token or launching the game unauthenticated.

### Remembered password

Remembering is opt-in and off by default. `login` without
`--remember-password` does not store the password and revokes any older saved
credential, so leaving the flag out is the explicit "do not remember" choice.

With `--remember-password`, a successful login stores one record for the
operating-system user: the account email, the auth base URL, and the password.
The record goes only into the platform credential store:

- **Windows**: Credential Manager through `CredWriteW`/`CredReadW`/
  `CredDeleteW` as a generic credential for the current user.
- **Linux**: the Secret Service through `secret-tool`. The secret is written to
  `secret-tool`'s standard input; its arguments carry only the fixed `service`
  and `purpose` attributes. If `secret-tool` or the Secret Service is
  unavailable, the login still succeeds and prints a clear warning instead of
  falling back to a plaintext file.

No plaintext credential file is ever created. `credential forget` and `logout`
delete the entry, and both are idempotent when nothing is saved. Logging in
again without `--remember-password` also deletes it.

When `run --mode online` has no usable saved session, it signs in with the
remembered password and saves a fresh opaque session. If the service rejects
that password, the launcher removes the stale entry and exits with a
`login required` prompt that names the login command. It never hangs and never
starts the game unauthenticated. The password is not written to launcher output,
the session file, child arguments, or the child environment.

`forgot-password` always prints the same accepted message whether or not the
address is registered, because the server response is deliberately generic.
`reset-password` keeps the new password out of arguments and logs.

The CLI distinguishes the states the service reports:

- **Success**: `Registration accepted.` followed by `Email: sent.`
- **Delayed email**: `Registration accepted.` followed by `Email: delayed.` and
  a ready-to-run `player-launcher resend` command. The account exists, so the
  player should retry rather than register again.
- **Failure**: a nonzero exit and a `Registration failed:` or
  `Verification failed:` line. Invalid join codes, validation errors, rate
  limits, and network errors are distinguishable, but the service never reveals
  whether an address is already registered.
- **Rate limited**: the message includes `rate limited` and the server's
  `Retry-After` policy in plain language.

Verification success prints `Email verified. You can continue to character
selection.` Resend prints `Resend accepted.` and the same sent/delayed state.

## Window account flow

The launcher window (`gui`, build tag `fyne`) handles sign-up and email
verification without a terminal. The GUI-independent presenter
(`internal/presenter`) owns the flow and returns a `Snapshot` after every
action; Fyne only renders it. Fake-port tests cover each transition and the
headless `--self-test` drives the main states without opening a window.

| Screen    | What the player does |
| --------- | -------------------- |
| `sign-in` | Email and password; links to create an account or verify an address. |
| `sign-up` | Email, password, confirmation, and the invitation (join) code. |
| `verify`  | Enter the emailed code, or click the link in the email and choose **Continue**; **Resend** asks for a fresh code. |
| `forgot-password` / `reset-password` | Request a reset code and set a new password; see below. |
| `main`    | Signed in: update progress and Play. |

- **Sign-up** is checked inline before any request (valid email, at least eight
  characters, matching confirmation, non-empty invitation code). A rejected
  invitation code, email, or password comes back from the service and appears
  next to the form.
- **Verify by code** consumes the code and returns to sign-in with the address
  filled in. **Verify by link** is two steps: the link in the email verifies the
  account in the browser, then **Continue** in the launcher signs in with the
  address and password the player chose. Until the account is verified that
  sign-in is refused, and the window says the email is not verified yet.
- **Resend** says whether the new email was sent or delayed. A delayed
  registration tells the player the account already exists, to wait a few
  minutes and use Resend, and not to register again.
- Failures are plain-language inline text, never a dialog: wrong credentials
  (with a hint to verify the email, because the service deliberately reports an
  unverified account the same way), an account that is already online, a rate
  limit with the wait time, and an unreachable server. Transport detail and
  request input, including the password, are never shown.

Passwords live only in the entry widgets and the request body. The presenter
does not keep them after an action, and they never reach argv, the environment,
or the log. The window clears the password entries once an action succeeds.

### Window password recovery

Sign-in has a **Forgot password** action for a lost password.

1. `forgot-password` asks for the account email and requests a reset code. The
   answer is the same for registered and unknown addresses, so the window only
   says that *if* the address has an account a one-time code, valid for one
   hour, is on its way. It then shows the `reset-password` screen.
2. `reset-password` takes the emailed code, the new password, and its
   confirmation. **I have a code** opens this screen directly for a player who
   already has one.
3. On success the server revokes every session for the account, so the launcher
   also deletes its own saved session. When it knows the address (the reset was
   requested in this window) it signs in with the new password and lands on the
   signed-in screen; otherwise it returns to sign-in with the address filled in
   and a "Password updated" notice.

Failures are inline: a malformed address, an invalid, expired, or already used
code (ask for a new one), a password that is too short or does not match its
confirmation, a rate limit with the wait time, and an unreachable server.

### Window session and remembered password

The window uses the same private session file and credential store as the CLI.

- **Remember my password on this computer** is a checkbox on the sign-in form,
  **off by default**. With it on, a successful sign-in stores the email, auth
  URL, and password through the operating-system credential store (Credential
  Manager on Windows, Secret Service on Linux) and nowhere else. If the store is
  unavailable the player stays signed in and sees a warning; there is no
  plaintext fallback. Signing in with the box off deletes anything stored
  earlier. **Forget password** (shown while one is stored) deletes it without
  signing out.
- **Startup restore.** A saved session that has not expired restores the
  signed-in screen immediately and is then checked with the service. Only an
  explicit 401/403 drops it, so a network failure never signs the player out.
- **Expired or rejected sessions.** An expired or malformed session file, a
  session the service rejects at startup, and a session the service rejects when
  Play exchanges it for a game token are all removed. If a remembered password
  exists the window signs in again silently; otherwise it shows the sign-in
  screen with "Your session expired", "Your saved session was rejected", or "The
  server rejected your session". A remembered password the service no longer
  accepts is deleted and the message says so; one that fails only because the
  server is unreachable is kept.
- **Log out** revokes the session, deletes the session file, and deletes the
  remembered password. A failed revoke call still clears everything local.
- The session file keeps the expiry the service issued, not a launcher-side
  guess.

### Window endpoints

The window trusts exactly one source for the portal and game addresses: the
`endpoints` block of the signed release manifest.

- **No compiled-in address and no endpoint flag.** The window source contains no
  production URL, and `gui` takes no portal or game flag; there is no
  player-entered server address. A source test fails if one is added.
- **Validated before use.** `release.ValidateEndpoints` requires an absolute
  `https` portal and an absolute `wss` game address with no credentials or
  fragment. The manifest, a fresh result, and the cache all pass through it.
- **Fresh check first.** Startup verifies the manifest before any account call,
  so sign-in, saved-session validation, and Play all use the verified portal and
  game address. Until then account actions say the address is not verified yet.
- **Cache in the install root.** Every accepted window check or install stores
  the signed manifest and its detached signature under
  `<install>/.rpg-update/verified/`. The cache holds the signed bytes, not just
  the addresses, and is re-verified against the embedded trust store whenever it
  is read, so an edited file or a key that is no longer trusted yields nothing.
  A rejected or older release is never cached.
- **Failed fresh check.** With a cached verified client (size and SHA-256 still
  match the install record) and cached verified endpoints, Play stays available
  and the window warns that it is using the last verified client and servers.
  With no verified cache, or a client without endpoints, Play is disabled and
  Retry is offered.
- **Development feed.** `--release-url` (or `RPG_GODOT_RELEASE_URL`) changes
  where the manifest is fetched, nothing else: the manifest must still verify
  against the trust store, and its signed endpoints are what the window uses.

### Window update states

The window checks the signed release feed at startup and again whenever it
reappears after the game. The presenter owns the states; Fyne renders them.

| Situation | What the window does |
| --------- | -------------------- |
| Client missing or stale, launcher current | Downloads and installs the verified client, then shows Ready. The launcher version does not matter. |
| Newer launcher, running launcher still meets the release minimum (**optional**) | Stages the launcher (downloaded, verified, installed on disk), shows **Restart**, and keeps Play available. |
| Newer launcher, running launcher below `compatibility.min_launcher` or `launcher.min_version` (**required**) | Stages the launcher and **restarts automatically**; Play is disabled meanwhile. |
| Launcher already staged | Not installed again; the same optional/required rule applies. |
| Staging the optional launcher fails | A warning; Play keeps working with the verified client. |
| Client install fails | An error and Retry; Play stays disabled. |
| Game rejected by the server (`CLIENT REJECTED`, update required) | Runs the update path for the server's required protocol and content schema, restarting if the launcher needs it. With no matching signed release it says so and points to the server operator. No dialog. |

**Restart** starts the replacement launcher from the install path captured at
startup and then closes the window. On Windows a staged swap is completed by the
helper, which restarts the launcher after this process exits, so the window only
closes. A failed restart is shown inline and the window stays open.

**Hide and reappear.** The window hides only after the game client completes the
local handshake (`launcher.Config.OnStarted`), so a failed launch stays visible
with its error. When the child exits the snapshot returns to Ready, the window
reappears, and the release check runs again.

## Handoff protocol

The launcher never passes a password or token to Godot in `argv` or the
environment. A one-shot token is written to a private bootstrap descriptor,
and Godot reads it from the filesystem.

### Descriptor

The launcher creates a fresh directory with mode `0700` (best effort on
Windows) under the OS temporary directory, then writes `handoff.json` with mode
`0600`:

```json
{
  "version": 1,
  "port": 45231,
  "token": "base64url-encoded-32-random-bytes",
  "protocol": "rpg-godot-handoff-v1",
  "expires_at": 1780000060,
  "game_token": "opaque-auth-service-game-token",
  "game_token_expires_at": 1780000060
}
```

- `version` is the descriptor schema version (`1`).
- `port` is the loopback TCP port (`127.0.0.1:0` chosen by the OS).
- `token` is 32 bytes from `crypto/rand`, raw URL-safe base64 encoded.
- `protocol` is agreed by both sides and included in `HELLO`.
- `expires_at` is a Unix timestamp in seconds. The default TTL is 60 seconds.
- `game_token` and `game_token_expires_at` are optional. `run --mode online`
  exchanges the saved session for a fresh 60-second game token and includes it
  here. Offline launches omit both fields. The token is never part of `HELLO`
  and is not logged.

The descriptor path is the only bootstrap value passed to the child.

### Exchange

The launcher invokes Godot as:

```text
<godot> --path <game-dir> [engine args] -- --handoff-file=<descriptor> --launcher-mode=<online|offline>
```

Godot reads `OS.get_cmdline_user_args()` for `--handoff-file=`. The
`HandoffBootstrap` autoload (`scripts/net/handoff_bootstrap.gd`) runs the
GDScript client (`scripts/net/handoff_client.gd`) on startup whenever that
argument is present. Without the argument (editor runs, `./run.sh`, smoke
tests) the autoload stays inert. A missing, expired, or denied descriptor makes
the game exit nonzero so the launcher reports a failed start.

1. Godot checks that the descriptor exists, is at most 4 KiB, and has the
   supported version and protocol. It rejects an expired or malformed
   descriptor before connecting.
2. Godot connects to `127.0.0.1:<port>` with `StreamPeerTCP`.
3. Godot sends exactly `HELLO rpg-godot-handoff-v1 <token>\n`.
4. The launcher accepts one connection within 60 seconds, reads at most
   512 bytes, and compares the token in constant time.
5. The launcher replies `OK\n` or `DENY\n`.
6. On every terminal outcome the launcher removes the descriptor, removes the
   private directory, and closes the listener. The child keeps running after
   `OK` until it exits or the launcher is interrupted.

The local handoff token is single-use. A wrong token, missing token, wrong
protocol, malformed line, timeout, or expiry is denied. This local token proves
only that the launcher started this process. The separate `game_token` in the
descriptor is the auth-service credential that the game handshake consumes
once; it is never sent in `HELLO` and is not the account password.

After the local HELLO succeeds, `HandoffBootstrap` retains both game-token
values. When `--launcher-mode=online` is present it refuses to start if the game
token is empty or its expiry is not in the future, and exits nonzero. Offline
mode accepts a descriptor with no game token. Explicit account logout revokes
unused game tokens, while session expiry does not interrupt a token that was
already issued to an active game.

The online client waits for that bootstrap to finish and forwards the game token
in its WebSocket `hello` (`game_token`, `lobby: true`, plus no preselected
character). The dedicated server exchanges it for a server-side lobby token and
opens the in-game character screen before any character slot is allocated. The
player lists, creates, selects, deletes, and enters from that screen; the launcher
only needs to pass the game token. The token never appears in argv, the
environment, a URL, or a log line.

## Linux desktop install

`packaging/linux/install.sh` turns the launcher into a normal desktop
application for one user. It needs no root and never writes outside the chosen
root.

```sh
# Per-user install under the XDG directories (default).
./install.sh [--command-link]

# Whole-root override, used by tests and CI: everything lives under <dir>.
./install.sh --prefix /tmp/launcher-root --command-link

./install.sh --uninstall [--prefix <dir>]
```

| What | Default (no `--prefix`) | With `--prefix <dir>` |
| --- | --- | --- |
| Managed root (launcher, `install.sh`, update state, installed client) | `$XDG_DATA_HOME/rpg-godot/launcher` | `<dir>/share/rpg-godot/launcher` |
| Menu entry `fun.ravine.rpg.desktop` | `$XDG_DATA_HOME/applications` | `<dir>/share/applications` |
| Icon `fun.ravine.rpg.svg` | `$XDG_DATA_HOME/icons/hicolor/scalable/apps` | `<dir>/share/icons/hicolor/scalable/apps` |
| Command link `player-launcher` (only with `--command-link`) | `~/.local/bin` | `<dir>/bin` |

`$XDG_DATA_HOME` defaults to `~/.local/share`. `--prefix` replaces the whole
root, so the layout is identical and `--prefix` is the single mechanism that
tests and CI use; the XDG defaults are covered by the installer's own tests.

The menu entry carries `Name`, `Comment`, an absolute quoted `Exec` (`... gui`)
and `TryExec`, `Icon=fun.ravine.rpg`, `Terminal=false`,
`Categories=Game;RolePlaying;`, `StartupNotify=true`, and
`StartupWMClass=fun.ravine.rpg`. The class matches the Fyne application ID
(`linuxpkg.AppID`): the window sets it as the Wayland app id and, on X11, as the
`WM_CLASS` instance through `RESOURCE_NAME`, so the window groups under the
menu entry and a task-bar pin. The entry is validated with
`desktop-file-validate` when available.

The icon is one committed SVG, `packaging/linux/fun.ravine.rpg.svg`. The window
embeds that same file (`linuxpkg.IconSVG`), and the installer copies it into the
hicolor theme as a scalable icon, so every size from the 48 px task bar to 256
px uses the same artwork.

**Install and upgrade.** Running the installer again is safe. The launcher is
replaced through a temporary file and a rename, the menu entry is rewritten to
the same name and the same absolute `Exec`, and the managed root's update state
(`.rpg-update`) and installed client are kept. A reinstall or upgrade therefore
keeps the executable path, the menu entry, and a task-bar pin. The installer
prints whether it installed fresh, was already current, or upgraded. After the
install it refreshes the desktop database (`update-desktop-database`) and icon
cache (`gtk-update-icon-cache`) when those tools exist; a failure is only a
note.

**Errors.** An unwritable root fails before any file is written, naming the
directory and suggesting `--prefix`. An existing file at the command-link path
that is not this launcher is never replaced. A missing launcher, template or
icon beside `install.sh` is reported by name.

**Uninstall.** `install.sh --uninstall` (also installed as
`<managed root>/install.sh`, and printed after every install) removes the
launcher, the managed root (installed client, update state, retained previous
build), the menu entry, the icon, and the command link when it points at this
launcher, then refreshes the desktop database and icon cache. It leaves game
saves and settings, the session file, and any file it did not install. A managed
root without the installer's marker file is left alone. It does not touch the OS
credential store; run `player-launcher credential forget` (or sign out in the
window) first to delete a remembered password. Keep your own files out of the
managed root: uninstall deletes it.

The throwaway-prefix install, reinstall, upgrade and uninstall are an
integration scenario (`launcher.linux_package_install`). What a desktop shell
does with the entry (menu, task-bar pin, window grouping) is a manual
checklist for GNOME and KDE Plasma in
[`acceptance/LINUX_LAUNCHER_ACCEPTANCE.md`](acceptance/LINUX_LAUNCHER_ACCEPTANCE.md).

After a self-update the launcher keeps working from the same managed path:
`player-launcher update` replaces the entry file in place, so the menu entry and
pin stay valid.

## Running the launcher

```sh
cd player-launcher
go build -o player-launcher ./cmd/player-launcher

# Native launcher window. Fyne needs cgo plus the platform X11/OpenGL
# development packages; the headless CLI does not.
go build -tags fyne -o player-launcher-gui ./cmd/player-launcher
./player-launcher-gui gui
# Development only: rehearse against another release feed. Its manifest is still
# signature-verified and still supplies the endpoints.
./player-launcher-gui gui --release-url https://releases.example.test/rpg-godot

# Real Godot, offline mode, from a checkout. The launcher starts the local
# auth/portal service and the authoritative Godot server first.
./player-launcher run \
  --godot "$HOME/Applications/godot/godot" \
  --game .. \
  --mode offline \
  --offline-auth-binary ../services/auth/auth-portal

# Online play requires a login and the public game URL. The launcher exchanges
# the saved session for a fresh 60-second game token and places it only in the
# private descriptor. --connect is passed to the game after the -- separator.
./player-launcher run --godot /path/to/godot --mode online \
  --connect wss://game.example.test

# Fake or test executable; engine args go before the separator.
./player-launcher run --godot /path/to/fake-godot --mode online \
  --connect wss://game.example.test -- --headless
```

`run` uses `--godot godot` by default, so a Godot binary on `PATH` works too.
`--connect` is required in online mode and rejected in offline mode, where the
launcher chooses its own loopback URL.
`gui` opens the Fyne window over the same presenter: sign in, watch the signed
release check and progress, press Play, and return to Ready when the game exits.
The presenter is display-free and covered by fake-port tests; the window is a
thin view. The window has no server setting: see "Window endpoints" below.
`run --mode online` fails with a clear `login required` message when there is no
saved session, the local expiry has passed, or the service rejects the saved
session; it never falls back to starting the game without authentication.

### Offline stack

`run --mode offline` is not a separate game build. It starts the same services
the public VPS runs, but every listener is on IPv4 loopback:

1. The auth/portal service starts on `127.0.0.1:8091` (override with
   `--offline-auth-addr`). It uses an explicit database at
   `<data dir>/auth.db`, where the data directory defaults to the per-user
   config directory (`rpg-godot/offline`) and is overridden by
   `--offline-data-dir` or `RPG_GODOT_OFFLINE_DATA_DIR`.
2. The same validated content worker from `services/data-deploy` starts in the
   background. It mirrors the Git source, validates candidates through the same
   Godot CLI, and writes `<data dir>/content/state.json` with the active pack
   pointer. Offline packs live only under `<data dir>/content/`, never in the
   online deployment directory. The worker polls immediately and then on the
   configured interval; a slow or unreachable mirror never blocks local play.
3. The authoritative Godot server starts on an OS-assigned ephemeral loopback
   port with `--auth-url=http://127.0.0.1:8091` and
   `--content-state=<data dir>/content/state.json`. No TLS certificate is used
   because the traffic never leaves the machine.
4. The launcher waits for the server's `SERVER READY` line, loads the isolated
   offline session, exchanges it for a 60-second single-use game token, and
   starts the client with `--connect=ws://127.0.0.1:<ephemeral>`.
5. When the client exits (or the launcher is cancelled), the Godot server, the
   auth/portal service, and the content worker are stopped. The launcher owns
   both child processes and the worker; a service that was already running is
   reused and left running.

The content source defaults to the game checkout's `origin` remote, so a source
checkout follows the same validated `main` stream as online play. Set
`--offline-content-repo` or `RPG_GODOT_CONTENT_REPO` to an explicit Git URL or
local path. `--offline-content-poll` / `RPG_GODOT_CONTENT_POLL` changes the
interval (default 30 s), and `--offline-content-state` /
`RPG_GODOT_CONTENT_STATE` overrides the pointer path. If no repository is
configured or the mirror is unreachable, offline play keeps using the checked-in
content or the last activated pack; the local auth server and game server never
depend on the public VPS.

Online and offline run the same worker code with different data directories.
For the same commit, both derive the same manifest `content_version`, stamp the
same `source_commit`, and therefore advertise the same bundle fingerprint to
their clients. An invalid pack is rejected in both modes and leaves the active
version unchanged.

Offline sessions live in `<data dir>/session.json`, never in the online session
file. Offline account commands (`register`, `verify`, `login`, `resend`,
`forgot-password`, `reset-password`) start a temporary local portal when
`--auth-url` is omitted. They persist to the same isolated database, skip the
join code because the database is already private, and still require email
verification before login or character entry. Email and content updates are the
only paths that may use the internet.

Isolation is structural:

- Online and offline databases are different files. The launcher passes the
  offline `-db` path explicitly and strips `AUTH_MODE`, `AUTH_DB_PATH`,
  `AUTH_JOIN_CODE`, and TLS settings from the child environment, so an operator
  shell cannot accidentally point the local stack at the shared world.
- The offline server never opens SQLite; it reaches only the local auth/portal
  over loopback, exactly like the public server.
- No character, town, session, or account transfer exists between
  modes. The launcher prefers the online session when both files exist; pass
  `--session-file <offline session>` to manage the local roster explicitly.

The launcher finds the auth/portal executable beside itself (`auth-portal` or
`auth-portal.exe`, `RPG_GODOT_AUTH_BINARY` overrides), the Godot server at the
same `--godot` binary with `--server` (`RPG_GODOT_SERVER_BINARY` or
`--offline-server-binary` overrides), and the offline data directory as above.
A missing offline session prints a `login required` message instead of launching
an unauthenticated world.

The launcher logs only mode/status lines. It does not log the descriptor
contents, handoff token, game token, account session token, password, child
environment, or child arguments. The logger additionally redacts both tokens as
defence in depth.

## Signed release verification

The launcher embeds only public ed25519 verification keys in
`internal/release/trusted_keys.go`. It never contains a private key. A release
is authenticated by a detached signature over the exact
`release-manifest.json` bytes:

```sh
player-launcher release verify \
  --manifest release-manifest.json \
  --signature release-manifest.json.sig \
  --artifact-dir .
```

The command checks the manifest schema, key id, manifest SHA-256, ed25519
signature, every artifact size, and every artifact SHA-256. It prints
`release verify: OK tag=... key=... artifacts=N` and exits nonzero on any
failure. Production verification uses the embedded key; `--public-key` exists
only for local development and tests. `--allow-test-key` is the explicit escape
hatch for the checked-in test-vector placeholder.

The checked-in trust store is a `TestOnly` placeholder so a checkout cannot
pretend to verify a release. Before the first public release an operator runs
`scripts/release/operator-setup.sh` to upload the private key to the protected
`release` environment secret and rewrite `trusted_keys.go` with the matching
public key. The release workflow refuses to sign with a key the embedded trust
store does not match. See [`RELEASES.md`](RELEASES.md) for the manifest schema,
artifact names, provisioning, and rotation.

## Compatibility and update-required UX

The server rejects an incompatible client before character entry with a stable
update-required reason and the required/allowed protocol, build, and content
matrix (see [`NETWORKING.md`](NETWORKING.md#compatibility-and-update-required-rejection)).
The Godot client prints one whitelisted line:

```text
CLIENT REJECTED {"code":"incompatible_protocol","reason":"client_too_old",
 "reason_code":"update_required","update_required":true,
 "required_protocol":1,"client_protocol":0,"required_content_schema":1}
```

`run --mode online` forwards the child output unchanged and parses only that
line. On an update-required mismatch it prints a plain-language explanation of
what the server requires versus what the client reported, then checks the signed
release feed for a newer build that matches the required protocol and content
schema:

- **Compatible release found** — prints the version and the exact action, for
  example
  `player-launcher update --with-client --required-protocol=2 --required-content-schema=1`.
  The explicit flags let the older launcher install the signed release for the
  server's contract even when its own compiled protocol predates the bump.
- **No compatible release** — says so plainly and points the player at the
  server operator.
- **Feed unreachable or unverified** — says the check could not complete and
  still offers the update action.

The check only discovers and verifies a signed manifest; it never installs until
the player runs `update`. The parsed rejection is restricted to version metadata,
so a password, session token, game token, reconnect capability, or arbitrary
server field can never appear in the launcher's explanation, arguments, logs, or
diagnostics. A compatible client receives the lobby welcome and opens the
in-game character screen; the player enters the town after selecting or
creating a character.

If the lobby token expires or is revoked (logout or password reset) while the
character screen is open, the screen shows the reason, removes every card and
dialog so only **Quit** remains, and exits the game process by itself after a
short fixed delay (8 seconds), or immediately on Quit. The exit code is `0` and
stderr carries one `CLIENT REJECTED {"code":"lobby_expired"|"lobby_logged_out"|
"lobby_reset"|"invalid_lobby_token",...}` line, so the launcher clears the saved
session and shows login instead of leaving the player on a dead screen.

## Self-update and rollback

`player-launcher update` discovers a signed release, verifies it, and installs
the launcher for the current platform. `player-launcher rollback` restores the
build that the last update replaced.

```sh
# Check the GitHub "latest" release without changing anything.
player-launcher update --check

# Install the newer launcher (and the matching game client with --with-client).
player-launcher update

# Use an operator mirror or a local test server.
player-launcher update --release-url https://releases.example.com/rpg-godot

# Restore the previous launcher after a bad update.
player-launcher rollback

# Compatibility update for a server that requires a newer protocol/schema.
player-launcher update --with-client --required-protocol=2 --required-content-schema=1
```

`--required-protocol` and `--required-content-schema` override the release
contract that `update` compares before installing. The compatibility UX fills
them from the server's rejection so a launcher that predates a protocol bump can
still install the newer signed bridge release. They default to `0`, which keeps
the existing "must match this launcher" behaviour.

`--release-url` is also read from `RPG_GODOT_RELEASE_URL`; the default is
`https://github.com/bestusecase/rpg-godot/releases/latest/download`. The
install root defaults to the directory containing the running launcher and can
be overridden with `--install-dir` or `RPG_GODOT_LAUNCHER_DIR`. Plain `http` is
accepted only for loopback addresses so the local test server works without
weakening real releases.

### Order of checks

Nothing is installed until every check below succeeds:

1. Fetch `release-manifest.json` and `release-manifest.json.sig` from the
   release base URL.
2. Verify the detached ed25519 signature with the embedded trust store, the
   manifest schema, and the SHA-256 binding between signature and manifest.
3. Require a consistent release: `tag == "v" + version`, launcher version
   equal to the release version, target newer than the installed version, and
   target at or above `compatibility.min_launcher` and `launcher.min_version`.
4. Require the release's `compatibility.protocol` and
   `compatibility.content_schema` to equal the values this launcher supports,
   or the server-required values supplied by `--required-protocol` and
   `--required-content-schema` from the compatibility UX.
5. Select the `launcher` artifact (and optionally `client`) for the current
   `platform`/`arch`. A missing artifact is an incompatible release.
6. Download each artifact into a private staging directory, enforcing the
   signed size (a transfer larger than the manifest size is truncated and
   rejected) and computing SHA-256 while streaming.
7. Re-read the staged manifest and signature, verify them again, and re-check
   every staged artifact with `release.VerifyArtifact`. The bytes on disk, not
   just the network response, are what get installed.

A signature failure returns `release manifest rejected`; a wrong size or hash
returns `artifact integrity check failed`; an older or mismatched version
returns `release version is not newer` or `release manifest rejected`; a
protocol/content-schema/missing-artifact problem returns `release is
incompatible with this launcher`. In every case the current launcher file and
install state are untouched.

### Atomic install and retained build

Managed files live under the install root:

```text
<install>/player-launcher(.exe)          # entry the player runs
<install>/<client artifact name>          # only with --with-client
<install>/.rpg-update/state.json          # atomic current/previous pointer
<install>/.rpg-update/releases/<id>/      # verified copies + manifest/signature
<install>/.rpg-update/recovery/           # stable copy of the last known-good build
<install>/.rpg-update/staging/            # per-attempt temp dir, removed on failure
```

Before replacing anything, the updater copies the running launcher (and an
installed client) into a `previous-*` release directory, records its size and
SHA-256 in `state.json`, and only then stages the new release. The new release
is downloaded and fully verified in `staging/`, renamed into `releases/`, and
the entry files are replaced through a same-directory temporary file plus
rename. `state.json` is written with the same temp-plus-rename pattern. A
network drop, disk-full error, or interrupted download therefore leaves the old
entry file and the old state in place, and a crash at any point leaves either
the old or the new pointer rather than a truncated file.

Rollback reads `state.json`, re-checks the retained file's recorded size and
SHA-256 (and re-verifies the signed manifest when one was recorded), then
replaces the entry the same way. The build being replaced is retained as the
new `previous`, so a rollback can itself be rolled back. `rollback` with no
retained build reports `no previous installation to roll back to` and changes
nothing. Old unreferenced `releases/` directories are pruned after a successful
install or rollback.

Because an update could install a build that cannot start at all, the build
being replaced is also copied to the stable path
`<install>/.rpg-update/recovery/player-launcher(.exe)` (and the client, if
installed). Run that file directly if the new launcher will not start, then run
`player-launcher rollback` from it.

### Windows

On Unix, renaming a new file over a running executable is atomic and the
running process keeps its old inode. Windows holds an exclusive lock on a
running `.exe`, so when the direct rename fails the updater:

1. copies the verified new file beside the target as
   `<entry>.pending-<pid>`;
2. writes `.rpg-update/pending-swap.json` with the source, target, and expected
   SHA-256;
3. writes `.rpg-update/finish-update.ps1` and starts PowerShell with the
   launcher's PID;
4. reports `staged launcher ...; it will replace the running launcher when this
   process exits`.

The helper waits for the launcher to exit, re-checks each staged file's
SHA-256, moves it over the target, removes the plan, and restarts the launcher.
If the launcher is not locked (for example an update run before first start, or
a client file), the normal atomic rename is used. `rollback` cancels any
pending plan and restores the retained build.

### Progress and recoverable errors

Downloads print the artifact name, total size, and 10% progress steps.
Verification and installation print their own lines, ending with
`installed launcher <version> (previous <version> retained); restart the
launcher to use it` (or the staged/restart message on Windows). Failures are
reported on standard error with the `player-launcher: update:` or
`player-launcher: rollback:` prefix and a non-zero exit code; the current
launcher remains runnable and the next `update` starts from a clean staging
directory.

`--public-key` and `--allow-test-key` exist for local development and tests,
mirroring `release verify`. Production update and rollback use only the
embedded trust store.

## Threat model

Assumed boundary: the operating-system user account is trusted, and local
processes running as that user are not hostile.

Mitigations:

- Random 256-bit handoff token from `crypto/rand`; no predictable token source.
- Random opaque account session and game tokens issued by the auth service.
- Session file contains no password, is written atomically with file mode
  `0600` in a directory created `0700`, and is removed on logout.
- Handoff token and optional game token exist only in launcher memory, the
  private descriptor file, and the child process that reads it.
- Descriptor directory `0700` and file `0600` on Unix; no token in `argv`,
  environment, or logs.
- Listener is bound explicitly to IPv4 loopback, never a public interface.
- Single accept and single use; constant-time handoff-token comparison; short
  TTL (60 seconds) and a matching 60-second handshake deadline. Game tokens are
  also 60 seconds and single-use.
- Descriptor and directory removed after success, denial, timeout, or normal
  shutdown.
- Release manifests are ed25519-signed; the launcher trusts only public keys
  embedded at build time and verifies every artifact size and SHA-256 before an
  updater may use it.

Residual risks:

- A same-user process can read the descriptor or the session file, inspect
  launcher memory, and can race the real client or deny the handshake. Do not
  run the launcher on an account shared with untrusted local users.
- Windows mode bits do not express Unix ACLs; Go's `0600`/`0700` requests are
  best-effort there. The descriptor still lives in the per-user temp area.
- A hard crash or forced kill can leave the descriptor until the OS cleans its
  temp directory. The token expires after the TTL and the listener dies with
  the process, so the file alone cannot complete a handshake.
- Remembered passwords are available only when the player opts in. They are held
  by Windows Credential Manager or the Linux Secret Service and protected by
  the operating-system user profile; the launcher adds no plaintext file of its
  own. A same-user process can still ask the credential store for the item, so
  the OS user boundary remains the trust boundary.
- Release verification and self-update are only as strong as the protection
  around the private signing key. The key lives only in the protected release
  environment secret; a compromised key or an unreviewed rotation defeats the
  manifest signature and can therefore authorize a malicious launcher update.
- A same-user process can modify the local install state or retained files. The
  updater re-checks recorded hashes and re-verifies the signed manifest before
  rollback, so corruption is detected, but a hostile process with write access
  to the install directory is outside the assumed trust boundary (it could also
  replace the launcher directly).
- The Windows swap helper runs as the same user and is written under the
  install directory; it re-checks the staged SHA-256 but relies on the same OS
  user boundary.

## Tests and builds

```sh
cd player-launcher
go vet ./...
go test ./...
go build -o player-launcher ./cmd/player-launcher
GOOS=windows GOARCH=amd64 go build -o player-launcher.exe ./cmd/player-launcher
./player-launcher --self-test

# The window build (what releases ship) needs cgo and, on Linux, the X11/OpenGL
# development packages; the commands above never do.
go build -tags fyne -o player-launcher-gui ./cmd/player-launcher
```

`go test ./packaging/...` runs the installer and the release packaging scripts
(reproducible tarball, stub and version refusal, tamper detection) with a fake
launcher executable. `scripts/release/package-linux-launcher.sh` and
`check-linux-package.sh` are described in [`RELEASES.md`](RELEASES.md#launcher-builds-and-the-linux-package).

The Go tests include a fake Godot process (the test binary re-executed as a
helper) that records its own `argv` and environment, reads the descriptor,
performs the real TCP handshake, and proves both the handoff token and optional
game token are absent from arguments, environment, and launcher logs. They also
assert descriptor/directory modes on Unix and cover valid, wrong, missing,
expired, and timed-out handshakes. Online launch tests run against an
`httptest` auth service, verify the saved session bearer call, and prove the
fresh game token reaches the descriptor.

Login/logout and password-reset command tests use an `httptest` fake auth API.
They assert the exact request body and bearer header, success and already-online
output, generic forgotten-password output, new-password handling, private
session-file modes, no password or token leakage, login-required behavior for
`run --mode online`, and that offline runs never consult the session file. They
also prove a 401/403 session rejection or local expiry clears the saved file and
prompts for login.

Remembered-password tests use an in-memory `credential.Store` and assert the
opt-in default, save/load/revoke, idempotent forget, store-failure warnings,
auto-login fallback, and stale-credential clearing. They also assert the
password never appears in launcher output or in the fake store's call log. A
Linux credential-store test runs a fake `secret-tool` that records its
arguments, proving the secret travels only on standard input, and covers a
missing binary and an unavailable Secret Service.

Account command tests run the CLI against an `httptest` fake auth API. They
assert the exact request body, success and delayed-email output, join-code,
validation, rate-limit, and verification failures, that the password never
appears in output or the request URL, that invalid input makes no network call,
and that the client refuses redirects. The auth service's own tests use
`email.Fake`, so the whole flow is exercised without a mail server.

The Godot-side stub has a self-contained headless smoke test. It starts a fake
`TCPServer` in a thread and never needs the Go launcher:

```sh
godot --headless --path . res://tests/handoff_smoke.tscn
```

It covers a missing descriptor, an expired descriptor, a wrong token, a valid
token, game-token exposure, and online bootstrap rejection of a missing or
expired game token while offline still succeeds without one. It prints named
`PASS`/`FAIL` lines and exits nonzero on failure.

Release verification tests live in `internal/release`. They generate test-only
ed25519 keys, sign manifests, publish a fake release over `httptest`, download
the manifest/signature/artifacts, and verify the signature, sizes, and hashes.
They also prove tampered manifests, tampered artifacts, unknown keys, test-only
keys, and hash mismatches fail. `release_commands_test.go` covers the CLI
`release verify` command. The auth service's `internal/releases` tests serve a
fake signed release directory and assert content types, cache headers, method
rejection, and traversal rejection.

Update tests live in `internal/update`. They publish a signed fake release over
a local **HTTPS** `httptest` server with the client trusting its test
certificate, and cover: successful download/verify/install, signature failure,
SHA-256 failure, size failure, interrupted download (the server aborts after a
partial body), wrong/older/mismatched versions, protocol/content-schema/minimum
launcher incompatibility, a missing platform artifact, `--check` leaving the
install untouched, client installation, rollback, rollback without a previous
build, a tampered retained build, and the generated Windows swap helper. Each
rejection assertion also checks that the running launcher file and install state
did not change. `update_commands_test.go` covers the CLI commands over a
loopback test server.

CI is `.github/workflows/player-launcher.yml`: Ubuntu and Windows matrix,
Go 1.27.x, vet, tests, native build, headless `--self-test`, and artifact
upload. The workflow also supports manual dispatch. Signed releases and their
download-and-verify check run in `.github/workflows/release.yml`; see
[`RELEASES.md`](RELEASES.md).
