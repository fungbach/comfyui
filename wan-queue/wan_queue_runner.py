#!/usr/bin/env python3
"""Sequential Wan 2.2 ComfyUI scene queue with last-frame chaining."""
from __future__ import annotations
import argparse, json, logging, os, shutil, sqlite3, sys, time, uuid, subprocess
from pathlib import Path
from typing import Any
import requests

ROOT = Path(__file__).resolve().parent


def load_json(path: Path):
    with path.open('r', encoding='utf-8') as f:
        return json.load(f)


def setup_logging(log_dir: Path):
    log_dir.mkdir(parents=True, exist_ok=True)
    logging.basicConfig(level=logging.INFO,
        format='%(asctime)s | %(levelname)s | %(message)s',
        handlers=[logging.StreamHandler(sys.stdout),
                  logging.FileHandler(log_dir / 'queue.log', encoding='utf-8')])


def db_connect(path: Path):
    path.parent.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(path)
    con.execute('''CREATE TABLE IF NOT EXISTS scenes (
        scene_id TEXT PRIMARY KEY, position INTEGER NOT NULL, prompt TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending', prompt_id TEXT,
        input_image TEXT, video_path TEXT, last_frame_path TEXT,
        error TEXT, updated_at TEXT DEFAULT CURRENT_TIMESTAMP)''')
    cols = {r[1] for r in con.execute('PRAGMA table_info(scenes)')}
    if 'frames' not in cols:
        con.execute('ALTER TABLE scenes ADD COLUMN frames INTEGER')
    if 'fps' not in cols:
        con.execute('ALTER TABLE scenes ADD COLUMN fps INTEGER')
    con.commit()
    return con


def _is_set(value) -> bool:
    return value is not None and not (isinstance(value, str) and not value.strip())


def snap_frames(frames: int) -> int:
    """Snap to the nearest Wan-compatible 4n+1 frame count (minimum 5)."""
    return max(5, 4 * round((frames - 1) / 4) + 1)


def resolve_fps(scene: dict, settings: dict) -> int:
    raw = scene.get('fps') if _is_set(scene.get('fps')) else settings.get('fps', 16)
    fps = int(float(raw))
    if fps <= 0:
        raise ValueError(f"Scene {scene.get('id')}: fps must be > 0; got {raw}")
    return fps


def resolve_frames(scene: dict, settings: dict, fps: int) -> tuple[int, str]:
    """Return (frames, source).

    Priority: scene.frames > scene.duration_seconds > settings.frames
    > settings.duration_seconds > 49. Values that are not 4n+1 are snapped.
    """
    sid = scene.get('id')
    candidates = [
        ('scene.frames', scene.get('frames'), False),
        ('scene.duration_seconds', scene.get('duration_seconds'), True),
        ('settings.frames', settings.get('frames'), False),
        ('settings.duration_seconds', settings.get('duration_seconds'), True),
    ]
    for source, value, is_seconds in candidates:
        if not _is_set(value):
            continue
        try:
            num = float(value)
        except (TypeError, ValueError):
            raise ValueError(f"Scene {sid}: {source} must be a number; got {value!r}")
        if num <= 0:
            raise ValueError(f"Scene {sid}: {source} must be > 0; got {value!r}")
        raw = num * fps if is_seconds else num
        frames = snap_frames(int(round(raw)))
        if not is_seconds and frames != int(round(raw)):
            logging.warning('Scene %s: %s=%s is not 4n+1 -> snapped to %d', sid, source, value, frames)
        return frames, source
    return 49, 'fallback'


def sync_scenes(con, scenes):
    """Add/update scene prompts while retaining completed scene outputs."""
    wanted = set()
    for i, scene in enumerate(scenes):
        sid = str(scene.get('id', i + 1))
        wanted.add(sid)
        prompt = str(scene['prompt'])
        row = con.execute('SELECT prompt,status FROM scenes WHERE scene_id=?', (sid,)).fetchone()
        if row is None:
            con.execute('INSERT INTO scenes(scene_id,position,prompt,status) VALUES(?,?,? ,\'pending\')',
                        (sid, i, prompt))
        elif row[0] != prompt and row[1] != 'completed':
            con.execute("UPDATE scenes SET position=?,prompt=?,status='pending',error=NULL,updated_at=CURRENT_TIMESTAMP WHERE scene_id=?",
                        (i, prompt, sid))
        else:
            con.execute('UPDATE scenes SET position=? WHERE scene_id=?', (i, sid))
    # Do not delete old rows; scenes removed from the JSON simply aren't processed.
    con.commit()


def comfy_upload(base_url: str, image_path: Path, subfolder='wan_queue') -> str:
    image_path = image_path.resolve()
    with image_path.open('rb') as f:
        r = requests.post(base_url.rstrip('/') + '/upload/image',
            files={'image': (image_path.name, f, 'image/png')},
            data={'type': 'input', 'overwrite': 'true', 'subfolder': subfolder}, timeout=120)
    r.raise_for_status()
    data = r.json()
    name = data.get('name', image_path.name)
    folder = data.get('subfolder', subfolder)
    return f'{folder}/{name}' if folder else name


def submit_prompt(base_url: str, workflow: dict, client_id: str):
    r = requests.post(base_url.rstrip('/') + '/prompt',
                      json={'prompt': workflow, 'client_id': client_id}, timeout=120)
    if not r.ok:
        raise RuntimeError(f'ComfyUI /prompt error {r.status_code}: {r.text[:3000]}')
    data = r.json()
    if 'prompt_id' not in data:
        raise RuntimeError(f'ComfyUI did not return prompt_id: {data}')
    return data['prompt_id']


def comfy_free_memory(base_url: str):
    """Ask ComfyUI to unload cached models and free RAM/VRAM between scenes."""
    try:
        r = requests.post(
            base_url.rstrip('/') + '/free',
            json={'unload_models': True, 'free_memory': True},
            timeout=30,
        )
        if r.ok:
            logging.info('Requested ComfyUI /free (unload_models + free_memory).')
    except Exception as exc:
        logging.debug('ComfyUI /free skipped: %s', exc)


def wait_history(base_url: str, prompt_id: str, poll_seconds: int, timeout_seconds: int):
    start = time.time()
    while time.time() - start < timeout_seconds:
        r = requests.get(base_url.rstrip('/') + f'/history/{prompt_id}', timeout=60)
        r.raise_for_status()
        data = r.json()
        item = data.get(prompt_id)
        if item:
            status = item.get('status', {})
            if status.get('status_str') == 'error' or status.get('completed') is False and status.get('messages'):
                raise RuntimeError(f'ComfyUI job failed: {status}')
            if item.get('outputs'):
                return item
        time.sleep(poll_seconds)
    raise TimeoutError(f'Timed out waiting for ComfyUI prompt {prompt_id}')


def collect_records(obj: Any, found=None):
    if found is None: found = []
    if isinstance(obj, dict):
        if isinstance(obj.get('filename'), str):
            found.append(obj)
        for v in obj.values(): collect_records(v, found)
    elif isinstance(obj, list):
        for v in obj: collect_records(v, found)
    return found


def download_record(base_url: str, record: dict, dest: Path):
    params = {'filename': record['filename'],
              'subfolder': record.get('subfolder', ''),
              'type': record.get('type', 'output')}
    r = requests.get(base_url.rstrip('/') + '/view', params=params, stream=True, timeout=300)
    r.raise_for_status()
    dest.parent.mkdir(parents=True, exist_ok=True)
    with dest.open('wb') as f:
        for chunk in r.iter_content(1024 * 1024):
            if chunk: f.write(chunk)
    return dest


def get_node_records(outputs: dict, node_id: str):
    node = outputs.get(str(node_id), {})
    return collect_records(node)


def set_scene_parameters(
    workflow: dict,
    scene: dict,
    settings: dict,
    uploaded_image: str,
    position: int,
    uploaded_face_image: str | None = None,
    uploaded_master_image: str | None = None,
):
    wf = json.loads(json.dumps(workflow))
    wf['12']['inputs']['image'] = uploaded_image
    if uploaded_face_image and '25' in wf and 'inputs' in wf['25']:
        wf['25']['inputs']['image'] = uploaded_face_image
    if uploaded_master_image and '30' in wf and 'inputs' in wf['30']:
        wf['30']['inputs']['image'] = uploaded_master_image
    if '32' in wf and wf['32'].get('class_type') in ('ColorMatch', 'ColorMatchV2') and 'inputs' in wf['32']:
        cm_method = scene.get('color_match_method') if _is_set(scene.get('color_match_method')) else settings.get('color_match_method')
        if _is_set(cm_method):
            wf['32']['inputs']['method'] = str(cm_method)
        cm_strength = scene.get('color_match_strength') if _is_set(scene.get('color_match_strength')) else settings.get('color_match_strength')
        if _is_set(cm_strength):
            val = float(cm_strength)
            if val < 0.0:
                raise ValueError(f"Scene {scene.get('id')}: color_match_strength must be >= 0; got {cm_strength!r}")
            wf['32']['inputs']['strength'] = val
    prefix = str(scene.get('prompt_prefix', settings.get('prompt_prefix', '')))
    suffix = str(scene.get('prompt_suffix', settings.get('prompt_suffix', '')))
    wf['15']['inputs']['text'] = (prefix + str(scene['prompt']) + suffix).strip()
    fps = resolve_fps(scene, settings)
    frames, _ = resolve_frames(scene, settings, fps)
    wf['16']['inputs']['length'] = frames
    wf['20']['inputs']['fps'] = fps
    wf['22']['inputs']['batch_index'] = frames - 1
    if 'seed' in scene:
        seed = int(scene['seed'])
    else:
        seed = int(settings.get('base_seed', 1001)) + position
    wf['17']['inputs']['noise_seed'] = seed
    # Make output names unique per scene; ComfyUI appends its own counter if needed.
    safe_id = ''.join(c if c.isalnum() or c in '-_' else '_' for c in str(scene.get('id', position+1)))
    wf['21']['inputs']['filename_prefix'] = f"video/wan_queue/scene_{position+1:04d}_{safe_id}"
    wf['23']['inputs']['filename_prefix'] = f"last_frame/wan_queue/scene_{position+1:04d}_{safe_id}"
    return wf, frames, fps


def run_scene(
    base_url,
    workflow,
    scene,
    settings,
    position,
    input_path,
    dirs,
    con,
    uploaded_face_image=None,
    uploaded_master_image=None,
):
    sid = str(scene.get('id', position + 1))
    uploaded = comfy_upload(base_url, input_path, subfolder='wan_queue_inputs')
    wf, frames, fps = set_scene_parameters(
        workflow,
        scene,
        settings,
        uploaded,
        position,
        uploaded_face_image=uploaded_face_image,
        uploaded_master_image=uploaded_master_image,
    )
    client_id = str(uuid.uuid4())
    prompt_id = submit_prompt(base_url, wf, client_id)
    con.execute("UPDATE scenes SET status='running',prompt_id=?,input_image=?,frames=?,fps=?,error=NULL,updated_at=CURRENT_TIMESTAMP WHERE scene_id=?",
                (prompt_id, str(input_path), frames, fps, sid)); con.commit()
    logging.info('Scene %s submitted | prompt_id=%s | %s frames @ %s fps', sid, prompt_id, frames, fps)
    history = wait_history(base_url, prompt_id, int(settings.get('poll_seconds', 3)), int(settings.get('timeout_seconds', 7200)))
    outputs = history.get('outputs', {})
    video_records = [x for x in get_node_records(outputs, '21') if Path(x['filename']).suffix.lower() in {'.mp4','.webm','.mov','.mkv','.gif'}]
    frame_records = [x for x in get_node_records(outputs, '23') if Path(x['filename']).suffix.lower() in {'.png','.jpg','.jpeg','.webp'}]
    if not video_records:
        raise RuntimeError(f'Scene {sid}: no video file found in output node 21. History outputs: {list(outputs)}')
    if not frame_records:
        raise RuntimeError(f'Scene {sid}: no last-frame image found in output node 23. History outputs: {list(outputs)}')
    video_dest = dirs['videos'] / f'scene_{position+1:04d}_{sid}{Path(video_records[-1]["filename"]).suffix}'
    frame_dest = dirs['frames'] / f'scene_{position+1:04d}_{sid}_last.png'
    download_record(base_url, video_records[-1], video_dest)
    download_record(base_url, frame_records[-1], frame_dest)
    con.execute("UPDATE scenes SET status='completed',video_path=?,last_frame_path=?,updated_at=CURRENT_TIMESTAMP WHERE scene_id=?",
                (str(video_dest), str(frame_dest), sid)); con.commit()
    logging.info('Scene %s completed | video=%s | last_frame=%s', sid, video_dest, frame_dest)
    comfy_free_memory(base_url)
    return frame_dest


def concat_videos(video_paths, output_path: Path, ffmpeg='ffmpeg'):
    if not video_paths: raise RuntimeError('No completed scene videos to concatenate.')
    output_path.parent.mkdir(parents=True, exist_ok=True)
    list_file = output_path.parent / 'concat_list.txt'
    with list_file.open('w', encoding='utf-8') as f:
        for p in video_paths:
            # concat demuxer requires single-quoted paths; escape embedded quotes.
            value = str(Path(p).resolve()).replace("'", "'\\''")
            f.write(f"file '{value}'\n")
    cmd = [ffmpeg, '-y', '-f', 'concat', '-safe', '0', '-i', str(list_file), '-c', 'copy', str(output_path)]
    logging.info('Concatenating %d videos...', len(video_paths))
    result = subprocess.run(cmd, capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError('FFmpeg concat failed. Try re-encoding clips to identical codec/FPS.\n' + result.stderr[-3000:])
    logging.info('Final video: %s', output_path)


def resolve_cfg_path(raw: str | Path, base_dir: Path) -> Path:
    p = Path(raw).expanduser()
    return p if p.is_absolute() else (base_dir / p).resolve()


def main():
    ap = argparse.ArgumentParser(description='Wan 2.2 sequential scene queue')
    ap.add_argument('--config', default=str(ROOT/'config.json'))
    ap.add_argument('--base-url', default=None, help='Override ComfyUI API base URL')
    ap.add_argument('--workflow', default=None, help='Override ComfyUI API workflow JSON path')
    ap.add_argument('--scenes', default=None, help='Override scenes JSON path')
    ap.add_argument('--initial-image', default=None, help='Override initial character image')
    ap.add_argument('--face-image', default=None, help='Override dedicated Face Reference image (Node 25; defaults to initial image)')
    ap.add_argument('--reference-master', default=None, help='Override dedicated Reference Master image (Node 30; defaults to initial image)')
    ap.add_argument('--retry-failed', action='store_true', help='Retry scenes marked failed')
    ap.add_argument('--only-scene', default=None, help='Run only this scene ID (input image will be initial image unless its prior scene is completed)')
    ap.add_argument('--no-concat', action='store_true')
    args = ap.parse_args()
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
    for p in dirs.values(): p.mkdir(parents=True, exist_ok=True)
    setup_logging(dirs['logs'])
    if not initial_path.exists(): raise FileNotFoundError(f'Initial image not found: {initial_path}')
    workflow = load_json(workflow_path)
    scene_doc = load_json(scenes_path)
    scenes = scene_doc.get('scenes', [])
    settings = dict(config.get('defaults', {})); settings.update(scene_doc.get('settings', {}))
    if not scenes: raise ValueError('No scenes found in scenes JSON.')
    for i,s in enumerate(scenes):
        if 'prompt' not in s: raise ValueError(f'Scene at position {i+1} has no prompt.')
    # Validate frames/fps for every scene up front and log the plan.
    total_seconds = 0.0
    for i, s in enumerate(scenes):
        s_fps = resolve_fps(s, settings)
        s_frames, source = resolve_frames(s, settings, s_fps)
        total_seconds += s_frames / s_fps
        logging.info('Plan scene %s: %d frames @ %d fps (%.2fs) [%s]',
                     s.get('id', i+1), s_frames, s_fps, s_frames / s_fps, source)
    logging.info('Plan total: %d scenes, ~%.1fs of video', len(scenes), total_seconds)
    # Check ComfyUI is reachable before modifying queue state.
    r = requests.get(base_url + '/system_stats', timeout=15); r.raise_for_status()
    uploaded_cache: dict[Path, str] = {}

    def upload_once(path: Path) -> str:
        resolved = path.resolve()
        if resolved not in uploaded_cache:
            uploaded_cache[resolved] = comfy_upload(base_url, resolved, subfolder='wan_queue_inputs')
        return uploaded_cache[resolved]

    uploaded_face_image = None
    if '25' in workflow and workflow['25'].get('class_type') == 'LoadImage':
        ref_img = None
        if face_path:
            if face_path.exists():
                ref_img = face_path
            else:
                logging.warning('Face reference image not found (%s); checking default face_reference files / falling back to initial image.', face_path)
        if ref_img is None:
            # Auto-detect dedicated face_reference image next to initial_image or in input/ before falling back.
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
    if '30' in workflow and workflow['30'].get('class_type') == 'LoadImage':
        master_img = master_path if (master_path and master_path.exists()) else initial_path
        if master_path and not master_path.exists():
            logging.warning('Reference Master image not found (%s); falling back to initial image: %s', master_path, initial_path)
        uploaded_master_image = upload_once(master_img)
        logging.info('Reference Master (Node 30) active -> %s (uploaded as %s)', master_img, uploaded_master_image)
    con = db_connect(resolve_cfg_path(config['database'], config_dir))
    sync_scenes(con, scenes)
    scene_by_id = {str(s.get('id', i+1)): (i,s) for i,s in enumerate(scenes)}
    if args.only_scene:
        if args.only_scene not in scene_by_id: raise ValueError(f'Unknown scene ID: {args.only_scene}')
        indices = [scene_by_id[args.only_scene][0]]
    else:
        indices = list(range(len(scenes)))
    previous_frame = None
    # Resume chain: for each scene, use the last frame of the nearest prior completed scene.
    for i in indices:
        scene = scenes[i]; sid = str(scene.get('id', i+1))
        row = con.execute('SELECT status,video_path,last_frame_path FROM scenes WHERE scene_id=?', (sid,)).fetchone()
        status, old_video, old_frame = row
        if status == 'completed' and old_video and old_frame and Path(old_video).exists() and Path(old_frame).exists():
            logging.info('Skipping completed scene %s', sid)
            previous_frame = Path(old_frame)
            continue
        if status == 'failed' and not args.retry_failed:
            con.close()
            raise RuntimeError(f'Scene {sid} is marked failed. Fix the issue and rerun with --retry-failed; stopping to preserve scene order.')
        # Find most recent completed prior scene, otherwise use original image.
        input_image = initial_path
        for j in range(i-1, -1, -1):
            prior_id = str(scenes[j].get('id', j+1))
            prior = con.execute('SELECT status,last_frame_path FROM scenes WHERE scene_id=?', (prior_id,)).fetchone()
            if prior and prior[0] == 'completed' and prior[1] and Path(prior[1]).exists():
                input_image = Path(prior[1]); break
        try:
            run_scene(
                base_url,
                workflow,
                scene,
                settings,
                i,
                input_image,
                dirs,
                con,
                uploaded_face_image=uploaded_face_image,
                uploaded_master_image=uploaded_master_image,
            )
        except KeyboardInterrupt:
            logging.warning('Interrupted. Completed scenes are saved; rerun the same command to resume.')
            con.close(); return
        except Exception as e:
            con.execute("UPDATE scenes SET status='failed',error=?,updated_at=CURRENT_TIMESTAMP WHERE scene_id=?", (str(e)[:4000], sid)); con.commit()
            logging.exception('Scene %s failed: %s', sid, e)
            logging.error('Stopping queue to avoid breaking the last-frame chain. Fix the issue, then rerun with --retry-failed.')
            con.close(); raise
    if not args.no_concat and not args.only_scene:
        completed = con.execute("SELECT video_path FROM scenes WHERE status='completed' AND video_path IS NOT NULL ORDER BY position").fetchall()
        video_paths = [Path(x[0]) for x in completed if Path(x[0]).exists()]
        concat_videos(video_paths, dirs['output'] / config.get('final_video_name','final.mp4'), config.get('ffmpeg','ffmpeg'))
    con.close()
    logging.info('Queue finished.')

if __name__ == '__main__':
    try: main()
    except Exception as exc:
        logging.error('%s', exc)
        sys.exit(1)
