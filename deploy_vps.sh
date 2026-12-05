#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# ComfyUI + wan-queue Auto-Deploy Script for Linux VPS / Cloud GPU
# Workflow: wan2_2_14B_i2v_facelock_3s_480p_16fps_optimized_face_ref.json
# Features:
#   - Installs latest ComfyUI
#   - Installs ComfyUI-Manager via: pip install -U --pre comfyui-manager
#   - Installs ComfyUI-ReActor + dependencies (onnxruntime-gpu)
#   - Downloads all required Wan 2.2 14B models, LoRAs, and ReActor face models
#   - Pre-loads workflow JSON into ComfyUI/user/default/workflows/
#   - Deploys wan-queue (sequential API queue runner with last-frame chaining & FaceLock)
#   - Creates start_comfyui.sh (--enable-manager, --tunnel, --daemon) and run_queue.sh
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMFY_DIR="${COMFY_DIR:-$SCRIPT_DIR/ComfyUI}"
OUTPUT_DIR="${OUTPUT_DIR:-$COMFY_DIR/output}"
WAN_QUEUE_DIR="${WAN_QUEUE_DIR:-$SCRIPT_DIR/wan-queue}"
PORT="${PORT:-8188}"
VENV_DIR="${VENV_DIR:-$SCRIPT_DIR/.venv}"
USE_VENV="${USE_VENV:-auto}"   # auto | 1 | 0

echo "============================================================"
echo "  ComfyUI VIP + wan-queue Deploy — Wan 2.2 14B FaceLock"
echo "============================================================"
echo "COMFY_DIR     : $COMFY_DIR"
echo "OUTPUT_DIR    : $OUTPUT_DIR"
echo "WAN_QUEUE_DIR : $WAN_QUEUE_DIR"
echo "PORT          : $PORT"
echo ""

# 1. System packages (aria2, ffmpeg, git, curl, unzip)
if command -v apt-get >/dev/null 2>&1; then
  SUDO=""
  if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  fi
  if [ "$(id -u)" -eq 0 ] || [ -n "$SUDO" ]; then
    echo "[1/7] Installing system tools (git, curl, aria2, ffmpeg, unzip, libgl1)..."
    $SUDO apt-get update -qq || true
    $SUDO apt-get install -y -qq git curl wget aria2 ffmpeg unzip libgl1 libglib2.0-0 || true
  fi
fi

# 2. Python environment selection
PYTHON_BIN="python3"
if [ "$USE_VENV" = "auto" ]; then
  if python3 -c "import torch; assert torch.cuda.is_available()" >/dev/null 2>&1; then
    echo "[2/7] Using existing CUDA-enabled Python environment ($(which python3))."
  else
    USE_VENV="1"
  fi
fi

if [ "$USE_VENV" = "1" ]; then
  echo "[2/7] Creating/activating virtual environment at $VENV_DIR..."
  if [ ! -d "$VENV_DIR" ]; then
    python3 -m venv "$VENV_DIR"
  fi
  # shellcheck disable=SC1091
  source "$VENV_DIR/bin/activate"
  PYTHON_BIN="$(which python)"
  "$PYTHON_BIN" -m pip install -q --upgrade pip
  if ! "$PYTHON_BIN" -c "import torch" >/dev/null 2>&1; then
    echo "Installing PyTorch (CUDA 12.4)..."
    "$PYTHON_BIN" -m pip install torch torchvision torchaudio --extra-index-url https://download.pytorch.org/whl/cu124
  fi
fi

# 3. Clone / Update ComfyUI
echo "[3/7] Installing / updating ComfyUI..."
if [ ! -d "$COMFY_DIR/.git" ]; then
  git clone --depth 1 https://github.com/comfyanonymous/ComfyUI.git "$COMFY_DIR"
else
  git -C "$COMFY_DIR" pull --ff-only || true
fi

"$PYTHON_BIN" -m pip install -r "$COMFY_DIR/requirements.txt"

# Install ComfyUI-Manager (new pip package + --enable-manager)
echo "[3.5/7] Installing ComfyUI-Manager (pip install -U --pre comfyui-manager)..."
if [ -d "$COMFY_DIR/custom_nodes/ComfyUI-Manager" ]; then
  echo "Removing legacy custom_nodes/ComfyUI-Manager to avoid conflicts..."
  rm -rf "$COMFY_DIR/custom_nodes/ComfyUI-Manager"
fi
"$PYTHON_BIN" -m pip install -U --pre comfyui-manager

# 4. Install ComfyUI-ReActor custom node
echo "[4/7] Installing ComfyUI-ReActor custom node..."
REACTOR_DIR="$COMFY_DIR/custom_nodes/ComfyUI-ReActor"
if [ ! -d "$REACTOR_DIR/.git" ]; then
  git clone --depth 1 https://github.com/Gourieff/ComfyUI-ReActor.git "$REACTOR_DIR"
else
  git -C "$REACTOR_DIR" pull --ff-only || true
fi
"$PYTHON_BIN" "$REACTOR_DIR/install.py" || {
  echo "[WARN] ReActor install.py returned non-zero; installing requirements manually..."
  "$PYTHON_BIN" -m pip install -r "$REACTOR_DIR/requirements.txt"
  "$PYTHON_BIN" -m pip install -U onnxruntime-gpu
}

# 5. Copy workflow JSON into ComfyUI default workflows directory
WORKFLOW_NAME="wan2_2_14B_i2v_facelock_3s_480p_16fps_optimized_face_ref.json"
WORKFLOW_DEST_DIR="$COMFY_DIR/user/default/workflows"
mkdir -p "$WORKFLOW_DEST_DIR" "$OUTPUT_DIR"
if [ -f "$SCRIPT_DIR/$WORKFLOW_NAME" ]; then
  cp -f "$SCRIPT_DIR/$WORKFLOW_NAME" "$WORKFLOW_DEST_DIR/$WORKFLOW_NAME"
  echo "[5/7] Installed workflow -> $WORKFLOW_DEST_DIR/$WORKFLOW_NAME"
else
  echo "[5/7] Note: $WORKFLOW_NAME not found in $SCRIPT_DIR; you can import it in ComfyUI UI."
fi

# 6. Deploy wan-queue (ComfyUI API sequential queue runner)
echo "[6/7] Setting up wan-queue (ComfyUI API auto-queue)..."
if [ ! -d "$WAN_QUEUE_DIR" ] && [ -f "$SCRIPT_DIR/wan-queue-colab.zip" ]; then
  "$PYTHON_BIN" -c "
import zipfile
from pathlib import Path
with zipfile.ZipFile('$SCRIPT_DIR/wan-queue-colab.zip') as zf:
    for info in zf.infolist():
        if '__pycache__' in info.filename or info.filename.endswith('.pyc'):
            continue
        zf.extract(info, '$SCRIPT_DIR')
"
fi
if [ -f "$WAN_QUEUE_DIR/requirements.txt" ]; then
  "$PYTHON_BIN" -m pip install -q -r "$WAN_QUEUE_DIR/requirements.txt"
  mkdir -p "$WAN_QUEUE_DIR"/{input,prompts,workflows,videos,frames,database,logs,output}
  echo "  [OK] wan-queue ready at $WAN_QUEUE_DIR"
else
  "$PYTHON_BIN" -m pip install -q "requests>=2.31.0"
  echo "  [WARN] wan-queue directory not found at $WAN_QUEUE_DIR"
fi

# 7. Download all required models & LoRAs
echo "[7/7] Downloading Wan 2.2 14B models, LoRAs, and ReActor models..."
"$PYTHON_BIN" "$SCRIPT_DIR/download_models.py" --comfy-dir "$COMFY_DIR"

# Install cloudflared binary for optional --tunnel mode
CLOUDFLARED_BIN="$SCRIPT_DIR/cloudflared"
if [ ! -x "$CLOUDFLARED_BIN" ]; then
  echo "Downloading cloudflared (for optional trycloudflare.com tunnel)..."
  curl -sL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64" -o "$CLOUDFLARED_BIN"
  chmod +x "$CLOUDFLARED_BIN"
fi

# Generate ComfyUI launcher script (supports --tunnel and --daemon)
START_SCRIPT="$SCRIPT_DIR/start_comfyui.sh"
cat > "$START_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail

USE_TUNNEL=0
DAEMON_MODE=0
EXTRA_ARGS=()
for arg in "\$@"; do
  if [ "\$arg" = "--tunnel" ]; then
    USE_TUNNEL=1
  elif [ "\$arg" = "--daemon" ]; then
    DAEMON_MODE=1
  else
    EXTRA_ARGS+=("\$arg")
  fi
done

COMFY_DIR="$COMFY_DIR"
OUTPUT_DIR="$OUTPUT_DIR"
PORT="$PORT"
PYTHON_BIN="$PYTHON_BIN"
CLOUDFLARED_BIN="$CLOUDFLARED_BIN"

mkdir -p "\$OUTPUT_DIR"

start_tunnel() {
  echo "Starting trycloudflare.com tunnel for http://127.0.0.1:\$PORT ..."
  rm -f "$SCRIPT_DIR/cloudflared.log"
  nohup "\$CLOUDFLARED_BIN" tunnel --url "http://127.0.0.1:\$PORT" --logfile "$SCRIPT_DIR/cloudflared.log" >/dev/null 2>&1 &
  CF_PID=\$!
  echo "\$CF_PID" > "$SCRIPT_DIR/cloudflared.pid"
  for _ in \$(seq 1 30); do
    URL=\$(grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' "$SCRIPT_DIR/cloudflared.log" 2>/dev/null | head -n 1 || true)
    if [ -n "\$URL" ]; then
      echo "============================================================"
      echo "  ComfyUI Public URL: \$URL"
      echo "============================================================"
      break
    fi
    sleep 1
  done
}

if [ "\$DAEMON_MODE" -eq 1 ]; then
  echo "Launching ComfyUI in background (--daemon, --enable-manager) on port \$PORT..."
  cd "\$COMFY_DIR"
  nohup "\$PYTHON_BIN" main.py \\
    --listen 0.0.0.0 \\
    --port "\$PORT" \\
    --enable-manager \\
    --output-directory "\$OUTPUT_DIR" \\
    "\${EXTRA_ARGS[@]}" > "$SCRIPT_DIR/comfyui.log" 2>&1 &
  COMFY_PID=\$!
  echo "\$COMFY_PID" > "$SCRIPT_DIR/comfyui.pid"
  echo "Waiting for ComfyUI API (http://127.0.0.1:\$PORT/system_stats)..."
  for _ in \$(seq 1 120); do
    if curl -sf "http://127.0.0.1:\$PORT/system_stats" >/dev/null 2>&1; then
      echo "[OK] ComfyUI API is ready! (PID=\$COMFY_PID, log=$SCRIPT_DIR/comfyui.log)"
      break
    fi
    sleep 1
  done
  if [ "\$USE_TUNNEL" -eq 1 ]; then
    start_tunnel
  fi
  exit 0
fi

cleanup() {
  if [ -n "\${CF_PID:-}" ]; then
    kill "\$CF_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

if [ "\$USE_TUNNEL" -eq 1 ]; then
  start_tunnel
fi

echo "Launching ComfyUI with --enable-manager on port \$PORT..."
cd "\$COMFY_DIR"
exec "\$PYTHON_BIN" main.py \\
  --listen 0.0.0.0 \\
  --port "\$PORT" \\
  --enable-manager \\
  --output-directory "\$OUTPUT_DIR" \\
  "\${EXTRA_ARGS[@]}"
EOF
chmod +x "$START_SCRIPT"

# Generate wan-queue runner helper script
QUEUE_SCRIPT="$SCRIPT_DIR/run_queue.sh"
cat > "$QUEUE_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail
cd "$WAN_QUEUE_DIR"
exec "$PYTHON_BIN" queue.py "\$@"
EOF
chmod +x "$QUEUE_SCRIPT"

echo ""
echo "============================================================"
echo "  DEPLOY COMPLETE!"
echo "  1. Start ComfyUI (foreground)          : bash $START_SCRIPT"
echo "  2. Start ComfyUI + trycloudflare       : bash $START_SCRIPT --tunnel"
echo "  3. Start ComfyUI nền để chạy wan-queue : bash $START_SCRIPT --daemon --tunnel"
echo "  4. Put input image at                  : $WAN_QUEUE_DIR/input/character_original.png"
echo "  5. Edit prompts at                     : $WAN_QUEUE_DIR/prompts/scenes.json"
echo "  6. Run auto-queue API                  : bash $QUEUE_SCRIPT"
echo "  7. Check queue status                  : $PYTHON_BIN $WAN_QUEUE_DIR/status.py"
echo "============================================================"
