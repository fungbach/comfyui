#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# ComfyUI VIP + wan-queue — Fast All-in-One Deploy & Provisioning for Vast.ai
# Workflow: wan2_2_14B_i2v_facelock_3s_480p_16fps_face_ref.json
# API JSON: wan-queue/workflows/wan_api.json (ReActor Codeberg v0.7.1+ Uncensored)
#
# Supports ALL 3 Vast.ai deployment modes from a single self-contained file:
#   1. Vast.ai Official ComfyUI Template (`vastai/comfy`):
#        Set env var PROVISIONING_SCRIPT=<raw_url_to_this_file>
#   2. Vast.ai PyTorch / CUDA Template (`vastai/pytorch`, `pytorch/pytorch`):
#        Use as On-Start Script (with AUTO_START=1 ENABLE_TUNNEL=1) or run via SSH
#   3. Manual SSH / Jupyter Terminal:
#        Upload this file (or the whole comfyui folder) and run:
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
#   SKIP_MODELS         Set to 1 to skip downloading models (~37 GiB)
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
WORKFLOW_NAME="wan2_2_14B_i2v_facelock_3s_480p_16fps_face_ref.json"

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
echo "WORKFLOW      : $WORKFLOW_NAME"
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
    echo "[WARN] Free disk space (${AVAIL_GB} GiB) is under 45 GiB! Wan 2.2 14B + ReActor models need ~37 GiB + output headroom."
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
# 4. Install comfyui-reactor-node (Codeberg v0.7.1+ Uncensored) + ONNX GPU
#    Provides: ReActorOptions, ReActorFaceBoost, ReActorFaceSwapOpt, ReActorUnload
# ------------------------------------------------------------------------------
echo "[4/7] Installing / verifying comfyui-reactor-node (Codeberg Uncensored)..."
mkdir -p "$COMFY_DIR/custom_nodes"
for old_reactor in "ComfyUI-ReActor" "comfyui-reactor-node-old"; do
  if [[ -d "$COMFY_DIR/custom_nodes/$old_reactor" ]]; then
    echo "      Removing legacy custom_nodes/$old_reactor to avoid conflicts with Codeberg ReActor..."
    rm -rf "$COMFY_DIR/custom_nodes/$old_reactor"
  fi
done

REACTOR_REPO="https://codeberg.org/Gourieff/comfyui-reactor-node.git"
REACTOR_DIR="$COMFY_DIR/custom_nodes/comfyui-reactor-node"
if [[ ! -d "$REACTOR_DIR/.git" ]]; then
  rm -rf "$REACTOR_DIR"
  git clone --depth 1 "$REACTOR_REPO" "$REACTOR_DIR"
else
  git -C "$REACTOR_DIR" remote set-url origin "$REACTOR_REPO" || true
  git -C "$REACTOR_DIR" pull --ff-only || true
fi

if [[ -f "$REACTOR_DIR/install.py" ]]; then
  (cd "$REACTOR_DIR" && "$PYTHON_BIN" install.py) || {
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
mkdir -p "$WORKFLOW_DEST_DIR" "$COMFY_DIR/workflows" "$OUTPUT_DIR"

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
# 6. Deploy wan-queue (wan_queue_runner.py + wan_api.json) & Auto-Configure API
# ------------------------------------------------------------------------------
echo "[6/7] Deploying wan-queue at $WAN_QUEUE_DIR..."
mkdir -p "$WAN_QUEUE_DIR"

if [[ -d "$SCRIPT_DIR/wan-queue" && "$(cd "$SCRIPT_DIR/wan-queue" && pwd)" != "$(cd "$WAN_QUEUE_DIR" && pwd)" ]]; then
  echo "      Copying local wan-queue (preserving existing input/prompts/config/database/outputs)..."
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
else
  "$PYTHON_BIN" - "$WAN_QUEUE_DIR" <<'PY_WQ'
import base64, io, tarfile, sys
from pathlib import Path

B64_DATA = """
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
H34ffh9+H36/5O//A9Zx0NYArAAA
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
print(f"      [OK] Synced embedded wan-queue (wan_queue_runner.py + wan_api.json) -> {dest}")
PY_WQ
fi

# Avoid legacy queue.py shadowing Python's stdlib queue module (imported by requests/urllib3)
if [[ -f "$WAN_QUEUE_DIR/wan_queue_runner.py" && -f "$WAN_QUEUE_DIR/queue.py" ]]; then
  mv -f "$WAN_QUEUE_DIR/queue.py" "$WAN_QUEUE_DIR/queue.py.legacy"
  echo "      [INFO] Renamed legacy queue.py -> queue.py.legacy (prevents stdlib queue shadowing)."
fi

# Mirror wan_api.json into ComfyUI/workflows/wan_api.json for convenience
if [[ -f "$WAN_QUEUE_DIR/workflows/wan_api.json" ]]; then
  cp -f "$WAN_QUEUE_DIR/workflows/wan_api.json" "$COMFY_DIR/workflows/wan_api.json"
fi

mkdir -p "$WAN_QUEUE_DIR"/{input,prompts,workflows,videos,frames,database,logs,output}
if [[ -f "$WAN_QUEUE_DIR/requirements.txt" ]]; then
  "$PYTHON_BIN" -m pip install -q -r "$WAN_QUEUE_DIR/requirements.txt"
else
  "$PYTHON_BIN" -m pip install -q "requests>=2.31.0"
fi

# Auto-update wan-queue/config.json base_url, workflow & face_reference_image
if [[ -f "$WAN_QUEUE_DIR/config.json" ]]; then
  "$PYTHON_BIN" - "$WAN_QUEUE_DIR" "http://127.0.0.1:${COMFY_API_PORT}" <<'PY_CFG'
import json, sys
from pathlib import Path

wq_dir = Path(sys.argv[1])
cfg_path = wq_dir / "config.json"
target_url = sys.argv[2]
data = json.loads(cfg_path.read_text(encoding="utf-8"))
changed = False

cur_url = data.get("comfyui", {}).get("base_url", "")
if cur_url in ("", "http://127.0.0.1:8188", "http://127.0.0.1:18188") and cur_url != target_url:
    data.setdefault("comfyui", {})["base_url"] = target_url
    changed = True

cur_wf = data.get("workflow", "")
if not cur_wf or not (wq_dir / cur_wf).exists():
    data["workflow"] = "workflows/wan_api.json"
    changed = True

if "face_reference_image" not in data:
    data["face_reference_image"] = ""
    changed = True

if changed:
    cfg_path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"      [OK] Updated wan-queue/config.json -> base_url={data['comfyui']['base_url']}, workflow={data['workflow']}")
else:
    print(f"      [INFO] Keeping wan-queue/config.json -> base_url={cur_url}, workflow={cur_wf}")
PY_CFG
fi

# ------------------------------------------------------------------------------
# 7. High-Speed Parallel Model Downloads (~37 GiB)
#    All models required by wan2_2_14B_i2v_facelock_3s_480p_16fps_face_ref.json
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
        "alt_paths": ["models/unet/wan2.2_i2v_high_noise_14B_fp8_scaled.safetensors"],
        "min_bytes": 10_000_000_000,
        "urls": [
            "https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/diffusion_models/wan2.2_i2v_high_noise_14B_fp8_scaled.safetensors",
        ],
    },
    {
        "name": "Wan 2.2 I2V 14B Low Noise (FP8 Scaled)",
        "dest": "models/diffusion_models/wan2.2_i2v_low_noise_14B_fp8_scaled.safetensors",
        "alt_paths": ["models/unet/wan2.2_i2v_low_noise_14B_fp8_scaled.safetensors"],
        "min_bytes": 10_000_000_000,
        "urls": [
            "https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/diffusion_models/wan2.2_i2v_low_noise_14B_fp8_scaled.safetensors",
        ],
    },
    {
        "name": "UMT5-XXL FP8 Scaled Text Encoder",
        "dest": "models/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors",
        "alt_paths": ["models/clip/umt5_xxl_fp8_e4m3fn_scaled.safetensors"],
        "min_bytes": 5_000_000_000,
        "urls": [
            "https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors",
            "https://huggingface.co/Comfy-Org/Wan_2.1_ComfyUI_repackaged/resolve/main/split_files/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors",
        ],
    },
    {
        "name": "Wan 2.1 VAE",
        "dest": "models/vae/wan_2.1_vae.safetensors",
        "alt_paths": [],
        "min_bytes": 200_000_000,
        "urls": [
            "https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/vae/wan_2.1_vae.safetensors",
            "https://huggingface.co/Comfy-Org/Wan_2.1_ComfyUI_repackaged/resolve/main/split_files/vae/wan_2.1_vae.safetensors",
        ],
    },
    {
        "name": "LightX2V 4-Step LoRA (Low Noise)",
        "dest": "models/loras/wan2.2_i2v_lightx2v_4steps_lora_v1_low_noise.safetensors",
        "alt_paths": [],
        "min_bytes": 900_000_000,
        "urls": [
            "https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/loras/wan2.2_i2v_lightx2v_4steps_lora_v1_low_noise.safetensors",
        ],
    },
    {
        "name": "General NSFW LoRA (High Noise - NSFW-22-H-e8)",
        "dest": "models/loras/NSFW-22-H-e8.safetensors",
        "alt_paths": [],
        "min_bytes": 400_000_000,
        "urls": [
            "https://huggingface.co/lopi999/Wan2.2-I2V_General-NSFW-LoRA/resolve/main/NSFW-22-H-e8.safetensors",
        ],
    },
    {
        "name": "General NSFW LoRA (Low Noise - NSFW-22-L-e8)",
        "dest": "models/loras/NSFW-22-L-e8.safetensors",
        "alt_paths": [],
        "min_bytes": 400_000_000,
        "urls": [
            "https://huggingface.co/lopi999/Wan2.2-I2V_General-NSFW-LoRA/resolve/main/NSFW-22-L-e8.safetensors",
        ],
    },
    {
        "name": "ReActor INSwapper 128 ONNX",
        "dest": "models/insightface/inswapper_128.onnx",
        "alt_paths": [],
        "min_bytes": 400_000_000,
        "urls": [
            "https://huggingface.co/datasets/Gourieff/ReActor/resolve/main/models/inswapper_128.onnx",
            "https://huggingface.co/ModelsLab/inswapper/resolve/main/inswapper_128.onnx",
        ],
    },
    {
        "name": "GPEN-BFR-512 Face Restore ONNX (Node 27 & 28)",
        "dest": "models/facerestore_models/GPEN-BFR-512.onnx",
        "alt_paths": [],
        "min_bytes": 200_000_000,
        "urls": [
            "https://huggingface.co/datasets/Gourieff/ReActor/resolve/main/models/facerestore_models/GPEN-BFR-512.onnx",
        ],
    },
    {
        "name": "RetinaFace ResNet50 Face Detection (Node 28)",
        "dest": "models/facedetection/detection_Resnet50_Final.pth",
        "alt_paths": [],
        "min_bytes": 90_000_000,
        "urls": [
            "https://huggingface.co/camenduru/facexlib/resolve/main/detection_Resnet50_Final.pth",
            "https://huggingface.co/gmk123/GFPGAN/resolve/main/detection_Resnet50_Final.pth",
        ],
    },
    {
        "name": "CodeFormer v0.1.0 Face Restore (Fallback)",
        "dest": "models/facerestore_models/codeformer-v0.1.0.pth",
        "alt_paths": [],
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


def find_existing(entry: Dict[str, Any]) -> Path | None:
    min_bytes = entry.get("min_bytes", 1_000_000)
    for rel in [entry["dest"]] + entry.get("alt_paths", []):
        p = COMFY_DIR / rel
        if p.exists() and p.stat().st_size >= min_bytes:
            return p
    return None


def ensure_model(entry: Dict[str, Any]) -> tuple[str, bool]:
    existing = find_existing(entry)
    if existing is not None:
        print(f"[SKIP] {entry['name']} -> {existing.relative_to(COMFY_DIR)} ({fmt_size(existing.stat().st_size)})", flush=True)
        return entry["name"], True

    dest = COMFY_DIR / entry["dest"]
    min_bytes = entry.get("min_bytes", 1_000_000)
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
    found = find_existing(entry)
    if found is not None:
        sz = found.stat().st_size
        total += sz
        print(f"  [OK        ] {found.relative_to(COMFY_DIR)} ({fmt_size(sz)})")
    else:
        print(f"  [MISSING   ] {entry['dest']}")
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
  for _ in \$(seq 1 120); do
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
  for _ in \$(seq 1 180); do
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

RUNNER="wan_queue_runner.py"
if [[ ! -f "\$RUNNER" && -f "queue.py" ]]; then
  RUNNER="queue.py"
fi

exec "$PYTHON_BIN" "\$RUNNER" \${EXTRA_URL_ARGS[@]+"\"\${EXTRA_URL_ARGS[@]}\""} "\$@"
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

CHECK_SCRIPT="$WORKSPACE/check_ready.sh"
cat > "$CHECK_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail

API_URL="\${1:-}"
if [[ -z "\$API_URL" ]]; then
  for p in "$COMFY_API_PORT" 18188 8188; do
    if curl -sf "http://127.0.0.1:\${p}/system_stats" >/dev/null 2>&1; then
      API_URL="http://127.0.0.1:\${p}"
      break
    fi
  done
fi

if [[ -z "\$API_URL" ]]; then
  echo "[ERROR] ComfyUI API is not reachable on ports $COMFY_API_PORT / 18188 / 8188."
  exit 1
fi

"$PYTHON_BIN" - "\$API_URL" <<'PY_CHK'
import json, sys, urllib.request

base_url = sys.argv[1].rstrip("/")

REQUIRED_NODES = [
    "UNETLoader", "CLIPLoader", "VAELoader", "LoraLoaderModelOnly",
    "ModelSamplingSD3", "CFGZeroStar", "CLIPTextEncode", "LoadImage",
    "ImageScaleToTotalPixels", "GetImageSize", "WanImageToVideo",
    "KSamplerAdvanced", "VAEDecode", "ReActorOptions", "ReActorFaceBoost",
    "ReActorFaceSwapOpt", "ReActorUnload", "CreateVideo", "SaveVideo",
    "ImageFromBatch", "SaveImage",
]

REQUIRED_CHOICES = [
    ("UNETLoader", "unet_name", "wan2.2_i2v_high_noise_14B_fp8_scaled.safetensors"),
    ("UNETLoader", "unet_name", "wan2.2_i2v_low_noise_14B_fp8_scaled.safetensors"),
    ("CLIPLoader", "clip_name", "umt5_xxl_fp8_e4m3fn_scaled.safetensors"),
    ("VAELoader", "vae_name", "wan_2.1_vae.safetensors"),
    ("LoraLoaderModelOnly", "lora_name", "NSFW-22-H-e8.safetensors"),
    ("LoraLoaderModelOnly", "lora_name", "NSFW-22-L-e8.safetensors"),
    ("LoraLoaderModelOnly", "lora_name", "wan2.2_i2v_lightx2v_4steps_lora_v1_low_noise.safetensors"),
    ("ReActorFaceSwapOpt", "swap_model", "inswapper_128.onnx"),
    ("ReActorFaceSwapOpt", "facedetection", "retinaface_resnet50"),
    ("ReActorFaceSwapOpt", "face_restore_model", "GPEN-BFR-512.onnx"),
]

with urllib.request.urlopen(f"{base_url}/object_info", timeout=30) as r:
    obj_info = json.loads(r.read().decode())

missing_nodes = [n for n in REQUIRED_NODES if n not in obj_info]
missing_models = []
for node_type, field, expected in REQUIRED_CHOICES:
    if node_type not in obj_info:
        continue
    inputs = obj_info[node_type].get("input", {})
    spec = inputs.get("required", {}).get(field) or inputs.get("optional", {}).get(field)
    choices = spec[0] if (isinstance(spec, list) and spec and isinstance(spec[0], list)) else []
    if expected not in choices:
        missing_models.append(f"{node_type}.{field} missing '{expected}'")

print(f"=== ComfyUI Readiness Check ({base_url}) ===")
print(f"Nodes verified : {len(REQUIRED_NODES) - len(missing_nodes)}/{len(REQUIRED_NODES)}")
if missing_nodes:
    print("[MISSING NODES]:", missing_nodes)
if missing_models:
    print("[MISSING MODELS]:")
    for item in missing_models:
        print("  -", item)
if not missing_nodes and not missing_models:
    print("[READY 100%] All 21 nodes & all Wan 2.2 + ReActor Codeberg models verified!")
else:
    sys.exit(1)
PY_CHK
EOF
chmod +x "$CHECK_SCRIPT"

# Restart ComfyUI automatically if already running under Vast.ai supervisor
API_STARTED=0
if [[ "$IS_VAST_COMFY" -eq 1 ]] && command -v supervisorctl >/dev/null 2>&1 && supervisorctl status comfyui >/dev/null 2>&1; then
  echo ""
  echo "Restarting Vast.ai ComfyUI service so ReActor Codeberg & new models load..."
  supervisorctl restart comfyui || true
  for _ in $(seq 1 120); do
    if curl -sf "http://127.0.0.1:${COMFY_API_PORT}/system_stats" >/dev/null 2>&1; then
      API_STARTED=1
      break
    fi
    sleep 1
  done
elif [[ "$IS_VAST_COMFY" -eq 0 && "$AUTO_START" == "1" ]]; then
  echo ""
  echo "AUTO_START=1 detected -> launching ComfyUI daemon..."
  if [[ "$ENABLE_TUNNEL" == "1" ]]; then
    bash "$START_SCRIPT" --daemon --tunnel
  else
    bash "$START_SCRIPT" --daemon
  fi
  API_STARTED=1
fi

if [[ "$API_STARTED" -eq 1 ]]; then
  echo ""
  bash "$CHECK_SCRIPT" "http://127.0.0.1:${COMFY_API_PORT}" || true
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
echo "  Verify Ready   : bash $CHECK_SCRIPT"
echo "  Workflow (UI)  : $WORKFLOW_DEST_DIR/$WORKFLOW_NAME"
echo "  Workflow (API) : $WAN_QUEUE_DIR/workflows/wan_api.json"
echo "  Input image    : $WAN_QUEUE_DIR/input/character_original.png"
echo "  Scenes JSON    : $WAN_QUEUE_DIR/prompts/scenes.json"
echo "  Run Auto-Queue : bash $QUEUE_SCRIPT"
echo "  Queue Status   : bash $STATUS_SCRIPT"
echo "============================================================"
