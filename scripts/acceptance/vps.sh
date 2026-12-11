#!/usr/bin/env bash
# Read-only acceptance checks for the public RPG Godot VPS (issue #120).
#
# This harness collects the automatable half of the VPS acceptance run:
# systemd unit state, the ops health report, the authoritative player count,
# the active content version, deploy-journal state, the empty-server deploy
# guard, the encrypted backup restore drill, and optional TLS/loopback/disk
# observations. It emits named PASS/FAIL/SKIP lines and a JSON report for the
# human acceptance record.
#
# It does not change production state by default:
#   * `ops status`, `ops deploy status`, and `ops backup restore-drill` are
#     read-only (the drill writes only to its scratch directory);
#   * the confirmation-gate check runs `ops deploy code` WITHOUT `--yes`, which
#     returns before touching a service;
#   * `--check-occupied-guard` is opt-in and only runs while a known positive
#     player count is reported. It asks the real orchestrator to refuse, which
#     appends a refusal to the deploy journal but never stops a service.
#
# It never runs a content activation, a code deploy, a live restore, or an
# `ops backup` create operation.
#
# Usage: scripts/acceptance/vps.sh --help

set -uo pipefail

SCHEMA_VERSION=1
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

MODE="live"
CONFIG_FLAG=""
OPS_FLAG=""
RELEASE_DIR=""
PORTAL_URL_FLAG=""
GAME_URL_FLAG=""
MIN_FREE_GIB=5
SKIP_BACKUP=0
SKIP_UNITS=0
SKIP_LISTENERS=0
CHECK_OCCUPIED=0
CHECK_TIMEOUT=60
BACKUP_TIMEOUT=900
BACKUP_FROM=""
JSON_OUT_FLAG=""
JSON_STDOUT=0
DRY_RUN=0
SELF_TEST=0
declare -a ENV_FILES=()
declare -a DATA_DIRS=()

usage() {
	cat <<'EOF'
Usage: scripts/acceptance/vps.sh [options]

Read-only acceptance checks for the public RPG Godot VPS. Run it on the VPS
as a user that can read the ops config and backup environment (usually root or
the rpg-godot service user).

Options:
  --config PATH             ops config (default: $RPG_OPS_CONFIG or
                            /etc/rpg-godot/ops.json)
  --ops PATH                ops binary (default: $RPG_OPS_BIN or
                            /usr/local/bin/ops)
  --release-dir PATH        verified release directory used by the deploy
                            confirmation-gate check
  --portal-url URL          public portal URL for the TLS check (for example
                            https://portal.example.test/health)
  --game-url URL            public game URL for the TLS check (for example
                            https://game.example.test/)
  --data-dir PATH           directory for the disk-headroom check; repeatable
  --min-free-gib N          minimum free GiB on each data directory (default 5)
  --env-file PATH           source a service environment file before running;
                            repeatable. Use for /etc/rpg-godot/backup.env when
                            the drill needs S3 credentials. Never enable xtrace.
  --backup-from NAME        drill a named object instead of the newest one
  --skip-backup             skip the encrypted backup restore drill
  --skip-units              skip systemctl unit checks
  --skip-listeners          skip the loopback listener check
  --check-occupied-guard    while a known positive player count is reported,
                            run `ops deploy code --yes` and require the real
                            guard to refuse. This writes a refusal line to the
                            deploy journal but never stops a service. Not run
                            when the server is empty.
  --timeout SECONDS         per-check timeout (default 60)
  --backup-timeout SECONDS  restore-drill timeout (default 900)
  --json-out PATH           write the JSON report to PATH; use - for stdout
  --json                    print JSON to stdout and the human report to stderr
  --dry-run                 print the planned checks without running anything
  --self-test               exercise the harness against fake ops/systemctl
                            binaries; requires no VPS and no production access
  --help                    print this help

Exit codes: 0 all checks pass or skip, 1 at least one check failed,
2 usage error, 3 the harness cannot run (missing ops, python3, or JSON path).

The live acceptance record template is docs/acceptance/VPS_ACCEPTANCE.md.
EOF
}

die() {
	echo "vps.sh: $*" >&2
	exit 3
}

usage_error() {
	echo "vps.sh: $*" >&2
	usage >&2
	exit 2
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--config) CONFIG_FLAG="${2:-}"; [[ -n "$CONFIG_FLAG" ]] || usage_error "--config requires a path"; shift 2 ;;
		--ops) OPS_FLAG="${2:-}"; [[ -n "$OPS_FLAG" ]] || usage_error "--ops requires a path"; shift 2 ;;
		--release-dir) RELEASE_DIR="${2:-}"; [[ -n "$RELEASE_DIR" ]] || usage_error "--release-dir requires a path"; shift 2 ;;
		--portal-url) PORTAL_URL_FLAG="${2:-}"; [[ -n "$PORTAL_URL_FLAG" ]] || usage_error "--portal-url requires a URL"; shift 2 ;;
		--game-url) GAME_URL_FLAG="${2:-}"; [[ -n "$GAME_URL_FLAG" ]] || usage_error "--game-url requires a URL"; shift 2 ;;
		--data-dir) DATA_DIRS+=("${2:-}"); [[ -n "${2:-}" ]] || usage_error "--data-dir requires a path"; shift 2 ;;
		--min-free-gib) MIN_FREE_GIB="${2:-}"; [[ "$MIN_FREE_GIB" =~ ^[0-9]+$ ]] || usage_error "--min-free-gib requires a whole number"; shift 2 ;;
		--env-file) ENV_FILES+=("${2:-}"); [[ -n "${2:-}" ]] || usage_error "--env-file requires a path"; shift 2 ;;
		--backup-from) BACKUP_FROM="${2:-}"; [[ -n "$BACKUP_FROM" ]] || usage_error "--backup-from requires a name"; shift 2 ;;
		--skip-backup) SKIP_BACKUP=1; shift ;;
		--skip-units) SKIP_UNITS=1; shift ;;
		--skip-listeners) SKIP_LISTENERS=1; shift ;;
		--check-occupied-guard) CHECK_OCCUPIED=1; shift ;;
		--timeout) CHECK_TIMEOUT="${2:-}"; [[ "$CHECK_TIMEOUT" =~ ^[0-9]+$ ]] || usage_error "--timeout requires a whole number"; shift 2 ;;
		--backup-timeout) BACKUP_TIMEOUT="${2:-}"; [[ "$BACKUP_TIMEOUT" =~ ^[0-9]+$ ]] || usage_error "--backup-timeout requires a whole number"; shift 2 ;;
		--json-out) JSON_OUT_FLAG="${2:-}"; [[ -n "$JSON_OUT_FLAG" ]] || usage_error "--json-out requires a path or -"; shift 2 ;;
		--json) JSON_STDOUT=1; shift ;;
		--dry-run) DRY_RUN=1; shift ;;
		--self-test) SELF_TEST=1; shift ;;
		--help|-h) usage; exit 0 ;;
		*) usage_error "unknown argument: $1" ;;
	esac
done

TMPDIR_RUN="$(mktemp -d "${TMPDIR:-/tmp}/rpg-godot-acceptance.XXXXXX")" || die "cannot create a temporary directory"
cleanup() {
	if [[ "${KEEP_TMP:-0}" != 1 ]]; then
		rm -rf "$TMPDIR_RUN"
	else
		echo "vps.sh: kept temporary directory $TMPDIR_RUN" >&2
	fi
}
trap cleanup EXIT

CHECKS_TSV="$TMPDIR_RUN/checks.tsv"
: > "$CHECKS_TSV"

# Source service environment files before resolving defaults. This makes
# RPG_OPS_CONFIG, RPG_BACKUP_KEY_FILE, and the S3 credentials visible to the
# child processes without putting secrets on a command line.
for env_file in "${ENV_FILES[@]}"; do
	if [[ ! -r "$env_file" ]]; then
		die "environment file is not readable: $env_file"
	fi
	set -a
	# shellcheck disable=SC1090
	. "$env_file"
	set +a
done

CONFIG="${CONFIG_FLAG:-${RPG_OPS_CONFIG:-/etc/rpg-godot/ops.json}}"
OPS_BIN="${OPS_FLAG:-${RPG_OPS_BIN:-/usr/local/bin/ops}}"
PORTAL_URL="${PORTAL_URL_FLAG:-${RPG_PORTAL_URL:-}}"
GAME_URL="${GAME_URL_FLAG:-${RPG_GAME_URL:-}}"

command -v python3 >/dev/null 2>&1 || die "python3 is required to parse the ops JSON report"

json_valid() {
	[[ -n "${1:-}" && -f "$1" ]] || return 1
	python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$1" >/dev/null 2>&1
}

json_get() {
	# json_get FILE dotted.path [default]
	local file="$1" path="$2" default="${3-}"
	[[ -n "$file" && -f "$file" ]] || { printf '%s' "$default"; return 0; }
	python3 - "$file" "$path" "$default" <<'PY'
import json
import sys

path, default = sys.argv[2], sys.argv[3]
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        current = json.load(handle)
    for part in path.split("."):
        if isinstance(current, dict) and part in current:
            current = current[part]
        elif isinstance(current, list) and part.isdigit() and int(part) < len(current):
            current = current[int(part)]
        else:
            print(default, end="")
            sys.exit(0)
except Exception:
    print(default, end="")
    sys.exit(0)

if current is None:
    print("null", end="")
elif isinstance(current, bool):
    print("true" if current else "false", end="")
elif isinstance(current, (dict, list)):
    print(json.dumps(current, separators=(",", ":")), end="")
else:
    print(current, end="")
PY
}

json_last_stage() {
	# json_last_stage FILE -> last deploy journal entry's stage, or empty.
	local file="$1"
	[[ -n "$file" && -f "$file" ]] || { printf ''; return 0; }
	python3 - "$file" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        document = json.load(handle)
    entries = document.get("entries") or []
    if entries:
        print(entries[-1].get("stage", ""), end="")
except Exception:
    pass
PY
}

json_array_len() {
	local file="$1" path="$2"
	[[ -n "$file" && -f "$file" ]] || { printf '0'; return 0; }
	python3 - "$file" "$path" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        current = json.load(handle)
    for part in sys.argv[2].split("."):
        if isinstance(current, dict) and part in current:
            current = current[part]
        else:
            print(0, end="")
            sys.exit(0)
    print(len(current) if isinstance(current, list) else 0, end="")
except Exception:
    print(0, end="")
PY
}

trim() {
	local value="${1-}"
	value="${value//$'\n'/ }"
	value="${value//$'\t'/ }"
	value="${value//$'\r'/ }"
	while [[ "$value" == *"  "* ]]; do
		value="${value//  / }"
	done
	printf '%s' "${value:0:400}"
}

add_check() {
	# add_check NAME STATUS DETAIL
	local name="$1" status="$2" detail
	detail="$(trim "${3-}")"
	printf '%s\t%s\t%s\n' "$name" "$status" "$detail" >> "$CHECKS_TSV"
}

pass() { add_check "$1" pass "${2-}"; }
fail() { add_check "$1" fail "${2-}"; }
skip() { add_check "$1" skip "${2-}"; }

run_capture() {
	# run_capture TIMEOUT OUTFILE ERRFILE COMMAND...
	local timeout_s="$1" out_file="$2" err_file="$3"
	shift 3
	if command -v timeout >/dev/null 2>&1; then
		timeout "$timeout_s" "$@" >"$out_file" 2>"$err_file"
	else
		"$@" >"$out_file" 2>"$err_file"
	fi
}

config_args() {
	if [[ -n "$CONFIG" && -r "$CONFIG" ]]; then
		printf '%s\0' --config "$CONFIG"
	fi
}

readarray -d '' CONFIG_ARGS < <(config_args) || true

check_units() {
	if [[ "$SKIP_UNITS" -eq 1 ]]; then
		skip unit.auth "skipped with --skip-units"
		skip unit.server "skipped with --skip-units"
		skip unit.deploy "skipped with --skip-units"
		skip unit.healthcheck_timer "skipped with --skip-units"
		skip unit.backup_timer "skipped with --skip-units"
		return 0
	fi
	if ! command -v systemctl >/dev/null 2>&1; then
		skip unit.auth "systemctl is not installed"
		skip unit.server "systemctl is not installed"
		skip unit.deploy "systemctl is not installed"
		skip unit.healthcheck_timer "systemctl is not installed"
		skip unit.backup_timer "systemctl is not installed"
		return 0
	fi

	local entry unit short state code
	for entry in \
		"rpg-godot-auth.service:auth" \
		"rpg-godot-server.service:server" \
		"rpg-godot-deploy.service:deploy" \
		"rpg-godot-healthcheck.timer:healthcheck_timer" \
		"rpg-godot-backup.timer:backup_timer"; do
		unit="${entry%%:*}"
		short="${entry##*:}"
		state="$(systemctl is-active "$unit" 2>&1)"
		code=$?
		if [[ $code -eq 0 && "$state" == "active" ]]; then
			pass "unit.$short" "$unit is active"
		else
			fail "unit.$short" "$unit is not active (state: ${state:-unknown}, exit $code)"
		fi
	done
}

STATUS_JSON=""
STATUS_CODE=""
check_status() {
	local out="$TMPDIR_RUN/status.out" err="$TMPDIR_RUN/status.err" code
	run_capture "$CHECK_TIMEOUT" "$out" "$err" "$OPS_BIN" status "${CONFIG_ARGS[@]}" --json
	code=$?
	STATUS_CODE=$code
	STATUS_JSON=""
	if json_valid "$out"; then
		cp "$out" "$TMPDIR_RUN/status.json"
		STATUS_JSON="$TMPDIR_RUN/status.json"
	else
		cp "$out" "$TMPDIR_RUN/status.invalid.json" 2>/dev/null || true
	fi

	if [[ $code -eq 0 && -n "$STATUS_JSON" ]]; then
		pass health.ops_status "ops status exit 0 (overall=$(json_get "$STATUS_JSON" overall unknown), readiness=$(json_get "$STATUS_JSON" readiness.status unknown))"
		return 0
	fi
	local detail="exit $code"
	case "$code" in
		1) detail="exit 1: a probed surface is degraded" ;;
		2) detail="exit 2: connected-player count is unknown (fail-closed)" ;;
		3) detail="exit 3: usage or configuration error" ;;
		124|137) detail="timed out after ${CHECK_TIMEOUT}s" ;;
	esac
	local errors; errors="$(json_get "$STATUS_JSON" errors "")"
	local stderr_text; stderr_text="$(trim "$(cat "$err" 2>/dev/null)")"
	[[ -n "$errors" && "$errors" != "[]" ]] && detail="$detail; errors=$errors"
	[[ -n "$stderr_text" ]] && detail="$detail; $stderr_text"
	fail health.ops_status "$detail"
}

check_players() {
	if [[ -z "$STATUS_JSON" ]]; then
		skip players.known_count "ops status JSON was not available"
		return 0
	fi
	local known count max
	known="$(json_get "$STATUS_JSON" connected_players_known false)"
	count="$(json_get "$STATUS_JSON" connected_players null)"
	max="$(json_get "$STATUS_JSON" game_server.max_players null)"
	if [[ "$known" == "true" && "$count" =~ ^[0-9]+$ ]]; then
		pass players.known_count "authoritative count is known: $count connected, max ${max:-unknown}"
	else
		fail players.known_count "authoritative count is unknown (known=$known, count=$count); never treat this as zero"
	fi
}

check_content() {
	if [[ -z "$STATUS_JSON" ]]; then
		skip content.version "ops status JSON was not available"
		return 0
	fi
	local status active game_v deploy_v source
	status="$(json_get "$STATUS_JSON" content.status unknown)"
	active="$(json_get "$STATUS_JSON" content.active_version null)"
	game_v="$(json_get "$STATUS_JSON" content.game_server_version null)"
	deploy_v="$(json_get "$STATUS_JSON" content.deploy_version null)"
	source="$(json_get "$STATUS_JSON" content.source unknown)"
	if [[ "$status" != "ok" || "$active" == "null" || -z "$active" ]]; then
		fail content.version "content is not healthy (status=$status, active=$active, source=$source)"
		return 0
	fi
	if [[ "$game_v" != "null" && "$deploy_v" != "null" && "$game_v" != "$deploy_v" ]]; then
		fail content.version "game server ($game_v) and deploy worker ($deploy_v) disagree"
		return 0
	fi
	pass content.version "active=$active source=$source game=$game_v worker=$deploy_v"
}

DEPLOY_JSON=""
check_deploy_journal() {
	local out="$TMPDIR_RUN/deploy-status.out" err="$TMPDIR_RUN/deploy-status.err" code
	run_capture "$CHECK_TIMEOUT" "$out" "$err" "$OPS_BIN" deploy status "${CONFIG_ARGS[@]}" --json
	code=$?
	DEPLOY_JSON=""
	if json_valid "$out"; then
		cp "$out" "$TMPDIR_RUN/deploy-status.json"
		DEPLOY_JSON="$TMPDIR_RUN/deploy-status.json"
	fi
	if [[ $code -ne 0 || -z "$DEPLOY_JSON" ]]; then
		fail deploy.journal "ops deploy status failed (exit $code): $(trim "$(cat "$err" 2>/dev/null)")"
		return 0
	fi
	local operation entries stage
	operation="$(json_get "$DEPLOY_JSON" operation "")"
	entries="$(json_array_len "$DEPLOY_JSON" entries)"
	if [[ -z "$operation" || "$entries" -eq 0 ]]; then
		pass deploy.journal "no deploy operation recorded"
		return 0
	fi
	stage="$(json_last_stage "$DEPLOY_JSON")"
	case "$stage" in
		complete|refused|rolled_back)
			pass deploy.journal "latest operation $operation ended at $stage"
			;;
		failed)
			fail deploy.journal "latest operation $operation failed at $stage; inspect the journal and recover"
			;;
		preflight|guard|autosave|snapshot|offsite_backup|stop|backup|install|migrate|start|health|rollback)
			fail deploy.journal "operation $operation is incomplete at $stage; run ops deploy recover --yes"
			;;
		*)
			pass deploy.journal "latest operation $operation ended at ${stage:-unknown}"
			;;
	esac
}

check_release() {
	if [[ -z "$RELEASE_DIR" ]]; then
		skip release.dir "no --release-dir or deployment.release_dir configured"
		return 0
	fi
	if [[ ! -d "$RELEASE_DIR" ]]; then
		fail release.dir "release directory does not exist: $RELEASE_DIR"
		return 0
	fi
	local missing=()
	[[ -f "$RELEASE_DIR/release-manifest.json" ]] || missing+=("release-manifest.json")
	[[ -f "$RELEASE_DIR/release-manifest.json.sig" ]] || missing+=("release-manifest.json.sig")
	if [[ ${#missing[@]} -gt 0 ]]; then
		fail release.dir "release directory is incomplete: missing ${missing[*]}"
		return 0
	fi
	pass release.dir "manifest and detached signature are present; verify them before copying (scripts/release/verify-release.sh)"
}

check_confirmation_gate() {
	if [[ -z "$RELEASE_DIR" || ! -f "$RELEASE_DIR/release-manifest.json" ]]; then
		skip deploy.confirmation_gate "no prepared release directory; cannot exercise the code-deploy confirmation gate"
		return 0
	fi
	local out="$TMPDIR_RUN/deploy-gate.out" err="$TMPDIR_RUN/deploy-gate.err" code
	run_capture "$CHECK_TIMEOUT" "$out" "$err" "$OPS_BIN" deploy code --release-dir "$RELEASE_DIR" "${CONFIG_ARGS[@]}" --json
	code=$?
	if [[ $code -eq 0 ]]; then
		fail deploy.confirmation_gate "ops deploy code ran without --yes; investigate immediately"
		return 0
	fi
	if [[ $code -eq 3 ]] && { grep -q "without --yes" "$out" 2>/dev/null || grep -q "without --yes" "$err" 2>/dev/null; }; then
		pass deploy.confirmation_gate "code deploy refuses without --yes (exit 3)"
		return 0
	fi
	fail deploy.confirmation_gate "expected exit 3 with the --yes refusal; got exit $code: $(trim "$(cat "$err" 2>/dev/null)")"
}

check_occupied_guard() {
	if [[ "$CHECK_OCCUPIED" -eq 0 ]]; then
		skip deploy.occupied_guard "opt-in: rerun with --check-occupied-guard while players are connected"
		return 0
	fi
	if [[ -z "$STATUS_JSON" ]]; then
		skip deploy.occupied_guard "player count is unavailable"
		return 0
	fi
	local known count
	known="$(json_get "$STATUS_JSON" connected_players_known false)"
	count="$(json_get "$STATUS_JSON" connected_players null)"
	if [[ "$known" != "true" || ! "$count" =~ ^[0-9]+$ ]]; then
		skip deploy.occupied_guard "player count is unknown; treating the server as occupied without running a destructive probe"
		return 0
	fi
	if [[ "$count" -eq 0 ]]; then
		skip deploy.occupied_guard "server is empty; refusing to run a destructive deploy probe"
		return 0
	fi
	if [[ -z "$RELEASE_DIR" || ! -f "$RELEASE_DIR/release-manifest.json" ]]; then
		skip deploy.occupied_guard "no prepared release directory; cannot exercise the occupied guard"
		return 0
	fi

	# The orchestrator checks the guard before it stops anything. With a
	# positive known player count this must return exit 2 / status=refused.
	local out="$TMPDIR_RUN/deploy-occupied.out" err="$TMPDIR_RUN/deploy-occupied.err" code
	run_capture "$CHECK_TIMEOUT" "$out" "$err" "$OPS_BIN" deploy code --release-dir "$RELEASE_DIR" "${CONFIG_ARGS[@]}" --yes --json
	code=$?
	if [[ $code -eq 0 ]]; then
		fail deploy.occupied_guard "ops deploy code succeeded with $count player(s) connected; investigate immediately"
		return 0
	fi
	if [[ $code -eq 2 ]] && json_valid "$out" \
		&& [[ "$(json_get "$out" status "")" == "refused" ]] \
		&& [[ "$(json_get "$out" stage "")" == "guard" ]]; then
		pass deploy.occupied_guard "refused while $count player(s) connected (exit 2, stage guard)"
		return 0
	fi
	fail deploy.occupied_guard "expected a guard refusal (exit 2); got exit $code: $(trim "$(cat "$err" 2>/dev/null)")"
}

BACKUP_JSON=""
check_backup() {
	if [[ "$SKIP_BACKUP" -eq 1 ]]; then
		skip backup.restore_drill "skipped with --skip-backup"
		return 0
	fi
	local out="$TMPDIR_RUN/backup.out" err="$TMPDIR_RUN/backup.err" code
	local args=(backup restore-drill)
	if [[ -n "$BACKUP_FROM" ]]; then
		args+=(--backup-from "$BACKUP_FROM")
	fi
	run_capture "$BACKUP_TIMEOUT" "$out" "$err" "$OPS_BIN" "${args[@]}" "${CONFIG_ARGS[@]}" --json
	code=$?
	BACKUP_JSON=""
	if json_valid "$out"; then
		cp "$out" "$TMPDIR_RUN/backup.json"
		BACKUP_JSON="$TMPDIR_RUN/backup.json"
	fi
	if [[ $code -ne 0 || -z "$BACKUP_JSON" ]]; then
		local detail="restore drill failed (exit $code)"
		case "$code" in
			124|137) detail="restore drill timed out after ${BACKUP_TIMEOUT}s" ;;
		esac
		local errors; errors="$(json_get "$BACKUP_JSON" errors "")"
		[[ -n "$errors" && "$errors" != "[]" ]] && detail="$detail; errors=$errors"
		local stderr_text; stderr_text="$(trim "$(cat "$err" 2>/dev/null)")"
		[[ -n "$stderr_text" ]] && detail="$detail; $stderr_text"
		fail backup.restore_drill "$detail"
		return 0
	fi
	local status scratch object key_id
	status="$(json_get "$BACKUP_JSON" status unknown)"
	scratch="$(json_get "$BACKUP_JSON" restored.scratch_restore false)"
	object="$(json_get "$BACKUP_JSON" backup null)"
	key_id="$(json_get "$BACKUP_JSON" key_id null)"
	if [[ "$status" == "ok" && "$scratch" == "true" ]]; then
		pass backup.restore_drill "scratch restore verified (object=$object, key_id=$key_id)"
	else
		fail backup.restore_drill "drill did not report a scratch restore (status=$status, scratch_restore=$scratch)"
	fi
}

check_tls() {
	if [[ -z "$PORTAL_URL" ]]; then
		skip tls.portal "no --portal-url or RPG_PORTAL_DOMAIN set"
	else
		if ! command -v curl >/dev/null 2>&1; then
			skip tls.portal "curl is not installed"
		else
			local http code
			http="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$PORTAL_URL" 2>"$TMPDIR_RUN/tls-portal.err")"
			code=$?
			if [[ $code -eq 0 && "$http" =~ ^2[0-9][0-9]$ ]]; then
				pass tls.portal "$PORTAL_URL returned HTTP $http"
			else
				fail tls.portal "$PORTAL_URL failed (curl exit $code, HTTP ${http:-none}): $(trim "$(cat "$TMPDIR_RUN/tls-portal.err" 2>/dev/null)")"
			fi
		fi
	fi

	if [[ -z "$GAME_URL" ]]; then
		skip tls.game "no --game-url or RPG_GAME_DOMAIN set"
	else
		if ! command -v curl >/dev/null 2>&1; then
			skip tls.game "curl is not installed"
		else
			local http code
			http="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$GAME_URL" 2>"$TMPDIR_RUN/tls-game.err")"
			code=$?
			# A plain GET is not a WebSocket upgrade. A TLS handshake plus any
			# HTTP response proves the certificate and listener are reachable.
			if [[ $code -eq 0 ]]; then
				pass tls.game "$GAME_URL completed a TLS/HTTP exchange (HTTP ${http:-unknown})"
			else
				fail tls.game "$GAME_URL failed (curl exit $code): $(trim "$(cat "$TMPDIR_RUN/tls-game.err" 2>/dev/null)")"
			fi
		fi
	fi
}

check_listeners() {
	if [[ "$SKIP_LISTENERS" -eq 1 ]]; then
		skip listener.backends "skipped with --skip-listeners"
		return 0
	fi
	if ! command -v ss >/dev/null 2>&1; then
		skip listener.backends "ss is not installed"
		return 0
	fi
	local table problems=() port addresses address
	table="$(ss -lntH 2>/dev/null)" || { skip listener.backends "ss failed"; return 0; }
	for port in 8081 9100 9101 2019; do
		addresses="$(printf '%s\n' "$table" | awk -v p=":${port}" '$4 ~ p"$" {print $4}')"
		[[ -z "$addresses" ]] && continue
		while IFS= read -r address; do
			case "$address" in
				127.0.0.1:"$port"|[::1]:"$port") ;;
				*) problems+=("$address") ;;
			esac
		done <<< "$addresses"
	done
	if [[ ${#problems[@]} -gt 0 ]]; then
		fail listener.backends "backend port bound outside loopback: ${problems[*]}"
	else
		pass listener.backends "auth, game, admin, and Caddy admin listeners are absent or loopback-only"
	fi
}

check_disk() {
	local dirs=()
	local dir
	for dir in "${DATA_DIRS[@]}"; do
		[[ -n "$dir" && -d "$dir" ]] && dirs+=("$dir")
	done
	if [[ ${#dirs[@]} -eq 0 ]]; then
		skip disk.headroom "no existing data directory to check"
		return 0
	fi
	local min_kb=$((MIN_FREE_GIB * 1024 * 1024))
	local failed=0 available detail=""
	for dir in "${dirs[@]}"; do
		available="$(df -Pk "$dir" 2>/dev/null | awk 'NR==2 {print $4}')"
		if [[ ! "$available" =~ ^[0-9]+$ ]]; then
			detail="$detail; cannot read free space for $dir"
			failed=1
			continue
		fi
		local gib; gib="$(awk -v kb="$available" 'BEGIN {printf "%.1f", kb/1024/1024}')"
		detail="$detail; $dir=${gib}GiB"
		if [[ "$available" -lt "$min_kb" ]]; then
			failed=1
		fi
	done
	if [[ "$failed" -eq 1 ]]; then
		fail disk.headroom "below ${MIN_FREE_GIB}GiB minimum${detail}"
	else
		pass disk.headroom "at least ${MIN_FREE_GIB}GiB free${detail}"
	fi
}

run_all_checks() {
	: > "$CHECKS_TSV"
	STATUS_JSON=""
	DEPLOY_JSON=""
	BACKUP_JSON=""
	check_units
	check_status
	check_players
	check_content
	check_deploy_journal
	check_release
	check_confirmation_gate
	check_occupied_guard
	check_backup
	check_tls
	check_listeners
	check_disk
}

dedupe_data_dirs() {
	local -A seen=()
	local -a unique=()
	local dir
	for dir in "${DATA_DIRS[@]}"; do
		[[ -n "$dir" ]] || continue
		[[ "${seen[$dir]:-0}" == 1 ]] && continue
		seen[$dir]=1
		unique+=("$dir")
	done
	DATA_DIRS=("${unique[@]}")
}

resolve_config_paths() {
	# Fill in defaults from the ops config after the config is known.
	if [[ -r "$CONFIG" ]]; then
		if [[ -z "$RELEASE_DIR" ]]; then
			RELEASE_DIR="$(json_get "$CONFIG" deployment.release_dir "")"
		fi
		local configured
		configured="$(json_get "$CONFIG" status.deploy_data_dir "")"
		[[ -n "$configured" ]] && DATA_DIRS+=("$configured")
		configured="$(json_get "$CONFIG" status.database_path "")"
		[[ -n "$configured" ]] && DATA_DIRS+=("$(dirname "$configured")")
	fi
	DATA_DIRS+=("/var/lib/rpg-godot" "/var/lib/rpg-deploy")
	dedupe_data_dirs
	if [[ -z "$PORTAL_URL" && -n "${RPG_PORTAL_DOMAIN:-}" ]]; then
		PORTAL_URL="https://${RPG_PORTAL_DOMAIN}/health"
	fi
	if [[ -z "$GAME_URL" && -n "${RPG_GAME_DOMAIN:-}" ]]; then
		GAME_URL="https://${RPG_GAME_DOMAIN}/"
	fi
}

write_report() {
	local generated_at hostname overall pass_count fail_count skip_count
	generated_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	hostname="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo unknown)"

	pass_count="$(awk -F '\t' '$2=="pass" {n++} END {print n+0}' "$CHECKS_TSV")"
	fail_count="$(awk -F '\t' '$2=="fail" {n++} END {print n+0}' "$CHECKS_TSV")"
	skip_count="$(awk -F '\t' '$2=="skip" {n++} END {print n+0}' "$CHECKS_TSV")"
	if [[ "$fail_count" -gt 0 ]]; then
		overall="fail"
	else
		overall="pass"
	fi

	local default_dir="${RPG_ACCEPTANCE_OUT_DIR:-${TMPDIR:-/tmp}/rpg-godot-acceptance}"
	local json_out
	if [[ "$JSON_OUT_FLAG" == "-" ]]; then
		json_out="$TMPDIR_RUN/report.json"
		JSON_STDOUT=1
	elif [[ -n "$JSON_OUT_FLAG" ]]; then
		json_out="$JSON_OUT_FLAG"
	else
		if ! mkdir -p "$default_dir" 2>/dev/null; then
			default_dir="$TMPDIR_RUN"
		fi
		json_out="$default_dir/vps-$(date -u +%Y%m%dT%H%M%SZ).json"
	fi
	if ! mkdir -p "$(dirname "$json_out")" 2>/dev/null; then
		die "cannot create JSON report directory for $json_out"
	fi

	python3 - "$CHECKS_TSV" "${STATUS_JSON:-}" "${BACKUP_JSON:-}" "${DEPLOY_JSON:-}" "$json_out" \
		"$MODE" "$hostname" "$generated_at" "$CONFIG" "$RELEASE_DIR" "$PORTAL_URL" "$GAME_URL" \
		"$SCHEMA_VERSION" "$overall" "$pass_count" "$fail_count" "$skip_count" <<'PY'
import json
import os
import sys

(checks_path, status_path, backup_path, deploy_path, out_path,
 mode, hostname, generated_at, config, release_dir, portal_url, game_url,
 schema_version, overall, pass_count, fail_count, skip_count) = sys.argv[1:]

checks = []
with open(checks_path, encoding="utf-8") as handle:
    for line in handle:
        line = line.rstrip("\n")
        if not line:
            continue
        name, status, detail = line.split("\t", 2)
        checks.append({"name": name, "status": status, "detail": detail})

def load(path):
    if not path or not os.path.isfile(path):
        return None
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except Exception:
        return None

document = {
    "schema_version": int(schema_version),
    "generated_at": generated_at,
    "mode": mode,
    "host": hostname,
    "overall": overall,
    "summary": {
        "pass": int(pass_count),
        "fail": int(fail_count),
        "skip": int(skip_count),
        "total": len(checks),
    },
    "inputs": {
        "config": config,
        "release_dir": release_dir,
        "portal_url": portal_url,
        "game_url": game_url,
    },
    "checks": checks,
    "observations": {
        "status": load(status_path),
        "backup_restore_drill": load(backup_path),
        "deploy_journal": load(deploy_path),
    },
}
with open(out_path, "w", encoding="utf-8") as handle:
    json.dump(document, handle, indent=2)
    handle.write("\n")
PY

	local report_file="$TMPDIR_RUN/report.txt"
	{
		echo "RPG Godot VPS acceptance checks"
		echo "mode: $MODE"
		echo "time: $generated_at"
		echo "config: $CONFIG"
		[[ -n "$RELEASE_DIR" ]] && echo "release: $RELEASE_DIR"
		echo
		while IFS=$'\t' read -r name status detail; do
			printf '%-4s %-28s %s\n' "$(printf '%s' "$status" | tr '[:lower:]' '[:upper:]')" "$name" "$detail"
		done < "$CHECKS_TSV"
		echo
		echo "Summary: $pass_count pass, $fail_count fail, $skip_count skip"
		printf 'RESULT: %s\n' "$(printf '%s' "$overall" | tr '[:lower:]' '[:upper:]')"
	} > "$report_file"

	if [[ "$JSON_STDOUT" -eq 1 ]]; then
		cat "$report_file" >&2
		echo "JSON report:"
		cat "$json_out"
	else
		cat "$report_file"
		echo "JSON report: $json_out"
	fi

	REPORT_OVERALL="$overall"
	REPORT_FAIL_COUNT="$fail_count"
	REPORT_JSON="$json_out"
}

setup_self_test() {
	MODE="self-test"
	SKIP_LISTENERS=1
	MIN_FREE_GIB=0
	CHECK_OCCUPIED=1
	CONFIG="$TMPDIR_RUN/ops.json"
	RELEASE_DIR="$TMPDIR_RUN/release"
	OPS_BIN="$TMPDIR_RUN/bin/ops"
	DATA_DIRS=("$TMPDIR_RUN/data")
	JSON_OUT_FLAG="$TMPDIR_RUN/report.json"
	mkdir -p "$TMPDIR_RUN/bin" "$RELEASE_DIR" "${DATA_DIRS[0]}"

	cat > "$CONFIG" <<'JSON'
{"schema_version":1,"status":{"deploy_data_dir":"/tmp/rpg-deploy"},"deployment":{"release_dir":"/tmp/releases"}}
JSON
	echo '{"schema":1,"tag":"v0.0.0-test"}' > "$RELEASE_DIR/release-manifest.json"
	echo '{"schema":1,"algorithm":"ed25519"}' > "$RELEASE_DIR/release-manifest.json.sig"

	cat > "$OPS_BIN" <<'FAKE'
#!/usr/bin/env bash
set -u
cmd="${1:-}"; shift || true

if [[ "$cmd" == "status" ]]; then
  if [[ "${FAKE_OPS_MODE:-healthy}" == "degraded" ]]; then
    cat <<'JSON'
{"schema_version":1,"overall":"degraded","exit_code":2,"liveness":"ok","readiness":{"status":"degraded","checks":{"auth":"fail","game":"ok","database":"ok","worker":"ok"}},"connected_players":null,"connected_players_known":false,"content":{"status":"degraded","active_version":null,"source":"game_server"},"errors":["auth unavailable"]}
JSON
    exit 2
  fi
  cat <<'JSON'
{"schema_version":1,"overall":"ok","exit_code":0,"liveness":"ok","readiness":{"status":"ok","checks":{"auth":"ok","game":"ok","database":"ok","worker":"ok"}},"connected_players":2,"connected_players_known":true,"game_server":{"status":"ok","connected_players":2,"connected_players_known":true,"max_players":4},"content":{"status":"ok","active_version":"1.8.0","source":"game_server","game_server_version":"1.8.0","deploy_version":"1.8.0"},"errors":[]}
JSON
  exit 0
fi

if [[ "$cmd" == "deploy" ]]; then
  target="${1:-}"; shift || true
  if [[ "$target" == "status" ]]; then
    echo '{"journal":"/tmp/deploy-journal.jsonl","operation":"","entries":[]}'
    exit 0
  fi
  if [[ "$target" == "code" ]]; then
    for arg in "$@"; do
      if [[ "$arg" == "--yes" ]]; then
        echo '{"schema_version":1,"operation":"test","status":"refused","exit_code":2,"stage":"guard","connected_players":2,"connected_players_known":true,"errors":["refusing deploy: 2 player(s) connected"]}'
        exit 2
      fi
    done
    echo "ops deploy code: refusing destructive deploy without --yes" >&2
    exit 3
  fi
fi

if [[ "$cmd" == "backup" ]]; then
  if [[ "${1:-}" == "restore-drill" ]]; then
    echo '{"schema_version":1,"operation":"restore-drill","status":"ok","exit_code":0,"backup":"auth-test.rpgbak","key_id":"test-key","restored":{"scratch_restore":true,"counts":{"accounts":3,"characters":4,"dead_archive":1,"world_state":1}}}'
    exit 0
  fi
fi

echo "fake ops: unsupported command: $cmd $*" >&2
exit 3
FAKE
	chmod +x "$OPS_BIN"

	cat > "$TMPDIR_RUN/bin/systemctl" <<'FAKE'
#!/usr/bin/env bash
if [[ "${1:-}" == "is-active" ]]; then
  echo active
  exit 0
fi
exit 0
FAKE
	chmod +x "$TMPDIR_RUN/bin/systemctl"
	PATH="$TMPDIR_RUN/bin:$PATH"
	export PATH
}

run_self_test() {
	setup_self_test

	FAKE_OPS_MODE=healthy
	export FAKE_OPS_MODE
	CHECKS_TSV="$TMPDIR_RUN/healthy.tsv"
	run_all_checks
	if awk -F '\t' '$2=="fail" {found=1} END {exit !found}' "$CHECKS_TSV"; then
		echo "vps.sh: self-test failed: the healthy fixture produced a FAIL" >&2
		cat "$CHECKS_TSV" >&2
		exit 1
	fi
	if ! awk -F '\t' '$2=="pass" {found=1} END {exit !found}' "$CHECKS_TSV"; then
		echo "vps.sh: self-test failed: the healthy fixture produced no PASS checks" >&2
		exit 1
	fi

	FAKE_OPS_MODE=degraded
	export FAKE_OPS_MODE
	CHECKS_TSV="$TMPDIR_RUN/degraded.tsv"
	run_all_checks
	if ! awk -F '\t' '$2=="fail" {found=1} END {exit !found}' "$CHECKS_TSV"; then
		echo "vps.sh: self-test failed: the degraded fixture was not detected" >&2
		cat "$CHECKS_TSV" >&2
		exit 1
	fi

	FAKE_OPS_MODE=healthy
	export FAKE_OPS_MODE
	CHECKS_TSV="$TMPDIR_RUN/checks.tsv"
	run_all_checks
	MODE="self-test"
}

dry_run_report() {
	MODE="dry-run"
	: > "$CHECKS_TSV"
	local item
	for item in \
		"unit.auth would run: systemctl is-active rpg-godot-auth.service" \
		"unit.server would run: systemctl is-active rpg-godot-server.service" \
		"unit.deploy would run: systemctl is-active rpg-godot-deploy.service" \
		"unit.healthcheck_timer would run: systemctl is-active rpg-godot-healthcheck.timer" \
		"unit.backup_timer would run: systemctl is-active rpg-godot-backup.timer" \
		"health.ops_status would run: $OPS_BIN status --config $CONFIG --json" \
		"players.known_count would parse: connected_players_known and connected_players" \
		"content.version would parse: content.active_version and worker agreement" \
		"deploy.journal would run: $OPS_BIN deploy status --config $CONFIG --json" \
		"release.dir would inspect: ${RELEASE_DIR:-<no release dir>}" \
		"deploy.confirmation_gate would run: $OPS_BIN deploy code --release-dir ${RELEASE_DIR:-<release>} --json (no --yes)" \
		"deploy.occupied_guard would run only with --check-occupied-guard and players > 0" \
		"backup.restore_drill would run: $OPS_BIN backup restore-drill --config $CONFIG --json" \
		"tls.portal would check: ${PORTAL_URL:-<no portal URL>}" \
		"tls.game would check: ${GAME_URL:-<no game URL>}" \
		"listener.backends would inspect: ss -lntH for 8081/9100/9101/2019" \
		"disk.headroom would inspect: ${DATA_DIRS[*]:-/var/lib/rpg-godot /var/lib/rpg-deploy}"; do
		local name="${item%% *}"
		local detail="${item#* }"
		skip "$name" "dry-run: $detail"
	done
}

if [[ "$SELF_TEST" -eq 1 ]]; then
	run_self_test
elif [[ "$DRY_RUN" -eq 1 ]]; then
	dry_run_report
else
	[[ -x "$OPS_BIN" ]] || die "ops binary is not executable: $OPS_BIN (use --ops or --self-test)"
	resolve_config_paths
	if [[ ! -r "$CONFIG" ]]; then
		echo "vps.sh: warning: ops config is not readable: $CONFIG; relying on ops defaults" >&2
	fi
	run_all_checks
fi

write_report

if [[ "$SELF_TEST" -eq 1 ]]; then
	if [[ "$REPORT_OVERALL" != "pass" || "$REPORT_FAIL_COUNT" -ne 0 ]]; then
		echo "vps.sh: self-test failed: the healthy fixture report was not clean" >&2
		exit 1
	fi
	python3 - "$REPORT_JSON" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    document = json.load(handle)
required = {
    "health.ops_status",
    "players.known_count",
    "content.version",
    "deploy.journal",
    "deploy.confirmation_gate",
    "deploy.occupied_guard",
    "backup.restore_drill",
    "disk.headroom",
}
names = {check["name"] for check in document["checks"]}
missing = sorted(required - names)
if missing:
    raise SystemExit("self-test missing checks: " + ", ".join(missing))
if document["summary"]["fail"] != 0:
    raise SystemExit("self-test reported failures")
PY
	echo "SELF-TEST: PASS (healthy fixture passed; degraded fixture detected)"
fi

if [[ "$REPORT_OVERALL" == "fail" ]]; then
	exit 1
fi
exit 0
