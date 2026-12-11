# VPS acceptance record (issue #120)

This is the human acceptance record for the public VPS. It is a template:
copy it, fill in the observed values, and attach it to issue #120. Do not mark
a checkbox from a local test, a dry run, or a faked service. The live run needs
a real VPS and two friends on different networks.

The automatable half is collected by
[`scripts/acceptance/vps.sh`](../../scripts/acceptance/vps.sh); the operator
procedure is in [`docs/RUNBOOK.md`](../RUNBOOK.md).

## How to use this record

1. Deploy the release to be accepted and run the harness on the VPS:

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

   `--check-occupied-guard` is safe only while a known positive player count is
   reported; it appends a refusal to the deploy journal but never stops a
   service. Run it again without that flag when the server is empty.

2. Complete the environment, participant, and scenario tables below.
3. Attach the harness JSON, `ops status --json`, relevant journal excerpts, and
   client screenshots or recordings. Redact secrets, but keep enough identity
   to make the result reproducible.
4. Report the result in issue #120. Leave the issue open until every live
   checkbox is genuinely satisfied.

## A. Harness summary

| Field | Value |
| --- | --- |
| Date/time (UTC) | `<YYYY-MM-DDThh:mm:ssZ>` |
| Operator | `<name>` |
| Release tag | `<release-tag>` |
| Git commit | `<full-sha>` |
| Harness command | `<exact command>` |
| Harness JSON attachment | `<file name or URL>` |
| Harness result | `<PASS / FAIL / skipped checks and why>` |

| Check | Result | Observed value or note |
| --- | --- | --- |
| `unit.auth` | `<PASS/FAIL/SKIP>` | `<systemctl is-active output>` |
| `unit.server` | `<PASS/FAIL/SKIP>` | |
| `unit.deploy` | `<PASS/FAIL/SKIP>` | |
| `unit.healthcheck_timer` | `<PASS/FAIL/SKIP>` | |
| `unit.backup_timer` | `<PASS/FAIL/SKIP>` | |
| `health.ops_status` | `<PASS/FAIL/SKIP>` | `overall`, `readiness` |
| `players.known_count` | `<PASS/FAIL/SKIP>` | `<count>` connected, max `<n>` |
| `content.version` | `<PASS/FAIL/SKIP>` | game `<v>`, worker `<v>` |
| `deploy.journal` | `<PASS/FAIL/SKIP>` | latest operation/stage |
| `release.dir` | `<PASS/FAIL/SKIP>` | manifest/signature present |
| `deploy.confirmation_gate` | `<PASS/FAIL/SKIP>` | exit 3 without `--yes` |
| `deploy.occupied_guard` | `<PASS/FAIL/SKIP>` | exit 2, stage `guard` |
| `backup.restore_drill` | `<PASS/FAIL/SKIP>` | object, counts, `scratch_restore` |
| `tls.portal` | `<PASS/FAIL/SKIP>` | HTTP status |
| `tls.game` | `<PASS/FAIL/SKIP>` | TLS exchange |
| `listener.backends` | `<PASS/FAIL/SKIP>` | loopback-only |
| `disk.headroom` | `<PASS/FAIL/SKIP>` | free GiB per directory |

## B. Environment

| Field | Value |
| --- | --- |
| VPS provider and region | `<provider / region>` |
| Public IPv4 / IPv6 used | `<redacted or private reference>` |
| OS and kernel | `<lsb_release -ds; uname -r>` |
| CPU / RAM / disk | `<vCPU / GiB / GiB free>` |
| Systemd version | `<systemctl --version>` |
| Caddy version | `<caddy version>` |
| Godot version | `<godot --version>` |
| Release launcher version | `<version>` |
| Server build / protocol | `<build / protocol>` |
| Content version / schema | `<version / schema>` |
| Portal hostname | `<portal-host>` |
| Game hostname | `<game-host>` |
| TLS issuer and earliest expiry | `<issuer; not-after>` |
| Email sender domain | `<sender-domain>` |
| SPF / DKIM / DMARC checked | `<PASS/FAIL + date>` |
| Backup destination | `<s3 provider/region/bucket alias>` |
| Backup key id (`key_id`) | `<non-secret fingerprint>` |
| Firewall policy | `22/tcp, 80/tcp, 443/tcp[, 443/udp]` only |
| Public listeners observed | `<ss -lntup summary>` |

## C. Participants and networks

Use two friends on genuinely different networks. A second client on the same
LAN or the same ISP is not sufficient evidence for the network criterion.

| Participant | Network / ISP | Region / country | Connection type | Approx. RTT to VPS | Client OS | Launcher version | Protocol | Content version | Joined at (UTC) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Friend A | `<ISP / ASN>` | `<region>` | `<fibre/cable/5G/...>` | `<ms>` | `<OS>` | `<version>` | `<n>` | `<version>` | `<time>` |
| Friend B | `<ISP / ASN>` | `<region>` | `<...>` | `<ms>` | `<OS>` | `<version>` | `<n>` | `<version>` | `<time>` |
| Operator | `<network>` | `<region>` | `<...>` | `<ms>` | `<OS>` | `<version>` | `<n>` | `<version>` | `<time>` |

## D. Live metrics

Record the measurement method next to the values. For example, use a
client-side network overlay or the game's own counters if available; state
which one you used.

### D.1 Latency and packet loss

| Participant | Min RTT (ms) | Avg RTT (ms) | p95 RTT (ms) | Max RTT (ms) | Packet loss (%) | Measurement window | Method |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Friend A | `<ms>` | `<ms>` | `<ms>` | `<ms>` | `<%>` | `<duration>` | `<tool/method>` |
| Friend B | `<ms>` | `<ms>` | `<ms>` | `<ms>` | `<%>` | `<duration>` | `<tool/method>` |
| Operator | `<ms>` | `<ms>` | `<ms>` | `<ms>` | `<%>` | `<duration>` | `<tool/method>` |

### D.2 Input responsiveness and interpolation

| Participant | Input responsiveness (1–5) | Observed input-to-action delay (ms) | Interpolation quality (1–5) | Artifacts observed | Notes |
| --- | --- | --- | --- | --- | --- |
| Friend A | `<1–5>` | `<ms>` | `<1–5>` | `<rubber-banding / snapping / smooth>` | `<jump, dodge, attack, turn>` |
| Friend B | `<1–5>` | `<ms>` | `<1–5>` | `<...>` | `<...>` |
| Operator | `<1–5>` | `<ms>` | `<1–5>` | `<...>` | `<...>` |

Rating guide: 1 = unusable, 2 = frequent visible problems, 3 = playable with
noticeable artifacts, 4 = good with minor artifacts, 5 = indistinguishable from
local play for the test conditions.

### D.3 Combat reconciliation

| Scenario | Expected | Observed | Result | Evidence |
| --- | --- | --- | --- | --- |
| Shared melee hit on one enemy | both clients see the same damage and death | `<damage, death timing>` | `<PASS/FAIL>` | `<log/screenshot>` |
| First-attacker claim | one attacker is credited consistently | `<attacker, credit>` | `<PASS/FAIL>` | |
| Projectile/arrow hit | server-owned hit matches client presentation | `<hit/miss>` | `<PASS/FAIL>` | |
| Enemy targeting and leash | no friendly fire; deterministic target | `<target, retarget>` | `<PASS/FAIL>` | |
| Player death | one player dies; the town continues for others | `<death time, others still active>` | `<PASS/FAIL>` | |
| Reconnect after death | rejoin succeeds; durable state is correct | `<rejoin time, state>` | `<PASS/FAIL>` | |

### D.4 Temporary death and waypoint respawn

| Item | Expected | Observed | Result | Evidence |
| --- | --- | --- | --- | --- |
| Character death is temporary | character, lease, and roster slot survive | roster unchanged | `<PASS/FAIL>` | death screen |
| Death screen and map | red tint, Respawn action, live town map, waypoint pin | one `town_spawn` pin | `<PASS/FAIL>` | screenshot |
| Waypoint respawn | full health at the town waypoint, brief protection | health/position | `<PASS/FAIL>` | client HUD |
| Dormant archive | no new public archive rows are written | count unchanged | `<PASS/FAIL>` | `ops admin archive list` |
| Reconnect grace | reserved slot or ephemeral reconnect works | `<time to rejoin>` | `<PASS/FAIL>` | |
| Durable state after reconnect | health, cooldowns, inventory, town state | `<values>` | `<PASS/FAIL>` | |

## E. Acceptance scenarios

Check a box only after the live run. Attach the named evidence for each.

### E.1 Runbook coverage (documentation)

- [x] The runbook covers VPS provisioning, DNS/TLS, email sender and domain
      choices, signing and off-site secrets, deploy/rollback, backup restore,
      and incident procedures. See [`docs/RUNBOOK.md`](../RUNBOOK.md).
- [x] The harness and this recording template exist and were self-tested without
      a VPS. See [`scripts/acceptance/vps.sh`](../../scripts/acceptance/vps.sh).

### E.2 Two friends on different networks

- [ ] Friend A and Friend B joined the same town from different networks.
- [ ] Latency, packet loss, input responsiveness, interpolation quality, and
      combat reconciliation are recorded in sections D.1–D.3.

Evidence: `<screen recording / screenshots / status JSON / timestamps>`.

### E.3 Live compatible data deploy while all players remain connected

- [ ] A compatible content pack was merged to `main` and activated while both
      friends stayed connected.
- [ ] No player was disconnected by the activation.
- [ ] `content.active_version` changed to the new version.
- [ ] `content.game_server_version` and `content.deploy_version` agree.
- [ ] Both clients observed the new content.

Before: `<active version, players, timestamp>`

After: `<active version, players, timestamp>`

Evidence: `<ops status JSON before/after, deploy worker journal, client notes>`.

### E.4 Code deploy refused while connected, then empty-server deploy and launcher update

- [ ] A code deploy was attempted with players connected and was refused with
      exit code `2`, `status: refused`, `stage: guard`.
- [ ] No service stopped and no binary changed during the refusal.
- [ ] After the server was empty, `ops deploy code --yes` succeeded with exit
      code `0` and the expected build/protocol/content.
- [ ] The launcher update succeeded and a client reported the new release.
- [ ] A stale client received the update-required path instead of entering.

Refusal output: `<paste exit code and status/stage>`

Empty-server deploy: `<release tag, build, protocol, content, health result>`

Launcher update: `<old version -> new version, verify output>`

Evidence: `<deploy journal, ops deploy status, screenshots>`.

### E.5 Backup restore into a scratch environment

- [ ] The daily encrypted backup ran and produced an object in the off-site
      destination.
- [ ] `ops backup restore-drill` restored the newest object into a scratch
      database and reported `scratch_restore: true`.
- [ ] Counts, schema version, content version, hash, and size matched the
      manifest.
- [ ] The scratch database was removed after the drill.

Object: `<auth-...rpgbak>`

Counts: `<accounts / living / dead / world_state / content_versions>`

Evidence: `<harness JSON, restore-drill JSON, journal excerpt>`.

### E.6 Crash and reboot recovery under systemd

- [ ] Killing the game server produced an automatic systemd restart, the admin
      socket returned, and the player count became known again.
- [ ] A killed auth service restarted; the game server recovered and handoff
      worked after the restart.
- [ ] A killed deploy worker restarted and polled again.
- [ ] A full reboot brought auth, game, and worker back without manual starts.
- [ ] Timers were scheduled after reboot and content caught up.
- [ ] A reconnecting player kept durable state.

Crash timings: `<signal, restart observed at, status>`

Reboot timings: `<reboot start/end, units active, timers, content>`

Evidence: `<journal excerpts, systemctl status, ops status JSON>`.

## F. Evidence log

List every attachment with a short description. Attach the harness JSON and the
`ops status --json` output rather than pasting secrets.

| # | File / link | What it proves |
| --- | --- | --- |
| 1 | `<vps-<release-tag>.json>` | harness checks and observations |
| 2 | `<ops-status-before.json>` | pre-deploy health and player count |
| 3 | `<ops-status-after.json>` | post-deploy health and content version |
| 4 | `<restore-drill.json>` | scratch restore result |
| 5 | `<deploy-journal.txt>` | deploy guard/refusal/empty-server sequence |
| 6 | `<journalctl-crash.txt>` | crash restart and recovery |
| 7 | `<client-capture>` | per-friend gameplay metrics |

Redaction note: `<state what was redacted and why>`.

## G. Sign-off

| Field | Value |
| --- | --- |
| Operator | `<name>` |
| Date (UTC) | `<date>` |
| Release | `<tag / commit>` |
| Result | `<PASS / FAIL / blocked>` |
| Remaining work | `<none / list>` |

Do not check the live acceptance boxes in issue #120 until this record is
attached and the evidence is reviewable.
