#!/usr/bin/env python3
import argparse, sqlite3
from pathlib import Path
p=argparse.ArgumentParser(description='Show Wan Queue scene statuses')
p.add_argument('--db', default=str(Path(__file__).resolve().parent/'database/queue.db'))
a=p.parse_args()
db=Path(a.db)
if not db.exists():
    print('Queue database not found:', db)
    raise SystemExit(1)
con=sqlite3.connect(db)
cols={r[1] for r in con.execute('PRAGMA table_info(scenes)')}
frames_col='frames' if 'frames' in cols else 'NULL'
fps_col='fps' if 'fps' in cols else 'NULL'
rows=con.execute(f'SELECT position,scene_id,status,video_path,last_frame_path,error,{frames_col},{fps_col} FROM scenes ORDER BY position').fetchall()
counts={}
for r in rows: counts[r[2]]=counts.get(r[2],0)+1
print('Summary:', ', '.join(f'{k}={v}' for k,v in sorted(counts.items())))
for pos,sid,status,video,frame,error,frames,fps in rows:
    fr=f'{frames}f@{fps}fps' if frames else '-'
    print(f'{pos+1:04d} | {sid:>8} | {status:10} | {fr:>12} | video={bool(video and Path(video).exists())} | last_frame={bool(frame and Path(frame).exists())}')
    if error: print('       error:', error[:500])
con.close()
