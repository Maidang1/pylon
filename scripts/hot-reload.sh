#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ZIG_DIR="$ROOT_DIR/zig"
PYLON_HOME="${PYLON_HOME:-$HOME/.pylon}"
SOCKET_PATH="${PYLON_SOCK:-$PYLON_HOME/pylond.sock}"
PID_PATH="${SOCKET_PATH}.pid"
DAEMON_BIN="$ZIG_DIR/zig-out/bin/pylond"
CLI_BIN="$ZIG_DIR/zig-out/bin/pylon-agent"
LOG_FILE="${PYLON_DAEMON_LOG:-$PYLON_HOME/pylond.log}"
STATE_DIR="${TMPDIR:-/tmp}/pylon-hot-reload"
CLI_PID_FILE="$STATE_DIR/cli.pid"
RELOAD_FLAG="$STATE_DIR/reload.flag"
WATCHER_PID=""
POLL_INTERVAL="${ZIG_WATCH_INTERVAL:-0.8}"

mkdir -p "$PYLON_HOME" "$STATE_DIR"

log() {
  printf '[hot-reload %s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

usage() {
  cat <<'EOF'
Usage: ./scripts/hot-reload.sh [OPTIONS]

Hot-reload Zig code, restart the background pylond daemon, and refresh the native TUI.

Options:
  --watch   Build Zig, start pylond, watch zig/ for changes, and run native TUI (default)
  --once    Build Zig, restart pylond once, and signal an active hot-reload TUI session
  -h, --help
EOF
}

build_zig() {
  log "Building Zig (pylon-agent + pylond + pylon-tui)..."
  if (cd "$ZIG_DIR" && bash ../scripts/prepare-opentui.sh && zig build); then
    log "Zig build succeeded."
    return 0
  else
    log "Zig build FAILED. Keeping existing daemon/TUI running."
    return 1
  fi
}

stop_daemon() {
  local pids=()

  if [[ -f "$PID_PATH" ]]; then
    local pid
    pid="$(tr -d '[:space:]' < "$PID_PATH" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      pids+=("$pid")
    fi
  fi

  while IFS= read -r pid; do
    [[ -n "$pid" ]] && pids+=("$pid")
  done < <(pgrep -f "pylond.*--socket[= ]${SOCKET_PATH}" 2>/dev/null || true)

  if ((${#pids[@]} > 0)); then
    log "Stopping pylond (PID: ${pids[*]})..."
    kill -TERM "${pids[@]}" 2>/dev/null || true
    for _ in {1..20}; do
      local alive=0
      for pid in "${pids[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then
          alive=1
          break
        fi
      done
      [[ "$alive" -eq 0 ]] && break
      sleep 0.1
    done
    for pid in "${pids[@]}"; do
      if kill -0 "$pid" 2>/dev/null; then
        kill -KILL "$pid" 2>/dev/null || true
      fi
    done
  fi

  rm -f "$SOCKET_PATH" "$PID_PATH"
}

start_daemon() {
  if [[ ! -x "$DAEMON_BIN" ]]; then
    log "Daemon binary not found: $DAEMON_BIN"
    return 1
  fi

  log "Starting background pylond daemon..."
  nohup "$DAEMON_BIN" \
    --socket "$SOCKET_PATH" \
    --home "$PYLON_HOME" \
    --workspace "$ROOT_DIR" \
    >>"$LOG_FILE" 2>&1 &
  local daemon_pid=$!

  for _ in {1..30}; do
    if [[ -S "$SOCKET_PATH" ]]; then
      log "pylond ready (PID: $daemon_pid, socket: $SOCKET_PATH)"
      return 0
    fi
    if ! kill -0 "$daemon_pid" 2>/dev/null; then
      log "pylond exited unexpectedly. Check log: $LOG_FILE"
      return 1
    fi
    sleep 0.1
  done

  log "pylond started (PID: $daemon_pid), waiting for socket timed out. Log: $LOG_FILE"
  return 1
}

restart_daemon() {
  stop_daemon
  start_daemon
}

refresh_tui() {
  if [[ -f "$CLI_PID_FILE" ]]; then
    local cli_pid
    cli_pid="$(tr -d '[:space:]' < "$CLI_PID_FILE" 2>/dev/null || true)"
    if [[ "$cli_pid" =~ ^[0-9]+$ ]] && kill -0 "$cli_pid" 2>/dev/null; then
      log "Refreshing native TUI (PID: $cli_pid)..."
      touch "$RELOAD_FLAG"
      kill -TERM "$cli_pid" 2>/dev/null || true
      return 0
    fi
  fi
  log "No managed native TUI PID found."
}

zig_fingerprint() {
  find "$ZIG_DIR" -maxdepth 4 \
    \( -path "$ZIG_DIR/zig-out" -o -path "$ZIG_DIR/.zig-cache" -o -path "$ZIG_DIR/.cache" \) -prune -o \
    \( -name '*.zig' -o -name 'build.zig.zon' \) -type f -print0 \
    | sort -z \
    | if [[ "$(uname -s)" == "Darwin" ]]; then xargs -0 stat -f '%m:%N'; else xargs -0 stat -c '%Y:%n'; fi \
    | if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi \
    | awk '{print $1}'
}

watch_zig_loop() {
  local last_fp current_fp
  last_fp="$(zig_fingerprint)"
  log "Watching Zig sources in $ZIG_DIR ..."

  while true; do
    sleep "$POLL_INTERVAL"
    current_fp="$(zig_fingerprint)"
    if [[ "$current_fp" != "$last_fp" ]]; then
      last_fp="$current_fp"
      log "Detected Zig file change."
      if build_zig; then
        restart_daemon || true
        refresh_tui
      fi
    fi
  done
}

cleanup() {
  if [[ -n "$WATCHER_PID" ]] && kill -0 "$WATCHER_PID" 2>/dev/null; then
    kill "$WATCHER_PID" 2>/dev/null || true
  fi
  if [[ -f "$CLI_PID_FILE" ]]; then
    local cli_pid
    cli_pid="$(tr -d '[:space:]' < "$CLI_PID_FILE" 2>/dev/null || true)"
    if [[ "$cli_pid" =~ ^[0-9]+$ ]] && kill -0 "$cli_pid" 2>/dev/null; then
      kill -TERM "$cli_pid" 2>/dev/null || true
    fi
    rm -f "$CLI_PID_FILE"
  fi
  rm -f "$RELOAD_FLAG"
}

run_watch_mode() {
  build_zig
  restart_daemon

  trap cleanup EXIT INT TERM

  watch_zig_loop &
  WATCHER_PID=$!

  cd "$ROOT_DIR"
  while true; do
    rm -f "$RELOAD_FLAG"
    "$CLI_BIN" <&0 &
    local cli_pid=$!
    echo "$cli_pid" > "$CLI_PID_FILE"

    set +e
    wait "$cli_pid"
    local exit_code=$?
    set -e

    rm -f "$CLI_PID_FILE"
    if [[ -f "$RELOAD_FLAG" ]]; then
      rm -f "$RELOAD_FLAG"
      log "Restarting native TUI..."
      continue
    fi
    exit "$exit_code"
  done
}

run_once_mode() {
  build_zig
  restart_daemon
  refresh_tui
}

MODE="watch"
case "${1:-}" in
  ""|--watch)
    MODE="watch"
    ;;
  --once|-1)
    MODE="once"
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    usage >&2
    exit 1
    ;;
esac

if [[ "$MODE" == "once" ]]; then
  run_once_mode
else
  run_watch_mode
fi
