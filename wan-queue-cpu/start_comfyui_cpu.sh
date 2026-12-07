#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Start ComfyUI on Ubuntu CPU-Only (No GPU)
#
# Usage:
#   bash start_comfyui_cpu.sh                  # foreground (recommended in tmux)
#   bash start_comfyui_cpu.sh --daemon         # background with PID & log file
#   bash start_comfyui_cpu.sh --fp32 --daemon  # add --force-fp32 if CPU hits dtype/NaN issues
#   bash start_comfyui_cpu.sh --threads 8      # set explicit CPU thread count
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMFY_DIR="${COMFY_DIR:-$SCRIPT_DIR/ComfyUI}"
OUTPUT_DIR="${OUTPUT_DIR:-$COMFY_DIR/output}"
VENV_DIR="${VENV_DIR:-$SCRIPT_DIR/.venv}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-8188}"
NICE_LEVEL="${NICE_LEVEL:-10}"
DAEMON_MODE=0
PRECISION_FLAGS=()
EXTRA_ARGS=()

# Default CPU threads: leave 1 core free for SSH/OS when host has >= 4 cores
TOTAL_CORES="$(nproc 2>/dev/null || echo 1)"
if [[ "$TOTAL_CORES" -ge 4 ]]; then
  CPU_THREADS="${CPU_THREADS:-$((TOTAL_CORES - 1))}"
else
  CPU_THREADS="${CPU_THREADS:-$TOTAL_CORES}"
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --daemon)
      DAEMON_MODE=1
      shift
      ;;
    --listen)
      HOST="$2"
      shift 2
      ;;
    --port)
      PORT="$2"
      shift 2
      ;;
    --threads)
      CPU_THREADS="$2"
      shift 2
      ;;
    --fp32)
      PRECISION_FLAGS+=("--force-fp32")
      shift
      ;;
    --bf16)
      PRECISION_FLAGS+=("--bf16-unet" "--bf16-vae" "--bf16-text-enc")
      shift
      ;;
    -h|--help)
      sed -n '4,12p' "$0"
      exit 0
      ;;
    *)
      EXTRA_ARGS+=("$1")
      shift
      ;;
  esac
done

PYTHON_BIN="${PYTHON_BIN:-}"
if [[ -z "$PYTHON_BIN" ]]; then
  if [[ -x "$VENV_DIR/bin/python" ]]; then
    PYTHON_BIN="$VENV_DIR/bin/python"
  else
    PYTHON_BIN="$(command -v python3)"
  fi
fi

if [[ ! -f "$COMFY_DIR/main.py" ]]; then
  echo "[ERROR] ComfyUI not found at $COMFY_DIR. Run deploy_ubuntu_cpu.sh or set COMFY_DIR." >&2
  exit 1
fi

mkdir -p "$OUTPUT_DIR" "$SCRIPT_DIR/logs"

# CPU-only environment tuning for Ubuntu Linux
export CUDA_VISIBLE_DEVICES=""
export OMP_NUM_THREADS="$CPU_THREADS"
export MKL_NUM_THREADS="$CPU_THREADS"
export OPENBLAS_NUM_THREADS="$CPU_THREADS"
export NUMEXPR_NUM_THREADS="$CPU_THREADS"
export TORCH_NUM_THREADS="$CPU_THREADS"
export MALLOC_ARENA_MAX=2
export PYTHONUNBUFFERED=1

CMD=(
  nice -n "$NICE_LEVEL"
  "$PYTHON_BIN" main.py
  --cpu
  --cache-none
  --listen "$HOST"
  --port "$PORT"
  --enable-manager
  --output-directory "$OUTPUT_DIR"
)
if [[ ${#PRECISION_FLAGS[@]} -gt 0 ]]; then
  CMD+=("${PRECISION_FLAGS[@]}")
fi
if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
  CMD+=("${EXTRA_ARGS[@]}")
fi

echo "Starting ComfyUI in Ubuntu CPU-only mode:"
echo "  COMFY_DIR : $COMFY_DIR"
echo "  PYTHON    : $PYTHON_BIN"
echo "  ENDPOINT  : http://${HOST}:${PORT}"
echo "  THREADS   : ${CPU_THREADS}/${TOTAL_CORES} (nice=${NICE_LEVEL}, MALLOC_ARENA_MAX=2)"

if [[ "$DAEMON_MODE" -eq 1 ]]; then
  PID_FILE="$SCRIPT_DIR/comfyui_cpu.pid"
  LOG_FILE="$SCRIPT_DIR/logs/comfyui_cpu.log"
  if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
    echo "[INFO] ComfyUI CPU daemon is already running (PID=$(cat "$PID_FILE"))."
    exit 0
  fi
  cd "$COMFY_DIR"
  nohup "${CMD[@]}" > "$LOG_FILE" 2>&1 &
  COMFY_PID=$!
  echo "$COMFY_PID" > "$PID_FILE"
  echo "Waiting for ComfyUI API (http://127.0.0.1:${PORT}/system_stats)..."
  for _ in $(seq 1 180); do
    if ! kill -0 "$COMFY_PID" 2>/dev/null; then
      echo "[ERROR] ComfyUI exited unexpectedly. Last log lines:" >&2
      tail -n 40 "$LOG_FILE" >&2 || true
      rm -f "$PID_FILE"
      exit 1
    fi
    if curl -sf "http://127.0.0.1:${PORT}/system_stats" >/dev/null 2>&1; then
      echo "[OK] ComfyUI CPU API is ready! (PID=$COMFY_PID, log=$LOG_FILE)"
      exit 0
    fi
    sleep 1
  done
  echo "[WARN] ComfyUI did not respond within 180s (PID=$COMFY_PID). Check $LOG_FILE."
  exit 1
fi

cd "$COMFY_DIR"
exec "${CMD[@]}"
