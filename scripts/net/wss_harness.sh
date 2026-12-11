#!/usr/bin/env bash
# Process-level WSS harness: starts the real dedicated server and real scripted
# Godot client processes with a temporary self-signed certificate.
#
# Prints named PASS/FAIL lines and exits nonzero on failure. Logs are kept in
# build/wss-harness/ (ignored by Git) so CI can upload them on failure.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GODOT_BIN="${GODOT_BIN:-godot}"
LOG_DIR="${WSS_HARNESS_LOG_DIR:-$ROOT/build/wss-harness}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rpg-wss-harness.XXXXXX")"
SERVER_PID=""
LATE_HOLD_PID=""
CONTENT_PIDS=()
FAILURES=0

cleanup() {
  for content_pid in "${CONTENT_PIDS[@]}"; do
    if [[ -n "$content_pid" ]] && kill -0 "$content_pid" 2>/dev/null; then
      kill "$content_pid" 2>/dev/null || true
      wait "$content_pid" 2>/dev/null || true
    fi
  done
  if [[ -n "$LATE_HOLD_PID" ]] && kill -0 "$LATE_HOLD_PID" 2>/dev/null; then
    kill "$LATE_HOLD_PID" 2>/dev/null || true
    wait "$LATE_HOLD_PID" 2>/dev/null || true
  fi
  if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

pass() {
  echo "PASS: $1"
}

fail() {
  echo "FAIL: $1"
  FAILURES=$((FAILURES + 1))
}

finish() {
  echo ""
  if (( FAILURES == 0 )); then
    echo "WSS HARNESS: PASS"
    exit 0
  fi
  echo "WSS HARNESS: FAIL ($FAILURES)"
  exit 1
}

mkdir -p "$LOG_DIR"

if ! command -v "$GODOT_BIN" >/dev/null 2>&1 && [[ ! -x "$GODOT_BIN" ]]; then
  fail "godot_binary_available ($GODOT_BIN)"
  finish
fi

TLS_LOG="$LOG_DIR/tls.log"
if "$GODOT_BIN" --headless --path "$ROOT" \
  -s res://scripts/net/generate_test_tls.gd -- --out-dir="$TMP_DIR" \
  >"$TLS_LOG" 2>&1 \
  && [[ -s "$TMP_DIR/test-cert.pem" && -s "$TMP_DIR/test-key.pem" ]]; then
  pass "local_tls_test_certificate"
else
  fail "local_tls_test_certificate"
  tail -n 30 "$TLS_LOG" 2>/dev/null || true
  finish
fi

# Candidate packs for the synchronized content reload scenario. They live under
# user:// so both the server and the client processes can read the same source
# resources; the client still receives the manifest and files over WSS and
# installs its own copy in the content cache.
CONTENT_RELOAD_DIR="$TMP_DIR/content-reload"
CONTENT_STATE="$CONTENT_RELOAD_DIR/state.json"
rm -f "$CONTENT_STATE"
PREP_LOG="$LOG_DIR/content-reload-prep.log"
if "$GODOT_BIN" --headless --path "$ROOT" \
  -s res://tests/net/prepare_content_reload.gd \
  -- --out-dir="$CONTENT_RELOAD_DIR" >"$PREP_LOG" 2>&1 \
  && grep -q 'CONTENT RELOAD PREP: PASS' "$PREP_LOG"; then
  pass "content_reload_candidate_packs"
else
  fail "content_reload_candidate_packs"
  tail -n 40 "$PREP_LOG" 2>/dev/null || true
  finish
fi

SERVER_LOG="$LOG_DIR/server.log"
: >"$SERVER_LOG"
"$GODOT_BIN" --headless --path "$ROOT" -- \
  --server \
  --bind=127.0.0.1 \
  --port=0 \
  --tls-cert="$TMP_DIR/test-cert.pem" \
  --tls-key="$TMP_DIR/test-key.pem" \
  --handshake-timeout=1.0 \
  --reconnect-grace-ms=500 \
  --content-state="$CONTENT_STATE" \
  --content-poll-ms=100 \
  >"$SERVER_LOG" 2>&1 &
SERVER_PID=$!

READY_DEADLINE=$((SECONDS + 60))
READY_LINE=""
while (( SECONDS < READY_DEADLINE )); do
  READY_LINE="$(grep -m1 '^SERVER READY ' "$SERVER_LOG" || true)"
  [[ -n "$READY_LINE" ]] && break
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    break
  fi
  sleep 0.1
done

if [[ -z "$READY_LINE" ]]; then
  fail "server_starts"
  tail -n 80 "$SERVER_LOG" 2>/dev/null || true
  finish
fi

PORT="$(sed -n 's/.*"port":\([0-9][0-9]*\).*/\1/p' <<<"$READY_LINE")"
if [[ -z "$PORT" ]]; then
  fail "server_reports_port"
  finish
fi
URL="wss://127.0.0.1:$PORT"
pass "server_starts"

[[ "$READY_LINE" == *'"players":0'* ]] \
  && pass "server_starts_with_zero_players" \
  || fail "server_starts_with_zero_players"
[[ "$READY_LINE" == *'"tls":true'* ]] \
  && pass "server_uses_local_tls_certificate" \
  || fail "server_uses_local_tls_certificate"
if [[ "$READY_LINE" == *'"simulation":60'* \
  && "$READY_LINE" == *'"input":30'* \
  && "$READY_LINE" == *'"snapshot":20'* ]]; then
  pass "rate_targets_60_30_20"
else
  fail "rate_targets_60_30_20"
fi

run_probe() {
  local name="$1"
  shift
  local log="$LOG_DIR/client-$name.log"
  if timeout 40 "$GODOT_BIN" --headless --path "$ROOT" \
    res://tests/net/wss_client_probe.tscn -- \
    --url="$URL" --tls-unsafe "$@" >"$log" 2>&1 \
    && grep -q 'CLIENT PROBE: PASS' "$log"; then
    pass "$name"
    return 0
  fi
  fail "$name"
  tail -n 40 "$log" 2>/dev/null || true
  return 1
}

run_probe "incompatible_protocol" --probe=incompatible --protocol=999 || true
run_probe "wss_handshake_join" --probe=join || true
run_probe "actor_world_state" --probe=actors || true

# A late join must receive the actor that is already connected in its reliable
# world state, not just the background enemies.
LATE_HOLD_LOG="$LOG_DIR/late-hold.log"
timeout 40 "$GODOT_BIN" --headless --path "$ROOT" \
  res://tests/net/wss_client_probe.tscn -- \
  --url="$URL" --tls-unsafe --probe=hold --hold-seconds=5 \
  >"$LATE_HOLD_LOG" 2>&1 &
LATE_HOLD_PID=$!
LATE_HOLD_DEADLINE=$((SECONDS + 20))
while (( SECONDS < LATE_HOLD_DEADLINE )); do
  grep -q '^CLIENT JOINED ' "$LATE_HOLD_LOG" 2>/dev/null && break
  sleep 0.1
done
if grep -q '^CLIENT JOINED ' "$LATE_HOLD_LOG" 2>/dev/null; then
  run_probe "late_join_world_state" \
    --probe=late-join --expect-existing-players=1 || true
else
  fail "late_join_holder_joins"
fi

# Never block forever on a holder that failed to finish. Bounded wait, then
# kill so a failed join cannot keep a character slot occupied.
LATE_HOLD_WAIT_DEADLINE=$((SECONDS + 15))
while kill -0 "$LATE_HOLD_PID" 2>/dev/null \
  && (( SECONDS < LATE_HOLD_WAIT_DEADLINE )); do
  sleep 0.1
done
if kill -0 "$LATE_HOLD_PID" 2>/dev/null; then
  kill "$LATE_HOLD_PID" 2>/dev/null || true
  wait "$LATE_HOLD_PID" 2>/dev/null || true
  fail "late_join_holder_client (timed out)"
  tail -n 30 "$LATE_HOLD_LOG" 2>/dev/null || true
elif wait "$LATE_HOLD_PID" && grep -q 'CLIENT PROBE: PASS' "$LATE_HOLD_LOG"; then
  pass "late_join_holder_client"
else
  fail "late_join_holder_client"
  tail -n 30 "$LATE_HOLD_LOG" 2>/dev/null || true
fi
LATE_HOLD_PID=""

# A real enemy can be fought over WSS: the probe walks to the nearest enemy,
# swings, and checks the server's damage and the enemy's windup telegraph.
run_probe "enemy_can_be_fought" --probe=fight --hold-seconds=25 || true

run_probe "handshake_timeout" --probe=timeout || true
run_probe "message_size_limit" --probe=oversize || true
run_probe "input_rate_limit" --probe=input-rate || true

HOLD_LOGS=()
HOLD_PIDS=()
for index in 1 2 3 4; do
  hold_log="$LOG_DIR/hold-$index.log"
  timeout 40 "$GODOT_BIN" --headless --path "$ROOT" \
    res://tests/net/wss_client_probe.tscn -- \
    --url="$URL" --tls-unsafe --probe=hold --hold-seconds=5 \
    >"$hold_log" 2>&1 &
  HOLD_LOGS+=("$hold_log")
  HOLD_PIDS+=("$!")
done

HOLD_DEADLINE=$((SECONDS + 30))
HOLD_JOINED=0
while (( SECONDS < HOLD_DEADLINE )); do
  HOLD_JOINED=0
  for hold_log in "${HOLD_LOGS[@]}"; do
    grep -q '^CLIENT JOINED ' "$hold_log" 2>/dev/null && HOLD_JOINED=$((HOLD_JOINED + 1))
  done
  (( HOLD_JOINED == 4 )) && break
  sleep 0.1
done

if (( HOLD_JOINED == 4 )); then
  pass "four_active_characters"
else
  fail "four_active_characters (joined $HOLD_JOINED of 4)"
fi

run_probe "server_full_fifth_connection" --probe=full || true

HOLD_OK=1
for index in "${!HOLD_PIDS[@]}"; do
  hold_log="${HOLD_LOGS[$index]}"
  if wait "${HOLD_PIDS[$index]}" && grep -q 'CLIENT PROBE: PASS' "$hold_log"; then
    :
  else
    HOLD_OK=0
    fail "hold_client_$((index + 1))"
    tail -n 30 "$hold_log" 2>/dev/null || true
  fi
done
if (( HOLD_OK == 1 )); then
  pass "sustained_30hz_input"
fi

LEAVE_DEADLINE=$((SECONDS + 10))
while (( SECONDS < LEAVE_DEADLINE )); do
  JOINS="$(grep -c '^SERVER JOIN ' "$SERVER_LOG" || true)"
  LEAVES="$(grep -c '^SERVER LEAVE ' "$SERVER_LOG" || true)"
  (( JOINS == LEAVES )) && break
  sleep 0.1
done

if kill -0 "$SERVER_PID" 2>/dev/null; then
  pass "server_alive_after_disconnects"
else
  fail "server_alive_after_disconnects"
fi

# Every disconnected character keeps its slot for the ten-second reconnect
# grace. Wait for every reservation logged so far to expire before proving a
# fresh entry can take a released slot.
RESERVED="$(grep -c '^SERVER LEAVE .*"reserved":true' "$SERVER_LOG" || true)"
EXPIRE_DEADLINE=$((SECONDS + 16))
EXPIRES=0
while (( SECONDS < EXPIRE_DEADLINE )); do
  EXPIRES="$(grep -c '^SERVER RECONNECT EXPIRE ' "$SERVER_LOG" || true)"
  (( EXPIRES >= RESERVED )) && break
  sleep 0.1
done
if (( EXPIRES >= RESERVED )); then
  pass "disconnect_grace_reservations_expire"
else
  fail "disconnect_grace_reservations_expire (expired $EXPIRES of $RESERVED)"
fi

run_probe "rejoin_after_all_disconnect" --probe=reconnect || true

# --- Synchronized server/client content reload (#107) ----------------------
# Two real clients negotiate one compatible pack, activate it at the same
# boundary, then stay on it while the deploy pointer names a protocol-2 pack.
write_content_state() {
  local version="$1"
  local pack_path="$2"
  cat > "$CONTENT_STATE.tmp" <<EOF
{
  "schema_version": 1,
  "sequence": 1,
  "active": {
    "branch": "main",
    "version": "$version",
    "commit": "0123456789abcdef0123456789abcdef01234567",
    "path": "$pack_path",
    "valid": true
  }
}
EOF
  mv "$CONTENT_STATE.tmp" "$CONTENT_STATE"
}

CONTENT_LOGS=()
CONTENT_PIDS=()
for index in 1 2; do
  content_log="$LOG_DIR/content-client-$index.log"
  timeout 45 "$GODOT_BIN" --headless --path "$ROOT" \
    res://tests/net/wss_client_probe.tscn -- \
    --url="$URL" --tls-unsafe --probe=content \
    --expect-content-version=1.11.0 --hold-seconds=10 \
    >"$content_log" 2>&1 &
  CONTENT_LOGS+=("$content_log")
  CONTENT_PIDS+=("$!")
done

CONTENT_JOIN_DEADLINE=$((SECONDS + 25))
CONTENT_JOINED=0
while (( SECONDS < CONTENT_JOIN_DEADLINE )); do
  CONTENT_JOINED=0
  for content_log in "${CONTENT_LOGS[@]}"; do
    grep -q '^CLIENT JOINED ' "$content_log" 2>/dev/null \
      && CONTENT_JOINED=$((CONTENT_JOINED + 1))
  done
  (( CONTENT_JOINED == 2 )) && break
  sleep 0.1
done
if (( CONTENT_JOINED == 2 )); then
  pass "content_two_clients_join"
else
  fail "content_two_clients_join (joined $CONTENT_JOINED of 2)"
fi

write_content_state "1.11.0" "$CONTENT_RELOAD_DIR/pack-valid"
CONTENT_ACTIVE_DEADLINE=$((SECONDS + 25))
CONTENT_ACTIVE=0
while (( SECONDS < CONTENT_ACTIVE_DEADLINE )); do
  CONTENT_ACTIVE=0
  for content_log in "${CONTENT_LOGS[@]}"; do
    grep -q '"version":"1.11.0"' "$content_log" 2>/dev/null \
      && grep -q '^CONTENT ACTIVE ' "$content_log" 2>/dev/null \
      && CONTENT_ACTIVE=$((CONTENT_ACTIVE + 1))
  done
  (( CONTENT_ACTIVE == 2 )) && break
  sleep 0.1
done
if (( CONTENT_ACTIVE == 2 )); then
  pass "content_version_agreement_and_reload"
else
  fail "content_version_agreement_and_reload (activated $CONTENT_ACTIVE of 2)"
fi
if grep -q '^SERVER CONTENT ACTIVE .*"version":"1.11.0"' "$SERVER_LOG"; then
  pass "server_activates_negotiated_content"
else
  fail "server_activates_negotiated_content"
fi
if grep -q '^SERVER CONTENT OFFER .*"version":"1.11.0"' "$SERVER_LOG"; then
  pass "server_distributes_content_pack"
else
  fail "server_distributes_content_pack"
fi

write_content_state "2.0.0" "$CONTENT_RELOAD_DIR/pack-incompatible"
CONTENT_STAGE_DEADLINE=$((SECONDS + 15))
while (( SECONDS < CONTENT_STAGE_DEADLINE )); do
  grep -q '^SERVER CONTENT STAGED .*"outcome":"incompatible"' \
    "$SERVER_LOG" 2>/dev/null && break
  sleep 0.1
done
if grep -q '^SERVER CONTENT STAGED .*"outcome":"incompatible"' "$SERVER_LOG"; then
  pass "incompatible_pack_stays_staged"
else
  fail "incompatible_pack_stays_staged"
fi
sleep 0.5
CONTENT_ALIVE=1
for index in "${!CONTENT_PIDS[@]}"; do
  if ! kill -0 "${CONTENT_PIDS[$index]}" 2>/dev/null; then
    CONTENT_ALIVE=0
  fi
done
if (( CONTENT_ALIVE == 1 )); then
  pass "content_mismatch_keeps_clients_connected"
else
  fail "content_mismatch_keeps_clients_connected"
fi

CONTENT_OK=1
for index in "${!CONTENT_PIDS[@]}"; do
  content_log="${CONTENT_LOGS[$index]}"
  if wait "${CONTENT_PIDS[$index]}" && grep -q 'CLIENT PROBE: PASS' "$content_log"; then
    :
  else
    CONTENT_OK=0
    fail "content_client_$((index + 1))"
    tail -n 40 "$content_log" 2>/dev/null || true
  fi
  if grep -q '^CONTENT ACTIVE .*"version":"2.0.0"' "$content_log"; then
    CONTENT_OK=0
    fail "content_client_$((index + 1))_activated_incompatible"
  fi
done
if (( CONTENT_OK == 1 )); then
  pass "content_two_client_mismatch_handling"
fi
CONTENT_PIDS=()

CLIENT_APP_LOG="$LOG_DIR/client-mode.log"
"$GODOT_BIN" --headless --path "$ROOT" -- \
  --client --connect="$URL" --tls-unsafe \
  >"$CLIENT_APP_LOG" 2>&1 &
CLIENT_APP_PID=$!
CLIENT_APP_DEADLINE=$((SECONDS + 20))
while (( SECONDS < CLIENT_APP_DEADLINE )); do
  grep -q '^CLIENT ONLINE' "$CLIENT_APP_LOG" 2>/dev/null && break
  if ! kill -0 "$CLIENT_APP_PID" 2>/dev/null; then
    break
  fi
  sleep 0.1
done
if grep -q '^CLIENT ONLINE' "$CLIENT_APP_LOG"; then
  pass "client_mode_joins_over_wss"
else
  fail "client_mode_joins_over_wss"
  tail -n 40 "$CLIENT_APP_LOG" 2>/dev/null || true
fi
kill "$CLIENT_APP_PID" 2>/dev/null || true
wait "$CLIENT_APP_PID" 2>/dev/null || true

if grep -qE 'SCRIPT ERROR:|^ERROR:' "$SERVER_LOG"; then
  fail "server_log_clean"
else
  pass "server_log_clean"
fi

kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
SERVER_PID=""

finish
