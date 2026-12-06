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
E9XHKeBx4AYBHWGL5+dM6xhKNc9brpfALUyx+Thf4HZXCLuPz32O3VDWlrSeVKMJ/0KiAfA4FfkplWjkQjcto9U5sJrbRYw9KDNi
WMtavcl0aq5RQmPBJgdDQvWu2Sd/Q6EMc3sBBo9whXE9rS1l61tNyzSfobLlTAXzZr/lXF/AMJf/34bnIUbPtOIGQnmqJnM9Fx6i
1CdpemJUfDJV4vSkdXo6J4xYlCaHY4LH/FTRNlb9zAMZfMIM+5NMdn6kj3ejTW2bM8dR48lRWfmk0GhQOiKQFc0pr45dCFZEmQLT
CH8SbtQMkp74p8+XbRp5Ym4ZWbzp485txD9jI4g+iQr4jT1l/KjxCUCZlKPXIJY2XPB5c7p8/ja1BTfPUGzDLX+c2qO7bB3sES5G
nbfdRzsUy86gGSqZarOUGZcz+eFELui2MoJy4Uv0THaVoxY3TteWbxk20+/y0/Nhb4bZVZxc56fpRJ9aiAeBkWevbNs9p1PwCEOL
DsIzOPURVI2ngONxg4nsoxfRPHwvN7eAMvAQ6kuEHNln+vS4gneL/Wbd+fMYMtC3tIaMGNtvtOuC/z817tS8U+ag9OTbU4OLvi1x
UV5oOS89lIE0HAu4SNEJN0xnSeETbliawyr8rX1akL9OWUT9s1gtF3sueqBcnedlSuvfidweFo/362Zzd0biF86c+FPLzn8vr3uR
m3i7uPAimcTZHTpKng9Jf+7hinSw83PFBPnB4xiYoLPFIvI5jqVtzfC35sjnytU3DWt5ifyD9pPpuI32sXCg+8HRGY7GyNrJ5hpu
9FgcepnGn9SgG3EYvei6iLbIBYXZuDjSsoO1csCkexEBCxKNkUxR86a5bXxKPukjRBdJqOWjgsLRNIRIyIaRo/zQJdk7T8cpxFdZ
CKwoIWDsf53D+DOhN7G1/8oss3tU7MOdOa5jpXRch4bIcOmjRqSi063TWhHULoAuwtctQyScGt1bGNhiS1ytQMZwaMmJMXULl1W3
8mMjcRl5KS+Hwep5PMzYy2vMZ+V5mY9a4Us9eIzxcBaHGnMckoWOg+5xx1GGEkoq5TCvLOTAeZtUFK0Wu1F0BtyPLtURLr/2CQ2/
7M84/yO/9+Jdt/Hw+59W28/aH+5/eh+/eeNv3nvyLtpYfv5LZ3V15v7f9fV268P5L+/jR/dMtIu7KNlDkr9DyiTEhVLqvkUgjY7d
cfzOhTPyhyOHl9a21144g3gDZlAXp2WMd2cyTKMkzdeIrFxKPKre8dDhRVdxsouT14GqPY4rhU8Ms7zd3z5Gp5hM9N2Tzlhmrglc
5md8nyjmE6/8wWBCFz68xk2MovoFtAnmPBobeOwrXnD1AqOOn098vGVENV7RN0x2/hw8oJf4LxwNe9HlFBZ20GNxEAUwx85gYXUZ
FjBMn2NhMs7WnaurgHot18arg3Bp53WPAHtFogd2df++uHi5t3vwIFxgAVF9+/p4vfH113vUd1xSNR5L1P/SwaWD0g470oCO0D45
voRnDnmsLUPMhStN6nA6dtuBtBIilnTsy63tB/UL8osqh/vb9II927jaEC/pHlX0ZM7Av74M/iBK3LwD+0c7XzU6ncYXDbkxfyhx
RxnuLODtwlCmZX+af9RpJ7lCBSKmWC3WUk+nS/CxB+AwQoiG34CCfjdmPqcD4QOB4NMVaYQVQwhUzY7VEeYWoaqxF/XPZ/D19MH4
2nsIvjbWlyGs8+shrBAXVbNjdYJ5Cb6eLcNXOvIHeC/Q0k6vP7DT1NUjvMoK1PmjV6t393i6BM8RdXGE4Il1uzXTq417U4E5KaCU
v4KHNTzFO3Uo30W7mCzeEZU8fR9Usoed+brzpVhrHOGZ5EQoNKm82d/7gyILfQk0xVAWzCyfLkPlnN49e2DvXu58/s9kEuFFN3f3
ysisFAWk/Xar9Zj78BtxdM63DEZ43+Icem+3fjbBb/wKBL+H7rrF9N5eqg3ikkC6XxtRNI6SeESn9NEdCnSwnjotv27cPIBXxaDb
j8qkl25cF3S1Bt27AM9BBvkoikkL1rJk0ucrxD1aOZ4V3wYSqQx3R7jpNczhWeL3hbzGBLolCXLy21gGtDCS3y7dJKYTQCa0JQgD
x7hrP5OStwjpVsIIDyCchKGi5W/dy4CuR0wnHvSLL/xDZ1+driqMzQS8pVLiVXG4ACtOIlyNoroc9dI+QO3V8f4tjAZdyKQADs/G
S4tELAHwR+S46AWTBC9C4ER8S67VCx45EA34wnSjT73Iu847DGDg2YZ4ziLvAc/oJJTAH/dShtjVL+q+wvK3AaRI9Nr2oJsEJ/SI
L8szv7iAr2gMzY4nGa06yxMKVNLd8BiQpeG4uhYxOv9g9PBDne5raPDl8OigpbQ+SUdE2zhKXV9fY+Cqmw3oK7SfIGIwvkyPCRiu
HpJWhJUzGnEYQN39Vibn1wKPpsI1XXQsK91vz3fg4Yie07X1yO/EvHW+fQNvDVXv+iJ7MQj8/rlM6vqBmGA4ilK+5h7j/t9N3IAY
AbeDCBeGAQYuo4GgZgdJ9EepVpwjToAJMFjDq26LKQEV7rLMWH2oVAQV+Bjq3KYFu3dLjH05dCncfcCnV1S3OPpNMhKkpli116dk
JYrHutgCzm+8RpnQfNPvB2SCNF/SOM1KmaW2Frn/ERZ1TyVutlimPedLJ+6pPe/SYkG+aaX6RoegDuVAvDnEizb5xhG8HETs6Mt5
Zruw1FCaxGQJISCjiG5IDNyw/8fImO3HgGgi6ZRm+tVCgS6u8HBIf6CrHuvT2DHV64eqi9T3I4TwODqOwOA5YEDuxB+VEWsbrRgv
lMOFONU97lid+vD6QHTFxtrGFWTBrdUbrSt4A+IA3glxv/kMGpeaVfP6+lAG+Fxm3F3/j/cgkK1JFnH/tviOnEOUOGBsiSvxxSz0
S40qPVuqWx3rdL3L0E8CvkUTJSWINwptuHy/psxl1nkIcxjtD9JX4QyCKErsX1M0HOjLmbRoWLVbT1NQJvAEXY4VoWDgawxRMLwq
VqeL3Xxh/1cY1nmpDgqeRelSu+vS97LRFEGszet2jqYRuVyWFGnPFOFd83zXqk7jve8p0hBwY56s76uaqn+uJZMXCpWInSo010jO
C124U/mXd5tOs3LeBf985YbEP8cR3W51N5lMFRDVtU/xhBEmlr8CITCIgReIx/LpY5YMlpqTuDybDCmaJUIURAVjFBv+caharbaB
FCVN1wouGgwhAea0IhPNOUlu18lJkPtl8DMqUZQE3+hUS7kyhXU3I7mNYj3/IkPPSC9a4/Cxg0LACeQgQ1Vocdfm2BCfLiWDBfQ5
13C8iz6fLmca3I80n+LMgp17UNzvj3gItrwLPCrKu5vkDCcPeXifkE+j8YWothqfrTdhvLXqUhfbV3id/P/92y76f1pzLKClJn+J
8sB2WEJ6rbvprv2LUN36AqprY2zinpQ307V5Xr3WXz7tPdSJ8HDaK/xluadEkd+eqK43Pmuv5fTXtlt18eki/0h7qYOECSSd6t5c
D8ID54wl2Phya/uVvJ9ygF5ozosCnxVnEPO5U3o23LJUd8ptgPK2iXdtCkyv+c2tgQPQaRLXzwqN5mVER9dlYouvZN4KAlZ60tmu
LdVheF0U9it1aCUdmwfJUIIN7AZBwXNmTjp2B3MWTLfiyQyPIAPVEWrh5c2kb0aGbKDL7u/VWinr3c1x9un28OrqCAwfPKCf7gYo
STlcFYubptANFEvPwZU3kAH3UC0Z1EMJNmiU8G3i9zBSVH6hCojqS6DKnkyG4qJlP6MRPWRAxBEDwnSA/tDZsVyqiPAEjdJ+gEdd
FupiFKVZ7sdd+fxge7/xYuewsd7u2FEYXpljDKZ/HLFjA/O+8PuTnt8vclz4qd/z0ZuwMuUSRm4jz0/iXGo1t2Wvz6CbZDwtmnEH
GVEAQXs3yhEtL7Ar90c6YZLKyAT4Sd8Aj0h/s7MjetcgJSjQR8uWKBKJ+iGpirPIXzoXF8hHAiroGMa0QL0fMrElTruzMYV7JHUm
aoV7mBOB+5XISUOZrbfKuR2N0vsMbanAnz+KxjrKKem/XPdT/DynYGe5fRIpRiuXWT5vU1+J6qeKPXQCNigPmRMI6CG0hy4bJEAs
Kk7eHBzvvtk/OjUkwNtQOxaJJPcjjn7t+OiGnqW/pVNyBpPFkNjJ7PBDnfoK+Ld0EMjdfeV8Qnf5NZ/XXN3BE5bpQOsXvDNqH+/U
1TvCMfB/OAln+7c0hjGYdj31/MzxZEy28QreyW3K/QB3S8UuTwnp4ecvjI+jJBq7TjrppSoUMa8CT/Z5NgkNtZOod5oU59L9EhS/
TCRoiPc0XzmzULZr+ylfL23YsGy7zuJyaeRk6vA0bIhPZvuKw4a4egRDh0iNDpIwWsVOmxQMZzV1sEmynA3xQlfyzGKS0+0coQvw
XE4mYKbQPFe9X4Lm/Abse/gRIatGMXkCqG/EkjNOpVlML/UeG6cUogtnY9at0y5T188kLlI3d4DAX2DDd3d9G4MrYIEa/mXykPCK
203he1dddJkCuN32bN+Xup3nUJlxPp9BamUywxFwEB4C5w7me6ivOb/V/J5UUfa7Y8CSXPYZSGo0LtoduvyaxNtqOkshldt/5Gt2
3+WvWP+pbkNqqmsQ3tXiz4/uvv95fX32/r/2+of1n+/jR+s/9aYdZMkVPgZthXzfhQbAsodpIxcHNys+RbZarTaeocQUhAkY5riE
CT8UQRSdp7ijAFRsvP0n45viKeRaFzo63AONgHaF0EUBkx7GQXCnSDaimwSVWCma6yxqjmIo1xxd0Rd7odmjr/aS13QzfYbil8Iu
BTRzmlld1EwaRJd4BMkkAeNyBGYOLQRIKTyM6RFvb5GDDGqtoHT8S5VJBf/TXNK0h352LmX8Ltu4i//nrP9/1u584P8Pvw+/D78P
v1/y9/8BilGkMwCuAAA=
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
