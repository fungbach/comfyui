#!/usr/bin/env python3
"""Show Ubuntu CPU Wan Queue scene statuses and elapsed render durations."""
from __future__ import annotations

import argparse
import sqlite3
from pathlib import Path


def format_duration(seconds: float | None) -> str:
    if seconds is None:
        return '-'
    total = max(0, int(round(seconds)))
    h, rem = divmod(total, 3600)
    m, s = divmod(rem, 60)
    return f'{h:02d}:{m:02d}:{s:02d}'


def main() -> None:
    p = argparse.ArgumentParser(description='Show Wan Queue (Ubuntu CPU) scene statuses')
    p.add_argument('--db', default=str(Path(__file__).resolve().parent / 'database' / 'queue_cpu.db'))
    args = p.parse_args()

    db = Path(args.db)
    if not db.exists():
        print('Queue database not found:', db)
        raise SystemExit(1)

    con = sqlite3.connect(db)
    cols = {r[1] for r in con.execute('PRAGMA table_info(scenes)')}
    frames_col = 'frames' if 'frames' in cols else 'NULL'
    fps_col = 'fps' if 'fps' in cols else 'NULL'
    elapsed_col = 'elapsed_seconds' if 'elapsed_seconds' in cols else 'NULL'

    rows = con.execute(
        f'SELECT position, scene_id, status, prompt_id, video_path, last_frame_path, error, '
        f'{frames_col}, {fps_col}, {elapsed_col}, updated_at '
        f'FROM scenes ORDER BY position'
    ).fetchall()

    counts: dict[str, int] = {}
    total_elapsed = 0.0
    for r in rows:
        counts[r[2]] = counts.get(r[2], 0) + 1
        if r[9] is not None:
            total_elapsed += float(r[9])

    print('Summary:', ', '.join(f'{k}={v}' for k, v in sorted(counts.items())), f'| total_time={format_duration(total_elapsed)}')
    for pos, sid, status, prompt_id, video, frame, error, frames, fps, elapsed, updated_at in rows:
        fr = f'{frames}f@{fps}fps' if frames else '-'
        el = format_duration(elapsed)
        vid_ok = bool(video and Path(video).exists())
        frm_ok = bool(frame and Path(frame).exists())
        pid_short = (prompt_id[:8] + '..') if prompt_id else '-'
        print(
            f'{pos + 1:04d} | {sid:>8} | {status:10} | {fr:>10} | {el:>8} | '
            f'pid={pid_short:10} | video={vid_ok!s:5} | frame={frm_ok!s:5} | {updated_at or ""}'
        )
        if error:
            print('       error:', error[:500])
    con.close()


if __name__ == '__main__':
    main()
