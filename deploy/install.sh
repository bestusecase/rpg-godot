#!/bin/sh
# Install the RPG Godot systemd units, directories, and example configuration.
#
# This script is idempotent. It never overwrites an existing env file, ops
# config, or Caddyfile unless --force is passed, and it never writes a real
# secret: the installed env files contain placeholders that an operator must
# replace before --start.
#
#   sudo ./deploy/install.sh                 # install and enable, do not start
#   sudo ./deploy/install.sh --start         # install, enable, and start
#   sudo ./deploy/install.sh --force         # replace existing config files
#   sudo ./deploy/install.sh --skip-caddy    # leave Caddy files untouched
#
# Binaries are not built here. Install them at the documented paths first:
#   /usr/local/bin/portal
#   /usr/local/bin/rpg-godot-server
#   /usr/local/bin/data-deploy
#   /usr/local/bin/ops
#   /usr/local/bin/godot

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

START=0
FORCE=0
INSTALL_CADDY=1

usage() {
	cat <<'EOF'
Usage: install.sh [--start] [--force] [--skip-caddy] [--help]

  --start       start the services after enabling them
  --force       replace existing env files, ops.json, and Caddyfile
  --skip-caddy  do not install or reload the Caddy configuration
  --help        show this help
EOF
}

for arg in "$@"; do
	case "$arg" in
		--start) START=1 ;;
		--force) FORCE=1 ;;
		--skip-caddy) INSTALL_CADDY=0 ;;
		--help|-h) usage; exit 0 ;;
		*) echo "install.sh: unknown argument: $arg" >&2; usage >&2; exit 2 ;;
	esac
done

if [ "$(id -u)" -ne 0 ]; then
	echo "install.sh: run as root (sudo)" >&2
	exit 1
fi

install_file() {
	src=$1
	dst=$2
	mode=$3
	owner=$4
	group=$5
	if [ -e "$dst" ] && [ "$FORCE" -ne 1 ]; then
		echo "keep    $dst (exists; use --force to replace)"
		return 0
	fi
	install -D -m "$mode" -o "$owner" -g "$group" "$src" "$dst"
	echo "install $dst"
}

ensure_user() {
	name=$1
	group=$2
	if id -u "$name" >/dev/null 2>&1; then
		echo "keep    user $name"
		return 0
	fi
	useradd --system --no-create-home --home-dir /nonexistent \
		--shell /usr/sbin/nologin --gid "$group" "$name"
	echo "create  user $name (group $group)"
}

ensure_group() {
	name=$1
	if getent group "$name" >/dev/null 2>&1; then
		return 0
	fi
	groupadd --system "$name"
	echo "create  group $name"
}

ensure_dir() {
	path=$1
	owner=$2
	group=$3
	mode=$4
	mkdir -p "$path"
	chown "$owner:$group" "$path"
	chmod "$mode" "$path"
	echo "ensure  $path ($owner:$group $mode)"
}

ensure_group rpg-godot
ensure_group rpg-godot-client
ensure_user rpg-godot rpg-godot
ensure_user rpg-godot-client rpg-godot-client

ensure_dir /srv/rpg-godot root rpg-godot 0750
# Godot's import cache is the only writable part of the read-only checkout.
ensure_dir /srv/rpg-godot/.godot rpg-godot rpg-godot 0750
ensure_dir /var/lib/rpg-godot rpg-godot rpg-godot 0750
# Encrypted backup staging and a local rehearsal destination. Production
# should point deployment.backup.destination at an S3-compatible bucket.
ensure_dir /var/lib/rpg-godot/backups rpg-godot rpg-godot 0750
ensure_dir /var/lib/rpg-godot/backups/offsite rpg-godot rpg-godot 0750
# The game server's HOME/cache; systemd also creates this via StateDirectory.
ensure_dir /var/lib/rpg-godot-server rpg-godot rpg-godot 0750
# The worker writes here; the game server reads the active pack through the
# shared rpg-godot group.
ensure_dir /var/lib/rpg-deploy rpg-godot-client rpg-godot 0750
# Code-deploy snapshots and previous-build backups. The orchestrator runs with
# local service-control privileges; the auth database keeps its owner on
# restore.
ensure_dir /var/lib/rpg-godot/snapshots rpg-godot rpg-godot 0750
ensure_dir /var/lib/rpg-godot/builds rpg-godot rpg-godot 0750
# Verified signed release directories are prepared by the operator.
ensure_dir /srv/rpg-releases root rpg-godot 0750
ensure_dir /etc/rpg-godot root rpg-godot 0750
ensure_dir /var/log/rpg-godot rpg-godot rpg-godot 0750

install_file "$SCRIPT_DIR/env/auth.env.example" "/etc/rpg-godot/auth.env" 0640 root rpg-godot
install_file "$SCRIPT_DIR/env/server.env.example" "/etc/rpg-godot/server.env" 0640 root rpg-godot
install_file "$SCRIPT_DIR/env/deploy.env.example" "/etc/rpg-godot/deploy.env" 0640 root rpg-godot
install_file "$SCRIPT_DIR/env/ops.env.example" "/etc/rpg-godot/ops.env" 0644 root rpg-godot
install_file "$SCRIPT_DIR/env/backup.env.example" "/etc/rpg-godot/backup.env" 0640 root rpg-godot
install_file "$SCRIPT_DIR/env/alert.env.example" "/etc/rpg-godot/alert.env" 0640 root rpg-godot
install_file "$SCRIPT_DIR/ops/ops.json.example" "/etc/rpg-godot/ops.json" 0644 root rpg-godot

install -D -m 0755 -o root -g root "$SCRIPT_DIR/bin/rpg-godot-healthcheck" \
	/usr/local/bin/rpg-godot-healthcheck

for unit in "$SCRIPT_DIR"/systemd/*.service "$SCRIPT_DIR"/systemd/*.timer; do
	install -D -m 0644 -o root -g root "$unit" "/etc/systemd/system/$(basename "$unit")"
done

if [ "$INSTALL_CADDY" -eq 1 ]; then
	if ! command -v caddy >/dev/null 2>&1; then
		echo "warn    caddy is not installed; skipping Caddyfile installation" >&2
	else
		caddy_group=root
		if getent group caddy >/dev/null 2>&1; then
			caddy_group=caddy
		fi
		install_file "$SCRIPT_DIR/Caddyfile" "/etc/caddy/Caddyfile" 0644 root "$caddy_group"
	fi
fi

systemctl daemon-reload
systemctl enable rpg-godot-auth.service rpg-godot-server.service \
	rpg-godot-deploy.service rpg-godot-healthcheck.timer rpg-godot-backup.timer

if [ "$INSTALL_CADDY" -eq 1 ] && command -v caddy >/dev/null 2>&1; then
	if systemctl is-active --quiet caddy; then
		systemctl reload caddy
	else
		systemctl enable --now caddy
	fi
fi

if [ "$START" -eq 1 ]; then
	systemctl start rpg-godot-auth.service rpg-godot-deploy.service
	systemctl start rpg-godot-server.service
	systemctl start rpg-godot-healthcheck.timer
	systemctl start rpg-godot-backup.timer
fi

cat <<'EOF'

Installed. Before starting, an operator must:
  1. Replace the AUTH_JOIN_CODE placeholder and review every value in
     /etc/rpg-godot/auth.env, server.env, deploy.env, backup.env,
     alert.env, and ops.json.
  2. Generate /etc/rpg-godot/backup.key (32 bytes, root:rpg-godot 0640), keep a
     second copy off the VPS, then configure the S3-compatible backup
     destination in /etc/rpg-godot/ops.json and its credentials in
     /etc/rpg-godot/backup.env.
  3. Set RPG_PORTAL_DOMAIN, RPG_GAME_DOMAIN, and RPG_TLS_EMAIL in Caddy's
     environment so it can obtain certificates.
  4. Put the exported binaries at the documented /usr/local/bin paths and copy
     the project to /srv/rpg-godot.
  5. Point DNS at this host, then run:
       systemctl start rpg-godot-auth rpg-godot-server rpg-godot-deploy
       systemctl start rpg-godot-healthcheck.timer rpg-godot-backup.timer
       systemctl reload caddy

Take the first backup and prove it restores before public play:
  systemctl start rpg-godot-backup.service
  systemd-run --wait --pipe --unit=rpg-godot-restore-drill \
    --property=User=rpg-godot \
    --property=EnvironmentFile=/etc/rpg-godot/ops.env \
    --property=EnvironmentFile=/etc/rpg-godot/backup.env \
    /usr/local/bin/ops backup restore-drill --config /etc/rpg-godot/ops.json

Health is visible with:
  systemctl status rpg-godot-auth rpg-godot-server rpg-godot-deploy
  systemctl list-timers rpg-godot-healthcheck.timer rpg-godot-backup.timer
  journalctl -u rpg-godot-auth -u rpg-godot-server -u rpg-godot-deploy
  journalctl -u rpg-godot-backup --since "2 days ago"
  /usr/local/bin/ops status --config /etc/rpg-godot/ops.json
EOF
