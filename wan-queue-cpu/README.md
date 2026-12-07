# wan-queue-cpu — Wan 2.2 TI2V-5B-Turbo (4 Bước) + Codeberg ReActor cho Ubuntu CPU (không GPU)

Bản tách riêng của `wan-queue` tối ưu tốc độ tối đa cho **máy Ubuntu chỉ có CPU (không có GPU NVIDIA/CUDA)**, kết hợp **Wan 2.2 TI2V-5B-Turbo (4 bước, CFG 1.0)** và **Codeberg ReActor v0.7.1+ Uncensored (ONNX CPU + `retinaface_mobile0.25`)**.

---

## 1. Tại sao bản này nhanh nhất có thể trên CPU mà vẫn khóa mặt?

| Tối ưu | Bản GPU (`wan-queue/`) | Bản Ubuntu CPU (`wan-queue-cpu/`) |
|---|---|---|
| Diffusion Model | 2 model 14B MoE (~27 GiB) | **1 model duy nhất `Wan2_2-TI2V-5B-Turbo_fp16`** (~10.2 GiB) |
| Số bước (Steps) | 14 bước (2 stage KSamplerAdvanced) | **4 bước** (1 stage `KSampler`, `euler` + `simple`) |
| CFG Scale | CFG 3.5 (chạy 2 lượt positive + negative) | **CFG 1.0** (bỏ lượt negative → **nhanh gấp 2× mỗi step**) |
| VAE | Wan 2.1 VAE (nén 8×8) | **Wan 2.2 VAE (nén 16×16×4)** → giảm **4× số token không gian**, giảm rất mạnh tải attention trên CPU |
| Khóa khuôn mặt (Codeberg ReActor) | `retinaface_resnet50` (nặng, ~109 MB) + `onnxruntime-gpu` | **Codeberg ReActor (`ReActorFaceSwapOpt` + `ReActorOptions` + `ReActorUnload`)** dùng **`retinaface_mobile0.25`** (~1.7 MB, nhanh hơn 4–5× trên CPU) + `onnxruntime` CPU, tắt FaceBoost, có cờ `--no-face-restore` để tối đa tốc độ |
| Độ phân giải & khung hình | 480p (0.39 MP), 49–81 frames | Mặc định **0.25 MP (~640×384 / 512×512, căn chia hết cho 32)**, **25 frames @ 16 fps** |
| Timeout & Heartbeat | 7200s, poll 3s | **`0` (không giới hạn)**, poll 10s, heartbeat 60s in RAM/Swap/CPU load từ `/proc` |
| Chống lỗi & Resume | Chưa nối lại job cũ | Tự retry lỗi HTTP tạm thời, tự nối lại `prompt_id` đang chạy trong SQLite, khóa đơn tiến trình `fcntl.flock` |

---

## 2. Danh sách Model tải về (~18.9 GiB tổng, tải tự động bằng `download_models_cpu.py`)

| Thành phần | Thư mục trong `ComfyUI/` | Tên file | Dung lượng |
|---|---|---|---|
| Diffusion Model (5B Turbo 4-step) | `models/diffusion_models/` | `Wan2_2-TI2V-5B-Turbo_fp16.safetensors` | ~10.2 GB |
| Text Encoder (CLIP CPU) | `models/text_encoders/` | `umt5_xxl_fp8_e4m3fn_scaled.safetensors` | ~6.3 GB |
| Wan 2.2 VAE (16×16×4) | `models/vae/` | `wan2.2_vae.safetensors` | ~1.4 GB |
| ReActor Face Swap (Node 28) | `models/insightface/` | `inswapper_128.onnx` | ~529 MB |
| ReActor Face Restore ONNX (Node 28) | `models/facerestore_models/` | `GPEN-BFR-512.onnx` | ~280 MB |
| ReActor Face Analyzer | `models/insightface/models/buffalo_l/` | `buffalo_l` (`*.onnx`) | ~275 MB |
| Fast CPU Face Detector (Node 28) | `models/facedetection/` | `detection_mobilenet0.25_Final.pth` | ~1.7 MB |

> **Lưu ý RAM + Swap trên Ubuntu CPU**: Khuyến nghị tổng **RAM + Swap ≥ 24 GiB**:
> ```bash
> sudo fallocate -l 16G /swapfile
> sudo chmod 600 /swapfile
> sudo mkswap /swapfile
> sudo swapon /swapfile
> ```

---

## 3. Cài đặt trên Ubuntu

### Cách A: Trọn bộ ComfyUI CPU + 5B-Turbo 4 bước + Codeberg ReActor

```bash
cd wan-queue-cpu
chmod +x *.sh *.py

# Cài PyTorch CPU-only, ComfyUI, Codeberg ReActor (onnxruntime CPU) và tải model (~18.9 GiB)
bash deploy_ubuntu_cpu.sh

# Nếu đã có sẵn model, bỏ qua bước tải:
bash deploy_ubuntu_cpu.sh --skip-models
```

### Cách B: Chỉ cài Queue Runner (kết nối ComfyUI ở máy khác)

```bash
cd wan-queue-cpu
chmod +x *.sh *.py
bash deploy_ubuntu_cpu.sh --runner-only
```

---

## 4. Khởi chạy & sử dụng

### Bước 1: Chuẩn bị ảnh gốc & kịch bản
1. Đặt ảnh nhân vật gốc vào `input/character_original.png`.
2. (Tùy chọn) Đặt ảnh chân dung rõ mặt vào `input/face_reference.png` và khai báo `face_reference_image` trong `config_cpu.json` (nếu bỏ trống sẽ tự lấy `character_original.png` cho Node 25).
3. Chỉnh danh sách cảnh trong `prompts/scenes.json`.

### Bước 2: Bật ComfyUI chế độ CPU

```bash
# Mặc định (--cpu --cache-none, MALLOC_ARENA_MAX=2, nice=10, trừ 1 core cho SSH/OS):
bash start_comfyui_cpu.sh --daemon

# Nếu CPU hỗ trợ AVX-512 BF16 / AMX (Intel Xeon mới / AMD Zen 4+) để nhanh hơn và tốn ít RAM hơn:
bash start_comfyui_cpu.sh --bf16 --daemon

# Nếu CPU đời cũ gặp lỗi NaN/dtype, dùng --fp32:
bash start_comfyui_cpu.sh --fp32 --daemon

# Xem log / Dừng ComfyUI:
tail -f logs/comfyui_cpu.log
bash stop_comfyui_cpu.sh
```

### Bước 3: Kiểm tra trước khi chạy (`--dry-run`)

```bash
bash run_queue_cpu.sh --dry-run
```

### Bước 4: Chạy Queue Runner

```bash
# Test nhanh nhất có thể (17 frames ~1s, 0.16MP ~480x320, 4 steps, CFG 1.0, giữ ReActor swap nhưng tắt restore):
bash run_queue_cpu.sh --only-scene 001 --frames 17 --megapixels 0.16 --steps 4 --cfg 1.0 --no-face-restore

# Chạy chuẩn mặc định (5B-Turbo 4 bước + Codeberg ReActor + GPEN-BFR-512.onnx, trong tmux):
tmux new -s wan-cpu
bash run_queue_cpu.sh

# Hoặc chạy nền bằng nohup:
bash run_queue_cpu.sh --background
tail -f logs/queue_cpu.log

# Chỉ định ảnh Face Reference riêng (Node 25):
bash run_queue_cpu.sh --face-image input/face_reference.png

# Chạy lại scene bị lỗi / Xem trạng thái:
bash run_queue_cpu.sh --retry-failed
.venv/bin/python status.py
```

---

## 5. Chạy nền 24/7 bằng Ubuntu `systemd`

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
- `database/queue_cpu.db`: Trạng thái từng scene, `prompt_id`, thời gian chạy `elapsed_seconds`.
- `database/runner_cpu.lock`: File khóa chống chạy trùng.
- `logs/queue_cpu.log` & `logs/comfyui_cpu.log`: Log vận hành.
- `output/final_cpu.mp4`: Video ghép hoàn chỉnh (tự fallback CPU `libx264` nếu `-c copy` lỗi).

**Kiểm tra nếu ComfyUI bị tắt đột ngột (OOM):**
```bash
dmesg -T | grep -i -E "killed process|oom"
```
Nếu thiếu RAM, tăng Swap Ubuntu, thêm `--no-face-restore`, hoặc hạ `--megapixels 0.16` và `--frames 17` (bắt buộc dạng `4n+1`: `17`, `21`, `25`, `29`, `33`, ...).
