# wan-queue — ComfyUI Wan 2.2 sequential scene runner

This starter package runs one ComfyUI API workflow repeatedly. It changes the prompt and input image for each scene, waits for the job to finish, downloads the MP4 and last-frame PNG, then uses that PNG as the next scene's input image.

**Current scope:** one initial image + last-frame chaining. It does not yet implement a separate Face Reference conditioning branch or Character LoRA. Keep your current experimental workflow unchanged for the first test.

## 1. Colab prerequisites

1. Start ComfyUI in the Colab runtime and make sure it is reachable at `http://127.0.0.1:8188` from the notebook runtime.
2. Upload/extract this package in Colab, for example to `/content/wan-queue`.
3. Ensure your ComfyUI API workflow is at `workflows/wan_api.json` (the supplied file is already included).
4. Upload a character/source image to `input/character_original.png`.
5. Edit `prompts/scenes.json` and replace the sample prompts.

If ComfyUI runs in another runtime or machine, change `comfyui.base_url` in `config.json` to the reachable ComfyUI address. `127.0.0.1` only works when the queue script and ComfyUI share the same runtime/network namespace.

## 2. Install dependencies

In a Colab cell:

```bash
%cd /content/wan-queue
!pip -q install -r requirements.txt
!ffmpeg -version | head -n 1
```

If FFmpeg is missing:

```bash
!apt-get -qq update && apt-get -qq install -y ffmpeg
```

## 3. Prepare input image

Upload one image to `input/character_original.png`. For example, using Colab's upload dialog:

```python
from google.colab import files
uploaded = files.upload()  # choose your source image
name = next(iter(uploaded))
import shutil
shutil.move(name, '/content/wan-queue/input/character_original.png')
```

The source image is used for scene 1. The last frame saved from scene 1 becomes scene 2's start image, and so on.

## 4. Edit prompts

`prompts/scenes.json`:

```json
{
  "settings": {"frames": 49, "fps": 16},
  "scenes": [
    {"id": "001", "prompt": "She looks at the camera."},
    {"id": "002", "prompt": "She gently smiles."},
    {"id": "003", "prompt": "She slowly turns her head."}
  ]
}
```

There is no hard-coded 20/50 scene limit; add or remove entries in `scenes`. Runtime, Colab session length, storage and GPU memory are the practical limits.

Queue sẽ ghép prompt theo cấu trúc `prompt_prefix + prompt + prompt_suffix`. Mặc định giữ trigger `nsfwsks` của workflow và thêm mô tả chất lượng hình ảnh; bạn có thể sửa hai trường `prompt_prefix` và `prompt_suffix` trong `config.json`, hoặc override riêng ở từng scene.

Optional per-scene overrides:

```json
{"id":"004", "prompt":"She takes one slow step forward.", "frames":65, "fps":16, "seed":202604}
```

Or use `duration_seconds` instead of `frames`; the program rounds to the nearest Wan-compatible `4n+1` frame count. For this workflow, use 49/65/81/97/... frames. Keep FPS consistent across scenes if you want straightforward lossless concatenation.

Số frame được chọn theo thứ tự ưu tiên:

1. `frames` trong từng scene
2. `duration_seconds` trong từng scene
3. `settings.frames` trong `scenes.json` (mặc định cho mọi scene)
4. `settings.duration_seconds` trong `scenes.json`
5. `defaults.frames` trong `config.json`

Ví dụ: `settings.frames = 81`, scene `005` có `"frames": 49` thì scene 005 chạy 49 frame, các scene còn lại chạy 81 frame. Giá trị không phải `4n+1` (vd. 50) sẽ tự làm tròn về số gần nhất (49) và ghi cảnh báo. Khi khởi động, runner in ra kế hoạch frames/fps của từng scene; `status.py` cũng hiển thị số frame đã chạy.

## 5. Start the queue

First confirm ComfyUI is reachable:

```bash
!curl -s http://127.0.0.1:8188/system_stats | head
```

Run:

```bash
!python queue.py
```

The program submits scenes sequentially. It downloads each scene MP4 and last-frame PNG into `videos/` and `frames/`. The final concatenated file is written to `output/final.mp4`.

## 6. Resume and retry

- If the Colab runtime disconnects, completed outputs and the SQLite DB must still exist. If they were only on ephemeral Colab disk, they are lost when the runtime is deleted. Store/copy the package and outputs on Google Drive for persistence.
- Reconnect ComfyUI, then run `!python queue.py` again. Completed scenes with valid local MP4 and PNG files are skipped; the next scene uses the latest completed predecessor frame.
- If a scene failed, queue stops to preserve scene order. Fix the cause and run `!python queue.py --retry-failed`.
- Stop gracefully with Ctrl+C. Completed scenes are retained.
- Run one scene only with `!python queue.py --only-scene 002`. This is mainly for testing; if the previous scene is not completed, it starts from the original image.

Do not edit the prompts of already-completed scene IDs and expect them to regenerate automatically. To regenerate a completed scene, remove its row from `database/queue.db` or use a fresh database/package copy; back up first.

## 7. Output folders

- `videos/`: individual scene videos.
- `frames/`: last-frame PNG for each scene.
- `database/queue.db`: scene status, prompt ID, outputs and error text.
- `logs/queue.log`: run log.
- `output/final.mp4`: concatenated video.

## 8. Important notes

1. The API workflow's node IDs are mapped in `queue.py`: 12 input image, 15 positive prompt, 16 frame length, 17 seed, 20 output FPS, 21 SaveVideo, 22 last-frame index, 23 SaveImage. If you change node IDs in ComfyUI, update these mappings.
2. The script assumes SaveVideo node 21 exposes a video filename in ComfyUI history and SaveImage node 23 exposes an image filename. If your custom ComfyUI build reports different output keys, inspect `logs/queue.log` and the `/history/<prompt_id>` response.
3. This initial release is sequential, not parallel. That is intentional: the next scene depends on the previous scene's last frame and the GPU should not be overloaded with concurrent 14B jobs.
4. Last-frame chaining can accumulate identity/pose drift. Review scene outputs and periodically restart from a clean reference image if needed.
5. The concat step uses FFmpeg stream copy. For reliable concat, keep resolution, codec, pixel format and FPS identical for every scene. If FFmpeg reports incompatible streams, normalize the clips before concatenating.
