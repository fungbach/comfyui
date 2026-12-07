# wan-queue-cpu — Wan 2.2 Queue Runner dành riêng cho Ubuntu CPU (không GPU)

Bản tách riêng của `wan-queue` được tối ưu cho **máy chủ / VPS / PC chạy Ubuntu chỉ có CPU (không có GPU NVIDIA/CUDA)**, hỗ trợ cả 2 chế độ:
1. **Local CPU ComfyUI**: Chạy ComfyUI trực tiếp bằng `--cpu` ngay trên Ubuntu (PyTorch CPU + `onnxruntime` CPU).
2. **Runner-Only (nhẹ)**: Chạy `wan_queue_runner_cpu.py` trên Ubuntu CPU để điều khiển một máy ComfyUI ở nơi khác (LAN / tunnel).

---

## 1. Khác biệt so với bản GPU (`wan-queue/`)

| Hạng mục | Bản GPU (`wan-queue/`) | Bản Ubuntu CPU (`wan-queue-cpu/`) |
|---|---|---|
| Timeout mỗi scene | 7200s (2 giờ) — dễ timeout khi chạy CPU | **`0` (không giới hạn)** mặc định |
| Polling & Heartbeat | Poll mỗi 3s, im lặng khi đợi | Poll mỗi 10s + **heartbeat mỗi 60s** in thời gian chạy, trạng thái `/queue`, **RAM/Swap trống** & **CPU load** từ `/proc` |
| Chịu lỗi HTTP tạm thời | Lỗi 1 lần là dừng | Retry tối đa 12 lần liên tiếp khi ComfyUI lag do 100% CPU; phát hiện sớm nếu ComfyUI bị Linux OOM killer giết |
| Resume job đang chạy | Không nối lại `prompt_id` cũ | **Tự nối lại `prompt_id` đang chạy/vừa xong** trong SQLite nếu SSH rớt hoặc runner khởi động lại |
| Chống chạy trùng | Không có | **PID lock (`fcntl.flock`)** tránh chạy 2 runner cùng lúc gây tràn RAM |
| Tự thích nghi Workflow CPU | Giữ nguyên workflow GPU | Ép `CLIPLoader` chạy `cpu`, chặn `fp8_e4m3fn_fast` (chỉ chạy được trên CUDA), cho phép chỉnh nhanh `--megapixels`, `--frames`, `--steps`, và **tự động bỏ qua & nối dây lại** nếu tắt/thiếu ReActor hoặc ColorMatch |
| Quản lý RAM giữa các scene | Chỉ gọi `/free` | Kiểm tra RAM + Swap trước mỗi scene, gọi `/free` + `cooldown_seconds`, tắt cache ComfyUI (`--cache-none`), `MALLOC_ARENA_MAX=2` |
| Ghép video FFmpeg | Chỉ `-c copy` | Thử `-c copy`, nếu khác codec/stream tự fallback **re-encode CPU `libx264`** |
| Cài đặt Ubuntu | Cài PyTorch CUDA + `onnxruntime-gpu` | Cài **PyTorch CPU-only** + **`onnxruntime` (CPU)**, không dính CUDA |

---

## 2. Lưu ý thực tế về RAM & thời gian khi chạy Wan 2.2 14B trên CPU

- **RAM + Swap**: Hai model Wan 2.2 14B FP8 (~13.3 GiB mỗi bản) + UMT5-XXL (~6.3 GiB) khi nạp trên CPU cần **tối thiểu 32–48 GiB (RAM + Swap)** để không bị Linux OOM killer giết tiến trình.
  - Nếu máy Ubuntu có ít RAM (ví dụ 16 GiB RAM), nên tạo thêm swapfile 32 GiB:
    ```bash
    sudo fallocate -l 32G /swapfile
    sudo chmod 600 /swapfile
    sudo mkswap /swapfile
    sudo swapon /swapfile
    ```
- **Tốc độ CPU**: Chạy mô hình video 14B hoàn toàn trên CPU sẽ **rất chậm** (có thể mất nhiều giờ cho 1 scene). Nên:
  - Test trước 1 scene ngắn & độ phân giải thấp (`--only-scene 001 --frames 17 --megapixels 0.20 --steps 8 --no-reactor`).
  - Luôn chạy trong `tmux` hoặc `systemd` để không bị đứt khi tắt SSH.

---

## 3. Cài đặt trên Ubuntu

### Cách A: Chạy trọn bộ ComfyUI CPU + Queue Runner ngay trên Ubuntu

```bash
cd wan-queue-cpu
chmod +x *.sh wan_queue_runner_cpu.py status.py

# Cài đặt đầy đủ (PyTorch CPU, ComfyUI, ReActor CPU, KJNodes, tải model ~37 GiB)
bash deploy_ubuntu_cpu.sh

# Hoặc cài gọn không ReActor/KJNodes để nhẹ CPU & RAM nhất:
bash deploy_ubuntu_cpu.sh --no-reactor --no-kjnodes

# Hoặc bỏ qua bước tải model nếu đã có sẵn model:
bash deploy_ubuntu_cpu.sh --skip-models
```

### Cách B: Chỉ cài Queue Runner trên Ubuntu CPU (kết nối ComfyUI từ xa)

```bash
cd wan-queue-cpu
chmod +x *.sh wan_queue_runner_cpu.py status.py
bash deploy_ubuntu_cpu.sh --runner-only
```
Sau đó sửa `comfyui.base_url` trong `config_cpu.json` thành địa chỉ ComfyUI API (hoặc truyền `--base-url`).

---

## 4. Khởi chạy & sử dụng

### Bước 1: Chuẩn bị ảnh đầu vào và kịch bản
1. Đặt ảnh nhân vật gốc vào `input/character_original.png`.
2. (Tùy chọn) Đặt ảnh khuôn mặt riêng vào `input/face_reference.png` và khai báo trong `config_cpu.json`.
3. Chỉnh danh sách cảnh trong `prompts/scenes.json`.

### Bước 2: Khởi chạy ComfyUI ở chế độ CPU (nếu chạy local)

```bash
# Chạy nền (tự set --cpu --cache-none, MALLOC_ARENA_MAX=2, nice=10, giới hạn số thread):
bash start_comfyui_cpu.sh --daemon

# Nếu CPU đời cũ gặp lỗi dtype/NaN với FP8/BF16, thêm --fp32:
bash start_comfyui_cpu.sh --fp32 --daemon

# Nếu muốn giới hạn số luồng CPU cụ thể (ví dụ 8 luồng):
bash start_comfyui_cpu.sh --threads 8 --daemon

# Xem log ComfyUI:
tail -f logs/comfyui_cpu.log

# Dừng ComfyUI:
bash stop_comfyui_cpu.sh
```

### Bước 3: Kiểm tra trước khi chạy thật (`--dry-run`)

```bash
bash run_queue_cpu.sh --dry-run
```
Lệnh này kiểm tra kết nối ComfyUI, thiết bị CPU, danh sách node hiện có, RAM/Swap của Ubuntu và kế hoạch frames/fps mà không submit job.

### Bước 4: Chạy Queue Runner

Khuyên dùng trong `tmux`:

```bash
tmux new -s wan-cpu
bash run_queue_cpu.sh
```

Hoặc chạy nền bằng `nohup`:

```bash
bash run_queue_cpu.sh --background
tail -f logs/queue_cpu.log
```

### Các tùy chọn CLI hữu ích cho CPU

```bash
# Test nhanh 1 scene nhẹ (17 frames ~1s, ~320p, 8 steps, tắt ReActor):
bash run_queue_cpu.sh --only-scene 001 --frames 17 --megapixels 0.20 --steps 8 --no-reactor

# Chạy chất lượng 480p chuẩn giống bản GPU:
bash run_queue_cpu.sh --megapixels 0.39 --frames 49

# Tắt ReActor và ColorMatch để tiết kiệm CPU/RAM tối đa:
bash run_queue_cpu.sh --no-reactor --no-color-match

# Chạy lại scene lỗi sau khi đã xử lý:
bash run_queue_cpu.sh --retry-failed

# Trỏ tới ComfyUI ở máy khác:
bash run_queue_cpu.sh --base-url http://192.168.1.50:8188

# Xem tiến độ và thời gian render từng scene:
.venv/bin/python status.py
```

---

## 5. Chạy bền bỉ 24/7 bằng Ubuntu `systemd`

Xem file mẫu `wan-queue-cpu.service.example`:

```bash
sudo cp wan-queue-cpu.service.example /etc/systemd/system/wan-queue-cpu.service
sudo nano /etc/systemd/system/wan-queue-cpu.service   # sửa User và đường dẫn thực tế
sudo systemctl daemon-reload
sudo systemctl enable --now wan-queue-cpu
journalctl -u wan-queue-cpu -f
```

---

## 6. Thư mục đầu ra & xử lý sự cố

- `videos/`: Video từng scene.
- `frames/`: Last-frame PNG dùng nối tiếp sang scene sau.
- `database/queue_cpu.db`: Trạng thái từng scene, `prompt_id`, thời gian chạy `elapsed_seconds` và lỗi.
- `database/runner_cpu.lock`: File khóa chống chạy trùng tiến trình.
- `logs/queue_cpu.log`: Log chi tiết + heartbeat RAM/Swap/CPU.
- `logs/comfyui_cpu.log`: Log của ComfyUI CPU daemon.
- `output/final_cpu.mp4`: Video ghép hoàn chỉnh.

**Nếu ComfyUI bị mất kết nối giữa chừng trên Ubuntu:**
```bash
dmesg -T | grep -i -E "killed process|oom"
```
Nếu thấy `Out of memory: Killed process`, hãy tăng Swap Ubuntu (32–64 GiB), giảm `megapixels` (xuống `0.20`–`0.25`), giảm `frames` (xuống `17` hoặc `33`), hoặc thêm `--no-reactor --no-color-match`.
