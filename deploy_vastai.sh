#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# ComfyUI VIP + wan-queue — Fast All-in-One Deploy & Provisioning for Vast.ai
# Workflow: wan2_2_14B_i2v_facelock_3s_480p_16fps_optimized_face_ref.json
#
# Supports ALL 3 Vast.ai deployment modes from a single self-contained file:
#   1. Vast.ai Official ComfyUI Template (`vastai/comfy`):
#        Set env var PROVISIONING_SCRIPT=<raw_url_to_this_file>
#   2. Vast.ai PyTorch / CUDA Template (`vastai/pytorch`, `pytorch/pytorch`):
#        Use as On-Start Script (with AUTO_START=1 ENABLE_TUNNEL=1) or run via SSH
#   3. Manual SSH / Jupyter Terminal:
#        Upload this file (or the whole ComfyUI_VIP folder) and run:
#        bash deploy_vastai.sh
#
# Configurable Environment Variables:
#   WORKSPACE           Target root directory (default: /workspace if writable, else script dir)
#   COMFY_DIR           ComfyUI directory (default: $WORKSPACE/ComfyUI)
#   OUTPUT_DIR          ComfyUI output directory (default: $COMFY_DIR/output)
#   WAN_QUEUE_DIR       wan-queue directory (default: $WORKSPACE/wan-queue)
#   PORT                ComfyUI port for standalone mode (default: 8188)
#   COMFY_API_PORT      API port for wan-queue (auto: 18188 on vastai/comfy, else $PORT)
#   VRAM_MODE           auto | normal | --lowvram | --highvram (default: auto)
#   PARALLEL_DOWNLOADS  Concurrent model downloads with aria2c (default: 3)
#   SKIP_MODELS         Set to 1 to skip downloading models (~36.6 GiB)
#   UPDATE_COMFYUI      Set to 1 to git pull ComfyUI if already installed (default: 0)
#   AUTO_START          Set to 1 to auto-start ComfyUI daemon on non-supervisor images (default: 0)
#   ENABLE_TUNNEL       Set to 1 to also start trycloudflare.com tunnel with AUTO_START=1 (default: 0)
#   HF_TOKEN            Optional HuggingFace token for faster/authenticated downloads
#   FORCE_PROVISION     Set to 1 to ignore /.noprovisioning guard
# ==============================================================================

if [[ -f /.noprovisioning && "${FORCE_PROVISION:-0}" != "1" ]]; then
  echo "[INFO] /.noprovisioning exists; skipping provisioning (set FORCE_PROVISION=1 to override)."
  exit 0
fi

# Safely resolve SCRIPT_DIR even when piped via `curl ... | bash`
SCRIPT_SRC="${BASH_SOURCE[0]:-}"
if [[ -n "$SCRIPT_SRC" && -f "$SCRIPT_SRC" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_SRC")" && pwd)"
else
  SCRIPT_DIR="$PWD"
fi

# Default WORKSPACE: prefer /workspace on Vast.ai if it exists or is creatable
if [[ -z "${WORKSPACE:-}" ]]; then
  if [[ -d /workspace && -w /workspace ]]; then
    WORKSPACE="/workspace"
  elif [[ "$(id -u)" -eq 0 ]]; then
    mkdir -p /workspace
    WORKSPACE="/workspace"
  else
    WORKSPACE="$SCRIPT_DIR"
  fi
fi

# Detect Vast.ai official ComfyUI image (supervisor-managed)
IS_VAST_COMFY=0
if [[ -f /opt/supervisor-scripts/comfyui.sh || -f /etc/supervisor/conf.d/comfyui.conf ]] || \
   (command -v supervisorctl >/dev/null 2>&1 && supervisorctl status comfyui >/dev/null 2>&1); then
  IS_VAST_COMFY=1
fi

COMFY_DIR="${COMFY_DIR:-$WORKSPACE/ComfyUI}"
OUTPUT_DIR="${OUTPUT_DIR:-$COMFY_DIR/output}"
WAN_QUEUE_DIR="${WAN_QUEUE_DIR:-$WORKSPACE/wan-queue}"
PORT="${PORT:-8188}"
VRAM_MODE="${VRAM_MODE:-auto}"
PARALLEL_DOWNLOADS="${PARALLEL_DOWNLOADS:-3}"
SKIP_MODELS="${SKIP_MODELS:-0}"
UPDATE_COMFYUI="${UPDATE_COMFYUI:-0}"
AUTO_START="${AUTO_START:-0}"
ENABLE_TUNNEL="${ENABLE_TUNNEL:-0}"
HF_TOKEN="${HF_TOKEN:-}"
WORKFLOW_NAME="wan2_2_14B_i2v_facelock_3s_480p_16fps_optimized_face_ref.json"

# Auto-detect internal ComfyUI API port (vastai/comfy uses 18188 behind Caddy proxy on 8188)
if [[ -z "${COMFY_API_PORT:-}" ]]; then
  if [[ "$IS_VAST_COMFY" -eq 1 ]]; then
    DETECTED_PORT=""
    for cfg in /opt/supervisor-scripts/comfyui.sh /etc/supervisor/conf.d/comfyui.conf; do
      if [[ -f "$cfg" ]]; then
        DETECTED_PORT="$(grep -oE -- '--port[= ]+[0-9]+' "$cfg" 2>/dev/null | grep -oE '[0-9]+' | head -n 1 || true)"
        [[ -n "$DETECTED_PORT" ]] && break
      fi
    done
    COMFY_API_PORT="${DETECTED_PORT:-${COMFYUI_PORT:-18188}}"
  else
    COMFY_API_PORT="$PORT"
  fi
fi

echo "============================================================"
echo "  ComfyUI VIP + wan-queue — Vast.ai Quick Deploy"
echo "============================================================"
echo "Mode          : $([[ "$IS_VAST_COMFY" -eq 1 ]] && echo "Vast.ai ComfyUI Template (Supervisor)" || echo "Standalone / PyTorch Template")"
echo "WORKSPACE     : $WORKSPACE"
echo "COMFY_DIR     : $COMFY_DIR"
echo "OUTPUT_DIR    : $OUTPUT_DIR"
echo "WAN_QUEUE_DIR : $WAN_QUEUE_DIR"
echo "COMFY_API_PORT: $COMFY_API_PORT"
echo "PARALLEL_DL   : $PARALLEL_DOWNLOADS"
echo ""

# ------------------------------------------------------------------------------
# 0. GPU & Disk Space Pre-flight Check
# ------------------------------------------------------------------------------
GPU_NAME="Unknown"
GPU_VRAM_MB=0
if command -v nvidia-smi >/dev/null 2>&1; then
  GPU_NAME="$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -n 1 || echo "Unknown")"
  GPU_VRAM_MB="$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -n 1 | tr -dc '0-9' || echo "0")"
  GPU_VRAM_MB="${GPU_VRAM_MB:-0}"
  echo "[GPU] Detected: $GPU_NAME (${GPU_VRAM_MB} MiB VRAM)"
fi

if [[ "$VRAM_MODE" == "auto" ]]; then
  if [[ "$GPU_VRAM_MB" -gt 0 && "$GPU_VRAM_MB" -lt 20000 ]]; then
    VRAM_FLAG="--lowvram"
    echo "[GPU] VRAM < 20 GiB -> defaulting standalone launcher to --lowvram"
  else
    VRAM_FLAG=""
    echo "[GPU] VRAM >= 20 GiB (or unmanaged) -> using default high-speed VRAM mode"
  fi
elif [[ "$VRAM_MODE" == "normal" ]]; then
  VRAM_FLAG=""
else
  VRAM_FLAG="$VRAM_MODE"
fi

mkdir -p "$WORKSPACE"
AVAIL_GB="$(df -BG "$WORKSPACE" 2>/dev/null | awk 'NR==2 {gsub(/G/,"",$4); print $4}' || echo "0")"
if [[ -n "$AVAIL_GB" && "$AVAIL_GB" =~ ^[0-9]+$ ]]; then
  echo "[DISK] Available space on $WORKSPACE: ${AVAIL_GB} GiB"
  if [[ "$SKIP_MODELS" != "1" && "$AVAIL_GB" -lt 45 ]]; then
    echo "[WARN] Free disk space (${AVAIL_GB} GiB) is under 45 GiB! Wan 2.2 14B models need ~36.6 GiB + output headroom."
    echo "       Recommended Vast.ai container disk size: >= 80-100 GB."
  fi
fi
echo ""

# ------------------------------------------------------------------------------
# 1. System Packages (aria2, ffmpeg, git, curl, unzip, OpenCV libs)
# ------------------------------------------------------------------------------
NEED_APT=0
for bin in git curl wget aria2c ffmpeg unzip; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    NEED_APT=1
    break
  fi
done
if ! ldconfig -p 2>/dev/null | grep -q "libGL\.so\.1"; then
  NEED_APT=1
fi

if [[ "$NEED_APT" -eq 1 ]] && command -v apt-get >/dev/null 2>&1; then
  SUDO=""
  if [[ "$(id -u)" -ne 0 ]] && command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  fi
  if [[ "$(id -u)" -eq 0 || -n "$SUDO" ]]; then
    echo "[1/7] Installing missing system tools (aria2, ffmpeg, git, curl, unzip, libgl1)..."
    export DEBIAN_FRONTEND=noninteractive
    $SUDO apt-get update -qq || true
    $SUDO apt-get install -y -qq --no-install-recommends \
      git curl wget aria2 ffmpeg unzip ca-certificates libgl1 libglib2.0-0 || true
  fi
else
  echo "[1/7] System tools already installed (aria2c, ffmpeg, git, curl, unzip)."
fi

# ------------------------------------------------------------------------------
# 2. Detect or Create Python Environment (/venv/main on Vast.ai)
# ------------------------------------------------------------------------------
PYTHON_BIN=""
VENV_ACTIVATE=""
for candidate in \
  "/venv/main/bin/python" \
  "/opt/environments/python/comfyui/bin/python" \
  "$WORKSPACE/venv/bin/python" \
  "$WORKSPACE/.venv/bin/python" \
  "$SCRIPT_DIR/.venv/bin/python"; do
  if [[ -x "$candidate" ]]; then
    PYTHON_BIN="$candidate"
    VENV_ACTIVATE="$(dirname "$candidate")/activate"
    break
  fi
done

if [[ -n "$PYTHON_BIN" ]]; then
  echo "[2/7] Using Vast.ai / existing virtualenv: $PYTHON_BIN"
  if [[ -f "$VENV_ACTIVATE" ]]; then
    # shellcheck disable=SC1090
    source "$VENV_ACTIVATE"
  fi
elif command -v python3 >/dev/null 2>&1 && python3 -c "import torch; assert torch.cuda.is_available()" >/dev/null 2>&1; then
  PYTHON_BIN="$(command -v python3)"
  echo "[2/7] Using existing CUDA-enabled Python: $PYTHON_BIN"
else
  VENV_DIR="$WORKSPACE/.venv"
  echo "[2/7] Creating virtual environment at $VENV_DIR..."
  python3 -m venv "$VENV_DIR"
  # shellcheck disable=SC1091
  source "$VENV_DIR/bin/activate"
  PYTHON_BIN="$VENV_DIR/bin/python"
  "$PYTHON_BIN" -m pip install -q --upgrade pip
  if ! "$PYTHON_BIN" -c "import torch; assert torch.cuda.is_available()" >/dev/null 2>&1; then
    echo "      Installing PyTorch (CUDA 12.4)..."
    "$PYTHON_BIN" -m pip install torch torchvision torchaudio --extra-index-url https://download.pytorch.org/whl/cu124
  fi
fi

# ------------------------------------------------------------------------------
# 3. Install / Update ComfyUI & ComfyUI-Manager
# ------------------------------------------------------------------------------
echo "[3/7] Checking ComfyUI at $COMFY_DIR..."
FRESH_COMFY=0
if [[ ! -d "$COMFY_DIR/.git" && ! -f "$COMFY_DIR/main.py" ]]; then
  echo "      Cloning ComfyUI..."
  git clone --depth 1 https://github.com/comfyanonymous/ComfyUI.git "$COMFY_DIR"
  FRESH_COMFY=1
elif [[ "$UPDATE_COMFYUI" == "1" && -d "$COMFY_DIR/.git" ]]; then
  echo "      Updating ComfyUI..."
  git -C "$COMFY_DIR" pull --ff-only || true
  FRESH_COMFY=1
else
  echo "      ComfyUI already installed at $COMFY_DIR."
fi

if [[ "$FRESH_COMFY" -eq 1 && -f "$COMFY_DIR/requirements.txt" ]]; then
  "$PYTHON_BIN" -m pip install -q -r "$COMFY_DIR/requirements.txt"
fi

echo "[3.5/7] Ensuring ComfyUI-Manager..."
SUPERVISOR_USES_FLAG=0
if [[ "$IS_VAST_COMFY" -eq 1 ]]; then
  if grep -qs -- '--enable-manager' /opt/supervisor-scripts/comfyui.sh /etc/supervisor/conf.d/comfyui.conf 2>/dev/null; then
    SUPERVISOR_USES_FLAG=1
  fi
fi

if [[ "$IS_VAST_COMFY" -eq 0 || "$SUPERVISOR_USES_FLAG" -eq 1 ]]; then
  if [[ -d "$COMFY_DIR/custom_nodes/ComfyUI-Manager" ]]; then
    echo "        Removing legacy custom_nodes/ComfyUI-Manager (using --enable-manager)..."
    rm -rf "$COMFY_DIR/custom_nodes/ComfyUI-Manager"
  fi
  "$PYTHON_BIN" -m pip install -q -U --pre comfyui-manager || true
else
  # On vastai/comfy images without --enable-manager in supervisor script, ensure Manager works either way
  if [[ ! -d "$COMFY_DIR/custom_nodes/ComfyUI-Manager" ]]; then
    "$PYTHON_BIN" -m pip install -q -U --pre comfyui-manager || true
  else
    echo "        Keeping Vast.ai pre-configured custom_nodes/ComfyUI-Manager."
  fi
fi

# ------------------------------------------------------------------------------
# 4. Install ComfyUI-ReActor + Verify GPU ONNX Runtime
# ------------------------------------------------------------------------------
echo "[4/7] Installing / verifying ComfyUI-ReActor..."
mkdir -p "$COMFY_DIR/custom_nodes"
REACTOR_DIR="$COMFY_DIR/custom_nodes/ComfyUI-ReActor"
if [[ ! -d "$REACTOR_DIR/.git" ]]; then
  git clone --depth 1 https://github.com/Gourieff/ComfyUI-ReActor.git "$REACTOR_DIR"
else
  git -C "$REACTOR_DIR" pull --ff-only || true
fi

if [[ -f "$REACTOR_DIR/install.py" ]]; then
  "$PYTHON_BIN" "$REACTOR_DIR/install.py" || {
    echo "      [WARN] ReActor install.py returned non-zero; installing requirements manually..."
    [[ -f "$REACTOR_DIR/requirements.txt" ]] && "$PYTHON_BIN" -m pip install -q -r "$REACTOR_DIR/requirements.txt"
  }
elif [[ -f "$REACTOR_DIR/requirements.txt" ]]; then
  "$PYTHON_BIN" -m pip install -q -r "$REACTOR_DIR/requirements.txt"
fi

# Ensure onnxruntime-gpu is active and not shadowed by CPU onnxruntime
if ! "$PYTHON_BIN" -c "import onnxruntime as ort; assert 'CUDAExecutionProvider' in ort.get_available_providers()" >/dev/null 2>&1; then
  echo "      Fixing onnxruntime -> installing onnxruntime-gpu for CUDA acceleration..."
  "$PYTHON_BIN" -m pip uninstall -y -q onnxruntime >/dev/null 2>&1 || true
  "$PYTHON_BIN" -m pip install -q -U onnxruntime-gpu || true
fi
echo "      ONNX Runtime providers: $("$PYTHON_BIN" -c "import onnxruntime as ort; print(ort.get_available_providers())" 2>/dev/null || echo "unknown")"

# ------------------------------------------------------------------------------
# 5. Install Workflow JSON into ComfyUI/user/default/workflows/
# ------------------------------------------------------------------------------
echo "[5/7] Installing workflow JSON ($WORKFLOW_NAME)..."
WORKFLOW_DEST_DIR="$COMFY_DIR/user/default/workflows"
mkdir -p "$WORKFLOW_DEST_DIR" "$OUTPUT_DIR"

if [[ -f "$SCRIPT_DIR/$WORKFLOW_NAME" ]]; then
  cp -f "$SCRIPT_DIR/$WORKFLOW_NAME" "$WORKFLOW_DEST_DIR/$WORKFLOW_NAME"
  echo "      [OK] Copied local workflow -> $WORKFLOW_DEST_DIR/$WORKFLOW_NAME"
else
  "$PYTHON_BIN" - "$WORKFLOW_DEST_DIR/$WORKFLOW_NAME" <<'PY_WF'
import base64, gzip, sys
from pathlib import Path

B64_DATA = """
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
"""
dest = Path(sys.argv[1])
dest.parent.mkdir(parents=True, exist_ok=True)
dest.write_bytes(gzip.decompress(base64.b64decode("".join(B64_DATA.split()))))
print(f"      [OK] Extracted embedded workflow -> {dest}")
PY_WF
fi

# ------------------------------------------------------------------------------
# 6. Deploy wan-queue & Auto-Configure ComfyUI API URL
# ------------------------------------------------------------------------------
echo "[6/7] Deploying wan-queue at $WAN_QUEUE_DIR..."
mkdir -p "$WAN_QUEUE_DIR"

if [[ -d "$SCRIPT_DIR/wan-queue" && "$(cd "$SCRIPT_DIR/wan-queue" && pwd)" != "$(cd "$WAN_QUEUE_DIR" && pwd)" ]]; then
  echo "      Copying local wan-queue (preserving existing input/prompts/database/outputs)..."
  "$PYTHON_BIN" - "$SCRIPT_DIR/wan-queue" "$WAN_QUEUE_DIR" <<'PY_COPY'
import shutil, sys
from pathlib import Path

src = Path(sys.argv[1])
dst = Path(sys.argv[2])
preserve_if_exists = {"prompts/scenes.json", "config.json"}
skip_dirs = {"__pycache__", ".git", "database", "videos", "frames", "output", "logs", "input"}

for p in src.rglob("*"):
    rel = p.relative_to(src)
    if any(part in skip_dirs for part in rel.parts) or p.suffix == ".pyc" or p.name == ".DS_Store":
        continue
    target = dst / rel
    if p.is_dir():
        target.mkdir(parents=True, exist_ok=True)
    else:
        target.parent.mkdir(parents=True, exist_ok=True)
        if rel.as_posix() in preserve_if_exists and target.exists():
            continue
        shutil.copy2(p, target)
PY_COPY
elif [[ ! -f "$WAN_QUEUE_DIR/queue.py" ]]; then
  "$PYTHON_BIN" - "$WAN_QUEUE_DIR" <<'PY_WQ'
import base64, io, tarfile, sys
from pathlib import Path

B64_DATA = """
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
rX6r3+q3+q1+q987+v1/WYbLNgDwAAA=
"""
dest = Path(sys.argv[1])
dest.mkdir(parents=True, exist_ok=True)
preserve_if_exists = {"prompts/scenes.json", "config.json"}
raw = base64.b64decode("".join(B64_DATA.split()))
with tarfile.open(fileobj=io.BytesIO(raw), mode="r:gz") as tf:
    for m in tf.getmembers():
        if not m.isfile():
            continue
        parts = Path(m.name).parts
        rel = Path(*parts[1:]) if len(parts) > 1 and parts[0] == "wan-queue" else Path(m.name)
        target = dest / rel
        if rel.as_posix() in preserve_if_exists and target.exists():
            continue
        target.parent.mkdir(parents=True, exist_ok=True)
        with tf.extractfile(m) as src_f, open(target, "wb") as out_f:
            out_f.write(src_f.read())
print(f"      [OK] Extracted embedded wan-queue -> {dest}")
PY_WQ
else
  echo "      wan-queue already present at $WAN_QUEUE_DIR (preserving user files)."
fi

mkdir -p "$WAN_QUEUE_DIR"/{input,prompts,workflows,videos,frames,database,logs,output}
if [[ -f "$WAN_QUEUE_DIR/requirements.txt" ]]; then
  "$PYTHON_BIN" -m pip install -q -r "$WAN_QUEUE_DIR/requirements.txt"
else
  "$PYTHON_BIN" -m pip install -q "requests>=2.31.0"
fi

# Auto-update wan-queue/config.json base_url to match detected ComfyUI API port
if [[ -f "$WAN_QUEUE_DIR/config.json" ]]; then
  "$PYTHON_BIN" - "$WAN_QUEUE_DIR/config.json" "http://127.0.0.1:${COMFY_API_PORT}" <<'PY_CFG'
import json, sys
from pathlib import Path

cfg_path = Path(sys.argv[1])
target_url = sys.argv[2]
data = json.loads(cfg_path.read_text(encoding="utf-8"))
cur = data.get("comfyui", {}).get("base_url", "")
if cur in ("", "http://127.0.0.1:8188", "http://127.0.0.1:18188"):
    data.setdefault("comfyui", {})["base_url"] = target_url
    cfg_path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"      [OK] Configured wan-queue API URL -> {target_url}")
else:
    print(f"      [INFO] Keeping custom wan-queue API URL -> {cur}")
PY_CFG
fi

# ------------------------------------------------------------------------------
# 7. High-Speed Parallel Model Downloads (~36.6 GiB)
# ------------------------------------------------------------------------------
if [[ "$SKIP_MODELS" == "1" ]]; then
  echo "[7/7] Skipping model downloads (SKIP_MODELS=1)."
else
  echo "[7/7] Downloading Wan 2.2 14B models, LoRAs & ReActor face models (parallel=${PARALLEL_DOWNLOADS})..."
  "$PYTHON_BIN" - "$COMFY_DIR" "$PARALLEL_DOWNLOADS" "$HF_TOKEN" <<'PY_DL'
from __future__ import annotations
import concurrent.futures
import shutil
import subprocess
import sys
import urllib.request
import zipfile
from pathlib import Path
from typing import Any, Dict, List

COMFY_DIR = Path(sys.argv[1]).resolve()
MAX_WORKERS = max(1, int(sys.argv[2]))
HF_TOKEN = sys.argv[3].strip() or None

MODELS: List[Dict[str, Any]] = [
    {
        "name": "Wan 2.2 I2V 14B High Noise (FP8 Scaled)",
        "dest": "models/diffusion_models/wan2.2_i2v_high_noise_14B_fp8_scaled.safetensors",
        "min_bytes": 10_000_000_000,
        "urls": [
            "https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/diffusion_models/wan2.2_i2v_high_noise_14B_fp8_scaled.safetensors",
        ],
    },
    {
        "name": "Wan 2.2 I2V 14B Low Noise (FP8 Scaled)",
        "dest": "models/diffusion_models/wan2.2_i2v_low_noise_14B_fp8_scaled.safetensors",
        "min_bytes": 10_000_000_000,
        "urls": [
            "https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/diffusion_models/wan2.2_i2v_low_noise_14B_fp8_scaled.safetensors",
        ],
    },
    {
        "name": "UMT5-XXL FP8 Scaled Text Encoder",
        "dest": "models/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors",
        "min_bytes": 5_000_000_000,
        "urls": [
            "https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors",
            "https://huggingface.co/Comfy-Org/Wan_2.1_ComfyUI_repackaged/resolve/main/split_files/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors",
        ],
    },
    {
        "name": "Wan 2.1 VAE",
        "dest": "models/vae/wan_2.1_vae.safetensors",
        "min_bytes": 200_000_000,
        "urls": [
            "https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/vae/wan_2.1_vae.safetensors",
            "https://huggingface.co/Comfy-Org/Wan_2.1_ComfyUI_repackaged/resolve/main/split_files/vae/wan_2.1_vae.safetensors",
        ],
    },
    {
        "name": "LightX2V 4-Step LoRA (Low Noise)",
        "dest": "models/loras/wan2.2_i2v_lightx2v_4steps_lora_v1_low_noise.safetensors",
        "min_bytes": 900_000_000,
        "urls": [
            "https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/loras/wan2.2_i2v_lightx2v_4steps_lora_v1_low_noise.safetensors",
        ],
    },
    {
        "name": "General NSFW LoRA (High Noise - NSFW-22-H-e8)",
        "dest": "models/loras/NSFW-22-H-e8.safetensors",
        "min_bytes": 400_000_000,
        "urls": [
            "https://huggingface.co/lopi999/Wan2.2-I2V_General-NSFW-LoRA/resolve/main/NSFW-22-H-e8.safetensors",
        ],
    },
    {
        "name": "General NSFW LoRA (Low Noise - NSFW-22-L-e8)",
        "dest": "models/loras/NSFW-22-L-e8.safetensors",
        "min_bytes": 400_000_000,
        "urls": [
            "https://huggingface.co/lopi999/Wan2.2-I2V_General-NSFW-LoRA/resolve/main/NSFW-22-L-e8.safetensors",
        ],
    },
    {
        "name": "ReActor INSwapper 128 ONNX",
        "dest": "models/insightface/inswapper_128.onnx",
        "min_bytes": 400_000_000,
        "urls": [
            "https://huggingface.co/datasets/Gourieff/ReActor/resolve/main/models/inswapper_128.onnx",
            "https://huggingface.co/ModelsLab/inswapper/resolve/main/inswapper_128.onnx",
        ],
    },
    {
        "name": "CodeFormer v0.1.0 Face Restore",
        "dest": "models/facerestore_models/codeformer-v0.1.0.pth",
        "min_bytes": 300_000_000,
        "urls": [
            "https://huggingface.co/datasets/Gourieff/ReActor/resolve/main/models/facerestore_models/codeformer-v0.1.0.pth",
            "https://github.com/sczhou/CodeFormer/releases/download/v0.1.0/codeformer.pth",
        ],
    },
]

BUFFALO_ZIP_URL = "https://huggingface.co/datasets/Gourieff/ReActor/resolve/main/models/buffalo_l.zip"


def fmt_size(num_bytes: float) -> str:
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if num_bytes < 1024.0:
            return f"{num_bytes:.2f} {unit}"
        num_bytes /= 1024.0
    return f"{num_bytes:.2f} PB"


def download_file(url: str, dest: Path) -> bool:
    dest.parent.mkdir(parents=True, exist_ok=True)
    headers: Dict[str, str] = {}
    if HF_TOKEN and "huggingface.co" in url:
        headers["Authorization"] = f"Bearer {HF_TOKEN}"

    if shutil.which("aria2c"):
        cmd = [
            "aria2c",
            "--console-log-level=warn",
            "--summary-interval=0",
            "--file-allocation=none",
            "--max-tries=5",
            "--retry-wait=3",
            "-c",
            "-x", "16",
            "-s", "16",
            "-k", "4M",
            "--auto-file-renaming=false",
            "--allow-overwrite=true",
            "-d", str(dest.parent),
            "-o", dest.name,
        ]
        for k, v in headers.items():
            cmd.extend(["--header", f"{k}: {v}"])
        cmd.append(url)
        return subprocess.run(cmd).returncode == 0

    if shutil.which("curl"):
        cmd = ["curl", "-fsSL", "-C", "-", "--retry", "4", "-o", str(dest)]
        for k, v in headers.items():
            cmd.extend(["-H", f"{k}: {v}"])
        cmd.append(url)
        return subprocess.run(cmd).returncode == 0

    try:
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req) as resp, open(dest, "wb") as out:
            shutil.copyfileobj(resp, out, length=1024 * 1024)
        return True
    except Exception as exc:
        print(f"  [ERROR] Python download failed for {dest.name}: {exc}", flush=True)
        return False


def ensure_model(entry: Dict[str, Any]) -> tuple[str, bool]:
    dest = COMFY_DIR / entry["dest"]
    min_bytes = entry.get("min_bytes", 1_000_000)
    if dest.exists() and dest.stat().st_size >= min_bytes:
        print(f"[SKIP] {entry['name']} ({fmt_size(dest.stat().st_size)})", flush=True)
        return entry["name"], True

    print(f"[DOWNLOAD] {entry['name']} -> {entry['dest']}", flush=True)
    for url in entry["urls"]:
        ok = download_file(url, dest)
        if ok and dest.exists() and dest.stat().st_size >= min_bytes:
            print(f"[OK] {entry['name']} ({fmt_size(dest.stat().st_size)})", flush=True)
            return entry["name"], True
        if dest.exists() and dest.stat().st_size < min_bytes:
            dest.unlink(missing_ok=True)
    print(f"[FAIL] {entry['name']}", flush=True)
    return entry["name"], False


def ensure_buffalo_l() -> bool:
    target_dir = COMFY_DIR / "models" / "insightface" / "models" / "buffalo_l"
    existing = list(target_dir.glob("*.onnx")) if target_dir.exists() else []
    if len(existing) >= 5:
        print(f"[SKIP] InsightFace buffalo_l ({len(existing)} onnx files)", flush=True)
        return True
    print("[DOWNLOAD] InsightFace buffalo_l", flush=True)
    zip_path = COMFY_DIR / "models" / "insightface" / "models" / "buffalo_l.zip"
    if not download_file(BUFFALO_ZIP_URL, zip_path):
        print("[WARN] Failed to download buffalo_l.zip (ReActor will retry on first run).", flush=True)
        return False
    target_dir.mkdir(parents=True, exist_ok=True)
    try:
        with zipfile.ZipFile(zip_path, "r") as zf:
            for member in zf.infolist():
                if member.is_dir():
                    continue
                fname = Path(member.filename).name
                if not fname:
                    continue
                with zf.open(member) as src, open(target_dir / fname, "wb") as dst:
                    shutil.copyfileobj(src, dst)
        zip_path.unlink(missing_ok=True)
        extracted = list(target_dir.glob("*.onnx"))
        print(f"[OK] InsightFace buffalo_l ({len(extracted)} onnx files)", flush=True)
        return len(extracted) > 0
    except Exception as exc:
        print(f"[WARN] Could not extract buffalo_l.zip: {exc}", flush=True)
        return False


failed = []
with concurrent.futures.ThreadPoolExecutor(max_workers=MAX_WORKERS) as pool:
    futs = [pool.submit(ensure_model, entry) for entry in MODELS]
    buffalo_fut = pool.submit(ensure_buffalo_l)
    for fut in concurrent.futures.as_completed(futs):
        name, ok = fut.result()
        if not ok:
            failed.append(name)
    buffalo_fut.result()

print("\n=== Model Verification Summary ===")
total = 0
for entry in MODELS:
    p = COMFY_DIR / entry["dest"]
    if p.exists():
        sz = p.stat().st_size
        total += sz
        st = "OK" if sz >= entry.get("min_bytes", 1_000_000) else "INCOMPLETE"
        print(f"  [{st:10s}] {entry['dest']} ({fmt_size(sz)})")
    else:
        print(f"  [{'MISSING':10s}] {entry['dest']}")
print(f"Total verified model size: {fmt_size(total)}")
if failed:
    print(f"[ERROR] Failed downloads: {', '.join(failed)}")
    sys.exit(1)
PY_DL
fi

# ------------------------------------------------------------------------------
# Generate Helper Scripts in $WORKSPACE
# ------------------------------------------------------------------------------
CLOUDFLARED_BIN="$WORKSPACE/cloudflared"
if [[ "$IS_VAST_COMFY" -eq 0 && ! -x "$CLOUDFLARED_BIN" ]]; then
  echo "Downloading cloudflared (for optional --tunnel mode)..."
  curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64" -o "$CLOUDFLARED_BIN" || true
  [[ -f "$CLOUDFLARED_BIN" ]] && chmod +x "$CLOUDFLARED_BIN"
fi

START_SCRIPT="$WORKSPACE/start_comfyui.sh"
cat > "$START_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail

USE_TUNNEL=0
DAEMON_MODE=0
EXTRA_ARGS=()
for arg in "\$@"; do
  if [[ "\$arg" == "--tunnel" ]]; then
    USE_TUNNEL=1
  elif [[ "\$arg" == "--daemon" ]]; then
    DAEMON_MODE=1
  else
    EXTRA_ARGS+=("\$arg")
  fi
done

COMFY_DIR="$COMFY_DIR"
OUTPUT_DIR="$OUTPUT_DIR"
PORT="$PORT"
COMFY_API_PORT="$COMFY_API_PORT"
PYTHON_BIN="$PYTHON_BIN"
CLOUDFLARED_BIN="$CLOUDFLARED_BIN"
IS_VAST_COMFY="$IS_VAST_COMFY"
DEFAULT_VRAM_FLAG="$VRAM_FLAG"

# On Vast.ai official ComfyUI image, delegate to supervisor unless --standalone is requested
if [[ "\$IS_VAST_COMFY" -eq 1 ]] && command -v supervisorctl >/dev/null 2>&1 && supervisorctl status comfyui >/dev/null 2>&1; then
  echo "Vast.ai Supervisor manages ComfyUI -> restarting comfyui service..."
  supervisorctl restart comfyui
  echo "Waiting for ComfyUI API (http://127.0.0.1:\$COMFY_API_PORT/system_stats)..."
  for _ in \$(seq 1 90); do
    if curl -sf "http://127.0.0.1:\$COMFY_API_PORT/system_stats" >/dev/null 2>&1; then
      echo "[OK] ComfyUI API is ready on port \$COMFY_API_PORT! Open ComfyUI via Vast.ai Instance Portal."
      exit 0
    fi
    sleep 1
  done
  echo "[WARN] Timed out waiting for ComfyUI; check /var/log/portal/comfyui.log or supervisorctl status."
  exit 0
fi

mkdir -p "\$OUTPUT_DIR"
if [[ -n "\$DEFAULT_VRAM_FLAG" ]]; then
  HAS_VRAM=0
  for a in "\${EXTRA_ARGS[@]:-}"; do
    [[ "\$a" == --*vram* ]] && HAS_VRAM=1
  done
  [[ "\$HAS_VRAM" -eq 0 ]] && EXTRA_ARGS+=("\$DEFAULT_VRAM_FLAG")
fi

start_tunnel() {
  if [[ ! -x "\$CLOUDFLARED_BIN" ]]; then
    curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64" -o "\$CLOUDFLARED_BIN"
    chmod +x "\$CLOUDFLARED_BIN"
  fi
  echo "Starting trycloudflare.com tunnel for http://127.0.0.1:\$PORT ..."
  rm -f "$WORKSPACE/cloudflared.log"
  nohup "\$CLOUDFLARED_BIN" tunnel --url "http://127.0.0.1:\$PORT" --logfile "$WORKSPACE/cloudflared.log" >/dev/null 2>&1 &
  CF_PID=\$!
  echo "\$CF_PID" > "$WORKSPACE/cloudflared.pid"
  for _ in \$(seq 1 30); do
    URL=\$(grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' "$WORKSPACE/cloudflared.log" 2>/dev/null | head -n 1 || true)
    if [[ -n "\$URL" ]]; then
      echo "============================================================"
      echo "  ComfyUI Public URL: \$URL"
      echo "============================================================"
      break
    fi
    sleep 1
  done
}

if [[ "\$DAEMON_MODE" -eq 1 ]]; then
  if [[ -f "$WORKSPACE/comfyui.pid" ]] && kill -0 "\$(cat "$WORKSPACE/comfyui.pid")" 2>/dev/null; then
    echo "[INFO] Stopping previous ComfyUI PID \$(cat "$WORKSPACE/comfyui.pid")..."
    kill "\$(cat "$WORKSPACE/comfyui.pid")" 2>/dev/null || true
    sleep 2
  fi
  echo "Launching ComfyUI in background (--daemon, --enable-manager) on port \$PORT..."
  cd "\$COMFY_DIR"
  nohup "\$PYTHON_BIN" main.py \\
    --listen 0.0.0.0 \\
    --port "\$PORT" \\
    --enable-manager \\
    --output-directory "\$OUTPUT_DIR" \\
    \${EXTRA_ARGS[@]+"\"\${EXTRA_ARGS[@]}\""} > "$WORKSPACE/comfyui.log" 2>&1 &
  COMFY_PID=\$!
  echo "\$COMFY_PID" > "$WORKSPACE/comfyui.pid"
  echo "Waiting for ComfyUI API (http://127.0.0.1:\$PORT/system_stats)..."
  for _ in \$(seq 1 120); do
    if curl -sf "http://127.0.0.1:\$PORT/system_stats" >/dev/null 2>&1; then
      echo "[OK] ComfyUI API is ready! (PID=\$COMFY_PID, log=$WORKSPACE/comfyui.log)"
      break
    fi
    sleep 1
  done
  if [[ "\$USE_TUNNEL" -eq 1 ]]; then
    start_tunnel
  fi
  exit 0
fi

cleanup() {
  if [[ -n "\${CF_PID:-}" ]]; then
    kill "\$CF_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

if [[ "\$USE_TUNNEL" -eq 1 ]]; then
  start_tunnel
fi

echo "Launching ComfyUI (--enable-manager) on port \$PORT..."
cd "\$COMFY_DIR"
exec "\$PYTHON_BIN" main.py \\
  --listen 0.0.0.0 \\
  --port "\$PORT" \\
  --enable-manager \\
  --output-directory "\$OUTPUT_DIR" \\
  \${EXTRA_ARGS[@]+"\"\${EXTRA_ARGS[@]}\""}
EOF
chmod +x "$START_SCRIPT"

STOP_SCRIPT="$WORKSPACE/stop_comfyui.sh"
cat > "$STOP_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail
for name in comfyui cloudflared; do
  PID_FILE="$WORKSPACE/\${name}.pid"
  if [[ -f "\$PID_FILE" ]]; then
    PID="\$(cat "\$PID_FILE")"
    if kill -0 "\$PID" 2>/dev/null; then
      kill "\$PID" 2>/dev/null || true
      echo "Stopped \$name (PID=\$PID)"
    fi
    rm -f "\$PID_FILE"
  fi
done
EOF
chmod +x "$STOP_SCRIPT"

QUEUE_SCRIPT="$WORKSPACE/run_queue.sh"
cat > "$QUEUE_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail

cd "$WAN_QUEUE_DIR"

# Auto-detect live ComfyUI API URL unless --base-url was explicitly passed
HAS_BASE_URL=0
for arg in "\$@"; do
  [[ "\$arg" == "--base-url" || "\$arg" == --base-url=* ]] && HAS_BASE_URL=1
done

EXTRA_URL_ARGS=()
if [[ "\$HAS_BASE_URL" -eq 0 ]]; then
  for p in "$COMFY_API_PORT" 18188 8188; do
    if curl -sf "http://127.0.0.1:\${p}/system_stats" >/dev/null 2>&1; then
      EXTRA_URL_ARGS=("--base-url" "http://127.0.0.1:\${p}")
      break
    fi
  done
fi

exec "$PYTHON_BIN" queue.py \${EXTRA_URL_ARGS[@]+"\"\${EXTRA_URL_ARGS[@]}\""} "\$@"
EOF
chmod +x "$QUEUE_SCRIPT"

STATUS_SCRIPT="$WORKSPACE/status_queue.sh"
cat > "$STATUS_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail
cd "$WAN_QUEUE_DIR"
exec "$PYTHON_BIN" status.py "\$@"
EOF
chmod +x "$STATUS_SCRIPT"

# Restart ComfyUI automatically if already running under Vast.ai supervisor
if [[ "$IS_VAST_COMFY" -eq 1 ]] && command -v supervisorctl >/dev/null 2>&1 && supervisorctl status comfyui >/dev/null 2>&1; then
  echo ""
  echo "Restarting Vast.ai ComfyUI service so ReActor & new models load..."
  supervisorctl restart comfyui || true
elif [[ "$IS_VAST_COMFY" -eq 0 && "$AUTO_START" == "1" ]]; then
  echo ""
  echo "AUTO_START=1 detected -> launching ComfyUI daemon..."
  if [[ "$ENABLE_TUNNEL" == "1" ]]; then
    bash "$START_SCRIPT" --daemon --tunnel
  else
    bash "$START_SCRIPT" --daemon
  fi
fi

echo ""
echo "============================================================"
echo "  VAST.AI DEPLOY COMPLETE!"
echo "============================================================"
if [[ "$IS_VAST_COMFY" -eq 1 ]]; then
  echo "  Web UI         : Open ComfyUI from Vast.ai Instance Portal"
  echo "  API Endpoint   : http://127.0.0.1:$COMFY_API_PORT"
else
  echo "  Start ComfyUI  : bash $START_SCRIPT --daemon --tunnel"
  echo "  Stop ComfyUI   : bash $STOP_SCRIPT"
fi
echo "  Workflow       : $WORKFLOW_DEST_DIR/$WORKFLOW_NAME"
echo "  Input image    : $WAN_QUEUE_DIR/input/character_original.png"
echo "  Scenes JSON    : $WAN_QUEUE_DIR/prompts/scenes.json"
echo "  Run Auto-Queue : bash $QUEUE_SCRIPT"
echo "  Queue Status   : bash $STATUS_SCRIPT"
echo "============================================================"
