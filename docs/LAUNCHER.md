# Player launcher (Go)

The native player launcher is a standard-library Go shell that ships as a
single executable for Windows and Linux. It owns the player-facing navigation
scaffold, registration/verification/resend against the auth API, and the local
token handoff that starts Godot. Login, password reset, remembered credentials,
self-update, and signed release verification are deliberately later issues.

The existing C# launcher under `launcher/` remains active and untouched. This
document covers only `player-launcher/`.

## Architecture

```text
player-launcher (Go)
  internal/shell      GUI-independent screen and transition model
  internal/auth       HTTP client for registration, verification, and resend
  internal/handoff    random token, private descriptor, loopback TCP server
  internal/launcher   starts Godot, waits for the handoff, reaps the child
  internal/app        CLI rendering, account commands, self-test, `run` command
  cmd/player-launcher main entry point
```

The shell has no GUI dependency yet. A future native toolkit or web view can
render `shell.State` and dispatch `shell.Action` values without changing the
navigation rules. The CLI exposes the same model for smoke tests and headless
diagnostics.

## Screens and navigation

| Screen        | Available actions                                  | Purpose |
| ------------- | -------------------------------------------------- | ------- |
| `account`     | `continue`, `diagnostics`                          | Sign-in (later issue); registration commands live in the CLI. |
| `character`   | `online`, `offline`, `back`, `diagnostics`         | Choose play mode after character selection. |
| `online`      | `start`, `back`, `diagnostics`                     | Start online co-op (auth and update flow later). |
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

# Ask for a fresh code; the previous unused code stops working.
player-launcher resend --email player@example.com
```

`register` reads the password from standard input so it never appears in
`argv`, shell history, or the launcher log. The join code is a flag because it is
a shared invitation secret, not the player's password; pass it through an
environment variable in scripts so it stays out of shell history. The client
never follows HTTP redirects, so credentials cannot be replayed to another host.
Only the request body carries the password; the URL contains just the endpoint.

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
  "expires_at": 1780000060
}
```

- `version` is the descriptor schema version (`1`).
- `port` is the loopback TCP port (`127.0.0.1:0` chosen by the OS).
- `token` is 32 bytes from `crypto/rand`, raw URL-safe base64 encoded.
- `protocol` is agreed by both sides and included in `HELLO`.
- `expires_at` is a Unix timestamp in seconds. The default TTL is 60 seconds.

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

The token is single-use. A wrong token, missing token, wrong protocol, malformed
line, timeout, or expiry is denied. The handoff token proves only that the
launcher started this process; it is not an account session token, and no real
authentication is implemented in this issue.

## Running the launcher

```sh
cd player-launcher
go build -o player-launcher ./cmd/player-launcher

# Real Godot, offline mode, from a checkout.
./player-launcher run \
  --godot "$HOME/Applications/godot/godot" \
  --game .. \
  --mode offline

# Fake or test executable; engine args go before the separator.
./player-launcher run --godot /path/to/fake-godot --mode online -- --headless
```

`run` uses `--godot godot` by default, so a Godot binary on `PATH` works too.
The launcher logs only mode/status lines. It does not log the descriptor
contents, token, child environment, or child arguments. The logger additionally
redacts the token as defence in depth.

## Threat model

Assumed boundary: the operating-system user account is trusted, and local
processes running as that user are not hostile.

Mitigations:

- Random 256-bit token from `crypto/rand`; no predictable token source.
- Token exists only in launcher memory and the descriptor file.
- Descriptor directory `0700` and file `0600` on Unix; no token in `argv`,
  environment, or logs.
- Listener is bound explicitly to IPv4 loopback, never a public interface.
- Single accept and single use; constant-time token comparison; short TTL
  (60 seconds) and a matching 60-second handshake deadline.
- Descriptor and directory removed after success, denial, timeout, or normal
  shutdown.

Residual risks:

- A same-user process can read the descriptor or inspect launcher memory, and
  can race the real client or deny the handshake. Do not run the launcher on an
  account shared with untrusted local users.
- Windows mode bits do not express Unix ACLs; Go's `0600`/`0700` requests are
  best-effort there. The descriptor still lives in the per-user temp area.
- A hard crash or forced kill can leave the descriptor until the OS cleans its
  temp directory. The token expires after the TTL and the listener dies with
  the process, so the file alone cannot complete a handshake.
- Registration and verification do not yet produce a play session. Login,
  remembered credentials, and release-signature verification are separate
  follow-up issues in the parent spec. The handoff token remains proof only that
  this launcher started this process.

## Tests and builds

```sh
cd player-launcher
go vet ./...
go test ./...
go build -o player-launcher ./cmd/player-launcher
GOOS=windows GOARCH=amd64 go build -o player-launcher.exe ./cmd/player-launcher
./player-launcher --self-test
```

The Go tests include a fake Godot process (the test binary re-executed as a
helper) that records its own `argv` and environment, reads the descriptor,
performs the real TCP handshake, and proves the token is absent from arguments,
environment, and launcher logs. They also assert descriptor/directory modes on
Unix and cover valid, wrong, missing, expired, and timed-out handshakes.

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

It covers a missing descriptor, an expired descriptor, a wrong token, and a
valid token, prints named `PASS`/`FAIL` lines, and exits nonzero on failure.

CI is `.github/workflows/player-launcher.yml`: Ubuntu and Windows matrix,
Go 1.27.x, vet, tests, native build, headless `--self-test`, and artifact
upload. The workflow also supports manual dispatch.
