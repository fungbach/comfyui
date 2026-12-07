#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# ComfyUI VIP + wan-queue — Fast All-in-One Deploy & Provisioning for Vast.ai
# Workflow: wan2_2_14B_i2v_facelock_3s_480p_16fps_face_ref.json
# API JSON: wan-queue/workflows/wan_api.json (ReActor Codeberg v0.7.1+ Uncensored + KJNodes Reference Master ColorMatch)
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
#   LOW_RAM_MODE        auto | 1 | 0 — add --cache-none when RAM < 48 GiB to reduce RAM bloat (default: auto)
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
LOW_RAM_MODE="${LOW_RAM_MODE:-auto}"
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
SYS_RAM_GB="$(awk '/MemTotal:/ {printf "%d", $2/1048576}' /proc/meminfo 2>/dev/null || echo "0")"
RAM_FLAGS=""
if [[ "$LOW_RAM_MODE" == "1" ]] || [[ "$LOW_RAM_MODE" == "auto" && "$SYS_RAM_GB" -gt 0 && "$SYS_RAM_GB" -lt 48 ]]; then
  RAM_FLAGS="--cache-none"
  echo "[RAM] Detected ${SYS_RAM_GB} GiB System RAM (< 48 GiB) -> enabling '${RAM_FLAGS}' to minimize ComfyUI RAM caching"
elif [[ "$SYS_RAM_GB" -gt 0 ]]; then
  echo "[RAM] Detected ${SYS_RAM_GB} GiB System RAM"
fi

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

# Ensure importlib-metadata exists (Python 3.12+/setuptools>=82 removed pkg_resources used by ReActor install.py)
"$PYTHON_BIN" -m pip install -q importlib-metadata || true

if [[ -f "$REACTOR_DIR/install.py" ]]; then
  (cd "$REACTOR_DIR" && "$PYTHON_BIN" install.py) || {
    echo "      [WARN] ReActor install.py returned non-zero; installing requirements manually..."
  }
fi
if [[ -f "$REACTOR_DIR/requirements.txt" ]]; then
  "$PYTHON_BIN" -m pip install -q -r "$REACTOR_DIR/requirements.txt"
fi

# Ensure onnxruntime-gpu is active and expose venv CUDA/cuDNN .so libs to dynamic linker
# (Prevents silent fallback to CPUExecutionProvider which causes massive RAM spikes in ReActor)
if ! "$PYTHON_BIN" -c "import onnxruntime as ort; assert 'CUDAExecutionProvider' in ort.get_available_providers()" >/dev/null 2>&1; then
  echo "      Fixing onnxruntime -> installing onnxruntime-gpu for CUDA acceleration..."
  "$PYTHON_BIN" -m pip uninstall -y -q onnxruntime >/dev/null 2>&1 || true
  "$PYTHON_BIN" -m pip install -q -U onnxruntime-gpu || true
fi

if [[ "$(id -u)" -eq 0 ]]; then
  "$PYTHON_BIN" - <<'PY_LD'
import glob, site, subprocess
from pathlib import Path

lib_dirs = []
for sp in site.getsitepackages():
    for d in sorted(glob.glob(str(Path(sp) / "nvidia" / "*" / "lib"))):
        if Path(d).is_dir() and d not in lib_dirs:
            lib_dirs.append(d)
if lib_dirs:
    conf = Path("/etc/ld.so.conf.d/comfyui-nvidia.conf")
    conf.write_text("\n".join(lib_dirs) + "\n", encoding="utf-8")
    subprocess.run(["ldconfig"], check=False)
    print(f"      [OK] Registered {len(lib_dirs)} NVIDIA/cuDNN lib dirs via ldconfig for ONNX GPU.")
PY_LD
fi
echo "      ONNX Runtime providers: $("$PYTHON_BIN" -c "import onnxruntime as ort; (ort.preload_dlls() if hasattr(ort, 'preload_dlls') else None); print(ort.get_available_providers())" 2>/dev/null || echo "unknown")"

# ------------------------------------------------------------------------------
# 4.5. Install ComfyUI-KJNodes (provides ColorMatch for Reference Master anti-drift)
# ------------------------------------------------------------------------------
echo "[4.5/7] Installing / verifying ComfyUI-KJNodes (Reference Master ColorMatch)..."
KJNODES_REPO="https://github.com/kijai/ComfyUI-KJNodes.git"
KJNODES_DIR="$COMFY_DIR/custom_nodes/ComfyUI-KJNodes"
if [[ ! -d "$KJNODES_DIR/.git" ]]; then
  rm -rf "$KJNODES_DIR"
  git clone --depth 1 "$KJNODES_REPO" "$KJNODES_DIR"
else
  git -C "$KJNODES_DIR" pull --ff-only || true
fi
if [[ -f "$KJNODES_DIR/requirements.txt" ]]; then
  "$PYTHON_BIN" -m pip install -q -r "$KJNODES_DIR/requirements.txt" || {
    echo "      [WARN] KJNodes requirements.txt returned non-zero; installing color-matcher directly..."
  }
fi
if ! "$PYTHON_BIN" -c "import color_matcher" >/dev/null 2>&1; then
  "$PYTHON_BIN" -m pip install -q color-matcher || true
fi
echo "      color-matcher status: $("$PYTHON_BIN" -c "import color_matcher; print('OK')" 2>/dev/null || echo "MISSING")"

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

if "face_reference_image" not in data or not str(data.get("face_reference_image", "")).strip():
    default_face = "input/face_reference.png" if (wq_dir / "input" / "face_reference.png").exists() else ""
    if data.get("face_reference_image") != default_face or "face_reference_image" not in data:
        data["face_reference_image"] = default_face
        changed = True

if "reference_master_image" not in data:
    data["reference_master_image"] = ""
    changed = True

defaults = data.setdefault("defaults", {})
if "color_match_method" not in defaults:
    defaults["color_match_method"] = "mkl"
    changed = True
if "color_match_strength" not in defaults:
    defaults["color_match_strength"] = 0.75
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
        "min_bytes": 550_000_000,
        "urls": [
            "https://huggingface.co/datasets/Gourieff/ReActor/resolve/main/models/inswapper_128.onnx",
            "https://huggingface.co/ezioruan/inswapper_128.onnx/resolve/main/inswapper_128.onnx",
        ],
    },
    {
        "name": "GPEN-BFR-512 Face Restore ONNX (Node 27 & 28)",
        "dest": "models/facerestore_models/GPEN-BFR-512.onnx",
        "alt_paths": [],
        "min_bytes": 280_000_000,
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
DEFAULT_RAM_FLAGS="$RAM_FLAGS"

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
if [[ -n "\$DEFAULT_RAM_FLAGS" ]]; then
  HAS_CACHE=0
  for a in "\${EXTRA_ARGS[@]:-}"; do
    [[ "\$a" == --cache-* ]] && HAS_CACHE=1
  done
  if [[ "\$HAS_CACHE" -eq 0 ]]; then
    # shellcheck disable=SC2206
    EXTRA_ARGS+=(\$DEFAULT_RAM_FLAGS)
  fi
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
    "ReActorFaceSwapOpt", "ReActorUnload", "ColorMatch", "CreateVideo",
    "SaveVideo", "ImageFromBatch", "SaveImage",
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
    ("ColorMatch", "method", "mkl"),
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
    print(f"[READY 100%] All {len(REQUIRED_NODES)} nodes & all Wan 2.2 + ReActor Codeberg + KJNodes ColorMatch models verified!")
else:
    sys.exit(1)
PY_CHK
EOF
chmod +x "$CHECK_SCRIPT"

# Apply --cache-none to Vast.ai supervisor script if RAM < 48 GiB (never use --disable-smart-memory which increases RAM offload)
if [[ "$IS_VAST_COMFY" -eq 1 && -n "$RAM_FLAGS" && -w /opt/supervisor-scripts/comfyui.sh ]]; then
  cp -n /opt/supervisor-scripts/comfyui.sh /opt/supervisor-scripts/comfyui.sh.bak 2>/dev/null || true
  "$PYTHON_BIN" - /opt/supervisor-scripts/comfyui.sh "$RAM_FLAGS" <<'PY_SUP'
import re, sys
from pathlib import Path

p = Path(sys.argv[1])
flags = sys.argv[2].strip()
txt = p.read_text(encoding="utf-8")
orig = txt
txt = txt.replace("--disable-smart-memory ", "").replace(" --disable-smart-memory", "")
if "--cache-none" not in txt and "--cache-lru" not in txt:
    txt, _ = re.subn(r'(main\.py\b)', r'\1 ' + flags, txt, count=1)
if txt != orig:
    p.write_text(txt, encoding="utf-8")
    print(f"[OK] Updated {p} with '{flags}' (backup at {p}.bak)")
PY_SUP
fi

# Clean pip cache to preserve Container Disk space on Vast.ai
rm -rf /root/.cache/pip "${HOME:-/root}/.cache/pip" 2>/dev/null || true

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
