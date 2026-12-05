#!/usr/bin/env python3
"""
Download all models, LoRAs, and face-swap assets required by:
  wan2_2_14B_i2v_facelock_3s_480p_16fps_optimized_face_ref.json

Usage:
  python3 download_models.py --comfy-dir /content/ComfyUI
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import urllib.request
import zipfile
from pathlib import Path
from typing import List, Dict, Any

MODELS: List[Dict[str, Any]] = [
    # --- Wan 2.2 14B I2V Diffusion Models (High + Low Noise MoE, FP8 Scaled) ---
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
    # --- Text Encoder (CLIP UMT5-XXL FP8 Scaled) ---
    {
        "name": "UMT5-XXL FP8 Scaled Text Encoder",
        "dest": "models/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors",
        "min_bytes": 5_000_000_000,
        "urls": [
            "https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors",
            "https://huggingface.co/Comfy-Org/Wan_2.1_ComfyUI_repackaged/resolve/main/split_files/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors",
        ],
    },
    # --- VAE (Wan 2.1 VAE) ---
    {
        "name": "Wan 2.1 VAE",
        "dest": "models/vae/wan_2.1_vae.safetensors",
        "min_bytes": 200_000_000,
        "urls": [
            "https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/vae/wan_2.1_vae.safetensors",
            "https://huggingface.co/Comfy-Org/Wan_2.1_ComfyUI_repackaged/resolve/main/split_files/vae/wan_2.1_vae.safetensors",
        ],
    },
    # --- LoRAs ---
    {
        "name": "LightX2V 4-Step LoRA (Low Noise)",
        "dest": "models/loras/wan2.2_i2v_lightx2v_4steps_lora_v1_low_noise.safetensors",
        "min_bytes": 900_000_000,
        "urls": [
            "https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/loras/wan2.2_i2v_lightx2v_4steps_lora_v1_low_noise.safetensors",
        ],
    },
    {
        "name": "General NSFW LoRA (High Noise — NSFW-22-H-e8)",
        "dest": "models/loras/NSFW-22-H-e8.safetensors",
        "min_bytes": 400_000_000,
        "urls": [
            "https://huggingface.co/lopi999/Wan2.2-I2V_General-NSFW-LoRA/resolve/main/NSFW-22-H-e8.safetensors",
        ],
    },
    {
        "name": "General NSFW LoRA (Low Noise — NSFW-22-L-e8)",
        "dest": "models/loras/NSFW-22-L-e8.safetensors",
        "min_bytes": 400_000_000,
        "urls": [
            "https://huggingface.co/lopi999/Wan2.2-I2V_General-NSFW-LoRA/resolve/main/NSFW-22-L-e8.safetensors",
        ],
    },
    # --- ReActor FaceSwap & Face Restoration Models ---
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


def format_size(num_bytes: int) -> str:
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if num_bytes < 1024.0:
            return f"{num_bytes:.2f} {unit}"
        num_bytes /= 1024.0
    return f"{num_bytes:.2f} PB"


def download_file(url: str, dest: Path, hf_token: str | None = None) -> bool:
    dest.parent.mkdir(parents=True, exist_ok=True)
    headers: Dict[str, str] = {}
    if hf_token and "huggingface.co" in url:
        headers["Authorization"] = f"Bearer {hf_token}"

    if shutil.which("aria2c"):
        cmd = [
            "aria2c",
            "--console-log-level=warn",
            "--summary-interval=10",
            "-c",
            "-x",
            "16",
            "-s",
            "16",
            "-k",
            "1M",
            "--auto-file-renaming=false",
            "--allow-overwrite=true",
            "-d",
            str(dest.parent),
            "-o",
            dest.name,
        ]
        for k, v in headers.items():
            cmd.extend(["--header", f"{k}: {v}"])
        cmd.append(url)
        res = subprocess.run(cmd)
        return res.returncode == 0

    if shutil.which("curl"):
        cmd = ["curl", "-L", "-C", "-", "--fail", "--retry", "3", "-o", str(dest)]
        for k, v in headers.items():
            cmd.extend(["-H", f"{k}: {v}"])
        cmd.append(url)
        res = subprocess.run(cmd)
        return res.returncode == 0

    # Pure Python fallback
    try:
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req) as resp, open(dest, "wb") as out:
            shutil.copyfileobj(resp, out, length=1024 * 1024)
        return True
    except Exception as exc:
        print(f"  [ERROR] Python download failed: {exc}")
        return False


def ensure_model(comfy_dir: Path, entry: Dict[str, Any], hf_token: str | None) -> bool:
    dest = comfy_dir / entry["dest"]
    min_bytes = entry.get("min_bytes", 1_000_000)

    if dest.exists() and dest.stat().st_size >= min_bytes:
        print(f"[SKIP] {entry['name']} -> {entry['dest']} ({format_size(dest.stat().st_size)})")
        return True

    print(f"\n[DOWNLOAD] {entry['name']}")
    print(f"  -> {dest}")

    for idx, url in enumerate(entry["urls"], 1):
        print(f"  Trying URL {idx}/{len(entry['urls'])}: {url}")
        ok = download_file(url, dest, hf_token=hf_token)
        if ok and dest.exists() and dest.stat().st_size >= min_bytes:
            print(f"  [OK] Saved ({format_size(dest.stat().st_size)})")
            return True
        print("  [WARN] Download incomplete or failed, checking fallback if available...")
        if dest.exists() and dest.stat().st_size < min_bytes:
            try:
                dest.unlink()
            except OSError:
                pass

    print(f"  [FAIL] Could not download {entry['name']}!")
    return False


def ensure_buffalo_l(comfy_dir: Path, hf_token: str | None) -> bool:
    target_dir = comfy_dir / "models" / "insightface" / "models" / "buffalo_l"
    existing_onnx = list(target_dir.glob("*.onnx")) if target_dir.exists() else []
    if len(existing_onnx) >= 5:
        print(f"[SKIP] InsightFace buffalo_l ({len(existing_onnx)} onnx files present)")
        return True

    print("\n[DOWNLOAD] InsightFace buffalo_l (face detector/analyzer for ReActor)")
    zip_path = comfy_dir / "models" / "insightface" / "models" / "buffalo_l.zip"
    if not download_file(BUFFALO_ZIP_URL, zip_path, hf_token=hf_token):
        print("  [WARN] Could not download buffalo_l.zip (ReActor may still auto-download on first run).")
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
                out_path = target_dir / fname
                with zf.open(member) as src, open(out_path, "wb") as dst:
                    shutil.copyfileobj(src, dst)
        zip_path.unlink(missing_ok=True)
        extracted = list(target_dir.glob("*.onnx"))
        print(f"  [OK] Extracted {len(extracted)} ONNX files into {target_dir}")
        return len(extracted) > 0
    except Exception as exc:
        print(f"  [WARN] Failed to extract buffalo_l.zip: {exc}")
        return False


def main() -> int:
    parser = argparse.ArgumentParser(description="Download Wan 2.2 14B FaceLock models for ComfyUI")
    parser.add_argument("--comfy-dir", default="./ComfyUI", help="Path to ComfyUI directory")
    parser.add_argument("--hf-token", default=os.environ.get("HF_TOKEN", ""), help="Optional HuggingFace token")
    args = parser.parse_args()

    comfy_dir = Path(args.comfy_dir).resolve()
    hf_token = args.hf_token.strip() or None

    print(f"=== ComfyUI Model Downloader (Wan 2.2 14B I2V FaceLock) ===")
    print(f"Target ComfyUI dir: {comfy_dir}")

    failed = []
    for entry in MODELS:
        if not ensure_model(comfy_dir, entry, hf_token):
            failed.append(entry["name"])

    ensure_buffalo_l(comfy_dir, hf_token)

    print("\n=== Verification Summary ===")
    total_bytes = 0
    for entry in MODELS:
        p = comfy_dir / entry["dest"]
        if p.exists():
            sz = p.stat().st_size
            total_bytes += sz
            status = "OK" if sz >= entry.get("min_bytes", 1_000_000) else "INCOMPLETE"
            print(f"  [{status:10s}] {entry['dest']} ({format_size(sz)})")
        else:
            print(f"  [{'MISSING':10s}] {entry['dest']}")

    print(f"\nTotal verified model size: {format_size(total_bytes)}")
    if failed:
        print(f"[ERROR] Failed downloads: {', '.join(failed)}")
        return 1
    print("[SUCCESS] All required models & LoRAs are ready!")
    return 0


if __name__ == "__main__":
    sys.exit(main())
