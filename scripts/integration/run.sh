#!/usr/bin/env bash
# Full-stack integration suite runner.
#
# Reads scripts/integration/scenarios.txt (TAB-separated), runs each named scenario through its
# public interface (real WSS/HTTPS/SQLite/filesystem/processes), writes one log
# per scenario, prints a PASS/FAIL summary, and exits nonzero on any failure.
#
# Usage:
#   ./scripts/integration/run.sh                     # every scenario
#   ./scripts/integration/run.sh --list              # names and descriptions
#   ./scripts/integration/run.sh --category net      # one CI matrix slice
#   ./scripts/integration/run.sh --filter content    # regex on scenario name
#   ./scripts/integration/run.sh --jobs 2            # run up to two at once
#
# Environment:
#   GODOT_BIN             Godot 4.7.2 binary (default: godot on PATH)
#   INTEGRATION_MANIFEST  alternate manifest path
#   INTEGRATION_LOG_DIR   alternate log directory
#
# Scenarios are independent. Run them concurrently only when their Godot
# user:// caches cannot collide; the CI matrix parallelizes categories on
# separate runners and keeps a single job sequential.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
MANIFEST="${INTEGRATION_MANIFEST:-$SCRIPT_DIR/scenarios.txt}"

CATEGORY=""
FILTER=""
JOBS=1
LIST_ONLY=0

usage() {
  sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while (( $# > 0 )); do
  case "$1" in
    --category)
      CATEGORY="${2:-}"
      shift 2
      ;;
    --filter)
      FILTER="${2:-}"
      shift 2
      ;;
    --jobs)
      JOBS="${2:-}"
      shift 2
      ;;
    --list)
      LIST_ONLY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "run.sh: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if ! [[ "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
  echo "run.sh: --jobs must be a positive integer" >&2
  exit 2
fi

if [[ ! -f "$MANIFEST" ]]; then
  echo "run.sh: manifest not found: $MANIFEST" >&2
  exit 2
fi

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

CATEGORIES=()
NAMES=()
TIMEOUTS=()
WORKDIRS=()
COMMANDS=()
DESCRIPTIONS=()

line_number=0
while IFS=$'\t' read -r category name timeout workdir command description; do
  line_number=$((line_number + 1))
  category="$(trim "$category")"
  [[ -z "$category" || "$category" == \#* ]] && continue
  name="$(trim "$name")"
  timeout="$(trim "$timeout")"
  workdir="$(trim "$workdir")"
  command="$(trim "$command")"
  description="$(trim "$description")"
  if [[ -z "$name" || -z "$timeout" || -z "$workdir" || -z "$command" ]]; then
    echo "run.sh: manifest line $line_number is incomplete" >&2
    exit 2
  fi
  if [[ ! "$name" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "run.sh: manifest line $line_number has an unsafe scenario name: $name" >&2
    exit 2
  fi
  if [[ ! "$timeout" =~ ^[0-9]+s?$ ]]; then
    echo "run.sh: manifest line $line_number has an invalid timeout: $timeout" >&2
    exit 2
  fi
  CATEGORIES+=("$category")
  NAMES+=("$name")
  TIMEOUTS+=("$timeout")
  WORKDIRS+=("$workdir")
  COMMANDS+=("$command")
  DESCRIPTIONS+=("$description")
done < "$MANIFEST"

SELECTED=()
for index in "${!NAMES[@]}"; do
  if [[ -n "$CATEGORY" && "${CATEGORIES[$index]}" != "$CATEGORY" ]]; then
    continue
  fi
  if [[ -n "$FILTER" ]] && ! [[ "${NAMES[$index]}" =~ $FILTER ]]; then
    continue
  fi
  SELECTED+=("$index")
done

if (( ${#SELECTED[@]} == 0 )); then
  echo "run.sh: no scenarios match category='$CATEGORY' filter='$FILTER'" >&2
  echo "Categories: $(printf '%s\n' "${CATEGORIES[@]}" | sort -u | tr '\n' ' ')" >&2
  exit 2
fi

if (( LIST_ONLY == 1 )); then
  printf '%-12s %-44s %-7s %s\n' "CATEGORY" "SCENARIO" "TIMEOUT" "DESCRIPTION"
  for index in "${SELECTED[@]}"; do
    printf '%-12s %-44s %-7s %s\n' \
      "${CATEGORIES[$index]}" "${NAMES[$index]}" "${TIMEOUTS[$index]}" "${DESCRIPTIONS[$index]}"
  done
  exit 0
fi

for tool in bash go timeout git; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "run.sh: required tool is not installed: $tool" >&2
    exit 2
  fi
done

GODOT_BIN="${GODOT_BIN:-godot}"
if [[ "$GODOT_BIN" == */* ]]; then
  if [[ ! -x "$GODOT_BIN" ]]; then
    echo "run.sh: GODOT_BIN is not executable: $GODOT_BIN" >&2
    exit 2
  fi
  GODOT_BIN="$(cd "$(dirname "$GODOT_BIN")" && pwd)/$(basename "$GODOT_BIN")"
else
  resolved="$(command -v "$GODOT_BIN" 2>/dev/null || true)"
  if [[ -z "$resolved" ]]; then
    echo "run.sh: Godot is not installed; set GODOT_BIN (see docs/INTEGRATION.md)" >&2
    exit 2
  fi
  GODOT_BIN="$resolved"
fi
export GODOT_BIN
export ROOT

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
LOG_DIR="${INTEGRATION_LOG_DIR:-$ROOT/build/integration/$STAMP}"
if [[ "$LOG_DIR" != /* ]]; then
  LOG_DIR="$ROOT/$LOG_DIR"
fi
mkdir -p "$LOG_DIR"
export INTEGRATION_LOG_DIR="$LOG_DIR"

STARTED_NS="$(date +%s%N)"

run_one() {
  local index="$1"
  local name="${NAMES[$index]}"
  local workdir="${WORKDIRS[$index]}"
  local log="$LOG_DIR/$name.log"
  local status_file="$LOG_DIR/$name.status"
  local scenario_start
  scenario_start="$(date +%s%N)"

  {
    printf 'scenario: %s\n' "$name"
    printf 'category: %s\n' "${CATEGORIES[$index]}"
    printf 'workdir: %s\n' "$workdir"
    printf 'command: %s\n' "${COMMANDS[$index]}"
    printf 'started: %s\n\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$log"

  (
    cd "$ROOT/$workdir" || exit 97
    timeout --signal=TERM --kill-after=15s "${TIMEOUTS[$index]}" \
      bash -c "${COMMANDS[$index]}"
  ) >> "$log" 2>&1
  local code=$?
  local scenario_end
  scenario_end="$(date +%s%N)"
  local duration_ms=$(( (scenario_end - scenario_start) / 1000000 ))

  {
    printf '\nfinished: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'exit_code: %s\n' "$code"
    printf 'duration_ms: %s\n' "$duration_ms"
  } >> "$log"

  printf '%s|%s|%s\n' "$code" "$duration_ms" "$scenario_start" > "$status_file"
  if (( code == 0 )); then
    printf 'PASS %-48s %8.1fs\n' "$name" "$(awk -v ms="$duration_ms" 'BEGIN { print ms/1000 }')"
  elif (( code == 124 || code == 137 )); then
    printf 'FAIL %-48s %8.1fs (timeout after %s)\n' \
      "$name" "$(awk -v ms="$duration_ms" 'BEGIN { print ms/1000 }')" "${TIMEOUTS[$index]}"
  else
    printf 'FAIL %-48s %8.1fs (exit %s)\n' \
      "$name" "$(awk -v ms="$duration_ms" 'BEGIN { print ms/1000 }')" "$code"
  fi
}

echo "Integration suite: ${#SELECTED[@]} scenario(s)"
echo "Repository: $ROOT"
echo "Godot:      $GODOT_BIN"
echo "Logs:       $LOG_DIR"
if (( JOBS > 1 )); then
  echo "Jobs:       $JOBS"
fi
echo ""

pids=()
for index in "${SELECTED[@]}"; do
  while (( ${#pids[@]} >= JOBS )); do
    wait "${pids[0]}" 2>/dev/null || true
    pids=("${pids[@]:1}")
  done
  printf 'RUN  %-48s %s\n' "${NAMES[$index]}" "${CATEGORIES[$index]}"
  run_one "$index" &
  pids+=("$!")
done
for pid in "${pids[@]}"; do
  wait "$pid" 2>/dev/null || true
done

ENDED_NS="$(date +%s%N)"
TOTAL_MS=$(( (ENDED_NS - STARTED_NS) / 1000000 ))

PASSED=0
FAILED=0
FAILED_NAMES=()
printf '\nSummary\n'
printf '%-4s %-44s %-12s %10s\n' "RESULT" "SCENARIO" "CATEGORY" "TIME"
for index in "${SELECTED[@]}"; do
  name="${NAMES[$index]}"
  status_file="$LOG_DIR/$name.status"
  code=1
  duration_ms=0
  if [[ -f "$status_file" ]]; then
    IFS='|' read -r code duration_ms _ < "$status_file"
  fi
  if [[ "$code" == "0" ]]; then
    PASSED=$((PASSED + 1))
    result="PASS"
  else
    FAILED=$((FAILED + 1))
    FAILED_NAMES+=("$name")
    result="FAIL"
  fi
  printf '%-4s %-44s %-12s %8.1fs\n' \
    "$result" "$name" "${CATEGORIES[$index]}" \
    "$(awk -v ms="$duration_ms" 'BEGIN { print ms/1000 }')"
done

if (( FAILED > 0 )); then
  echo ""
  for name in "${FAILED_NAMES[@]}"; do
    echo "--- $name (last 40 log lines) ---"
    tail -n 40 "$LOG_DIR/$name.log" 2>/dev/null || true
    echo ""
  done
fi

printf '\nTOTAL: %d passed, %d failed, %.1fs wall clock\n' \
  "$PASSED" "$FAILED" "$(awk -v ms="$TOTAL_MS" 'BEGIN { print ms/1000 }')"
echo "Logs: $LOG_DIR"

if (( FAILED > 0 )); then
  echo "INTEGRATION SUITE: FAIL"
  exit 1
fi
echo "INTEGRATION SUITE: PASS"
exit 0
