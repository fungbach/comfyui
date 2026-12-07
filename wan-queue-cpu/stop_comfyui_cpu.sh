#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PID_FILE="$SCRIPT_DIR/comfyui_cpu.pid"

if [[ ! -f "$PID_FILE" ]]; then
  echo "No PID file found at $PID_FILE (ComfyUI CPU daemon may not be running)."
  exit 0
fi

PID="$(cat "$PID_FILE")"
if kill -0 "$PID" 2>/dev/null; then
  echo "Stopping ComfyUI CPU daemon (PID=$PID)..."
  kill -TERM "$PID"
  for _ in $(seq 1 20); do
    if ! kill -0 "$PID" 2>/dev/null; then
      break
    fi
    sleep 1
  done
  if kill -0 "$PID" 2>/dev/null; then
    echo "Force killing PID=$PID..."
    kill -KILL "$PID" || true
  fi
  echo "[OK] Stopped."
else
  echo "Process PID=$PID is not running."
fi
rm -f "$PID_FILE"
