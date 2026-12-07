#!/usr/bin/env python3
"""
Download the lightweight Wan 2.2 TI2V-5B-Turbo (4-step) + Codeberg ReActor CPU models.

Total download size: ~18.9 GiB (vs ~37 GiB for the 14B MoE GPU stack):
  Wan 2.2 5B-Turbo (4-Step):
    1. Wan2_2-TI2V-5B-Turbo_fp16.safetensors (~10.2 GB) -> models/diffusion_models/
    2. umt5_xxl_fp8_e4m3fn_scaled.safetensors (~6.3 GB) -> models/text_encoders/
    3. wan2.2_vae.safetensors (~1.4 GB)                 -> models/vae/
  Codeberg ReActor (CPU ONNX):
    4. inswapper_128.onnx (~529 MB)                     -> models/insightface/
    5. GPEN-BFR-512.onnx (~280 MB)                      -> models/facerestore_models/
    6. detection_mobilenet0.25_Final.pth (~1.7 MB)      -> models/facedetection/
    7. buffalo_l (*.onnx, ~275 MB)                      -> models/insightface/models/buffalo_l/

Usage:
  python3 download_models_cpu.py --comfy-dir ./ComfyUI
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
from typing import Any

WAN_MODELS: list[dict[str, Any]] = [
    {
        'name': 'Wan 2.2 TI2V-5B-Turbo (4-Step Distilled, FP16)',
        'dest': 'models/diffusion_models/Wan2_2-TI2V-5B-Turbo_fp16.safetensors',
        'min_bytes': 8_000_000_000,
        'urls': [
            'https://huggingface.co/Kijai/WanVideo_comfy/resolve/main/Wan22-Turbo/Wan2_2-TI2V-5B-Turbo_fp16.safetensors',
        ],
    },
    {
        'name': 'UMT5-XXL FP8 Scaled Text Encoder',
        'dest': 'models/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors',
        'min_bytes': 5_000_000_000,
        'urls': [
            'https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors',
            'https://huggingface.co/Comfy-Org/Wan_2.1_ComfyUI_repackaged/resolve/main/split_files/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors',
        ],
    },
    {
        'name': 'Wan 2.2 VAE (16x16x4 High Compression)',
        'dest': 'models/vae/wan2.2_vae.safetensors',
        'min_bytes': 1_000_000_000,
        'urls': [
            'https://huggingface.co/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/vae/wan2.2_vae.safetensors',
        ],
    },
]

REACTOR_MODELS: list[dict[str, Any]] = [
    {
        'name': 'ReActor INSwapper 128 ONNX (Node 28)',
        'dest': 'models/insightface/inswapper_128.onnx',
        'min_bytes': 400_000_000,
        'urls': [
            'https://huggingface.co/datasets/Gourieff/ReActor/resolve/main/models/inswapper_128.onnx',
            'https://huggingface.co/ezioruan/inswapper_128.onnx/resolve/main/inswapper_128.onnx',
        ],
    },
    {
        'name': 'GPEN-BFR-512 Face Restore ONNX (Node 28 — CPU Fast)',
        'dest': 'models/facerestore_models/GPEN-BFR-512.onnx',
        'min_bytes': 250_000_000,
        'urls': [
            'https://huggingface.co/datasets/Gourieff/ReActor/resolve/main/models/facerestore_models/GPEN-BFR-512.onnx',
        ],
    },
    {
        'name': 'RetinaFace MobileNet0.25 Face Detection (Node 28 — CPU Fast)',
        'dest': 'models/facedetection/detection_mobilenet0.25_Final.pth',
        'min_bytes': 1_000_000,
        'urls': [
            'https://huggingface.co/camenduru/facexlib/resolve/main/detection_mobilenet0.25_Final.pth',
            'https://github.com/xinntao/facexlib/releases/download/v0.1.0/detection_mobilenet0.25_Final.pth',
        ],
    },
]

BUFFALO_ZIP_URL = 'https://huggingface.co/datasets/Gourieff/ReActor/resolve/main/models/buffalo_l.zip'


def format_size(num_bytes: float) -> str:
    for unit in ('B', 'KB', 'MB', 'GB', 'TB'):
        if num_bytes < 1024.0:
            return f'{num_bytes:.2f} {unit}'
        num_bytes /= 1024.0
    return f'{num_bytes:.2f} PB'


def download_file(url: str, dest: Path, hf_token: str | None = None) -> bool:
    dest.parent.mkdir(parents=True, exist_ok=True)
    headers: dict[str, str] = {}
    if hf_token and 'huggingface.co' in url:
        headers['Authorization'] = f'Bearer {hf_token}'

    if shutil.which('aria2c'):
        cmd = [
            'aria2c',
            '--console-log-level=warn',
            '--summary-interval=10',
            '-c', '-x', '16', '-s', '16', '-k', '1M',
            '--auto-file-renaming=false',
            '--allow-overwrite=true',
            '-d', str(dest.parent),
            '-o', dest.name,
        ]
        for k, v in headers.items():
            cmd.extend(['--header', f'{k}: {v}'])
        cmd.append(url)
        return subprocess.run(cmd).returncode == 0

    if shutil.which('curl'):
        cmd = ['curl', '-L', '-C', '-', '--fail', '--retry', '3', '-o', str(dest)]
        for k, v in headers.items():
            cmd.extend(['-H', f'{k}: {v}'])
        cmd.append(url)
        return subprocess.run(cmd).returncode == 0

    try:
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req) as resp, dest.open('wb') as out:
            shutil.copyfileobj(resp, out, length=1024 * 1024)
        return True
    except Exception as exc:
        print(f'  [ERROR] Python download failed: {exc}')
        return False


def ensure_model(comfy_dir: Path, entry: dict[str, Any], hf_token: str | None) -> bool:
    dest = comfy_dir / entry['dest']
    min_bytes = int(entry.get('min_bytes', 1_000_000))

    if dest.exists() and dest.stat().st_size >= min_bytes:
        print(f"[SKIP] {entry['name']} -> {entry['dest']} ({format_size(dest.stat().st_size)})")
        return True

    print(f"\n[DOWNLOAD] {entry['name']}")
    print(f'  -> {dest}')

    for idx, url in enumerate(entry['urls'], 1):
        print(f"  Trying URL {idx}/{len(entry['urls'])}: {url}")
        ok = download_file(url, dest, hf_token=hf_token)
        if ok and dest.exists() and dest.stat().st_size >= min_bytes:
            print(f'  [OK] Saved ({format_size(dest.stat().st_size)})')
            return True
        print('  [WARN] Download incomplete or failed; checking fallback if available...')
        if dest.exists() and dest.stat().st_size < min_bytes:
            try:
                dest.unlink()
            except OSError:
                pass

    print(f"  [FAIL] Could not download {entry['name']}!")
    return False


def ensure_buffalo_l(comfy_dir: Path, hf_token: str | None) -> bool:
    target_dir = comfy_dir / 'models' / 'insightface' / 'models' / 'buffalo_l'
    existing_onnx = list(target_dir.glob('*.onnx')) if target_dir.exists() else []
    if len(existing_onnx) >= 5:
        print(f'[SKIP] InsightFace buffalo_l ({len(existing_onnx)} onnx files present)')
        return True

    print('\n[DOWNLOAD] InsightFace buffalo_l (face analyzer for Codeberg ReActor)')
    zip_path = comfy_dir / 'models' / 'insightface' / 'models' / 'buffalo_l.zip'
    if not download_file(BUFFALO_ZIP_URL, zip_path, hf_token=hf_token):
        print('  [WARN] Could not download buffalo_l.zip (ReActor may still auto-download on first run).')
        return False

    target_dir.mkdir(parents=True, exist_ok=True)
    try:
        with zipfile.ZipFile(zip_path, 'r') as zf:
            for member in zf.infolist():
                if member.is_dir():
                    continue
                fname = Path(member.filename).name
                if not fname:
                    continue
                out_path = target_dir / fname
                with zf.open(member) as src, out_path.open('wb') as dst:
                    shutil.copyfileobj(src, dst)
        zip_path.unlink(missing_ok=True)
        extracted = list(target_dir.glob('*.onnx'))
        print(f'  [OK] Extracted {len(extracted)} ONNX files into {target_dir}')
        return len(extracted) > 0
    except Exception as exc:
        print(f'  [WARN] Failed to extract buffalo_l.zip: {exc}')
        return False


def main() -> int:
    parser = argparse.ArgumentParser(description='Download lightweight Wan 2.2 5B-Turbo 4-step + Codeberg ReActor CPU models')
    parser.add_argument('--comfy-dir', default='./ComfyUI', help='Path to ComfyUI directory')
    parser.add_argument('--hf-token', default=os.environ.get('HF_TOKEN', ''), help='Optional HuggingFace token')
    parser.add_argument('--skip-reactor-models', action='store_true', help='Skip downloading Codeberg ReActor face models')
    args = parser.parse_args()

    comfy_dir = Path(args.comfy_dir).resolve()
    hf_token = args.hf_token.strip() or None

    models = list(WAN_MODELS)
    if not args.skip_reactor_models:
        models.extend(REACTOR_MODELS)

    print('=== ComfyUI Lightweight CPU Model Downloader (Wan 2.2 5B-Turbo 4-Step + Codeberg ReActor) ===')
    print(f'Target ComfyUI dir: {comfy_dir}')

    failed = []
    for entry in models:
        if not ensure_model(comfy_dir, entry, hf_token):
            failed.append(entry['name'])

    if not args.skip_reactor_models:
        ensure_buffalo_l(comfy_dir, hf_token)

    print('\n=== Verification Summary ===')
    total_bytes = 0
    for entry in models:
        p = comfy_dir / entry['dest']
        if p.exists():
            sz = p.stat().st_size
            total_bytes += sz
            status = 'OK' if sz >= entry.get('min_bytes', 1_000_000) else 'INCOMPLETE'
            print(f"  [{status:10s}] {entry['dest']} ({format_size(sz)})")
        else:
            print(f"  [{'MISSING':10s}] {entry['dest']}")

    print(f'\nTotal verified model size: {format_size(total_bytes)}')
    if failed:
        print(f"[ERROR] Failed downloads: {', '.join(failed)}")
        return 1
    print('[SUCCESS] All lightweight Wan 2.2 5B-Turbo 4-step + Codeberg ReActor CPU models are ready!')
    return 0


if __name__ == '__main__':
    sys.exit(main())
