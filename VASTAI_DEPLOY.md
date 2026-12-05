# Hướng dẫn Deploy nhanh trên Vast.ai (`deploy_vastai.sh`)

File **`deploy_vastai.sh`** là script **all-in-one tự chứa (self-contained)** tối ưu riêng cho **Vast.ai**:
- **Tự nhận diện môi trường Vast.ai**: hỗ trợ cả template **ComfyUI chính chủ Vast.ai** (`vastai/comfy` — dùng `/venv/main`, Supervisor, API port nội bộ `18188`) lẫn template **PyTorch / CUDA** (`vastai/pytorch`, `pytorch/pytorch` — port `8188` + `trycloudflare.com`).
- **Tải Model siêu tốc song song**: dùng `aria2c -x 16 -s 16 --file-allocation=none` tải đồng thời 3 file (`PARALLEL_DOWNLOADS=3`) toàn bộ ~36.6 GiB model Wan 2.2 14B FP8 + LoRA + ReActor (chỉ mất ~2–4 phút trên mạng Vast.ai 1–10 Gbps).
- **Nhúng sẵn Workflow & `wan-queue`**: chỉ cần **1 file `deploy_vastai.sh` duy nhất** (dùng qua `PROVISIONING_SCRIPT`, `curl | bash`, hoặc upload 1 file lên `/workspace`). Nếu chạy trong thư mục `ComfyUI_VIP` có sẵn file cục bộ, script ưu tiên dùng file cục bộ và không ghi đè `prompts/scenes.json`, `input/`, `database/`, hay video đã render.
- **Tự kiểm tra GPU & `onnxruntime-gpu`**: tự bật `--lowvram` nếu VRAM < 20 GiB và tự sửa lỗi CPU `onnxruntime` cho ReActor FaceLock.

---

## 1. Cấu hình máy khuyến nghị trên Vast.ai

| Thông số | Tối thiểu | Khuyên dùng |
|---|---|---|
| **GPU** | RTX 3060/4060 Ti 16GB hoặc T4 16GB (`--lowvram`) | **RTX 3090 24GB / RTX 4090 24GB / A6000 48GB / L40S 48GB** |
| **Disk Space** | 60 GB | **80 – 100 GB+** (~36.6 GB model + video output & frames) |
| **Download Speed** | ≥ 300 Mbps | **≥ 1,000 Mbps** (tải xong toàn bộ model trong ~2–4 phút) |
| **Template** | `vastai/comfy` hoặc `vastai/pytorch` | **Vast.ai Official ComfyUI** (`vastai/comfy`) |

---

## 2. Các cách Deploy nhanh trên Vast.ai

### Cách 1: 1-Click Auto-Provisioning (Khuyên dùng — Template ComfyUI chính chủ)

1. Upload file `deploy_vastai.sh` lên **GitHub Repo** hoặc **GitHub Gist** và lấy link **Raw**, ví dụ:
   ```text
   https://raw.githubusercontent.com/<user>/<repo>/main/deploy_vastai.sh
   ```
2. Trên Vast.ai → chọn **Templates** → chọn template **ComfyUI** chính chủ (`vastai/comfy`) → bấm **Edit**.
3. Trong mục **Docker Options / Environment Variables**, thêm biến:
   ```bash
   -e PROVISIONING_SCRIPT="https://raw.githubusercontent.com/<user>/<repo>/main/deploy_vastai.sh"
   ```
   *(Tùy chọn: thêm `-e HF_TOKEN="hf_xxx"` nếu muốn tốc độ tải HuggingFace ổn định hơn.)*
4. Đặt **Disk Space ≥ 80 GB**, chọn GPU (RTX 4090 / 3090 / A6000) và bấm **Rent**.
5. Khi máy khởi động xong:
   - Bấm **Open** trên Vast.ai Instance Portal để vào **ComfyUI Web UI** (workflow `wan2_2_14B_i2v_facelock_3s_480p_16fps_optimized_face_ref.json` đã nạp sẵn trong mục Workflows).
   - `wan-queue` đã sẵn sàng tại `/workspace/wan-queue` và tự cấu hình trỏ vào API nội bộ `http://127.0.0.1:18188`.

---

### Cách 2: Chạy trực tiếp 1 lệnh qua SSH / Jupyter Terminal (Không cần host link Raw)

1. Thuê máy Vast.ai (template **ComfyUI** hoặc **PyTorch**, Disk ≥ 80 GB).
2. Upload **chỉ 1 file `deploy_vastai.sh`** (hoặc cả thư mục `ComfyUI_VIP`) vào `/workspace/` (qua Jupyter Upload hoặc `scp`):
   ```bash
   scp -P <SSH_PORT> deploy_vastai.sh root@<SSH_HOST>:/workspace/
   ```
3. SSH vào máy (hoặc mở Terminal trong Jupyter) và chạy:
   ```bash
   cd /workspace
   chmod +x deploy_vastai.sh
   bash deploy_vastai.sh
   ```
   - Nếu dùng **Template ComfyUI chính chủ**: script tự tải model, cài ReActor, nạp workflow + `wan-queue` và tự `supervisorctl restart comfyui`.
   - Nếu dùng **Template PyTorch**: thêm `AUTO_START=1 ENABLE_TUNNEL=1` để cài xong tự bật ComfyUI + link công khai `trycloudflare.com`:
     ```bash
     AUTO_START=1 ENABLE_TUNNEL=1 bash deploy_vastai.sh
     ```

---

### Cách 3: On-Start Script trên Template PyTorch / CUDA

Nếu bạn dùng template `vastai/pytorch` (hoặc `pytorch/pytorch`), mở cổng `-p 8188:8188` và dán dòng sau vào mục **On-start Script**:

```bash
AUTO_START=1 ENABLE_TUNNEL=1 curl -fsSL https://raw.githubusercontent.com/<user>/<repo>/main/deploy_vastai.sh | bash
```

Xem link `trycloudflare.com` hoặc log ComfyUI sau khi máy lên:
```bash
cat /workspace/cloudflared.log | grep trycloudflare
tail -f /workspace/comfyui.log
```

---

### Cách 4: Tạo máy bằng Vast.ai CLI (1 lệnh từ máy cá nhân)

```bash
# 1. Tìm máy RTX 4090 (24GB VRAM, mạng >= 1000 Mbps, disk >= 100 GB)
vastai search offers 'gpu_name=RTX_4090 num_gpus=1 inet_down>=1000 disk_space>=100 reliability>=0.98 rentable=true' -o 'dph+'

# 2. Tạo instance với template ComfyUI + tự động provision toàn bộ ComfyUI VIP
vastai create instance <OFFER_ID> \
  --image vastai/comfy:latest \
  --disk 100 \
  --env '-p 8188:8188 -e PROVISIONING_SCRIPT=https://raw.githubusercontent.com/<user>/<repo>/main/deploy_vastai.sh' \
  --ssh --direct
```

---

## 3. Chạy `wan-queue` Auto-Queue sau khi Deploy

Sau khi `deploy_vastai.sh` chạy xong, các lệnh điều khiển đã được tạo sẵn tại `/workspace/`:

```bash
# 1. Upload ảnh nhân vật gốc vào:
#    /workspace/wan-queue/input/character_original.png
#    (và tùy chọn ảnh khóa mặt riêng: /workspace/wan-queue/input/face_reference.png)

# 2. Chỉnh sửa kịch bản các cảnh:
nano /workspace/wan-queue/prompts/scenes.json

# 3. Chạy tự động queue nối cảnh (tự dò đúng port 18188 hoặc 8188):
bash /workspace/run_queue.sh

# Các lệnh hữu ích khác:
bash /workspace/run_queue.sh --only-scene 001                       # Test chạy riêng scene 001
bash /workspace/run_queue.sh --retry-failed                         # Chạy lại scene lỗi & nối tiếp
bash /workspace/run_queue.sh --face-image input/face_reference.png  # Dùng ảnh Face Reference riêng
bash /workspace/run_queue.sh --workflow workflows/wan_api.json      # Chạy bản Wan 2.2 gốc (không ReActor)
bash /workspace/status_queue.sh                                     # Xem tiến độ tất cả scene
```

Trên template PyTorch (không có Supervisor), điều khiển ComfyUI bằng:
```bash
bash /workspace/start_comfyui.sh --daemon --tunnel   # Chạy nền + link public trycloudflare.com
bash /workspace/stop_comfyui.sh                      # Dừng ComfyUI & tunnel
```

Tải video hoàn chỉnh về máy cá nhân:
```bash
scp -P <SSH_PORT> root@<SSH_HOST>:/workspace/wan-queue/output/final.mp4 ./
```

---

## 4. Biến môi trường tùy chỉnh (`deploy_vastai.sh`)

| Biến | Mặc định | Mô tả |
|---|---|---|
| `WORKSPACE` | `/workspace` | Thư mục gốc cài đặt |
| `COMFY_DIR` | `$WORKSPACE/ComfyUI` | Thư mục ComfyUI |
| `WAN_QUEUE_DIR` | `$WORKSPACE/wan-queue` | Thư mục `wan-queue` |
| `PARALLEL_DOWNLOADS` | `3` | Số file model tải song song bằng `aria2c` |
| `HF_TOKEN` | *(trống)* | Token HuggingFace (tùy chọn) |
| `VRAM_MODE` | `auto` | `auto` (`--lowvram` nếu < 20GB VRAM), `normal`, `--lowvram`, `--highvram` |
| `SKIP_MODELS` | `0` | Đặt `1` để bỏ qua tải model (chỉ cập nhật node/workflow/wan-queue) |
| `UPDATE_COMFYUI` | `0` | Đặt `1` để `git pull` cập nhật ComfyUI nếu đã tồn tại |
| `AUTO_START` | `0` | Đặt `1` để tự khởi chạy ComfyUI nền trên template PyTorch |
| `ENABLE_TUNNEL` | `0` | Đặt `1` để mở kèm link `trycloudflare.com` khi `AUTO_START=1` |
| `FORCE_PROVISION` | `0` | Đặt `1` để bỏ qua cờ `/.noprovisioning` của Vast.ai |
