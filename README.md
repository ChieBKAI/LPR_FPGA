# Catapult V3 · Phát hiện biển số 640 × 640 RGB

Bản thử nghiệm trên board thật dùng model **core-finetune INT8 p9999 v2**,
đầu vào RGB 640 × 640, tối đa 16 box sau NMS và confidence mặc định 0,43.
SOF ở thư mục `bitstream/` chứa đúng weights của bundle
`fpga/deploy/int8-p9999-v2/`.

| Chỉ số | Kết quả |
| --- | ---: |
| Tốc độ toàn pipeline trên clip 1080p | 8,74 FPS |
| Tốc độ lõi FPGA ở 100 MHz | 43,30 FPS |
| Frame có box / tổng số frame | 3.440 / 3.598 |
| Tổng số box | 10.793 |

Ở ngưỡng 0,43 và IoU 0,50, tập test mosaic 16 biển số đạt 92,39% precision
và 86,98% recall.

- [Ảnh xem trước](results/hardware/preview.jpg), [báo cáo phần cứng](results/hardware/report.json) và [box từng frame](results/hardware/frames.jsonl)
- [Validation và test INT8](results/validation/release-validation.json)
- [Checkpoint PyTorch](model/plate-rgb640.pt) và [bundle triển khai](fpga/deploy/int8-p9999-v2/)

Video benchmark đầy đủ được lưu riêng tại
`fpga30_rgb640/results/hardware/core-finetune-p9999-v2-uncached/detections.mp4`
trong workspace gốc. Thư mục Git mang theo ảnh xem trước và box của toàn clip.

## Báo cáo thiết kế

Bài báo thiết kế trình bày kiến trúc, dữ liệu, huấn luyện, phép đo trên board và các vấn đề đã được khắc phục theo bố cục paper kỹ thuật. Có thể xem [PDF](thesis/thesis.pdf), [nguồn LaTeX](thesis/thesis.tex), [tài liệu tham khảo](thesis/references.bib) và [hướng dẫn biên dịch](thesis/BUILD.md).

## Nạp và chạy

Chạy từ thư mục này. Cần Linux trên host gắn Catapult V3, Quartus Programmer
trên máy truy cập JTAG, Python 3 và FFmpeg có `ffprobe` và `libx264`.

```bash
(cd bitstream && sha256sum -c SHA256SUMS)
(cd fpga/deploy/int8-p9999-v2 && sha256sum -c SHA256SUMS)
jtagconfig
quartus_pgm -c '<tên cáp từ jtagconfig>' -m JTAG \
  -o 'P;bitstream/lpr_catapult_v3_rgb640_core_finetune_p9999_v2.sof@1'
```

Dùng index thiết bị từ `jtagconfig` nếu khác 1. Sau khi nạp thành công,
reboot **host gắn card** để PCIe enumerate lại.

```bash
python3 -m venv .venv
.venv/bin/python -m pip install -r software/requirements.txt
lspci -D -nn -d 1172:e003
bdf=0000:01:00.0
pci_path="/sys/bus/pci/devices/$bdf"
if [ "$(cat "$pci_path/enable")" -eq 0 ]; then
  echo 1 | sudo tee "$pci_path/enable"
fi
sudo flock -n "/tmp/catapult-lpr-$bdf.lock" \
  "$PWD/.venv/bin/python" software/catapult_lpr_video.py \
  --bdf "$bdf" --video /path/to/input.mp4 --out output/video
```

Đổi BDF theo kết quả `lspci`. Runner kiểm tra chữ ký tại BAR4 + `0x90000`
và tạo `detections.mp4`, `frames.jsonl`, `report.json` trong thư mục output mới.
Với ảnh tĩnh, dùng `software/catapult_lpr.py --bdf "$bdf" --image /path/to/input.jpg --out output/image`
với cùng lệnh `sudo flock` và Python ở trên.

Gói chạy dùng ghi PCIe uncached. Trên board đã thử, đầu ra uncached khớp
19.200/19.200 byte của vector chuẩn. Write combining làm sai tensor đầu ra
trên cùng vector.

## Build RTL

Dùng Quartus Prime Pro 25.1 và Arria 10 device support. Script tải các
reference shell theo commit đã ghim trong cấu hình.

```bash
python3 scripts/setup/fetch_board_references.py
bash scripts/setup/build_catapult_lpr.sh \
  build/catapult-v3 10 conservative 3 parallel fpga/deploy/int8-p9999-v2
```

Thư mục build phải mới. SOF thử nghiệm đóng gói ở đây được assemble từ bản
fit seed 3 và đã được dùng trong lượt chạy board được báo cáo ở trên.
