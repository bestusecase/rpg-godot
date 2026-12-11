# Operations runbook: public VPS

This is the operator procedure for a real, public RPG Godot VPS. It covers
provisioning, DNS and TLS, email, secrets, deploy and rollback, backups,
incidents, and crash/reboot recovery. It is intentionally procedural;
[`DEPLOYMENT.md`](DEPLOYMENT.md) is the configuration reference for the units,
Caddyfile, installer, and deploy state machine, and
[`RELEASES.md`](RELEASES.md) is the signed-release reference.

The live acceptance record for issue #120 lives in
[`docs/acceptance/VPS_ACCEPTANCE.md`](acceptance/VPS_ACCEPTANCE.md). That file
contains the human-observed metrics template; the automatable half is collected
by [`scripts/acceptance/vps.sh`](../scripts/acceptance/vps.sh).

Throughout this runbook, angle-bracket values are placeholders:

| Placeholder | Meaning |
| --- | --- |
| `<portal-host>` | public auth/portal hostname, for example `portal.<domain>` |
| `<game-host>` | public game WebSocket hostname, for example `game.<domain>` |
| `<vps-public-ip>` | the VPS IPv4 address |
| `<vps-public-ipv6>` | the VPS IPv6 address, if used |
| `<release-tag>` | a tag such as `v0.2.0` |
| `<operator-email>` | the mailbox that receives alerts and ACME notices |
| `<sender-domain>` | the domain or subdomain used for transactional email |
| `<backup-bucket>` | the private S3-compatible bucket for encrypted backups |

Never commit a filled-in environment file, private key, real hostname policy,
or generated certificate. Use `sudoedit` for files that may contain secrets and
never run the acceptance harness with `bash -x`.

## Topology and trust boundary

Caddy is the only public listener. Every backend is a loopback address.

| Public name | Caddy site | Backend | Protocol |
| --- | --- | --- | --- |
| `<portal-host>` | portal/API | `127.0.0.1:8081` | HTTPS to plaintext loopback HTTP |
| `<game-host>` | game | `127.0.0.1:9100` | WSS to plaintext loopback WebSocket |
| — | ops diagnostics | `127.0.0.1:9101` | loopback admin socket, read-only `status` |
| — | data-deploy | none | pull-only Git worker, no listener |
| — | alerts | — | systemd `OnFailure` → `ops alert` → SMTP |

There is no public deployment webhook, no public game admin socket, and no
public Caddy admin API. Caddy's admin API is pinned to `127.0.0.1:2019` and is
only used by `systemctl reload caddy`.

The only public firewall ports are:

- `22/tcp` for SSH;
- `80/tcp` for ACME HTTP-01 and redirects;
- `443/tcp` (and `443/udp` if you keep Caddy's HTTP/3 listener enabled).

Everything else is denied. The auth service, game server, admin socket, and
Caddy admin API must never be reachable from the internet.

## 1. Provision the VPS

### 1.1 Host baseline

Use a current LTS distribution with systemd, for example Ubuntu 24.04 LTS or
Debian 12. The checked-in units assume systemd. A small public server is enough
for the current town and four players; give it at least 2 vCPU, 4 GiB RAM, and
20 GiB of free disk so snapshots, backup staging, and Godot validation have
room.

Before exposing the host:

```sh
sudo apt update && sudo apt full-upgrade -y
sudo apt install -y ca-certificates curl git jq openssl sqlite3 ufw chrony \
  unattended-upgrades dnsutils iproute2
sudo timedatectl set-timezone UTC
sudo systemctl enable --now chrony
sudo systemctl enable --now unattended-upgrades
```

Enable persistent journald storage if your image does not already do so:

```sh
sudo mkdir -p /var/log/journal
sudo systemd-tmpfiles --create --prefix /var/log/journal
sudo systemctl restart systemd-journald
```

Confirm time is synchronized. ACME, deploy timestamps, backup object names, and
SQLite snapshots all assume a correct clock:

```sh
timedatectl status
```

### 1.2 Administrator and SSH

Create a named administrator. Do not run the game or auth services as this
user, and do not operate routinely as `root`.

```sh
sudo adduser ops
sudo usermod -aG sudo ops
sudo install -d -m 0700 -o ops -g ops /home/ops/.ssh
# Paste the operator's public key into /home/ops/.ssh/authorized_keys.
sudo chown ops:ops /home/ops/.ssh/authorized_keys
sudo chmod 0600 /home/ops/.ssh/authorized_keys
```

Test a second SSH session before changing the SSH daemon. Then disable password
authentication and direct root login in a drop-in:

```sh
sudo sh -c 'cat >/etc/ssh/sshd_config.d/60-rpg-godot.conf <<EOF
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
EOF'
sudo sshd -t
sudo systemctl reload ssh
```

If your provider injects its own SSH key or uses a nonstandard port, keep that
path working. Locking yourself out is an outage, not a hardening success.

### 1.3 Firewall

Allow SSH first, then enable the firewall. Replace `22` if you use a different
SSH port.

```sh
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow 22/tcp
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
# Keep this only if Caddy's HTTP/3 listener is enabled.
sudo ufw allow 443/udp
sudo ufw enable
sudo ufw status verbose
```

The deploy services bind loopback only. Do not add rules for `8081`, `9100`,
`9101`, or `2019`. A non-loopback bind is refused by the auth service and the
game admin socket at startup.

### 1.4 Packages and project checkout

Install the pinned Godot 4.7.2 engine and matching export templates where the
project expects them. The deploy worker and content validator use
`/usr/local/bin/godot`; the server unit uses `/usr/local/bin/rpg-godot-server`.

Check out the project read-only for the service users. The deploy worker keeps
its own Git mirror under `/var/lib/rpg-deploy`; do not point the worker at the
live checkout.

```sh
sudo git clone --depth 1 https://github.com/bestusecase/rpg-godot.git /srv/rpg-godot
sudo chown -R root:rpg-godot /srv/rpg-godot
sudo chmod -R u=rwX,g=rX,o= /srv/rpg-godot
```

Install the users, directories, units, and example configuration. The
installer is idempotent and never writes a real secret:

```sh
cd /srv/rpg-godot
sudo ./deploy/install.sh
```

The installer creates the `rpg-godot` and `rpg-godot-client` users, the data
directories, `/etc/rpg-godot`, and the systemd units. It also installs the
health-check wrapper. Binaries still have to be placed at the documented paths:

```sh
/usr/local/bin/portal
/usr/local/bin/rpg-godot-server
/usr/local/bin/data-deploy
/usr/local/bin/ops
/usr/local/bin/godot
```

The signed release supplies the server artifact. Build `portal`, `ops`, and
`data-deploy` from the same source revision, and install the Godot engine from
the pinned 4.7.2 build. Verify the release manifest before trusting the
server/portal pair. Do not build a release directly in the live checkout as a
shortcut; the signed manifest is the authority.

### 1.5 Configuration files

Edit every installed environment file before starting anything:

```sh
sudoedit /etc/rpg-godot/auth.env
sudoedit /etc/rpg-godot/server.env
sudoedit /etc/rpg-godot/deploy.env
sudoedit /etc/rpg-godot/backup.env
sudoedit /etc/rpg-godot/alert.env
sudoedit /etc/rpg-godot/ops.json
```

The installed files contain placeholders. In particular:

- `AUTH_JOIN_CODE` must be a private value of 8–256 characters.
- `AUTH_PUBLIC_URL` is the public portal base URL used for verification links,
  for example `https://<portal-host>`. Leave it unset to send the code only.
- `AUTH_ADDR` stays `127.0.0.1:8081`; Caddy terminates public TLS.
- `RPG_GODOT_PORT` and `RPG_GODOT_ADMIN_PORT` stay loopback ports `9100` and
  `9101`.
- `RPG_GODOT_AUTH_URL` stays `http://127.0.0.1:8081`.
- `RPG_GODOT_CONTENT_STATE` points at `/var/lib/rpg-deploy/state.json`.
- `DATA_DEPLOY_REPO` is the repository the worker may read. Use a read-only
  deploy key, not a personal SSH key.
- `deployment.backup.destination` is `s3` on a public VPS. `local` is only for
  rehearsal and tests.
- `deployment.backup.s3.bucket` names the private off-site bucket. The
  credentials belong in `backup.env`, never in `ops.json`.

The installed `ops.json` intentionally omits the optional `services` map.
systemd owns these process lifecycles; adding PID-file service entries while
systemd is also running them would produce false degradation reports.

After the files are filled in and DNS is ready, start the stack. Starting auth
and the deploy worker before the game server avoids a game boot without an auth
listener:

```sh
sudo systemctl daemon-reload
sudo systemctl start rpg-godot-auth rpg-godot-deploy
sudo systemctl start rpg-godot-server
sudo systemctl start rpg-godot-healthcheck.timer rpg-godot-backup.timer
sudo systemctl reload caddy
```

The installer's `--start` flag performs the same start after installation, but
only use it when the env files and DNS are already complete. Take the first
backup and prove it restores before inviting public play; see
[Backups and restore](#5-backups-and-restore).

## 2. DNS and TLS

### 2.1 Public DNS records

Create two hostnames that resolve to this VPS:

| Name | Type | Value | Notes |
| --- | --- | --- | --- |
| `<portal-host>` | `A` | `<vps-public-ip>` | HTTPS portal/API |
| `<portal-host>` | `AAAA` | `<vps-public-ipv6>` | only if the VPS has working IPv6 |
| `<game-host>` | `A` | `<vps-public-ip>` | WSS game |
| `<game-host>` | `AAAA` | `<vps-public-ipv6>` | only if the VPS has working IPv6 |

Use a short TTL during bring-up. Verify from outside the VPS as well as on it:

```sh
dig +short A <portal-host>
dig +short AAAA <portal-host>
dig +short A <game-host>
dig +short AAAA <game-host>
```

If you publish `AAAA`, the host must actually accept IPv6 on 80/443. A broken
AAAA record makes ACME and some clients fail while IPv4 looks fine.

Do not add a public wildcard record unless it is needed. Do not point either
name at a CDN or proxy that does not forward WebSocket upgrades; the game
connection is a long-lived WSS tunnel.

### 2.2 Caddy environment and first certificate

Set the Caddy site variables with a systemd drop-in so a package upgrade does
not overwrite them:

```sh
sudo systemctl edit caddy
```

```ini
[Service]
Environment=RPG_PORTAL_DOMAIN=<portal-host>
Environment=RPG_GAME_DOMAIN=<game-host>
Environment=RPG_TLS_EMAIL=<operator-email>
```

Then validate and reload:

```sh
sudo caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
sudo systemctl daemon-reload
sudo systemctl reload caddy
journalctl -u caddy -f
```

Caddy obtains and renews certificates automatically over ACME once both names
resolve and ports 80/443 reach the host. Watch the first issuance in the Caddy
log. Then verify both names from outside:

```sh
curl -I https://<portal-host>/health
curl -I https://<game-host>/
openssl s_client -connect <portal-host>:443 -servername <portal-host> </dev/null \
  | openssl x509 -noout -subject -issuer -dates
```

The game URL is a WebSocket endpoint; a plain GET may return a non-2xx HTTP
response. What matters here is that the TLS handshake completes for the correct
name. The real WSS handshake is exercised by the game client and the netcode
tests.

If you use CAA records, include the CA(s) Caddy actually uses. If you are
unsure during bring-up, omit CAA until issuance succeeds and then pin it
deliberately.

### 2.3 Renewal checks

Caddy renews well before expiry. Do not copy certificates into the repository
or a manual renewal cron; Caddy owns `/var/lib/caddy`.

Check renewal health:

```sh
sudo journalctl -u caddy --since "30 days ago" | grep -Ei 'certificate|acme|renew|error'
openssl s_client -connect <portal-host>:443 -servername <portal-host> </dev/null \
  | openssl x509 -noout -dates
curl -I https://<portal-host>/health
```

The portal should return HTTP 200 from `/health`. If renewal fails, see
[Certificate failure](#75-certificate-failure).

### 2.4 Email sender and DNS

Transactional auth email and operational alerts share the SMTP relay in
`/etc/rpg-godot/alert.env`. Use a dedicated sender domain or subdomain, for
example `mail.<domain>` or `notify.<domain>`, so a reputation problem does not
touch the main domain. The envelope sender, `RPG_SMTP_FROM`, and the SPF/DKIM
records must agree.

Publish at the sender domain:

| Record | Example value | Purpose |
| --- | --- | --- |
| SPF `TXT` at `<sender-domain>` | `v=spf1 include:<provider-spf-host> -all` | authorize the relay |
| DKIM `TXT` at `<selector>._domainkey.<sender-domain>` | provider-supplied public key | message signing |
| DMARC `TXT` at `_dmarc.<sender-domain>` | `v=DMARC1; p=none; rua=mailto:<dmarc-reports>; adkim=r; aspf=r; pct=100` | policy and reporting |

Start DMARC at `p=none` while you confirm alignment, then move to
`p=quarantine` and eventually `p=reject`. If you send directly from the VPS
instead of a relay, also set a matching PTR/rDNS record and be prepared to
manage reputation and bounces; a relay is strongly preferred.

Verify the records:

```sh
dig +short TXT <sender-domain>
dig +short TXT <selector>._domainkey.<sender-domain>
dig +short TXT _dmarc.<sender-domain>
```

Send a test registration and alert email to a mailbox you control, then inspect
the provider's `Authentication-Results` header for `spf=pass`, `dkim=pass`, and
`dmarc=pass`. Set `RPG_SMTP_FROM` to an address at the aligned sender domain and
`RPG_ALERT_EMAIL` to the operator mailbox.

## 3. Secrets: where they live and how to rotate them

No secret belongs in Git, `ops.json`, a shell history, or an alert message.
The services redact secrets before logging, but redaction is not a reason to
put them on a command line.

| Secret | Where it lives | Owner:group / mode | Used by | Rotation |
| --- | --- | --- | --- | --- |
| Release signing private key | GitHub protected environment `release` secret `RELEASE_SIGNING_KEY`; optional protected local file outside the repo | GitHub environment; local file `0600` | release workflow only | See below |
| Release public trust store | `player-launcher/internal/release/trusted_keys.go` | repository, public only | launcher verification | add new key before signing with it |
| Backup encryption key | `/etc/rpg-godot/backup.key` plus a copy outside the VPS | `root:rpg-godot 0640` | backup, restore drill, deploy preflight | new key file; keep old key until old backups age out |
| S3-compatible credentials | `/etc/rpg-godot/backup.env` | `root:rpg-godot 0640` | backup, restore drill, deploy preflight | rotate access key, update env, test backup + drill |
| SMTP credentials | `/etc/rpg-godot/alert.env` | `root:rpg-godot 0640` | auth email, alerts, health timer | rotate at provider, update env, test alert |
| Join code | `/etc/rpg-godot/auth.env` | `root:rpg-godot 0640` | auth registration/entry | replace, restart auth, distribute out of band |
| Git deploy key | read-only key in `/var/lib/rpg-deploy/.ssh` (the worker's `HOME`), readable by `rpg-godot-client` through that user's SSH config | `rpg-godot-client`, `0600` | data-deploy worker | add new deploy key, switch SSH config, restart worker, remove old |
| Caddy TLS private keys | `/var/lib/caddy` | managed by Caddy | Caddy only | never copy; let Caddy renew |

`ops.json` is paths and policy only. It must never contain a key, password,
token, or S3 secret.

### 3.1 Release signing key

The private key is created and stored only in protected storage. The
repository never creates or prints it.

```sh
umask 077
openssl genpkey -algorithm ED25519 -out /secure/rpg-godot-release-signing-key.pem
RELEASE_SIGNING_KEY_FILE=/secure/rpg-godot-release-signing-key.pem \
  ./scripts/release/operator-setup.sh --key-id release-2026 --write
```

`operator-setup.sh` uploads the private key to the `release` environment secret
with `gh secret set` and rewrites `trusted_keys.go` with public material only.
Review and merge that change before tagging. The GitHub environment must require
reviewers so a tag alone cannot use the key.

To rotate:

1. Generate the new key in protected storage.
2. Add the new public key beside the old one in `trusted_keys.go`; never remove
   a key that a supported minimum launcher still trusts.
3. Sign the next release with the new key.
4. Keep both public keys trusted until the minimum supported launcher can verify
   the new key.
5. Remove the old public key and retire the old private key.

### 3.2 Backup encryption key

Generate 32 random bytes once and keep a second copy outside the VPS
(password manager, hardware token, or sealed envelope). A key that exists only
on the lost VPS cannot decrypt its own backups.

```sh
sudo sh -c 'umask 0077; openssl rand 32 > /etc/rpg-godot/backup.key'
sudo chown root:rpg-godot /etc/rpg-godot/backup.key
sudo chmod 0640 /etc/rpg-godot/backup.key
```

The report exposes only a non-secret `key_id` fingerprint. To rotate, create a
new key file and keep the old file available until every backup encrypted under
it has aged out of retention. Drill old objects with
`--backup-key-file <old-key>`. Never overwrite the only copy of a key that still
protects a retained backup.

### 3.3 S3 credentials and bucket

Use a bucket-scoped key limited to `PutObject`, `GetObject`, `ListBucket`, and
`DeleteObject` in the configured prefix. Do not reuse a personal cloud key.
Set the endpoint, region, bucket, prefix, and path style in `ops.json`, and the
credentials in `backup.env`:

```sh
AWS_ACCESS_KEY_ID=...
AWS_SECRET_ACCESS_KEY=...
# AWS_SESSION_TOKEN=...
```

After rotation, run a backup and a restore drill before considering the
rotation complete.

### 3.4 SMTP credentials and join code

Update `/etc/rpg-godot/alert.env` or `/etc/rpg-godot/auth.env` with
`sudoedit`. Auth reads its environment at process start, so restart it after a
credential change:

```sh
sudo systemctl restart rpg-godot-auth
```

Send a test alert and a test registration. Rotating `AUTH_JOIN_CODE` does not
delete accounts or sessions; it changes what a new client must supply when
entering the town. Distribute it only through the intended private channel.

### 3.5 Git deploy key

The worker runs as `rpg-godot-client` with `HOME=/var/lib/rpg-deploy`. A
read-only deploy key is normally configured in that user's SSH config:

```
Host github.com
  IdentityFile /var/lib/rpg-deploy/.ssh/id_ed25519
  IdentitiesOnly yes
  StrictHostKeyChecking yes
```

Make the key and config unreadable to other users, and install the host key in
`known_hosts`. To rotate, add a new deploy key to the repository, update the
file, restart `rpg-godot-deploy.service`, confirm a poll succeeds, then remove
the old key.

## 4. Deploy and rollback

There are two independent deploy planes:

| Plane | What moves | Player impact | Authority |
| --- | --- | --- | --- |
| Content | `content/` pack from Git `main` | no disconnect; the server hot-reloads at a safe boundary | data-deploy worker |
| Code | Godot server and auth binaries | empty server only; clients must be compatible | `ops deploy code` |

### 4.1 Content deploy while players are connected

The worker polls `main`, validates a candidate with the same Godot content
validator CI uses, and atomically swaps `state.json` under a file lock. Feature
branches are staged but never activated. The running server follows
`--content-state` and applies the new pack at its normal safe boundary; clients
negotiate the pack through the content sync surface.

Procedure:

1. Merge the content change to `main` after the content tests pass.
2. Watch the worker and the active version:

   ```sh
   journalctl -u rpg-godot-deploy -f
   sudo /usr/local/bin/ops status --config /etc/rpg-godot/ops.json --json
   ```

3. Confirm all of the following in the JSON report:

   - `content.status` is `ok`;
   - `content.active_version` is the new version;
   - `content.game_server_version` and `content.deploy_version` agree;
   - `connected_players` remains known and non-zero if players were connected;
   - `deploy.main_outcome` is `activated`.

4. Ask the connected players to confirm the new content is visible. A
   compatible content deploy must not disconnect them.

If the new pack is wrong, roll it back without stopping the server:

```sh
sudo /usr/local/bin/ops rollback content --config /etc/rpg-godot/ops.json --json
```

Content rollback swaps `active` and `previous` and increments the sequence.
Running it again rolls forward. Do not edit `/var/lib/rpg-deploy/state.json` by
hand.

### 4.2 Code deploy is refused while players are connected

`ops deploy code` probes the loopback admin socket once. Any positive player
count refuses. An unreachable socket or a missing count is treated as occupied,
never as zero.

```sh
sudo systemd-run --wait --pipe --unit=rpg-godot-code-deploy \
  --property=EnvironmentFile=/etc/rpg-godot/ops.env \
  --property=EnvironmentFile=/etc/rpg-godot/backup.env \
  --property=EnvironmentFile=/etc/rpg-godot/alert.env \
  /usr/local/bin/ops deploy code \
    --config /etc/rpg-godot/ops.json \
    --release-dir /srv/rpg-releases/<release-tag> \
    --yes
```

The env files are part of the command: the `offsite_backup` stage reads the S3
credentials from `/etc/rpg-godot/backup.env`, and a bare `sudo` shell does not
load them.

While anyone is connected, expect exit code `2` and a report with
`status: refused` and `stage: guard`. No service is stopped and no binary is
installed. Do not override the refusal, do not stop the service manually to
make the count zero, and do not treat an unknown count as zero.

Wait until the report shows a known zero:

```sh
sudo /usr/local/bin/ops status --config /etc/rpg-godot/ops.json --json
# require connected_players_known=true and connected_players=0
```

The acceptance harness can exercise this refusal without performing a deploy:

```sh
sudo systemd-run --wait --pipe --unit=rpg-godot-acceptance \
  --property=EnvironmentFile=/etc/rpg-godot/ops.env \
  --property=EnvironmentFile=/etc/rpg-godot/backup.env \
  --property=EnvironmentFile=/etc/rpg-godot/alert.env \
  /bin/bash "$PWD/scripts/acceptance/vps.sh" \
  --config /etc/rpg-godot/ops.json \
  --release-dir /srv/rpg-releases/<release-tag> \
  --check-occupied-guard
```

That opt-in check appends a refusal to the journal but never stops a service.
It is skipped when the server is empty because an empty server would allow the
real deploy path.

### 4.3 Empty-server code deploy

1. Publish and verify the signed release (see [`RELEASES.md`](RELEASES.md)).
2. Copy the verified release directory to the VPS, for example
   `/srv/rpg-releases/<release-tag>`. It must contain
   `release-manifest.json`, `release-manifest.json.sig`, the Linux server
   artifact named by the manifest, and the `portal` auth binary. Keep it
   `root`-owned and not writable by `rpg-godot`.

   ```sh
   scripts/release/verify-release.sh /srv/rpg-releases/<release-tag>
   ```

3. Confirm the report is healthy and the player count is a known zero.
4. Start the deploy in a quiet window:

   ```sh
   sudo systemd-run --wait --pipe --unit=rpg-godot-code-deploy \
     --property=EnvironmentFile=/etc/rpg-godot/ops.env \
     --property=EnvironmentFile=/etc/rpg-godot/backup.env \
     --property=EnvironmentFile=/etc/rpg-godot/alert.env \
     /usr/local/bin/ops deploy code \
       --config /etc/rpg-godot/ops.json \
       --release-dir /srv/rpg-releases/<release-tag> \
       --yes
   ```

   The env files carry the S3 credentials the mandatory off-site backup stage
   needs; a plain `sudo` command stops at that stage.

The orchestrator performs guard → autosave barrier → `VACUUM INTO` snapshot →
mandatory encrypted off-site backup → stop services → back up installed
binaries → install → migrate → start → health. It asserts the expected build,
protocol, and content version. A migration or health failure restores the
previous binaries and database snapshot and verifies the previous identity.

The orchestrator installs the server and auth binaries; it does not update the
`/srv/rpg-godot` checkout. Keep that read-only project directory at the same
release revision as the binaries (the units pass `--path`), and do not rely on
the deploy to run `git pull`. The installer gives the checkout group-readable
ownership; do not make it writable by the service users.

Exit codes:

| Code | Meaning | Action |
| --- | --- | --- |
| `0` | new build healthy | verify players can enter |
| `1` | deploy or rollback failed | inspect `deploy status`, journal, then recover |
| `2` | refused before any destructive step | wait for an empty server or fix the player count |
| `3` | usage or configuration error | fix the release/config and retry |

If the process is interrupted, a second deploy refuses and points at recovery:

```sh
sudo /usr/local/bin/ops deploy status --config /etc/rpg-godot/ops.json
sudo /usr/local/bin/ops deploy recover --config /etc/rpg-godot/ops.json --yes
```

### 4.4 Launcher and client update

The launcher verifies the signed manifest with the embedded public key and
requires the launcher version, minimum launcher, protocol, and content schema
to be compatible. A client that is too old receives the update-required path
instead of entering the town.

On a workstation or release host:

```sh
player-launcher update --check
player-launcher update
player-launcher update --with-client
player-launcher rollback        # only if the new launcher fails
```

After a server code deploy, verify that a newly updated client reports the same
build/protocol/content identity as the server. Keep the previous release
artifacts until the minimum supported launcher has moved on.

## 5. Backups and restore

### 5.1 Daily encrypted off-site backup

`rpg-godot-backup.timer` runs daily with `Persistent=true` and a randomised
delay. It invokes `ops backup`, which takes a WAL-consistent `VACUUM INTO`
snapshot, runs `PRAGMA integrity_check`, encrypts the snapshot before it leaves
the host, uploads the authenticated `.rpgbak` object, and applies retention
(30 days by default). The plaintext staging file is removed immediately.

Check the timer and the last run:

```sh
systemctl list-timers rpg-godot-backup.timer
systemctl status rpg-godot-backup.service
journalctl -u rpg-godot-backup.service --since "7 days ago"
```

The `local` destination is only for tests and rehearsal; it is not off-site. A
public VPS must use `s3` or another genuine off-site store.

### 5.2 Restore drill (scratch environment)

Run a drill after the first backup, after changing the key, before public play,
and on a regular operator cadence. The drill downloads the newest object (or
`--backup-from <name>`), authenticates before writing plaintext, restores into a
scratch directory, opens it read-only, verifies integrity, accounts, living
characters, the dead archive, town state, content versions, schema version,
hash, and size, then removes the scratch database.

The systemd-run form supplies the root-owned environment files without putting
secrets in your shell:

```sh
sudo systemd-run --wait --pipe --unit=rpg-godot-restore-drill \
  --property=User=rpg-godot \
  --property=EnvironmentFile=/etc/rpg-godot/ops.env \
  --property=EnvironmentFile=/etc/rpg-godot/backup.env \
  /usr/local/bin/ops backup restore-drill --config /etc/rpg-godot/ops.json --json
```

Success prints `scratch_restore: true` and the observed counts. Any mismatch
prints both values and exits nonzero. The acceptance harness runs this drill as
one of its named checks.

### 5.3 Live restore (disaster only)

A live restore replaces the auth database. Stop both writers first:

```sh
sudo systemctl stop rpg-godot-server rpg-godot-auth
sudo -u rpg-godot /usr/local/bin/ops admin restore \
  --actor <operator-email> --yes --config /etc/rpg-godot/ops.json
sudo systemctl start rpg-godot-auth rpg-godot-server
```

The command verifies the decrypted database against its encrypted manifest,
keeps a timestamped pre-restore copy, removes stale `-wal`/`-shm` sidecars, and
installs the restored file atomically. The actor must be an allowlisted owner;
bootstrap the first owner with `ops admin grant` as described in
[`DEPLOYMENT.md`](DEPLOYMENT.md#admin-operations). A backup taken before the
admin migration does not contain the admin allowlist; re-bootstrap an owner
after restoring it.

### 5.4 If the key or destination is lost

If the backup key is lost, retained backups are unrecoverable. If the bucket or
credentials are lost, the backups may still exist but cannot be listed or
downloaded. Keep the key and bucket recovery material outside the VPS, and
record the non-secret `key_id` and destination in the acceptance record so a
future operator can identify which key protects which object.

## 6. Monitoring, logs, and routine checks

Daily:

```sh
systemctl is-active rpg-godot-auth rpg-godot-server rpg-godot-deploy
systemctl list-timers rpg-godot-healthcheck.timer rpg-godot-backup.timer
sudo /usr/local/bin/ops status --config /etc/rpg-godot/ops.json
sudo /usr/local/bin/ops status --config /etc/rpg-godot/ops.json --json
```

`ops status` is the single health authority. Exit codes:

| Code | Meaning |
| --- | --- |
| `0` | all probed surfaces healthy and the player count is known |
| `1` | a surface is degraded, but the count is known |
| `2` | the player count is unknown or unavailable; fail closed |
| `3` | usage or configuration error |
| `4` | local service control failed |

Never treat `connected_players: null` as zero. Fix the admin socket or the game
server first.

Logs are JSON Lines in journald:

```sh
journalctl -u rpg-godot-auth -u rpg-godot-server -u rpg-godot-deploy -f
journalctl -u rpg-godot-auth -o cat | jq 'select(.event == "auth_panic")'
journalctl -u rpg-godot-server -o cat | jq 'select(.level == "error")'
```

The `rpg-godot-healthcheck.timer` runs once a minute and exits nonzero when a
surface is degraded or the player count is unknown. A failed unit is visible in
`systemctl` and journald. The health timer also sends one recovery email when
the stack is healthy again.

Test alert delivery without waiting for a failure:

```sh
sudo systemd-run --wait --pipe --unit=rpg-godot-alert-test \
  --property=User=rpg-godot \
  --property=EnvironmentFile=/etc/rpg-godot/ops.env \
  --property=EnvironmentFile=/etc/rpg-godot/alert.env \
  /usr/local/bin/ops alert crash rpg-godot-auth --json
```

## 7. Incident procedures

### 7.1 Crash loop or repeated restart

```sh
systemctl status rpg-godot-auth rpg-godot-server rpg-godot-deploy
journalctl -u rpg-godot-server -n 200 --no-pager
systemctl show rpg-godot-server -p NRestarts -p ActiveState -p SubState
systemctl show rpg-godot-auth -p NRestarts -p ActiveState -p SubState
```

The units use `Restart=on-failure` with a bounded start-limit window. If
`systemctl status` reports `start-limit-hit`, fix the cause before resetting the
counter:

```sh
sudo systemctl reset-failed rpg-godot-server
sudo systemctl start rpg-godot-server
```

Common causes:

- **Auth:** unreadable `/etc/rpg-godot/auth.env`, invalid join code, database
  permission or migration failure, or a loopback bind conflict. Check
  `journalctl -u rpg-godot-auth` and `ops status --json` for the schema version.
- **Game server:** missing `/srv/rpg-godot` checkout, unreadable `server.env`, a
  non-loopback bind, an unreachable auth URL, or an unreadable content-state
  file. The server waits for auth at boot but does not silently fall back to a
  development configuration.
- **Deploy worker:** unreadable deploy key, unreachable Git remote, missing
  `/usr/local/bin/godot`, validation timeout, or a full disk. Content stops
  updating but the running game keeps serving the last active pack.

A game-server crash restarts cleanly against auth and data-deploy; the game
process owns no durable state. Connected clients use reconnect grace, but a
crash loop still requires fixing the underlying cause.

### 7.2 Failed or interrupted code deploy

```sh
sudo /usr/local/bin/ops deploy status --config /etc/rpg-godot/ops.json --json
sudo journalctl -u rpg-godot-auth -u rpg-godot-server --since "30 min ago"
sudo /usr/local/bin/ops deploy recover --config /etc/rpg-godot/ops.json --yes
```

Do not start a second deploy while the journal reports an incomplete operation.
`deploy recover` uses the snapshot and binary backups recorded in the journal.
If recovery itself fails, stop, preserve the journal and logs, and restore the
last known-good encrypted backup into a scratch environment first. Never
hand-edit the journal or `state.json` to make a failure disappear.

### 7.3 Failed backup or restore drill

```sh
systemctl status rpg-godot-backup.service
journalctl -u rpg-godot-backup.service --since "2 days ago"
sudo systemd-run --wait --pipe --unit=rpg-godot-backup-manual \
  --property=User=rpg-godot \
  --property=EnvironmentFile=/etc/rpg-godot/ops.env \
  --property=EnvironmentFile=/etc/rpg-godot/backup.env \
  /usr/local/bin/ops backup --config /etc/rpg-godot/ops.json --json
```

Check, in order: the key file is readable by `rpg-godot`, the S3 credentials
are present and scoped correctly, the endpoint/bucket/prefix resolve, the disk
has room for staging, and the database is readable. A failed run marks the unit
failed and invokes the alert hook; the timer retries on its next schedule. After
fixing the cause, run a fresh backup and a restore drill.

### 7.4 Auth outage

```sh
curl -fsS http://127.0.0.1:8081/health
curl -fsS http://127.0.0.1:8081/health/live
sudo /usr/local/bin/ops status --config /etc/rpg-godot/ops.json --json
journalctl -u rpg-godot-auth --since "15 min ago"
```

`/health` and `/health/ready` are readiness; `/health/live` is process
liveness without touching SQLite. If readiness returns 503, check the database
path, schema version, disk, and migration state. Restart auth after fixing the
cause:

```sh
sudo systemctl restart rpg-godot-auth
```

A game session may lose a run-token request during the gap, but durable
character state is in auth. If the database is corrupt or a migration is
inconsistent, use the restore procedure rather than deleting the database.

### 7.5 Certificate failure

```sh
journalctl -u caddy --since "30 min ago"
curl -I https://<portal-host>/health
openssl s_client -connect <portal-host>:443 -servername <portal-host> </dev/null \
  | openssl x509 -noout -subject -issuer -dates
dig +short A <portal-host>
dig +short AAAA <portal-host>
```

Check DNS (including a bad AAAA), ports 80/443, CAA policy, ACME rate limits,
and the host clock. Caddy renews automatically; never copy a certificate into
the repository or a manual path. If validation fails, the running config is
unchanged, so fix the Caddyfile or DNS and reload:

```sh
sudo caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
sudo systemctl reload caddy
```

### 7.6 Disk full

```sh
df -h
df -i
sudo du -x -h -d 2 /var/lib/rpg-godot /var/lib/rpg-deploy /srv/rpg-godot /var/log | sort -h | tail -40
```

Safe space to reclaim, newest first:

- journald: `sudo journalctl --vacuum-size=500M`;
- old encrypted backup staging under `/var/lib/rpg-godot/backups` (never delete
  the newest backup or the off-site objects);
- old code-deploy snapshots and previous-build backups under
  `/var/lib/rpg-godot/snapshots` and `/var/lib/rpg-godot/builds`, keeping the
  current and one rollback generation;
- unreferenced pack directories under `/var/lib/rpg-deploy/packs` (the worker
  prunes unreferenced packs after 24 hours; never remove the active or previous
  pack);
- old Caddy logs and package caches (`apt clean`).

Never delete `/var/lib/rpg-godot/online/auth.db`, its active `-wal`/`-shm`
sidecars, the current release directory, or the only copy of a backup key.
After freeing space, restart the failed unit and run `ops status`.

### 7.7 Backend exposed or firewall drift

```sh
sudo ss -lntup
sudo ufw status verbose
```

Only Caddy may listen on a public address. `8081`, `9100`, `9101`, and `2019`
must appear on `127.0.0.1`/`::1` or not at all. If a backend is public, stop the
offending unit, fix its bind or the firewall, and investigate how the
configuration changed. The auth service and admin socket fail closed on a
non-loopback bind, but a firewall mistake can still expose Caddy's admin API if
the config is edited.

## 8. Crash and reboot recovery

### 8.1 What systemd does

All long-running units declare `Wants=`/`After=network-online.target`. The game
server also waits for `rpg-godot-auth.service`. Restart policy:

| Unit | Policy |
| --- | --- |
| `rpg-godot-auth.service` | `on-failure`, `RestartSec=2s`, 5 starts / 60s |
| `rpg-godot-server.service` | `on-failure`, `RestartSec=3s`, 10 starts / 60s |
| `rpg-godot-deploy.service` | `on-failure`, `RestartSec=10s`, 5 starts / 120s |
| health and backup | oneshot units driven by timers |
| `rpg-godot-alert@.service` | oneshot `OnFailure` alert |

Auth is the only service writer and migration authority. The game server owns
no durable state; a crash restarts it against the same auth database and
content pointer. The worker owns only its mirror, packs, and `state.json`, all
written atomically under a lock.

### 8.2 Planned reboot

A reboot does not require an empty server, but warn players first. Prefer a
quiet window so no one is mid-death or mid-reconnect.

```sh
sudo systemctl reboot
```

After the host is back:

```sh
systemctl is-system-running
systemctl --failed
systemctl is-active rpg-godot-auth rpg-godot-server rpg-godot-deploy
systemctl list-timers rpg-godot-healthcheck.timer rpg-godot-backup.timer
sudo /usr/local/bin/ops status --config /etc/rpg-godot/ops.json --json
```

Then verify:

- the player count is known (even if zero);
- content active version matches the worker;
- the worker has polled since boot;
- the health and backup timers are scheduled;
- players can reconnect and see their durable state.

The backup timer uses `Persistent=true`, so a missed daily run is caught up
after boot. The health timer starts two minutes after boot and then runs every
minute.

### 8.3 Crash recovery test (acceptance)

This is destructive to the running process but not to durable state. Record the
results in the acceptance template.

```sh
sudo systemctl kill --signal=SIGKILL rpg-godot-server.service
sleep 5
systemctl status rpg-godot-server.service
journalctl -u rpg-godot-server --since "2 min ago"
sudo /usr/local/bin/ops status --config /etc/rpg-godot/ops.json --json
```

The unit should restart, the admin socket should return, and the player count
should become known again. Then repeat for auth (expect a brief handoff gap) and
the deploy worker (expect a new poll). A crash loop should stop at the start
limit instead of spinning forever; investigate before resetting.

### 8.4 Reboot recovery test (acceptance)

Record the pre-reboot build, protocol, content version, and player count; then
reboot and repeat the checks in [Planned reboot](#82-planned-reboot). Confirm
that the services come back without manual `systemctl start`, that timers are
scheduled, that content catches up, and that a reconnecting player keeps durable
state. Do not mark the acceptance checkbox from a local or faked run.

## 9. Acceptance harness and evidence

Run the automatable checks on the VPS:

```sh
sudo /srv/rpg-godot/scripts/acceptance/vps.sh \
  --config /etc/rpg-godot/ops.json \
  --release-dir /srv/rpg-releases/<release-tag> \
  --portal-url https://<portal-host>/health \
  --game-url https://<game-host>/ \
  --env-file /etc/rpg-godot/ops.env \
  --env-file /etc/rpg-godot/backup.env \
  --check-occupied-guard \
  --json-out /var/lib/rpg-godot/acceptance/vps-<release-tag>.json
```

`--check-occupied-guard` only does anything while a known positive player count
is reported; on an empty server it skips rather than running a real deploy.

The harness emits named PASS/FAIL/SKIP checks for units, ops health, the
authoritative player count, content version agreement, deploy-journal state,
the release directory, the code-deploy confirmation gate, the opt-in occupied
guard, the encrypted backup restore drill, TLS, loopback listeners, and disk
headroom. It does not run a content activation, a code deploy, a live restore,
or a backup create by default. `--help` documents every switch, and
`--self-test` requires no VPS.

After the harness, complete the human-observed sections in
[`docs/acceptance/VPS_ACCEPTANCE.md`](acceptance/VPS_ACCEPTANCE.md): two friends
on different networks, latency, packet loss, input responsiveness,
interpolation quality, combat reconciliation, death/reconnect, the dead-archive
cap, the live content deploy while connected, the code-deploy refusal, the
empty-server deploy, the launcher update, the backup restore drill, and the
crash/reboot runs. Attach the JSON report and logs to issue #120. The live
acceptance is not satisfied by this runbook or by a local test.

## 10. Reference

- [`DEPLOYMENT.md`](DEPLOYMENT.md) — units, installer, Caddyfile, deploy state
  machine, backup configuration, and local deployment tests.
- [`RELEASES.md`](RELEASES.md) — signed manifests, trust store, release
  verification, and launcher self-update.
- [`INTEGRATION.md`](INTEGRATION.md) — the full-stack CI gate and what is real
  versus faked.
- [`services/ops/README.md`](../services/ops/README.md) — status JSON contract,
  exit codes, admin CLI, backups, and deploy.
- [`services/data-deploy/README.md`](../services/data-deploy/README.md) — content
  worker state, locking, staging, and rollback.
- [`docs/acceptance/VPS_ACCEPTANCE.md`](acceptance/VPS_ACCEPTANCE.md) — the
  human acceptance record template for issue #120.
