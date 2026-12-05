# ComfyUI VIP — Wan 2.2 14B I2V FaceLock + `wan-queue` Auto-Queue API

Bộ triển khai tự động **ComfyUI** + **`wan-queue`** (tự động queue nối cảnh tuần tự qua ComfyUI API) tối ưu cho workflow **`wan2_2_14B_i2v_facelock_3s_480p_16fps_optimized_face_ref.json`**, chạy mượt trên **Google Colab**, **Jupyter Notebook**, hoặc **Linux GPU VPS** (RunPod, Vast.ai, Ubuntu/Debian).

---

## 1. Danh sách file trong dự án

| File / Thư mục | Mục đích |
|---|---|
| `ComfyUI_Wan22_FaceLock_Colab_Jupyter.ipynb` | Notebook All-in-One upload trực tiếp lên **Google Colab** hoặc **Jupyter Notebook (VPS)**. Tự động nhúng sẵn cả workflow JSON lẫn gói `wan-queue` (chỉ cần upload 1 file `.ipynb` duy nhất). |
| `wan-queue/` | Gói tự động queue nối cảnh qua API ComfyUI (giải nén từ `wan-queue-colab.zip` và bổ sung `workflows/wan_api_face_ref.json` hỗ trợ ReActor Face Reference Lock ở Node 25–26). |
| `deploy_vastai.sh` | Script **all-in-one tự chứa** deploy nhanh trên **Vast.ai** (hỗ trợ cả `PROVISIONING_SCRIPT` trên template `vastai/comfy` lẫn On-Start/SSH trên template PyTorch; tự tải model song song 3 luồng `aria2c`, tự dò `/venv/main` & port `18188`/`8188`, nhúng sẵn workflow JSON & `wan-queue`). |
| `VASTAI_DEPLOY.md` | Hướng dẫn chi tiết deploy nhanh trên Vast.ai (1-Click Provisioning, SSH 1 file, On-Start Script, Vast CLI & tối ưu cấu hình GPU/Disk). |
| `deploy_vps.sh` | Script cài đặt tự động 1-lệnh cho **Linux VPS** qua SSH (tạo sẵn `start_comfyui.sh` hỗ trợ `--enable-manager`, `--tunnel`, `--daemon` và `run_queue.sh`). |
| `download_models.py` | Script Python tải toàn bộ Model, LoRA & Face Models với `aria2c` đa luồng (tự fallback `curl`/Python, tự skip file đã tải đủ dung lượng). |
| `wan2_2_14B_i2v_facelock_3s_480p_16fps_optimized_face_ref.json` | File workflow Wan 2.2 14B I2V FaceLock + ReActor Face Reference cho giao diện Web ComfyUI. |

---

## 2. Tính năng đã tích hợp sẵn

- **ComfyUI-Manager mới nhất**: tự động chạy `pip install -U --pre comfyui-manager` và khởi chạy ComfyUI với cờ `--enable-manager` (tự dọn `custom_nodes/ComfyUI-Manager` cũ nếu có).
- **Mount Output & `wan-queue` vào Google Drive (Colab)**:
  - `ComfyUI/output` trỏ về `/content/drive/MyDrive/ComfyUI_VIP_Output` (cả symlink lẫn `--output-directory`).
  - `wan-queue` lưu tại `/content/drive/MyDrive/ComfyUI_VIP_Output/wan-queue` (`videos/`, `frames/`, `database/queue.db`, `output/final.mp4`, `prompts/scenes.json`, `input/`) -> ngắt kết nối Colab vẫn **resume** tiếp được.
- **Tích hợp sẵn `trycloudflare.com` + Chạy nền (`RUN_IN_BACKGROUND = True`)**: mở link Web UI công khai `https://xxxx.trycloudflare.com` đồng thời trả quyền điều khiển notebook ngay để chạy các cell `wan-queue` API trong cùng phiên Colab/Jupyter.
- **Tự động cài Custom Node & Model (~36.6 GiB)**: `ComfyUI-ReActor` + `onnxruntime-gpu` + toàn bộ model Wan 2.2 14B FP8, UMT5-XXL, Wan 2.1 VAE, LightX2V Low LoRA, NSFW-22-H/L LoRA, `inswapper_128.onnx`, `buffalo_l`, `codeformer-v0.1.0.pth`.
- **Tự động Queue nối cảnh qua ComfyUI API (`wan-queue`)**:
  - Hỗ trợ cả **`workflows/wan_api_face_ref.json`** (khóa khuôn mặt bằng ReActor Node 25–26 qua mọi scene — mặc định) và **`workflows/wan_api.json`** (Wan 2.2 gốc không qua ReActor).
  - Tự upload ảnh bắt đầu (`input/character_original.png`), tự nối last-frame PNG giữa các scene, tự giữ cố định ảnh Face Reference (`input/face_reference.png` hoặc tự dùng `character_original.png`), lưu tiến độ SQLite và ghép tự động `output/final.mp4` bằng FFmpeg.

---

## 3. Các Model & LoRA tự động tải sau khi deploy (~36.6 GiB)

| Nhóm | Thư mục đích trong `ComfyUI/` | Tên file | Dung lượng |
|---|---|---|---|
| Diffusion Model (High) | `models/diffusion_models/` | `wan2.2_i2v_high_noise_14B_fp8_scaled.safetensors` | ~13.31 GiB |
| Diffusion Model (Low) | `models/diffusion_models/` | `wan2.2_i2v_low_noise_14B_fp8_scaled.safetensors` | ~13.31 GiB |
| Text Encoder (CLIP) | `models/text_encoders/` | `umt5_xxl_fp8_e4m3fn_scaled.safetensors` | ~6.27 GiB |
| VAE | `models/vae/` | `wan_2.1_vae.safetensors` | ~242 MiB |
| LoRA (LightX2V Low) | `models/loras/` | `wan2.2_i2v_lightx2v_4steps_lora_v1_low_noise.safetensors` | ~1.14 GiB |
| LoRA (NSFW High) | `models/loras/` | `NSFW-22-H-e8.safetensors` | ~585 MiB |
| LoRA (NSFW Low) | `models/loras/` | `NSFW-22-L-e8.safetensors` | ~585 MiB |
| ReActor Swapper | `models/insightface/` | `inswapper_128.onnx` | ~529 MiB |
| ReActor Analyzer | `models/insightface/models/buffalo_l/` | `buffalo_l` (`*.onnx`) | ~275 MiB |
| Face Restore | `models/facerestore_models/` | `codeformer-v0.1.0.pth` | ~359 MiB |

---

## 4. Hướng dẫn triển khai

### Cách A: Google Colab / Jupyter Notebook (All-in-One)
1. Upload file `ComfyUI_Wan22_FaceLock_Colab_Jupyter.ipynb` lên **Google Colab** (chọn GPU L4 24GB / A100 40GB+; nếu dùng T4 16GB chọn `VRAM_MODE = "--lowvram"` ở Bước 5) hoặc mở trên **Jupyter Notebook**.
2. Chạy lần lượt **Bước 1 → Bước 5**:
   - **Bước 1**: Mount Google Drive (Colab) hoặc cấu hình thư mục VPS.
   - **Bước 2**: Cài ComfyUI, `pip install -U --pre comfyui-manager`, và `ComfyUI-ReActor`.
   - **Bước 3**: Tải toàn bộ Model, LoRA & ReActor face models.
   - **Bước 4**: Nạp sẵn workflow JSON vào ComfyUI Web UI.
   - **Bước 5**: Khởi chạy ComfyUI (`--enable-manager`) chạy nền (`RUN_IN_BACKGROUND = True`) + mở link **`trycloudflare.com`**.
3. Chạy tiếp **Bước 6 → Bước 8** để tự động queue nối cảnh qua API ComfyUI:
   - **Bước 6**: Triển khai `wan-queue` lên Google Drive/VPS, chọn API workflow (`wan_api_face_ref.json` hoặc `wan_api.json`) và kiểm tra `/system_stats`.
   - **Bước 7**: Upload ảnh bắt đầu `character_original.png` (và tùy chọn `face_reference.png`), kiểm tra/sửa `prompts/scenes.json`.
   - **Bước 8**: Chạy `queue.py` (hỗ trợ `--retry-failed`, `--only-scene`, `--no-concat`). Video cuối được lưu tại `wan-queue/output/final.mp4`.
   - **Bước 9**: Xem trạng thái `status.py`, xem log `/tmp/comfyui.log` hoặc dừng server ComfyUI.

### Cách B: VPS Linux qua SSH
Upload cả thư mục `ComfyUI_VIP` lên VPS rồi chạy:
```bash
chmod +x deploy_vps.sh
bash deploy_vps.sh
```
Sau khi cài đặt & tải model xong:
```bash
# 1. Khởi chạy ComfyUI nền (+ link public trycloudflare.com nếu muốn theo dõi Web UI)
bash start_comfyui.sh --daemon --tunnel

# 2. Đặt ảnh gốc vào wan-queue/input/character_original.png và sửa wan-queue/prompts/scenes.json
# 3. Chạy tự động queue nối cảnh qua API ComfyUI:
bash run_queue.sh

# Các lệnh hữu ích khác:
bash run_queue.sh --only-scene 001                       # Test chạy riêng 1 scene
bash run_queue.sh --retry-failed                         # Chạy lại scene bị lỗi
bash run_queue.sh --workflow workflows/wan_api.json      # Chạy bản Wan 2.2 gốc (không ReActor)
bash run_queue.sh --face-image input/face_reference.png  # Chỉ định ảnh Face Reference riêng
python3 wan-queue/status.py                              # Xem trạng thái tất cả scene
```

### Cách C: Vast.ai (Deploy nhanh 1-Click / 1-File)
Xem hướng dẫn đầy đủ tại **`VASTAI_DEPLOY.md`**.

- **Template ComfyUI chính chủ Vast.ai (`vastai/comfy`, Disk ≥ 80 GB)**: thêm biến môi trường trỏ tới link raw của `deploy_vastai.sh`:
  ```bash
  -e PROVISIONING_SCRIPT="https://raw.githubusercontent.com/<user>/<repo>/main/deploy_vastai.sh"
  ```
- **Hoặc chạy trực tiếp 1 file qua SSH / Jupyter Terminal** (không cần host link):
  ```bash
  # Trên template ComfyUI chính chủ (tự restart Supervisor + dò API port 18188):
  bash /workspace/deploy_vastai.sh

  # Trên template PyTorch/CUDA (tự chạy nền ComfyUI + mở link trycloudflare.com):
  AUTO_START=1 ENABLE_TUNNEL=1 bash /workspace/deploy_vastai.sh

  # Chạy auto-queue nối cảnh sau khi đặt ảnh input & sửa scenes.json:
  bash /workspace/run_queue.sh
  ```
