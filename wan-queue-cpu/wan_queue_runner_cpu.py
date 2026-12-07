#!/usr/bin/env python3
"""Sequential Wan 2.2 ComfyUI scene queue runner optimized for Ubuntu CPU-only (no GPU).

Key CPU-specific enhancements over the GPU runner:
  - Unlimited or long-duration timeouts (default: 0 = unlimited) with gentle polling.
  - Periodic heartbeat logs showing elapsed time, ComfyUI queue state, Ubuntu RAM/Swap & CPU load.
  - Resilient HTTP polling that tolerates brief ComfyUI CPU-load stalls and detects OOM crashes.
  - Resumes already-running ComfyUI jobs after SSH/runner restarts instead of wasting hours of work.
  - CPU-safe workflow adaptation (forces CLIP to CPU, prevents CUDA-only FP8 fast mode, optional
    resolution/steps overrides, and automatic rewiring when ReActor/ColorMatch are disabled or absent).
  - Single-instance PID lockfile (fcntl.flock) to prevent concurrent CPU runs from OOM-killing Ubuntu.
  - Pre-scene RAM/Swap checks, between-scene ComfyUI /free + cooldown, and POSIX SIGTERM handling.
  - FFmpeg lossless concat with automatic CPU libx264 re-encode fallback if clip streams differ.
"""
from __future__ import annotations

import argparse
import json
import logging
import os
import platform
import shutil
import signal
import sqlite3
import subprocess
import sys
import time
import uuid
from pathlib import Path
from typing import Any

import requests

try:
    import fcntl  # POSIX file locking (Ubuntu/Linux)
except ImportError:
    fcntl = None  # type: ignore[assignment]

ROOT = Path(__file__).resolve().parent


# ---------------------------------------------------------------------------
# Basic I/O, formatting & logging helpers
# ---------------------------------------------------------------------------

def load_json(path: Path) -> Any:
    with path.open('r', encoding='utf-8') as f:
        return json.load(f)


def resolve_cfg_path(raw: str | Path, base_dir: Path) -> Path:
    p = Path(raw).expanduser()
    return p if p.is_absolute() else (base_dir / p).resolve()


def _is_set(value: Any) -> bool:
    return value is not None and not (isinstance(value, str) and not value.strip())


def format_duration(seconds: float) -> str:
    total = max(0, int(round(seconds)))
    h, rem = divmod(total, 3600)
    m, s = divmod(rem, 60)
    return f'{h:02d}:{m:02d}:{s:02d}'


def setup_logging(log_dir: Path) -> None:
    log_dir.mkdir(parents=True, exist_ok=True)
    root_logger = logging.getLogger()
    root_logger.handlers.clear()
    logging.basicConfig(
        level=logging.INFO,
        format='%(asctime)s | %(levelname)s | %(message)s',
        handlers=[
            logging.StreamHandler(sys.stdout),
            logging.FileHandler(log_dir / 'queue_cpu.log', encoding='utf-8'),
        ],
    )


# ---------------------------------------------------------------------------
# Ubuntu / Linux CPU & Memory monitoring (pure stdlib)
# ---------------------------------------------------------------------------

def get_ubuntu_system_stats() -> dict[str, Any]:
    """Read Linux RAM, Swap, CPU cores, and load averages from /proc."""
    stats: dict[str, Any] = {
        'os': platform.system(),
        'cpu_count': os.cpu_count() or 1,
        'ram_total_gb': None,
        'ram_avail_gb': None,
        'swap_total_gb': None,
        'swap_free_gb': None,
        'load_1m': None,
    }
    meminfo = Path('/proc/meminfo')
    if meminfo.exists():
        try:
            values: dict[str, int] = {}
            for line in meminfo.read_text(encoding='utf-8', errors='ignore').splitlines():
                parts = line.split()
                if len(parts) >= 2 and parts[0].endswith(':'):
                    key = parts[0][:-1]
                    try:
                        values[key] = int(parts[1])  # KiB
                    except ValueError:
                        pass
            kib_to_gib = 1024.0 * 1024.0
            if 'MemTotal' in values:
                stats['ram_total_gb'] = values['MemTotal'] / kib_to_gib
            if 'MemAvailable' in values:
                stats['ram_avail_gb'] = values['MemAvailable'] / kib_to_gib
            elif 'MemFree' in values:
                stats['ram_avail_gb'] = values['MemFree'] / kib_to_gib
            if 'SwapTotal' in values:
                stats['swap_total_gb'] = values['SwapTotal'] / kib_to_gib
            if 'SwapFree' in values:
                stats['swap_free_gb'] = values['SwapFree'] / kib_to_gib
        except OSError:
            pass
    try:
        load1, _, _ = os.getloadavg()
        stats['load_1m'] = load1
    except (AttributeError, OSError):
        pass
    return stats


def format_sys_stats(stats: dict[str, Any]) -> str:
    parts = [f"CPU={stats.get('cpu_count', '?')}c"]
    if stats.get('load_1m') is not None:
        parts.append(f"load1={stats['load_1m']:.2f}")
    if stats.get('ram_avail_gb') is not None and stats.get('ram_total_gb') is not None:
        parts.append(f"RAM avail={stats['ram_avail_gb']:.1f}/{stats['ram_total_gb']:.1f} GiB")
    if stats.get('swap_total_gb') is not None and stats['swap_total_gb'] > 0:
        parts.append(f"Swap free={stats['swap_free_gb']:.1f}/{stats['swap_total_gb']:.1f} GiB")
    return ' | '.join(parts)


class SingleInstanceLock:
    """POSIX flock guard so two CPU queue runners cannot run simultaneously and cause OOM."""

    def __init__(self, lock_path: Path):
        self.lock_path = lock_path
        self._fp = None

    def acquire(self) -> None:
        self.lock_path.parent.mkdir(parents=True, exist_ok=True)
        self._fp = self.lock_path.open('a+', encoding='utf-8')
        if fcntl is not None:
            try:
                fcntl.flock(self._fp.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                self._fp.seek(0)
                existing_pid = self._fp.read().strip() or 'unknown'
                self._fp.close()
                self._fp = None
                raise RuntimeError(
                    f'Another CPU queue runner is already running (lock: {self.lock_path}, PID={existing_pid}). '
                    'Wait for it to finish or stop it before starting a new run.'
                )
        self._fp.seek(0)
        self._fp.truncate()
        self._fp.write(f'{os.getpid()}\n')
        self._fp.flush()

    def release(self) -> None:
        if self._fp is not None:
            try:
                if fcntl is not None:
                    fcntl.flock(self._fp.fileno(), fcntl.LOCK_UN)
            except OSError:
                pass
            try:
                self._fp.close()
            except OSError:
                pass
            self._fp = None


# ---------------------------------------------------------------------------
# SQLite queue state
# ---------------------------------------------------------------------------

def db_connect(path: Path) -> sqlite3.Connection:
    path.parent.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(path)
    con.execute('''CREATE TABLE IF NOT EXISTS scenes (
        scene_id TEXT PRIMARY KEY,
        position INTEGER NOT NULL,
        prompt TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending',
        prompt_id TEXT,
        input_image TEXT,
        video_path TEXT,
        last_frame_path TEXT,
        error TEXT,
        updated_at TEXT DEFAULT CURRENT_TIMESTAMP
    )''')
    cols = {r[1] for r in con.execute('PRAGMA table_info(scenes)')}
    if 'frames' not in cols:
        con.execute('ALTER TABLE scenes ADD COLUMN frames INTEGER')
    if 'fps' not in cols:
        con.execute('ALTER TABLE scenes ADD COLUMN fps INTEGER')
    if 'elapsed_seconds' not in cols:
        con.execute('ALTER TABLE scenes ADD COLUMN elapsed_seconds REAL')
    con.commit()
    return con


def sync_scenes(con: sqlite3.Connection, scenes: list[dict[str, Any]]) -> None:
    """Add/update scene prompts while retaining completed and in-flight scene records."""
    for i, scene in enumerate(scenes):
        sid = str(scene.get('id', i + 1))
        prompt = str(scene['prompt'])
        row = con.execute('SELECT prompt, status FROM scenes WHERE scene_id=?', (sid,)).fetchone()
        if row is None:
            con.execute(
                "INSERT INTO scenes(scene_id, position, prompt, status) VALUES(?, ?, ?, 'pending')",
                (sid, i, prompt),
            )
        elif row[0] != prompt and row[1] not in ('completed', 'running'):
            con.execute(
                "UPDATE scenes SET position=?, prompt=?, status='pending', error=NULL, "
                "updated_at=CURRENT_TIMESTAMP WHERE scene_id=?",
                (i, prompt, sid),
            )
        else:
            con.execute('UPDATE scenes SET position=? WHERE scene_id=?', (i, sid))
    con.commit()


# ---------------------------------------------------------------------------
# Frame / FPS resolution
# ---------------------------------------------------------------------------

def snap_frames(frames: int) -> int:
    """Snap to the nearest Wan-compatible 4n+1 frame count (minimum 5)."""
    return max(5, 4 * round((frames - 1) / 4) + 1)


def resolve_fps(scene: dict[str, Any], settings: dict[str, Any]) -> int:
    raw = scene.get('fps') if _is_set(scene.get('fps')) else settings.get('fps', 16)
    fps = int(float(raw))
    if fps <= 0:
        raise ValueError(f"Scene {scene.get('id')}: fps must be > 0; got {raw}")
    return fps


def resolve_frames(
    scene: dict[str, Any],
    settings: dict[str, Any],
    fps: int,
    cli_frames: int | None = None,
) -> tuple[int, str]:
    """Return (frames, source).

    Priority: scene.frames > scene.duration_seconds > --frames CLI > settings.frames
    > settings.duration_seconds > 33 (CPU-friendly fallback).
    Values that are not 4n+1 are snapped.
    """
    sid = scene.get('id')
    candidates = [
        ('scene.frames', scene.get('frames'), False),
        ('scene.duration_seconds', scene.get('duration_seconds'), True),
        ('--frames', cli_frames, False),
        ('settings.frames', settings.get('frames'), False),
        ('settings.duration_seconds', settings.get('duration_seconds'), True),
    ]
    for source, value, is_seconds in candidates:
        if not _is_set(value):
            continue
        try:
            num = float(value)
        except (TypeError, ValueError):
            raise ValueError(f'Scene {sid}: {source} must be a number; got {value!r}')
        if num <= 0:
            raise ValueError(f'Scene {sid}: {source} must be > 0; got {value!r}')
        raw = num * fps if is_seconds else num
        frames = snap_frames(int(round(raw)))
        if not is_seconds and frames != int(round(raw)):
            logging.warning('Scene %s: %s=%s is not 4n+1 -> snapped to %d', sid, source, value, frames)
        return frames, source
    return 25, 'cpu_fallback'


# ---------------------------------------------------------------------------
# ComfyUI HTTP API helpers
# ---------------------------------------------------------------------------

def comfy_get_system_stats(base_url: str, timeout: int = 30) -> dict[str, Any]:
    r = requests.get(base_url.rstrip('/') + '/system_stats', timeout=timeout)
    r.raise_for_status()
    return r.json()


def comfy_get_object_info(base_url: str, timeout: int = 60) -> set[str]:
    """Fetch registered ComfyUI node class_types so optional nodes can be checked."""
    try:
        r = requests.get(base_url.rstrip('/') + '/object_info', timeout=timeout)
        if r.ok:
            data = r.json()
            if isinstance(data, dict):
                return set(data.keys())
    except Exception as exc:
        logging.warning('Could not query ComfyUI /object_info (%s); skipping node auto-detection.', exc)
    return set()


def comfy_upload(base_url: str, image_path: Path, subfolder: str = 'wan_queue_cpu') -> str:
    image_path = image_path.resolve()
    with image_path.open('rb') as f:
        r = requests.post(
            base_url.rstrip('/') + '/upload/image',
            files={'image': (image_path.name, f, 'image/png')},
            data={'type': 'input', 'overwrite': 'true', 'subfolder': subfolder},
            timeout=180,
        )
    r.raise_for_status()
    data = r.json()
    name = data.get('name', image_path.name)
    folder = data.get('subfolder', subfolder)
    return f'{folder}/{name}' if folder else name


def submit_prompt(base_url: str, workflow: dict[str, Any], client_id: str) -> str:
    r = requests.post(
        base_url.rstrip('/') + '/prompt',
        json={'prompt': workflow, 'client_id': client_id},
        timeout=180,
    )
    if not r.ok:
        raise RuntimeError(f'ComfyUI /prompt error {r.status_code}: {r.text[:3000]}')
    data = r.json()
    if 'prompt_id' not in data:
        raise RuntimeError(f'ComfyUI did not return prompt_id: {data}')
    return str(data['prompt_id'])


def comfy_free_memory(base_url: str) -> None:
    """Ask ComfyUI to unload cached models and free system RAM between CPU scenes."""
    try:
        r = requests.post(
            base_url.rstrip('/') + '/free',
            json={'unload_models': True, 'free_memory': True},
            timeout=60,
        )
        if r.ok:
            logging.info('Requested ComfyUI /free (unload_models + free_memory).')
    except Exception as exc:
        logging.debug('ComfyUI /free skipped: %s', exc)


def comfy_prompt_queue_state(base_url: str, prompt_id: str, timeout: int = 30) -> str:
    """Return 'RUNNING', 'QUEUED (#n)', or 'NOT_IN_QUEUE' for prompt_id."""
    try:
        r = requests.get(base_url.rstrip('/') + '/queue', timeout=timeout)
        if not r.ok:
            return 'QUEUE_ERR'
        data = r.json()
        for entry in data.get('queue_running', []):
            if isinstance(entry, list) and len(entry) >= 2 and str(entry[1]) == prompt_id:
                return 'RUNNING'
        for idx, entry in enumerate(data.get('queue_pending', []), start=1):
            if isinstance(entry, list) and len(entry) >= 2 and str(entry[1]) == prompt_id:
                return f'QUEUED (#{idx})'
        return 'NOT_IN_QUEUE'
    except Exception:
        return 'BUSY'


def comfy_check_history_once(base_url: str, prompt_id: str, timeout: int = 60) -> dict[str, Any] | None:
    r = requests.get(base_url.rstrip('/') + f'/history/{prompt_id}', timeout=timeout)
    r.raise_for_status()
    data = r.json()
    item = data.get(prompt_id)
    if not item:
        return None
    status = item.get('status', {})
    if status.get('status_str') == 'error' or (status.get('completed') is False and status.get('messages')):
        raise RuntimeError(f'ComfyUI job failed: {status}')
    if item.get('outputs'):
        return item
    return None


def wait_history_cpu(
    base_url: str,
    prompt_id: str,
    scene_id: str,
    poll_seconds: int,
    timeout_seconds: int,
    heartbeat_seconds: int,
    max_poll_errors: int,
) -> tuple[dict[str, Any], float]:
    """Wait for a long-running CPU ComfyUI prompt with heartbeat logs & retry resilience.

    timeout_seconds <= 0 means unlimited (recommended for CPU inference).
    """
    start = time.time()
    last_heartbeat = start
    consecutive_errors = 0
    not_in_queue_streak = 0

    while True:
        elapsed = time.time() - start
        if timeout_seconds > 0 and elapsed >= timeout_seconds:
            raise TimeoutError(
                f'Timed out after {format_duration(elapsed)} waiting for ComfyUI prompt {prompt_id}. '
                'For CPU rendering, set timeout_seconds=0 (unlimited) in config_cpu.json or --timeout 0.'
            )

        try:
            item = comfy_check_history_once(base_url, prompt_id, timeout=90)
            consecutive_errors = 0
            if item is not None:
                return item, time.time() - start
        except RuntimeError:
            raise
        except requests.exceptions.ConnectionError as exc:
            consecutive_errors += 1
            logging.warning(
                'Scene %s: ComfyUI connection error (%d/%d): %s',
                scene_id, consecutive_errors, max_poll_errors, exc,
            )
            if consecutive_errors >= max_poll_errors:
                raise RuntimeError(
                    f'Lost connection to ComfyUI ({base_url}) {consecutive_errors} times consecutively '
                    f'while waiting for prompt {prompt_id}. On Ubuntu CPU, ComfyUI may have been killed '
                    'by the Linux OOM killer — check with: dmesg -T | grep -i -E "killed process|oom"'
                ) from exc
        except requests.exceptions.RequestException as exc:
            consecutive_errors += 1
            logging.warning(
                'Scene %s: transient ComfyUI HTTP poll error (%d/%d): %s',
                scene_id, consecutive_errors, max_poll_errors, exc,
            )
            if consecutive_errors >= max_poll_errors:
                raise RuntimeError(
                    f'ComfyUI polling failed {consecutive_errors} consecutive times for prompt {prompt_id}: {exc}'
                ) from exc

        now = time.time()
        if heartbeat_seconds > 0 and (now - last_heartbeat) >= heartbeat_seconds:
            q_state = comfy_prompt_queue_state(base_url, prompt_id)
            sys_stats = get_ubuntu_system_stats()
            logging.info(
                'Scene %s | elapsed=%s | ComfyUI=%s | %s',
                scene_id,
                format_duration(now - start),
                q_state,
                format_sys_stats(sys_stats),
            )
            last_heartbeat = now

            if q_state == 'NOT_IN_QUEUE':
                not_in_queue_streak += 1
                # Double-check history immediately in case it finished right between checks.
                try:
                    item = comfy_check_history_once(base_url, prompt_id, timeout=60)
                    if item is not None:
                        return item, time.time() - start
                except RuntimeError:
                    raise
                except requests.exceptions.RequestException:
                    pass
                if not_in_queue_streak >= 3:
                    raise RuntimeError(
                        f'Prompt {prompt_id} disappeared from ComfyUI /queue without producing history outputs. '
                        'ComfyUI may have restarted or been interrupted.'
                    )
            else:
                not_in_queue_streak = 0

        sleep_sec = poll_seconds if consecutive_errors == 0 else min(poll_seconds * 3, poll_seconds * (consecutive_errors + 1))
        time.sleep(max(1, sleep_sec))


def collect_records(obj: Any, found: list[dict[str, Any]] | None = None) -> list[dict[str, Any]]:
    if found is None:
        found = []
    if isinstance(obj, dict):
        if isinstance(obj.get('filename'), str):
            found.append(obj)
        for v in obj.values():
            collect_records(v, found)
    elif isinstance(obj, list):
        for v in obj:
            collect_records(v, found)
    return found


def download_record(base_url: str, record: dict[str, Any], dest: Path) -> Path:
    params = {
        'filename': record['filename'],
        'subfolder': record.get('subfolder', ''),
        'type': record.get('type', 'output'),
    }
    r = requests.get(base_url.rstrip('/') + '/view', params=params, stream=True, timeout=600)
    r.raise_for_status()
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + '.part')
    with tmp.open('wb') as f:
        for chunk in r.iter_content(1024 * 1024):
            if chunk:
                f.write(chunk)
    tmp.replace(dest)
    return dest


def get_node_records(outputs: dict[str, Any], node_id: str) -> list[dict[str, Any]]:
    node = outputs.get(str(node_id), {})
    return collect_records(node)


# ---------------------------------------------------------------------------
# CPU-safe workflow adaptation & scene parameter injection
# ---------------------------------------------------------------------------

def _replace_node_refs(wf: dict[str, Any], old_ids: set[str], replacement_ref: list[Any]) -> None:
    """Rewrite any [node_id, slot] link pointing to old_ids -> replacement_ref."""
    for node in wf.values():
        if not isinstance(node, dict):
            continue
        inputs = node.get('inputs')
        if not isinstance(inputs, dict):
            continue
        for key, val in list(inputs.items()):
            if isinstance(val, list) and len(val) == 2 and str(val[0]) in old_ids:
                inputs[key] = list(replacement_ref)


def prepare_cpu_workflow_template(
    workflow: dict[str, Any],
    cpu_cfg: dict[str, Any],
    available_nodes: set[str],
    disable_reactor_cli: bool = False,
    disable_color_match_cli: bool = False,
) -> tuple[dict[str, Any], dict[str, bool]]:
    """Adapt workflow template once for CPU execution and optional missing custom nodes."""
    wf = json.loads(json.dumps(workflow))
    features = {'reactor_active': False, 'color_match_active': False}

    # 1. Force CLIP loader to CPU device so it never attempts CUDA allocation.
    if cpu_cfg.get('force_clip_cpu', True):
        for nid, node in wf.items():
            if isinstance(node, dict) and node.get('class_type') == 'CLIPLoader':
                node.setdefault('inputs', {})['device'] = 'cpu'
                logging.info('CPU adapt: Node %s (CLIPLoader) device -> cpu', nid)

    # 2. Ensure UNETLoader weight_dtype is CPU-safe (CUDA-only fp8_e4m3fn_fast crashes on CPU).
    safe_dtype = str(cpu_cfg.get('safe_weight_dtype', 'default') or 'default')
    for nid, node in wf.items():
        if isinstance(node, dict) and node.get('class_type') == 'UNETLoader':
            cur = str(node.get('inputs', {}).get('weight_dtype', 'default'))
            if cur == 'fp8_e4m3fn_fast' or (safe_dtype and cur != safe_dtype):
                node.setdefault('inputs', {})['weight_dtype'] = safe_dtype
                logging.info('CPU adapt: Node %s (UNETLoader) weight_dtype %s -> %s', nid, cur, safe_dtype)

    # 3. ReActor handling (Nodes 25-29).
    has_reactor_nodes = '28' in wf and wf['28'].get('class_type') == 'ReActorFaceSwapOpt'
    want_reactor = bool(cpu_cfg.get('enable_reactor', True)) and not disable_reactor_cli
    reactor_installed = (not available_nodes) or ('ReActorFaceSwapOpt' in available_nodes)

    if has_reactor_nodes:
        if want_reactor and reactor_installed:
            features['reactor_active'] = True
            if 'inputs' in wf['28']:
                fd = cpu_cfg.get('reactor_facedetection')
                if _is_set(fd):
                    wf['28']['inputs']['facedetection'] = str(fd)
                fr = cpu_cfg.get('reactor_face_restore')
                if _is_set(fr):
                    wf['28']['inputs']['face_restore_model'] = str(fr)
        else:
            reason = 'disabled by config/CLI' if not want_reactor else 'ReActorFaceSwapOpt not installed in ComfyUI'
            logging.info('CPU adapt: Bypassing ReActor nodes (25-29) [%s]; rewiring directly from Node 19 (VAEDecode).', reason)
            upstream_ref = wf['28'].get('inputs', {}).get('input_image', ['19', 0])
            for nid in ('25', '26', '27', '28', '29'):
                wf.pop(nid, None)
            _replace_node_refs(wf, {'28', '29'}, upstream_ref)

    # 4. ColorMatch handling (Nodes 30-32).
    has_cm_nodes = '32' in wf and wf['32'].get('class_type') in ('ColorMatch', 'ColorMatchV2')
    want_cm = bool(cpu_cfg.get('enable_color_match', True)) and not disable_color_match_cli
    cm_class = wf['32'].get('class_type') if has_cm_nodes else 'ColorMatch'
    cm_installed = (not available_nodes) or (cm_class in available_nodes)

    if has_cm_nodes:
        if want_cm and cm_installed:
            features['color_match_active'] = True
            if 'color_match_multithread' in cpu_cfg and 'inputs' in wf['32']:
                wf['32']['inputs']['multithread'] = bool(cpu_cfg['color_match_multithread'])
        else:
            reason = 'disabled by config/CLI' if not want_cm else f'{cm_class} not installed in ComfyUI'
            logging.info('CPU adapt: Bypassing ColorMatch nodes (30-32) [%s]; rewiring video/frame outputs directly.', reason)
            upstream_ref = wf['32'].get('inputs', {}).get('image_target', ['19', 0])
            for nid in ('30', '31', '32'):
                wf.pop(nid, None)
            _replace_node_refs(wf, {'32'}, upstream_ref)

    return wf, features


def set_scene_parameters(
    workflow: dict[str, Any],
    scene: dict[str, Any],
    settings: dict[str, Any],
    cpu_cfg: dict[str, Any],
    uploaded_image: str,
    position: int,
    uploaded_face_image: str | None = None,
    uploaded_master_image: str | None = None,
    cli_overrides: dict[str, Any] | None = None,
) -> tuple[dict[str, Any], int, int]:
    cli_overrides = cli_overrides or {}
    wf = json.loads(json.dumps(workflow))
    sid = str(scene.get('id', position + 1))

    # Input start image (Node 12)
    wf['12']['inputs']['image'] = uploaded_image

    # Optional Face Reference (Node 25) & Reference Master (Node 30)
    if uploaded_face_image and '25' in wf and 'inputs' in wf['25']:
        wf['25']['inputs']['image'] = uploaded_face_image
    if uploaded_master_image and '30' in wf and 'inputs' in wf['30']:
        wf['30']['inputs']['image'] = uploaded_master_image

    # Optional ColorMatch overrides (Node 32)
    if '32' in wf and wf['32'].get('class_type') in ('ColorMatch', 'ColorMatchV2') and 'inputs' in wf['32']:
        cm_method = scene.get('color_match_method') if _is_set(scene.get('color_match_method')) else settings.get('color_match_method')
        if _is_set(cm_method):
            wf['32']['inputs']['method'] = str(cm_method)
        cm_strength = scene.get('color_match_strength') if _is_set(scene.get('color_match_strength')) else settings.get('color_match_strength')
        if _is_set(cm_strength):
            val = float(cm_strength)
            if val < 0.0:
                raise ValueError(f'Scene {sid}: color_match_strength must be >= 0; got {cm_strength!r}')
            wf['32']['inputs']['strength'] = val

    # Optional resolution override (megapixels on Node 13 and Node 31)
    mp = (
        scene.get('megapixels')
        if _is_set(scene.get('megapixels'))
        else (cli_overrides.get('megapixels') if _is_set(cli_overrides.get('megapixels')) else cpu_cfg.get('megapixels'))
    )
    if _is_set(mp):
        mp_val = float(mp)
        if mp_val <= 0:
            raise ValueError(f'Scene {sid}: megapixels must be > 0; got {mp!r}')
        for nid in ('13', '31'):
            if nid in wf and wf[nid].get('class_type') == 'ImageScaleToTotalPixels' and 'inputs' in wf[nid]:
                wf[nid]['inputs']['megapixels'] = mp_val

    # Optional steps / CFG overrides (supports single-stage KSampler & dual-stage KSamplerAdvanced)
    sampler_node = wf.get('17', {})
    is_single_sampler = sampler_node.get('class_type') == 'KSampler' or '18' not in wf

    steps_from_scene = _is_set(scene.get('steps'))
    steps_from_cli = _is_set(cli_overrides.get('steps'))
    steps_raw = (
        scene.get('steps')
        if steps_from_scene
        else (cli_overrides.get('steps') if steps_from_cli else cpu_cfg.get('steps'))
    )

    effective_steps: int | None = None
    if _is_set(steps_raw):
        effective_steps = int(steps_raw)
        min_steps = 1 if is_single_sampler else 2
        if effective_steps < min_steps:
            raise ValueError(f'Scene {sid}: steps must be >= {min_steps}; got {steps_raw!r}')
        if '17' in wf and 'inputs' in wf['17']:
            wf['17']['inputs']['steps'] = effective_steps
        if not is_single_sampler and '18' in wf and 'inputs' in wf['18']:
            wf['18']['inputs']['steps'] = effective_steps

    if not is_single_sampler:
        high_from_scene = _is_set(scene.get('high_end_step'))
        high_from_cli = _is_set(cli_overrides.get('high_end_step'))
        # Only inherit cpu_cfg.high_end_step if steps was not overridden at a higher precedence level.
        if high_from_scene:
            high_end_raw = scene.get('high_end_step')
        elif high_from_cli:
            high_end_raw = cli_overrides.get('high_end_step')
        elif not (steps_from_scene or steps_from_cli):
            high_end_raw = cpu_cfg.get('high_end_step')
        else:
            high_end_raw = None

        if effective_steps is not None and not _is_set(high_end_raw):
            auto_split = max(1, min(effective_steps - 1, int(round(effective_steps * (5.0 / 14.0)))))
            if '17' in wf and 'inputs' in wf['17']:
                wf['17']['inputs']['end_at_step'] = auto_split
            if '18' in wf and 'inputs' in wf['18']:
                wf['18']['inputs']['start_at_step'] = auto_split
        elif _is_set(high_end_raw):
            split_val = int(high_end_raw)
            if split_val < 1:
                raise ValueError(f'Scene {sid}: high_end_step must be >= 1; got {high_end_raw!r}')
            if effective_steps is not None and split_val >= effective_steps:
                split_val = max(1, effective_steps - 1)
                logging.warning('Scene %s: clamped high_end_step to %d (steps=%d)', sid, split_val, effective_steps)
            if '17' in wf and 'inputs' in wf['17']:
                wf['17']['inputs']['end_at_step'] = split_val
            if '18' in wf and 'inputs' in wf['18']:
                wf['18']['inputs']['start_at_step'] = split_val

    cfg_raw = (
        scene.get('cfg')
        if _is_set(scene.get('cfg'))
        else (
            cli_overrides.get('cfg')
            if _is_set(cli_overrides.get('cfg'))
            else (
                scene.get('cfg_high')
                if _is_set(scene.get('cfg_high'))
                else (cpu_cfg.get('cfg') if _is_set(cpu_cfg.get('cfg')) else cpu_cfg.get('cfg_high'))
            )
        )
    )
    if _is_set(cfg_raw) and '17' in wf and 'inputs' in wf['17']:
        wf['17']['inputs']['cfg'] = float(cfg_raw)

    # Positive prompt (Node 15)
    prefix = str(scene.get('prompt_prefix', settings.get('prompt_prefix', '')))
    suffix = str(scene.get('prompt_suffix', settings.get('prompt_suffix', '')))
    wf['15']['inputs']['text'] = (prefix + str(scene['prompt']) + suffix).strip()

    # Optional negative prompt override (Node 11)
    neg = scene.get('negative_prompt')
    if not _is_set(neg) and cpu_cfg.get('apply_settings_negative_prompt', False):
        neg = settings.get('negative_prompt')
    if _is_set(neg) and '11' in wf and 'inputs' in wf['11']:
        wf['11']['inputs']['text'] = str(neg).strip()

    # Frames, FPS, and last-frame batch index
    fps = resolve_fps(scene, settings)
    frames, _ = resolve_frames(scene, settings, fps, cli_frames=cli_overrides.get('frames'))
    wf['16']['inputs']['length'] = frames
    wf['20']['inputs']['fps'] = fps
    wf['22']['inputs']['batch_index'] = frames - 1

    # Seed (KSampler uses 'seed', KSamplerAdvanced uses 'noise_seed')
    if 'seed' in scene and _is_set(scene['seed']):
        seed = int(scene['seed'])
    else:
        seed = int(settings.get('base_seed', 1001)) + position
    if '17' in wf and 'inputs' in wf['17']:
        if wf['17'].get('class_type') == 'KSampler' or 'seed' in wf['17']['inputs']:
            wf['17']['inputs']['seed'] = seed
        else:
            wf['17']['inputs']['noise_seed'] = seed

    # Unique output prefixes
    safe_id = ''.join(c if c.isalnum() or c in '-_' else '_' for c in sid)
    wf['21']['inputs']['filename_prefix'] = f'video/wan_queue_cpu/scene_{position + 1:04d}_{safe_id}'
    wf['23']['inputs']['filename_prefix'] = f'last_frame/wan_queue_cpu/scene_{position + 1:04d}_{safe_id}'
    return wf, frames, fps


# ---------------------------------------------------------------------------
# Pre-scene RAM check & scene execution
# ---------------------------------------------------------------------------

def pre_scene_memory_check(base_url: str, cpu_cfg: dict[str, Any], strict_ram: bool) -> None:
    min_gb = float(cpu_cfg.get('min_available_ram_gb', 8.0))
    if min_gb <= 0:
        return
    stats = get_ubuntu_system_stats()
    ram_avail = stats.get('ram_avail_gb')
    swap_free = stats.get('swap_free_gb') or 0.0
    if ram_avail is None:
        return
    total_headroom = ram_avail + swap_free
    logging.info('Pre-scene host resources: %s', format_sys_stats(stats))
    if total_headroom < min_gb:
        logging.warning(
            'Low memory headroom (RAM avail %.1f GiB + Swap free %.1f GiB = %.1f GiB < %.1f GiB threshold). '
            'Requesting ComfyUI /free...',
            ram_avail, swap_free, total_headroom, min_gb,
        )
        comfy_free_memory(base_url)
        cooldown = int(cpu_cfg.get('cooldown_seconds', 5))
        if cooldown > 0:
            time.sleep(cooldown)
        stats = get_ubuntu_system_stats()
        ram_avail = stats.get('ram_avail_gb') or 0.0
        swap_free = stats.get('swap_free_gb') or 0.0
        total_headroom = ram_avail + swap_free
        if total_headroom < min_gb:
            msg = (
                f'Memory headroom is still low ({total_headroom:.1f} GiB < {min_gb:.1f} GiB). '
                'Consider adding Ubuntu swapfile (e.g. 32 GiB) or lowering megapixels/frames.'
            )
            if strict_ram:
                raise RuntimeError(msg)
            logging.warning(msg)


def _download_and_complete_scene(
    base_url: str,
    history: dict[str, Any],
    sid: str,
    position: int,
    dirs: dict[str, Path],
    con: sqlite3.Connection,
    elapsed: float,
    cpu_cfg: dict[str, Any],
) -> Path:
    outputs = history.get('outputs', {})
    video_records = [
        x for x in get_node_records(outputs, '21')
        if Path(x['filename']).suffix.lower() in {'.mp4', '.webm', '.mov', '.mkv', '.gif'}
    ]
    frame_records = [
        x for x in get_node_records(outputs, '23')
        if Path(x['filename']).suffix.lower() in {'.png', '.jpg', '.jpeg', '.webp'}
    ]
    if not video_records:
        raise RuntimeError(f'Scene {sid}: no video file found in output node 21. History outputs: {list(outputs)}')
    if not frame_records:
        raise RuntimeError(f'Scene {sid}: no last-frame image found in output node 23. History outputs: {list(outputs)}')

    safe_id = ''.join(c if c.isalnum() or c in '-_' else '_' for c in sid)
    video_dest = dirs['videos'] / f'scene_{position + 1:04d}_{safe_id}{Path(video_records[-1]["filename"]).suffix}'
    frame_dest = dirs['frames'] / f'scene_{position + 1:04d}_{safe_id}_last.png'
    download_record(base_url, video_records[-1], video_dest)
    download_record(base_url, frame_records[-1], frame_dest)

    con.execute(
        "UPDATE scenes SET status='completed', video_path=?, last_frame_path=?, elapsed_seconds=?, "
        "error=NULL, updated_at=CURRENT_TIMESTAMP WHERE scene_id=?",
        (str(video_dest), str(frame_dest), round(elapsed, 2), sid),
    )
    con.commit()
    logging.info(
        'Scene %s completed in %s | video=%s | last_frame=%s',
        sid, format_duration(elapsed), video_dest, frame_dest,
    )

    comfy_free_memory(base_url)
    cooldown = int(cpu_cfg.get('cooldown_seconds', 5))
    if cooldown > 0:
        time.sleep(cooldown)
    return frame_dest


def try_resume_inflight_scene(
    base_url: str,
    sid: str,
    prompt_id: str,
    position: int,
    dirs: dict[str, Path],
    con: sqlite3.Connection,
    settings: dict[str, Any],
    cpu_cfg: dict[str, Any],
) -> Path | None:
    """Attach to an existing ComfyUI prompt_id if it already finished or is still active."""
    try:
        item = comfy_check_history_once(base_url, prompt_id, timeout=60)
        if item is not None:
            logging.info('Scene %s: previously submitted prompt_id=%s already finished! Downloading outputs...', sid, prompt_id)
            return _download_and_complete_scene(base_url, item, sid, position, dirs, con, 0.0, cpu_cfg)
    except RuntimeError as exc:
        logging.warning('Scene %s: previous prompt_id=%s failed in ComfyUI (%s); will submit fresh.', sid, prompt_id, exc)
        return None
    except requests.exceptions.RequestException:
        pass

    q_state = comfy_prompt_queue_state(base_url, prompt_id)
    if q_state == 'RUNNING' or q_state.startswith('QUEUED'):
        logging.info('Scene %s: resuming active ComfyUI prompt_id=%s (%s)...', sid, prompt_id, q_state)
        history, elapsed = wait_history_cpu(
            base_url=base_url,
            prompt_id=prompt_id,
            scene_id=sid,
            poll_seconds=int(settings.get('poll_seconds', 10)),
            timeout_seconds=int(settings.get('timeout_seconds', 0)),
            heartbeat_seconds=int(cpu_cfg.get('heartbeat_seconds', 60)),
            max_poll_errors=int(cpu_cfg.get('max_poll_errors', 12)),
        )
        return _download_and_complete_scene(base_url, history, sid, position, dirs, con, elapsed, cpu_cfg)

    logging.info('Scene %s: previous prompt_id=%s is no longer in ComfyUI (%s); submitting fresh.', sid, prompt_id, q_state)
    return None


def run_scene_cpu(
    base_url: str,
    workflow: dict[str, Any],
    scene: dict[str, Any],
    settings: dict[str, Any],
    cpu_cfg: dict[str, Any],
    position: int,
    input_path: Path,
    dirs: dict[str, Path],
    con: sqlite3.Connection,
    uploaded_face_image: str | None = None,
    uploaded_master_image: str | None = None,
    cli_overrides: dict[str, Any] | None = None,
    strict_ram: bool = False,
) -> Path:
    sid = str(scene.get('id', position + 1))
    pre_scene_memory_check(base_url, cpu_cfg, strict_ram=strict_ram)

    uploaded = comfy_upload(base_url, input_path, subfolder='wan_queue_cpu_inputs')
    wf, frames, fps = set_scene_parameters(
        workflow=workflow,
        scene=scene,
        settings=settings,
        cpu_cfg=cpu_cfg,
        uploaded_image=uploaded,
        position=position,
        uploaded_face_image=uploaded_face_image,
        uploaded_master_image=uploaded_master_image,
        cli_overrides=cli_overrides,
    )

    client_id = str(uuid.uuid4())
    prompt_id = submit_prompt(base_url, wf, client_id)
    con.execute(
        "UPDATE scenes SET status='running', prompt_id=?, input_image=?, frames=?, fps=?, "
        "error=NULL, updated_at=CURRENT_TIMESTAMP WHERE scene_id=?",
        (prompt_id, str(input_path), frames, fps, sid),
    )
    con.commit()

    mp_info = wf.get('13', {}).get('inputs', {}).get('megapixels', '?')
    steps_info = wf.get('17', {}).get('inputs', {}).get('steps', '?')
    cfg_info = wf.get('17', {}).get('inputs', {}).get('cfg', '?')
    logging.info(
        'Scene %s submitted (CPU) | prompt_id=%s | %d frames @ %d fps | mp=%s | steps=%s | cfg=%s',
        sid, prompt_id, frames, fps, mp_info, steps_info, cfg_info,
    )

    history, elapsed = wait_history_cpu(
        base_url=base_url,
        prompt_id=prompt_id,
        scene_id=sid,
        poll_seconds=int(settings.get('poll_seconds', 10)),
        timeout_seconds=int(settings.get('timeout_seconds', 0)),
        heartbeat_seconds=int(cpu_cfg.get('heartbeat_seconds', 60)),
        max_poll_errors=int(cpu_cfg.get('max_poll_errors', 12)),
    )
    return _download_and_complete_scene(base_url, history, sid, position, dirs, con, elapsed, cpu_cfg)


# ---------------------------------------------------------------------------
# FFmpeg concatenation (stream copy + Ubuntu CPU libx264 fallback)
# ---------------------------------------------------------------------------

def concat_videos(
    video_paths: list[Path],
    output_path: Path,
    ffmpeg: str = 'ffmpeg',
    reencode_fallback: bool = True,
    ffmpeg_threads: int = 0,
) -> None:
    if not video_paths:
        raise RuntimeError('No completed scene videos to concatenate.')
    if not shutil.which(ffmpeg):
        raise RuntimeError(f'FFmpeg binary not found: {ffmpeg}. Install on Ubuntu: sudo apt-get install -y ffmpeg')

    output_path.parent.mkdir(parents=True, exist_ok=True)
    list_file = output_path.parent / 'concat_list.txt'
    with list_file.open('w', encoding='utf-8') as f:
        for p in video_paths:
            value = str(Path(p).resolve()).replace("'", "'\\''")
            f.write(f"file '{value}'\n")

    cmd_copy = [ffmpeg, '-y', '-f', 'concat', '-safe', '0', '-i', str(list_file), '-c', 'copy', str(output_path)]
    logging.info('Concatenating %d videos (lossless stream copy)...', len(video_paths))
    result = subprocess.run(cmd_copy, capture_output=True, text=True)
    if result.returncode == 0:
        logging.info('Final video: %s', output_path)
        return

    if not reencode_fallback:
        raise RuntimeError(
            'FFmpeg lossless concat failed (reencode_fallback is disabled).\n' + result.stderr[-3000:]
        )

    logging.warning('FFmpeg lossless concat failed; falling back to CPU libx264 re-encode...')
    cmd_reencode = [
        ffmpeg, '-y', '-f', 'concat', '-safe', '0', '-i', str(list_file),
        '-c:v', 'libx264', '-preset', 'medium', '-crf', '18',
        '-pix_fmt', 'yuv420p', '-movflags', '+faststart',
    ]
    if ffmpeg_threads > 0:
        cmd_reencode.extend(['-threads', str(ffmpeg_threads)])
    cmd_reencode.append(str(output_path))
    result2 = subprocess.run(cmd_reencode, capture_output=True, text=True)
    if result2.returncode != 0:
        raise RuntimeError('FFmpeg CPU re-encode concat also failed.\n' + result2.stderr[-3000:])
    logging.info('Final video (CPU libx264): %s', output_path)


# ---------------------------------------------------------------------------
# Main entrypoint
# ---------------------------------------------------------------------------

def install_signal_handlers() -> None:
    def _handle_term(signum: int, _frame: Any) -> None:
        sig_name = signal.Signals(signum).name if signum in signal.Signals._value2member_map_ else str(signum)
        logging.warning('Received %s; shutting down cleanly...', sig_name)
        raise KeyboardInterrupt()

    signal.signal(signal.SIGINT, _handle_term)
    if hasattr(signal, 'SIGTERM'):
        signal.signal(signal.SIGTERM, _handle_term)


def parse_args() -> argparse.Namespace:
    ap = argparse.ArgumentParser(
        description='Wan 2.2 sequential scene queue runner for Ubuntu CPU-only (no GPU)',
    )
    ap.add_argument('--config', default=str(ROOT / 'config_cpu.json'), help='Path to CPU config JSON')
    ap.add_argument('--base-url', default=None, help='Override ComfyUI API base URL (e.g. http://127.0.0.1:8188)')
    ap.add_argument('--workflow', default=None, help='Override ComfyUI API workflow JSON path')
    ap.add_argument('--scenes', default=None, help='Override scenes JSON path')
    ap.add_argument('--initial-image', default=None, help='Override initial character image')
    ap.add_argument('--face-image', default=None, help='Override Face Reference image (Node 25)')
    ap.add_argument('--reference-master', default=None, help='Override Reference Master image (Node 30)')
    ap.add_argument('--megapixels', type=float, default=None, help='Override scale megapixels (e.g. 0.16 ultra-fast, 0.25 fast CPU, 0.39 480p)')
    ap.add_argument('--frames', type=int, default=None, help='Override default frames (4n+1, e.g. 17, 25, 33, 49) for scenes without explicit frames')
    ap.add_argument('--steps', type=int, default=None, help='Override KSampler total steps (default: 4 for 5B-Turbo)')
    ap.add_argument('--cfg', type=float, default=None, help='Override KSampler CFG scale (default: 1.0 for 4-step Turbo — zero negative pass)')
    ap.add_argument('--high-end-step', type=int, default=None, help='Override High->Low handoff step (only for dual-stage KSamplerAdvanced workflows)')
    ap.add_argument('--no-reactor', action='store_true', help='Bypass ReActor face swap nodes (25-29) to save CPU & RAM')
    ap.add_argument('--no-face-restore', action='store_true', help='Keep Codeberg ReActor face swap ON but set face_restore_model=none for faster CPU')
    ap.add_argument('--no-color-match', action='store_true', help='Bypass ColorMatch nodes (30-32) to save CPU & RAM')
    ap.add_argument('--timeout', type=int, default=None, help='Per-scene timeout in seconds (0 = unlimited, recommended on CPU)')
    ap.add_argument('--poll-seconds', type=int, default=None, help='Seconds between /history polls (default: 10)')
    ap.add_argument('--heartbeat-seconds', type=int, default=None, help='Seconds between CPU/RAM heartbeat logs (default: 60)')
    ap.add_argument('--retry-failed', action='store_true', help='Retry scenes previously marked failed')
    ap.add_argument('--no-resume-running', action='store_true', help='Do not re-attach to an in-flight prompt_id from SQLite')
    ap.add_argument('--only-scene', default=None, help='Run only this scene ID')
    ap.add_argument('--no-concat', action='store_true', help='Skip FFmpeg final video concatenation')
    ap.add_argument('--strict-ram', action='store_true', help='Abort if available RAM+Swap falls below min_available_ram_gb')
    ap.add_argument('--dry-run', action='store_true', help='Validate ComfyUI, nodes, RAM, and scene plan without submitting jobs')
    return ap.parse_args()


def main() -> None:
    install_signal_handlers()
    args = parse_args()

    config_path = Path(args.config).expanduser().resolve()
    config_dir = config_path.parent
    config = load_json(config_path)

    base_url = (args.base_url or config['comfyui']['base_url']).rstrip('/')
    workflow_path = resolve_cfg_path(args.workflow or config['workflow'], config_dir)
    scenes_path = resolve_cfg_path(args.scenes or config['scenes_file'], config_dir)
    initial_path = resolve_cfg_path(args.initial_image or config['initial_image'], config_dir)
    face_raw = args.face_image or config.get('face_reference_image') or ''
    face_path = resolve_cfg_path(face_raw, config_dir) if str(face_raw).strip() else None
    master_raw = args.reference_master or config.get('reference_master_image') or ''
    master_path = resolve_cfg_path(master_raw, config_dir) if str(master_raw).strip() else None

    dirs = {k: resolve_cfg_path(v, config_dir) for k, v in config['paths'].items()}
    for p in dirs.values():
        p.mkdir(parents=True, exist_ok=True)
    setup_logging(dirs['logs'])

    cpu_cfg = dict(config.get('cpu', {}))
    if args.heartbeat_seconds is not None:
        cpu_cfg['heartbeat_seconds'] = args.heartbeat_seconds
    if args.no_face_restore:
        cpu_cfg['reactor_face_restore'] = 'none'

    scene_doc = load_json(scenes_path)
    scenes = scene_doc.get('scenes', [])
    settings = dict(config.get('defaults', {}))
    settings.update(scene_doc.get('settings', {}))
    if args.timeout is not None:
        settings['timeout_seconds'] = args.timeout
    if args.poll_seconds is not None:
        settings['poll_seconds'] = args.poll_seconds

    cli_overrides = {
        'megapixels': args.megapixels,
        'frames': args.frames,
        'steps': args.steps,
        'cfg': args.cfg,
        'high_end_step': args.high_end_step,
    }

    host_stats = get_ubuntu_system_stats()
    logging.info('=== Wan Queue Runner (Ubuntu CPU Edition) ===')
    logging.info('Host: %s | %s', host_stats['os'], format_sys_stats(host_stats))
    logging.info('Config: %s | ComfyUI: %s', config_path, base_url)
    if not initial_path.exists():
        raise FileNotFoundError(f'Initial image not found: {initial_path}')
    if not scenes:
        raise ValueError('No scenes found in scenes JSON.')
    for i, s in enumerate(scenes):
        if 'prompt' not in s:
            raise ValueError(f'Scene at position {i + 1} has no prompt.')

    # Validate frame plan upfront
    total_seconds = 0.0
    for i, s in enumerate(scenes):
        s_fps = resolve_fps(s, settings)
        s_frames, source = resolve_frames(s, settings, s_fps, cli_frames=args.frames)
        total_seconds += s_frames / s_fps
        logging.info(
            'Plan scene %s: %d frames @ %d fps (%.2fs) [%s]',
            s.get('id', i + 1), s_frames, s_fps, s_frames / s_fps, source,
        )
    timeout_sec = int(settings.get('timeout_seconds', 0))
    logging.info(
        'Plan total: %d scenes, ~%.1fs video | timeout=%s | poll=%ss | heartbeat=%ss',
        len(scenes),
        total_seconds,
        'unlimited' if timeout_sec <= 0 else format_duration(timeout_sec),
        settings.get('poll_seconds', 10),
        cpu_cfg.get('heartbeat_seconds', 60),
    )

    # Check ComfyUI reachability & devices
    sys_info = comfy_get_system_stats(base_url)
    devices = sys_info.get('devices', [])
    if devices:
        dev_summary = ', '.join(f"{d.get('name', '?')} ({d.get('type', '?')})" for d in devices)
        logging.info('ComfyUI devices: %s', dev_summary)
    else:
        logging.info('ComfyUI reachable at %s', base_url)

    # Adapt workflow for CPU and verify installed custom nodes
    raw_workflow = load_json(workflow_path)
    available_nodes = comfy_get_object_info(base_url)
    workflow, features = prepare_cpu_workflow_template(
        workflow=raw_workflow,
        cpu_cfg=cpu_cfg,
        available_nodes=available_nodes,
        disable_reactor_cli=args.no_reactor,
        disable_color_match_cli=args.no_color_match,
    )
    logging.info(
        'Workflow ready: %s | sampler=%s | ReActor=%s | ColorMatch=%s | megapixels=%s | steps=%s | cfg=%s',
        workflow_path.name,
        workflow.get('17', {}).get('class_type', '?'),
        'ON' if features['reactor_active'] else 'OFF',
        'ON' if features['color_match_active'] else 'OFF',
        args.megapixels if _is_set(args.megapixels) else cpu_cfg.get('megapixels', workflow.get('13', {}).get('inputs', {}).get('megapixels')),
        args.steps if _is_set(args.steps) else cpu_cfg.get('steps', workflow.get('17', {}).get('inputs', {}).get('steps')),
        args.cfg if _is_set(args.cfg) else cpu_cfg.get('cfg', workflow.get('17', {}).get('inputs', {}).get('cfg')),
    )

    # Verify required workflow nodes exist in ComfyUI
    if available_nodes:
        missing = sorted({
            node.get('class_type')
            for node in workflow.values()
            if isinstance(node, dict) and node.get('class_type') not in available_nodes
        })
        if missing:
            raise RuntimeError(f'Missing required ComfyUI nodes for adapted CPU workflow: {missing}')

    if args.dry_run:
        logging.info('Dry-run completed successfully! No jobs were submitted.')
        return

    db_path = resolve_cfg_path(config['database'], config_dir)
    lock = SingleInstanceLock(db_path.parent / 'runner_cpu.lock')
    lock.acquire()
    con: sqlite3.Connection | None = None
    try:
        uploaded_cache: dict[Path, str] = {}

        def upload_once(path: Path) -> str:
            resolved = path.resolve()
            if resolved not in uploaded_cache:
                uploaded_cache[resolved] = comfy_upload(base_url, resolved, subfolder='wan_queue_cpu_inputs')
            return uploaded_cache[resolved]

        uploaded_face_image = None
        if features['reactor_active'] and '25' in workflow and workflow['25'].get('class_type') == 'LoadImage':
            ref_img = None
            if face_path:
                if face_path.exists():
                    ref_img = face_path
                else:
                    logging.warning('Face reference image not found (%s); checking default face_reference files / falling back to initial image.', face_path)
            if ref_img is None:
                wf_face_name = Path(str(workflow['25'].get('inputs', {}).get('image', 'face_reference.png'))).name
                candidates = [
                    initial_path.parent / wf_face_name,
                    initial_path.parent / 'face_reference.png',
                    initial_path.parent / 'face_reference.jpg',
                    initial_path.parent / 'face_reference.jpeg',
                    initial_path.parent / 'face_reference.webp',
                    config_dir / 'input' / wf_face_name,
                    config_dir / 'input' / 'face_reference.png',
                ]
                for cand in candidates:
                    if cand.exists() and cand.is_file():
                        ref_img = cand.resolve()
                        break
            if ref_img is None:
                ref_img = initial_path
            uploaded_face_image = upload_once(ref_img)
            logging.info('Face Reference (Node 25) active -> %s (uploaded as %s)', ref_img, uploaded_face_image)

        uploaded_master_image = None
        if features['color_match_active'] and '30' in workflow and workflow['30'].get('class_type') == 'LoadImage':
            master_img = master_path if (master_path and master_path.exists()) else initial_path
            if master_path and not master_path.exists():
                logging.warning('Reference Master image not found (%s); falling back to initial image: %s', master_path, initial_path)
            uploaded_master_image = upload_once(master_img)
            logging.info('Reference Master (Node 30) active -> %s (uploaded as %s)', master_img, uploaded_master_image)

        con = db_connect(db_path)
        sync_scenes(con, scenes)

        scene_by_id = {str(s.get('id', i + 1)): (i, s) for i, s in enumerate(scenes)}
        if args.only_scene:
            if args.only_scene not in scene_by_id:
                raise ValueError(f'Unknown scene ID: {args.only_scene}')
            indices = [scene_by_id[args.only_scene][0]]
        else:
            indices = list(range(len(scenes)))

        resume_running = bool(cpu_cfg.get('resume_running', True)) and not args.no_resume_running

        for i in indices:
            scene = scenes[i]
            sid = str(scene.get('id', i + 1))
            row = con.execute(
                'SELECT status, prompt_id, video_path, last_frame_path FROM scenes WHERE scene_id=?',
                (sid,),
            ).fetchone()
            status, old_prompt_id, old_video, old_frame = row

            if status == 'completed' and old_video and old_frame and Path(old_video).exists() and Path(old_frame).exists():
                logging.info('Skipping completed scene %s', sid)
                continue

            if status == 'failed' and not args.retry_failed:
                raise RuntimeError(
                    f'Scene {sid} is marked failed. Fix the issue and rerun with --retry-failed; '
                    'stopping to preserve scene order.'
                )

            try:
                # If runner stopped while ComfyUI was still computing on CPU, re-attach instead of re-running!
                if status == 'running' and old_prompt_id and resume_running:
                    resumed = try_resume_inflight_scene(
                        base_url=base_url,
                        sid=sid,
                        prompt_id=old_prompt_id,
                        position=i,
                        dirs=dirs,
                        con=con,
                        settings=settings,
                        cpu_cfg=cpu_cfg,
                    )
                    if resumed is not None:
                        continue

                # Determine start image from nearest completed prior scene, else initial_path.
                input_image = initial_path
                for j in range(i - 1, -1, -1):
                    prior_id = str(scenes[j].get('id', j + 1))
                    prior = con.execute(
                        'SELECT status, last_frame_path FROM scenes WHERE scene_id=?',
                        (prior_id,),
                    ).fetchone()
                    if prior and prior[0] == 'completed' and prior[1] and Path(prior[1]).exists():
                        input_image = Path(prior[1])
                        break

                run_scene_cpu(
                    base_url=base_url,
                    workflow=workflow,
                    scene=scene,
                    settings=settings,
                    cpu_cfg=cpu_cfg,
                    position=i,
                    input_path=input_image,
                    dirs=dirs,
                    con=con,
                    uploaded_face_image=uploaded_face_image,
                    uploaded_master_image=uploaded_master_image,
                    cli_overrides=cli_overrides,
                    strict_ram=args.strict_ram,
                )
            except KeyboardInterrupt:
                logging.warning(
                    'Interrupted cleanly during scene %s. Completed scenes (and any in-flight prompt_id) '
                    'are preserved in SQLite; rerun the same command to resume.',
                    sid,
                )
                return
            except Exception as exc:
                con.execute(
                    "UPDATE scenes SET status='failed', error=?, updated_at=CURRENT_TIMESTAMP WHERE scene_id=?",
                    (str(exc)[:4000], sid),
                )
                con.commit()
                logging.exception('Scene %s failed: %s', sid, exc)
                logging.error(
                    'Stopping queue to preserve last-frame chain. Fix the issue, then rerun with --retry-failed.'
                )
                raise

        if not args.no_concat and not args.only_scene:
            completed = con.execute(
                "SELECT video_path FROM scenes WHERE status='completed' AND video_path IS NOT NULL ORDER BY position"
            ).fetchall()
            video_paths = [Path(x[0]) for x in completed if Path(x[0]).exists()]
            concat_videos(
                video_paths=video_paths,
                output_path=dirs['output'] / config.get('final_video_name', 'final_cpu.mp4'),
                ffmpeg=config.get('ffmpeg', 'ffmpeg'),
                reencode_fallback=bool(cpu_cfg.get('ffmpeg_reencode_fallback', True)),
                ffmpeg_threads=int(cpu_cfg.get('ffmpeg_threads', 0)),
            )

        logging.info('Ubuntu CPU queue finished successfully.')
    finally:
        if con is not None:
            con.close()
        lock.release()


if __name__ == '__main__':
    try:
        main()
    except Exception as exc:
        logging.error('%s', exc)
        sys.exit(1)
