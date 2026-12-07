#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Ubuntu CPU-Only (No GPU) Setup for ComfyUI + wan-queue-cpu
#
# Modes:
#   Default (full) : Installs Python venv, PyTorch CPU-only, ComfyUI,
#                    ComfyUI-Manager, optional ReActor (CPU onnxruntime) +
#                    KJNodes (ColorMatch), and downloads models.
#   --runner-only  : Lightweight Ubuntu setup for wan_queue_runner_cpu.py ONLY
#                    (e.g., Ubuntu CPU machine driving a remote ComfyUI API).
#
# Environment overrides:
#   COMFY_DIR         Target ComfyUI path (default: ./ComfyUI)
#   VENV_DIR          Python venv path    (default: ./.venv)
#   INSTALL_REACTOR   1 | 0 (default: 1 — uses CPU onnxruntime, NOT gpu)
#   INSTALL_KJNODES   1 | 0 (default: 1 — provides ColorMatch)
#   SKIP_MODELS       1 | 0 (default: 0 — set 1 to skip ~37 GiB download)
#   HF_TOKEN          Optional HuggingFace token
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
COMFY_DIR="${COMFY_DIR:-$SCRIPT_DIR/ComfyUI}"
VENV_DIR="${VENV_DIR:-$SCRIPT_DIR/.venv}"
INSTALL_REACTOR="${INSTALL_REACTOR:-1}"
INSTALL_KJNODES="${INSTALL_KJNODES:-1}"
SKIP_MODELS="${SKIP_MODELS:-0}"
RUNNER_ONLY=0

for arg in "$@"; do
  case "$arg" in
    --runner-only) RUNNER_ONLY=1 ;;
    --skip-models) SKIP_MODELS=1 ;;
    --no-reactor)  INSTALL_REACTOR=0 ;;
    --no-kjnodes)  INSTALL_KJNODES=0 ;;
    -h|--help)
      sed -n '4,22p' "$0"
      exit 0
      ;;
    *)
      echo "[ERROR] Unknown argument: $arg" >&2
      exit 1
      ;;
  esac
done

echo "============================================================"
echo "  Ubuntu CPU-Only Setup — Wan 2.2 Queue Runner (No GPU)"
echo "============================================================"
echo "Mode            : $([[ "$RUNNER_ONLY" -eq 1 ]] && echo "Runner-Only (lightweight)" || echo "Full Local CPU ComfyUI + Queue Runner")"
echo "SCRIPT_DIR      : $SCRIPT_DIR"
echo "VENV_DIR        : $VENV_DIR"
if [[ "$RUNNER_ONLY" -eq 0 ]]; then
  echo "COMFY_DIR       : $COMFY_DIR"
  echo "INSTALL_REACTOR : $INSTALL_REACTOR (CPU onnxruntime)"
  echo "INSTALL_KJNODES : $INSTALL_KJNODES"
  echo "SKIP_MODELS     : $SKIP_MODELS"
fi
echo ""

# 0. Hardware & RAM/Swap check (Ubuntu/Linux)
CPU_CORES="$(nproc 2>/dev/null || echo 1)"
RAM_GB="$(awk '/MemTotal:/ {printf "%.1f", $2/1048576}' /proc/meminfo 2>/dev/null || echo "0")"
SWAP_GB="$(awk '/SwapTotal:/ {printf "%.1f", $2/1048576}' /proc/meminfo 2>/dev/null || echo "0")"
echo "[SYS] CPU cores: ${CPU_CORES} | RAM: ${RAM_GB} GiB | Swap: ${SWAP_GB} GiB"
if [[ "$RUNNER_ONLY" -eq 0 ]]; then
  TOTAL_MEM_INT="$(awk '/MemTotal:/ {m=$2} /SwapTotal:/ {s=$2} END {printf "%d", (m+s)/1048576}' /proc/meminfo 2>/dev/null || echo 0)"
  if [[ "$TOTAL_MEM_INT" -gt 0 && "$TOTAL_MEM_INT" -lt 32 ]]; then
    echo "[WARN] Total RAM + Swap (${TOTAL_MEM_INT} GiB) is under 32 GiB!"
    echo "       Wan 2.2 14B on CPU needs >= 32-48 GiB (RAM + Swap) to avoid Linux OOM killer."
    echo "       Recommended swapfile on Ubuntu:"
    echo "         sudo fallocate -l 32G /swapfile && sudo chmod 600 /swapfile && sudo mkswap /swapfile && sudo swapon /swapfile"
  fi
fi
echo ""

# 1. Install Ubuntu system packages
if command -v apt-get >/dev/null 2>&1; then
  SUDO=""
  if [[ "$(id -u)" -ne 0 ]] && command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  fi
  if [[ "$(id -u)" -eq 0 || -n "$SUDO" ]]; then
    echo "[1/5] Installing Ubuntu packages..."
    export DEBIAN_FRONTEND=noninteractive
    $SUDO apt-get update -qq || true
    if [[ "$RUNNER_ONLY" -eq 1 ]]; then
      $SUDO apt-get install -y -qq python3 python3-venv python3-pip ffmpeg curl tmux ca-certificates || true
    else
      $SUDO apt-get install -y -qq \
        python3 python3-venv python3-pip git curl wget aria2 ffmpeg unzip tmux \
        ca-certificates libgl1 libglib2.0-0 libgomp1 || true
    fi
  fi
fi

# 2. Create Python virtual environment
echo "[2/5] Setting up Python virtual environment at $VENV_DIR..."
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
  python3 -m venv "$VENV_DIR"
fi
# shellcheck disable=SC1090
source "$VENV_DIR/bin/activate"
PYTHON_BIN="$VENV_DIR/bin/python"
"$PYTHON_BIN" -m pip install -q --upgrade pip
"$PYTHON_BIN" -m pip install -q -r "$SCRIPT_DIR/requirements.txt"

mkdir -p "$SCRIPT_DIR"/{input,prompts,workflows,videos,frames,database,logs,output}
chmod +x "$SCRIPT_DIR"/*.sh "$SCRIPT_DIR/wan_queue_runner_cpu.py" "$SCRIPT_DIR/status.py" 2>/dev/null || true

if [[ "$RUNNER_ONLY" -eq 1 ]]; then
  echo ""
  echo "============================================================"
  echo "  RUNNER-ONLY SETUP COMPLETE!"
  echo "  1. Edit ComfyUI URL in : $SCRIPT_DIR/config_cpu.json"
  echo "  2. Put start image at  : $SCRIPT_DIR/input/character_original.png"
  echo "  3. Edit prompts at     : $SCRIPT_DIR/prompts/scenes.json"
  echo "  4. Dry-run check       : bash $SCRIPT_DIR/run_queue_cpu.sh --dry-run"
  echo "  5. Start queue         : bash $SCRIPT_DIR/run_queue_cpu.sh"
  echo "============================================================"
  exit 0
fi

# 3. Install PyTorch CPU-only wheel (NO CUDA — much smaller & zero GPU probing)
echo "[3/5] Installing PyTorch CPU-only (no CUDA)..."
if ! "$PYTHON_BIN" -c "import torch; print(torch.__version__)" >/dev/null 2>&1; then
  "$PYTHON_BIN" -m pip install torch torchvision torchaudio --index-url https://download.pytorch.org/whl/cpu
else
  echo "      PyTorch already installed: $("$PYTHON_BIN" -c "import torch; print(torch.__version__, 'cuda=' + str(torch.cuda.is_available()))")"
fi

# 4. Clone / update ComfyUI + ComfyUI-Manager + optional CPU custom nodes
echo "[4/5] Installing ComfyUI + CPU custom nodes..."
if [[ ! -d "$COMFY_DIR/.git" && ! -f "$COMFY_DIR/main.py" ]]; then
  git clone --depth 1 https://github.com/comfyanonymous/ComfyUI.git "$COMFY_DIR"
else
  echo "      ComfyUI already exists at $COMFY_DIR."
fi
"$PYTHON_BIN" -m pip install -q -r "$COMFY_DIR/requirements.txt"

if [[ -d "$COMFY_DIR/custom_nodes/ComfyUI-Manager" ]]; then
  rm -rf "$COMFY_DIR/custom_nodes/ComfyUI-Manager"
fi
"$PYTHON_BIN" -m pip install -q -U --pre comfyui-manager || true

mkdir -p "$COMFY_DIR/custom_nodes"

if [[ "$INSTALL_REACTOR" == "1" ]]; then
  echo "      Installing comfyui-reactor-node (Codeberg, CPU onnxruntime)..."
  REACTOR_DIR="$COMFY_DIR/custom_nodes/comfyui-reactor-node"
  if [[ ! -d "$REACTOR_DIR/.git" ]]; then
    rm -rf "$REACTOR_DIR"
    git clone --depth 1 https://codeberg.org/Gourieff/comfyui-reactor-node.git "$REACTOR_DIR"
  fi
  "$PYTHON_BIN" -m pip install -q importlib-metadata || true
  if [[ -f "$REACTOR_DIR/requirements.txt" ]]; then
    "$PYTHON_BIN" -m pip install -q -r "$REACTOR_DIR/requirements.txt" || true
  fi
  # Enforce CPU onnxruntime (remove onnxruntime-gpu if anything pulled it in)
  "$PYTHON_BIN" -m pip uninstall -y -q onnxruntime-gpu >/dev/null 2>&1 || true
  "$PYTHON_BIN" -m pip install -q -U onnxruntime
  echo "      ONNX providers: $("$PYTHON_BIN" -c "import onnxruntime as ort; print(ort.get_available_providers())" 2>/dev/null || echo unknown)"
fi

if [[ "$INSTALL_KJNODES" == "1" ]]; then
  echo "      Installing ComfyUI-KJNodes (ColorMatch)..."
  KJNODES_DIR="$COMFY_DIR/custom_nodes/ComfyUI-KJNodes"
  if [[ ! -d "$KJNODES_DIR/.git" ]]; then
    rm -rf "$KJNODES_DIR"
    git clone --depth 1 https://github.com/kijai/ComfyUI-KJNodes.git "$KJNODES_DIR"
  fi
  if [[ -f "$KJNODES_DIR/requirements.txt" ]]; then
    "$PYTHON_BIN" -m pip install -q -r "$KJNODES_DIR/requirements.txt" || true
  fi
  "$PYTHON_BIN" -m pip install -q color-matcher || true
fi

# 5. Download required Wan 2.2 models
if [[ "$SKIP_MODELS" != "1" ]]; then
  echo "[5/5] Downloading Wan 2.2 14B models & LoRAs..."
  DL_SCRIPT="$REPO_ROOT/download_models.py"
  if [[ -f "$DL_SCRIPT" ]]; then
    "$PYTHON_BIN" "$DL_SCRIPT" --comfy-dir "$COMFY_DIR"
  else
    echo "[WARN] download_models.py not found at $DL_SCRIPT; download models manually into $COMFY_DIR/models/."
  fi
else
  echo "[5/5] Skipping model downloads (SKIP_MODELS=1)."
fi

echo ""
echo "============================================================"
echo "  UBUNTU CPU DEPLOY COMPLETE!"
echo "  1. Start ComfyUI (CPU) : bash $SCRIPT_DIR/start_comfyui_cpu.sh --daemon"
echo "  2. Put start image at  : $SCRIPT_DIR/input/character_original.png"
echo "  3. Edit scenes at      : $SCRIPT_DIR/prompts/scenes.json"
echo "  4. Dry-run check       : bash $SCRIPT_DIR/run_queue_cpu.sh --dry-run"
echo "  5. Start CPU queue     : bash $SCRIPT_DIR/run_queue_cpu.sh"
echo "  6. Check status        : $PYTHON_BIN $SCRIPT_DIR/status.py"
echo "  7. Stop ComfyUI (CPU)  : bash $SCRIPT_DIR/stop_comfyui_cpu.sh"
echo "============================================================"
