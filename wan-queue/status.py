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
rows=con.execute('SELECT position,scene_id,status,video_path,last_frame_path,error FROM scenes ORDER BY position').fetchall()
counts={}
for r in rows: counts[r[2]]=counts.get(r[2],0)+1
print('Summary:', ', '.join(f'{k}={v}' for k,v in sorted(counts.items())))
for pos,sid,status,video,frame,error in rows:
    print(f'{pos+1:04d} | {sid:>8} | {status:10} | video={bool(video and Path(video).exists())} | last_frame={bool(frame and Path(frame).exists())}')
    if error: print('       error:', error[:500])
con.close()
