#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Run Wan Queue Runner (Ubuntu CPU Edition)
#
# Usage:
#   bash run_queue_cpu.sh                         # foreground (use inside tmux)
#   bash run_queue_cpu.sh --dry-run               # verify API, nodes, RAM, plan
#   bash run_queue_cpu.sh --background            # detach with nohup -> logs/runner_stdout.log
#   bash run_queue_cpu.sh --no-reactor --frames 17 --megapixels 0.20
#   bash run_queue_cpu.sh --retry-failed
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV_DIR="${VENV_DIR:-$SCRIPT_DIR/.venv}"
BG_MODE=0
PASS_ARGS=()

for arg in "$@"; do
  if [[ "$arg" == "--background" ]]; then
    BG_MODE=1
  else
    PASS_ARGS+=("$arg")
  fi
done

PYTHON_BIN="${PYTHON_BIN:-}"
if [[ -z "$PYTHON_BIN" ]]; then
  if [[ -x "$VENV_DIR/bin/python" ]]; then
    PYTHON_BIN="$VENV_DIR/bin/python"
  else
    PYTHON_BIN="$(command -v python3)"
  fi
fi

export MALLOC_ARENA_MAX=2
export PYTHONUNBUFFERED=1

cd "$SCRIPT_DIR"
mkdir -p "$SCRIPT_DIR/logs"

if [[ "$BG_MODE" -eq 1 ]]; then
  LOG_FILE="$SCRIPT_DIR/logs/runner_stdout.log"
  PID_FILE="$SCRIPT_DIR/runner_cpu.pid"
  nohup "$PYTHON_BIN" "$SCRIPT_DIR/wan_queue_runner_cpu.py" ${PASS_ARGS[@]+"${PASS_ARGS[@]}"} >> "$LOG_FILE" 2>&1 &
  RPID=$!
  echo "$RPID" > "$PID_FILE"
  echo "[OK] Started wan_queue_runner_cpu.py in background (PID=$RPID)"
  echo "     Follow logs: tail -f $SCRIPT_DIR/logs/queue_cpu.log"
  exit 0
fi

exec "$PYTHON_BIN" "$SCRIPT_DIR/wan_queue_runner_cpu.py" ${PASS_ARGS[@]+"${PASS_ARGS[@]}"}
