# Signed releases

A **version tag** (`v0.1.0`, `v0.2.0-rc.1`) builds the Windows client, Linux
client, Linux dedicated server, the Go player launcher window for Windows and
Linux, and a versioned Linux launcher install package. The release job
publishes those files with a **signed release manifest**; the auth/portal
service can serve the manifest and artifacts; and the launcher embeds only the
public verification key.

The pipeline lives in [`.github/workflows/release.yml`](../.github/workflows/release.yml).
The manifest format and verification live in
[`player-launcher/internal/release/`](../player-launcher/internal/release/).

## Pipeline

| Job | Runs on | What it does |
| --- | --- | --- |
| `release-tests` | pull requests, tags, manual | Go tests, format/vet, a check that the headless CLI and `--self-test` still build without Fyne, and a sign/verify rehearsal with a throwaway test key. The rehearsal builds the real Fyne launcher, packages it, signs a manifest that lists the launcher and the package, verifies both, and checks the package. Also exercises the portal release handler. |
| `build-linux` | tags and manual | Pins Godot 4.7.2, exports the Linux client and dedicated server, installs the X11/OpenGL development packages, builds the Fyne (cgo) launcher, packages it, and checks each build identity matches the tag. |
| `build-windows` | tags and manual | Pins Godot 4.7.2, exports the Windows client, installs a MinGW-w64 C toolchain (MSYS2), builds the Fyne launcher window as a portable executable, and checks the build identity. |
| `publish` | tags and manual | Requires the protected `release` environment, signs the manifest with `RELEASE_SIGNING_KEY`, verifies it with the embedded public key, and creates/updates the GitHub Release. |
| `verify-release` | tags and manual | Downloads the published GitHub Release assets and verifies the detached signature, every SHA-256, the downloaded Linux client's build/protocol identity, and that the downloaded package is the window build at the tagged version and carries the signed launcher byte for byte. |

The release tag must match both the game `BUILD_VERSION` in
[`scripts/build_info.gd`](../scripts/build_info.gd) and `Version` in
[`player-launcher/internal/app/app.go`](../player-launcher/internal/app/app.go).
Bump both before tagging. The publish job fails if they differ, so an artifact
cannot be labelled with a version it does not report.

## Artifacts

The published asset names are stable. The manifest is the authority; the table
documents the expected set.

| Asset | Kind | Platform | Arch |
| --- | --- | --- | --- |
| `RpgGodot-windows-x86_64.exe` | client | windows | amd64 |
| `RpgGodot-linux-x86_64` | client | linux | amd64 |
| `RpgGodotServer-linux-x86_64` | server | linux | amd64 |
| `RpgGodotLauncher-windows-amd64.exe` | launcher | windows | amd64 |
| `RpgGodotLauncher-linux-amd64` | launcher | linux | amd64 |
| `RpgGodotLauncher-linux-x86_64-<version>.tar.gz` | package | linux | amd64 |
| `release-manifest.json` | — | — | — |
| `release-manifest.json.sig` | — | — | — |

## Manifest schema

`release-manifest.json` is canonical JSON. Its exact bytes are signed. The
detached `release-manifest.json.sig` carries the signature and the manifest
SHA-256, so a truncated or replaced manifest fails before ed25519 verification.

```json
{
  "schema": 1,
  "tag": "v0.2.0",
  "version": "0.2.0",
  "released_at": "2026-12-01T12:00:00Z",
  "game": {
    "build": "0.2.0",
    "protocol": 1,
    "content_version": "1.8.0",
    "content_schema": 1
  },
  "launcher": {
    "version": "0.2.0",
    "min_version": "0.2.0"
  },
  "compatibility": {
    "min_launcher": "0.2.0",
    "protocol": 1,
    "content_schema": 1
  },
  "endpoints": {
    "portal": "https://portal.ravine.fun",
    "game": "wss://game.ravine.fun"
  },
  "artifacts": [
    {
      "name": "RpgGodot-linux-x86_64",
      "kind": "client",
      "platform": "linux",
      "arch": "amd64",
      "size": 73400320,
      "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    }
  ],
  "signatures": [
    {
      "file": "release-manifest.json.sig",
      "algorithm": "ed25519",
      "key_id": "release-2026"
    }
  ],
  "signature_file": "release-manifest.json.sig"
}
```

`release-manifest.json.sig`:

```json
{
  "schema": 1,
  "algorithm": "ed25519",
  "key_id": "release-2026",
  "manifest_sha256": "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210",
  "signature": "<base64 ed25519 signature over the exact manifest bytes>"
}
```

| Field | Meaning |
| --- | --- |
| `schema` | Manifest/format version; currently `1`. |
| `tag` / `version` | Git version tag and its normalized version. |
| `released_at` | RFC3339 publication time. |
| `game.build` | Build identity reported by `--print-build-info`. |
| `game.protocol` | WebSocket/game protocol version (`NetProtocol`). |
| `game.content_version` / `content_schema` | Content pack version and schema from `content/manifest.json`. |
| `launcher.version` / `min_version` | Launcher build in this release and the minimum launcher it supports. A running launcher below `compatibility.min_launcher` or `launcher.min_version` gets a **required** update (see below). |
| `compatibility` | Install gate: minimum launcher, protocol, and content schema. |
| `endpoints` | Signed absolute `https` portal and `wss` game addresses; the only source the launcher window uses, with no player-entered server URL. The window caches the last verified manifest in `<install>/.rpg-update/verified/` and re-verifies it on read (see [`LAUNCHER.md`](LAUNCHER.md#window-endpoints)). |
| `artifacts[]` | Exact published file names, kinds (`client`, `server`, `launcher`, `package`), platforms, sizes, and lowercase SHA-256. Self-update reads only `launcher` and `client`; `package` is for first installs. |
| `signatures[]` | Detached signature files, algorithm, and key id. |
| `signature_file` | Name of the detached signature asset; must match a `signatures[]` entry. |

Client/server/launcher artifacts carry no signature of their own. The manifest
signature authenticates every artifact through its `sha256`; verifying one
requires verifying the other. `release-tool verify --artifact-dir` checks both.

## Signing and trust model

- **Algorithm:** ed25519.
- **Private key:** supplied only as the protected GitHub environment secret
  `RELEASE_SIGNING_KEY` (PEM PKCS#8, base64, or raw ed25519 key). The workflow
  refuses to publish when it is absent and never prints it.
- **Public key:** embedded in
  [`player-launcher/internal/release/trusted_keys.go`](../player-launcher/internal/release/trusted_keys.go).
  Nothing else is embedded.
- **Fail closed:** the checked-in trust store contains only a test-vector
  placeholder marked `TestOnly`. `release-tool` refuses to sign with a key that
  does not match a production embedded key, and the launcher refuses to verify a
  manifest signed by a test-only key. A tag release therefore fails clearly
  until an operator provisions the real key pair.
- **Environment protection:** the `publish` job runs in the GitHub environment
  `release`. Configure required reviewers and limit who can create that
  environment so a tag alone cannot exfiltrate the signing key.
- **Rotation:** add the new public key beside the old one, sign the next release
  with the new private key, and keep both trusted until the minimum supported
  launcher can verify the new key. Remove the old key afterwards.

### First-time provisioning

This is a manual step because only the operator can create and store the real
private key. The repository never creates or prints it.

1. Create a protected GitHub environment named `release` in the repository
   settings and require reviewers for tag deployments.
2. Create an ed25519 private key in protected storage, for example:

   ```sh
   umask 077
   openssl genpkey -algorithm ED25519 -out /secure/rpg-godot-release-signing-key.pem
   ```

   Do not place this file in the repository, a shell history, or CI logs.
3. Upload the secret and rewrite the public trust store:

   ```sh
   RELEASE_SIGNING_KEY_FILE=/secure/rpg-godot-release-signing-key.pem \
     ./scripts/release/operator-setup.sh --key-id release-2026 --write
   ```

   The script derives the public key, uploads the private key to the `release`
   environment secret `RELEASE_SIGNING_KEY` with `gh secret set`, and rewrites
   `trusted_keys.go` with public material only. Review and merge that change.
4. Tag a version:

   ```sh
   git tag v0.1.0
   git push origin v0.1.0
   ```

The `release-tool check-key`/`trusted-key-id` steps stop the publish job if the
secret does not match the key embedded in the launcher. This prevents publishing
artifacts that the shipped launcher cannot verify.

## Verification

The launcher verifies a downloaded manifest and its artifacts:

```sh
player-launcher release verify \
  --manifest release-manifest.json \
  --signature release-manifest.json.sig \
  --artifact-dir .
```

It prints `release verify: OK tag=... key=... artifacts=N` and exits nonzero on
any signature, schema, size, or hash failure. The default trust store is the
embedded public key. `--public-key` (file or base64) exists for local
development and the rehearsal workflow; real releases must use the embedded key.

The same check is available without building the launcher:

```sh
scripts/release/verify-release.sh <release-dir>
```

The tag pipeline runs that script against a fresh `gh release download`, then
executes the downloaded Linux client with `--print-build-info` and compares its
build and protocol with the signed manifest. The Go test
`TestDownloadAndVerifyRelease` covers the same download-and-verify path over
HTTP with a test-only key pair generated in the test, so CI never needs the real
signing key to prove the verification code works.

## Portal serving

Set `AUTH_RELEASE_DIR` (or `-release-dir`) to an operator-owned directory
containing the manifest, signature, and artifacts. The auth/portal service then
serves them read-only at `/releases/<file>`; see
[`services/auth/README.md`](../services/auth/README.md#release-assets). Caddy on
the VPS can proxy `/releases/*` to the loopback service, or serve the same
directory directly.

The handler only serves regular files, rejects traversal/directory requests,
sets `application/json` for the manifest and signature,
`application/octet-stream` (or `application/vnd.microsoft.portable-executable`
for `.exe`) for binaries, and uses `no-cache` for the mutable manifest/signature
and `public, max-age=3600` for artifacts.

## Launcher self-update

The player launcher consumes the manifest directly:

```sh
player-launcher update --check          # discover and verify, change nothing
player-launcher update                  # install the newer launcher
player-launcher update --with-client    # also install the matching game client
player-launcher rollback                # restore the retained previous build
```

The default base URL is
`https://github.com/bestusecase/rpg-godot/releases/latest/download`; override it
with `--release-url` or `RPG_GODOT_RELEASE_URL` to use the portal, a mirror, or
a local HTTPS test server. Plain `http` is accepted only for loopback.

The launcher fetches `release-manifest.json` and
`release-manifest.json.sig`, verifies the signature with the embedded key, then
requires:

- `tag == "v" + version`;
- the launcher version to equal the release version;
- the target to be newer than the installed launcher;
- the target to satisfy `compatibility.min_launcher` and
  `launcher.min_version`;
- `compatibility.protocol` and `compatibility.content_schema` to match the
  launcher build (or the server-required values supplied by the
  update-required UX through `--required-protocol` /
  `--required-content-schema`);
- a `launcher` artifact (and optional `client` artifact) for its platform/arch.

The launcher window classifies a newer release from the same signed fields:

- **Required**: the running launcher is below `compatibility.min_launcher` or
  `launcher.min_version`. The window stages the launcher, then restarts
  automatically.
- **Optional**: the running launcher still meets the minimum. The window stages
  the launcher, offers a Restart action, and keeps Play available.
- **Client repair**: a missing or stale client (any size or SHA-256 that differs
  from the signed `client` artifact) is installed even when the launcher version
  is current.
- A launcher that is already staged (recorded in `state.json` with the same
  manifest hash and an entry file matching the signed hash) is not installed
  again on the next check; it only waits for the restart.

Only then does it download, checking the signed size and SHA-256 while
streaming. A wrong size, hash, signature, version, or compatibility value is
rejected before any entry file or install pointer changes.

Installs are staged under `<install>/.rpg-update/staging`, published into
`<install>/.rpg-update/releases/<id>`, and selected by the atomically written
`state.json`. The running launcher, and an installed client, are copied into a
retained `previous-*` release before the swap. `rollback` re-checks the retained
size/hash (and the signed manifest when stored) and restores it atomically.
The build being replaced is also copied to
`<install>/.rpg-update/recovery/` so a launcher that cannot start can be
recovered without the new binary. On Windows the running `.exe` is locked, so
the verified replacement and a
PowerShell helper are staged; the helper waits for exit, re-checks the SHA-256,
moves the file into place, and restarts the launcher. The full design, error
messages, and threat-model notes are in
[`LAUNCHER.md`](LAUNCHER.md#self-update-and-rollback).

## Launcher builds and the Linux package

Both launcher executables are the **Fyne window build** (`-tags fyne`, cgo), so
the self-update `launcher` artifact never replaces a window with the headless
stub. The headless CLI and `--self-test` still build without Fyne
(`CGO_ENABLED=0 go build ./cmd/player-launcher`, covered by `release-tests` and
`player-launcher.yml`).

- **Linux** builds on `ubuntu-latest` after installing `gcc`, `libgl1-mesa-dev`,
  `xorg-dev`, and `libxkbcommon-dev`.
- **Windows** builds the same window as a portable `.exe` with no installer.
  This was decided on issue #255, which owns it: the Windows job installs
  MinGW-w64 through MSYS2 and builds with cgo. The executable keeps the console
  subsystem so the CLI commands and `--self-test` keep working; a console
  window can appear behind the launcher window when it is started by double
  click.

`scripts/release/package-linux-launcher.sh --binary <launcher> --version <x.y.z> --out <dir>`
produces `RpgGodotLauncher-linux-x86_64-<version>.tar.gz`, one top-level
directory holding `player-launcher`, `install.sh`, the desktop entry template
(`fun.ravine.rpg.desktop.in`), the icon (`fun.ravine.rpg.svg`), `INSTALL.txt`,
and `SHA256SUMS`. The install behaviour is in
[`LAUNCHER.md`](LAUNCHER.md#linux-desktop-install). The packaging step is
reproducible: files are added in sorted order with fixed owner, modes and a
fixed timestamp (`SOURCE_DATE_EPOCH`; CI uses the commit time) and gzip stores
no timestamp, so the same launcher executable gives the same tarball.

`scripts/release/check-linux-package.sh <tarball|dir> [--version <x.y.z>]` is the
single check used by packaging, CI, and the integration gate. It fails unless
the layout is complete, `SHA256SUMS` matches, the launcher accepts `gui -h`
(the CLI stub rejects `gui` with "no launcher window"), and the launcher
reports the expected version. A release therefore fails when the packaged
launcher is the stub or does not report the tag.

### Trust path

1. The ed25519 signature authenticates `release-manifest.json`.
2. The manifest lists the package's name, size, and SHA-256 (kind `package`),
   so `player-launcher release verify` and `scripts/release/verify-release.sh`
   authenticate the tarball.
3. `SHA256SUMS` inside the tarball covers the launcher, installer, template,
   icon, and instructions, and `sha256sum -c SHA256SUMS` detects a corrupted
   extraction.
4. The packaged `player-launcher` is the same file as the signed `launcher`
   artifact; `verify-release` compares them byte for byte.

A `package` artifact is not understood by launchers that predate it, because
manifest validation lists the allowed kinds. No signed release has been
published yet (the trust store is still the test-only placeholder), so no
shipped launcher is affected; a first release should be cut with this change.

## Out of scope

- Windows Authenticode / macOS notarization. The manifest signature is the
  release trust root; OS-level code signing is separate operational work.
- Reproducible compilation. The package step is reproducible from a given
  launcher executable, but the compiled Go/cgo binaries are not promised to be
  bit-identical across toolchains; the signed manifest binds the exact
  published bytes.
- A Windows installer. The Windows launcher stays a portable executable.
