#!/usr/bin/env python3
"""Annotate a video using the same FPGA runtime as the image runner."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from fractions import Fraction
import json
from pathlib import Path
import subprocess
import time

import cv2
from catapult_lpr import Board, decode, preprocess

cv2.setNumThreads(2)

def read_frame(capture, config):
    ok, image = capture.read()
    if not ok:
        return None
    started = time.monotonic()
    data = preprocess(image, config)
    return image, data, time.monotonic() - started


def write_frame(writer, log, path, image, boxes, index, cycles):
    for x1, y1, x2, y2, confidence in boxes:
        cv2.rectangle(image, (int(x1), int(y1)), (int(x2), int(y2)), (0, 255, 0), 2)
        cv2.putText(image, f"{confidence:.3f}", (int(x1), max(15, int(y1)-4)),
                    cv2.FONT_HERSHEY_SIMPLEX, .55, (0, 255, 0), 1)
    writer.stdin.write(memoryview(image).cast("B"))
    log.write(json.dumps({"frame": index, "cycles": cycles, "boxes_xyxy_conf": boxes}) + "\n")
    if path is not None:
        cv2.imwrite(str(path), image)


def main():
    parser = argparse.ArgumentParser(description="Run every frame of a constant-frame-rate video on Catapult V3.")
    parser.add_argument("--bdf", required=True)
    parser.add_argument("--bundle", type=Path, default=Path(__file__).resolve().parents[1] / "fpga/deploy/int8-p9999-v2")
    parser.add_argument("--video", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path, help="New output directory")
    parser.add_argument("--timeout", type=float, default=12, help="FPGA timeout per frame in seconds")
    parser.add_argument("--confidence", type=float, help="Override the bundle confidence threshold")
    parser.add_argument("--require-fps", type=float, default=30, help="Exit nonzero below this end-to-end throughput")
    args = parser.parse_args()
    if args.require_fps < 0:
        parser.error("--require-fps must be nonnegative")
    if args.confidence is not None and not 0 < args.confidence < 1:
        parser.error("--confidence must be in (0, 1)")
    job, bundle, bdf, source = args.out, args.bundle, args.bdf, args.video

    started = time.monotonic()
    info = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_streams",
        "-of", "json", str(source.resolve())
    ]))["streams"][0]
    frame_count = info.get("nb_frames", "N/A")
    expected = None if frame_count == "N/A" else int(frame_count)
    fps = info["avg_frame_rate"]
    if fps == "0/0":
        fps = info["r_frame_rate"]
    if fps == "0/0" or Fraction(fps) <= 0:
        raise ValueError("Video has no usable frame rate")
    width, height = info["width"], info["height"]
    config, tensors, schedule = (
        json.loads((bundle / name).read_text())
        for name in ("runtime_config.json", "tensor_table.json", "operator_schedule.json")
    )
    if args.confidence is not None:
        config["detection"]["confidence_threshold"] = args.confidence
    heads = [tensors[op["destination"]] for op in schedule if op["opcode"] == 1 and not op["silu"]]
    cap = cv2.VideoCapture(str(source), cv2.CAP_FFMPEG, [cv2.CAP_PROP_N_THREADS, 3])
    if not cap.isOpened():
        raise RuntimeError("Cannot open input video")
    expected_writes = sum(tensor["bytes"] for tensor in tensors[1:])
    board = Board(bdf)
    if board.is_rgb != (config["input"]["shape_nchw"][1] == 3):
        raise RuntimeError("The FPGA input profile does not match the model bundle")
    if board.read(2) & 1:
        raise RuntimeError("FPGA is busy")
    board.write(8, 0)
    job.mkdir(parents=True)
    writer = subprocess.Popen([
        "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error",
        "-f", "rawvideo", "-pix_fmt", "bgr24", "-s", f"{width}x{height}", "-r", fps,
        "-i", "pipe:0", "-i", source.resolve(), "-map", "0:v:0", "-map", "1:a:0?",
        "-c:v", "libx264", "-preset", "ultrafast", "-crf", "20", "-pix_fmt", "yuv420p",
        "-filter_threads", "2", "-threads", "4", "-c:a", "copy", "-movflags", "+faststart", "-y", job / "encoding.mp4"
    ], stdin=subprocess.PIPE)
    frame_index = frames_detected = detection_count = total_cycles = 0
    preprocess_seconds = upload_seconds = wait_seconds = readback_seconds = decode_seconds = 0.0
    try:
        with (job / "frames.jsonl").open("w") as log, ThreadPoolExecutor(max_workers=2) as pool:
            pending_read = pool.submit(read_frame, cap, config)
            pending_write = None
            while True:
                frame = pending_read.result()
                if frame is None:
                    break
                pending_read = pool.submit(read_frame, cap, config)
                image, data, preprocess_time = frame
                preprocess_done = time.monotonic()
                board.upload(tensors[0]["ddr_offset_bytes"], data)
                upload_done = time.monotonic()
                board.write(1, 1)
                deadline = time.monotonic() + args.timeout
                while True:
                    status = board.read(2)
                    if status & 8:
                        raise RuntimeError(f"FPGA error at frame {frame_index}")
                    if status & 2 and not status & 1:
                        break
                    if time.monotonic() >= deadline:
                        raise TimeoutError(f"Frame {frame_index}: op {board.read(3)}")
                    time.sleep(.0002)
                cycles = board.read(4) | board.read(5) << 32
                writes = board.read(6)
                if writes != expected_writes or not cycles:
                    raise RuntimeError(f"Incomplete FPGA inference at frame {frame_index}: {writes} writes")
                wait_done = time.monotonic()
                raw, masks = zip(*(board.download_head(head, config, branch)
                                   for branch, head in enumerate(heads)))
                readback_done = time.monotonic()
                boxes = decode(raw, heads, config, image.shape, candidate_masks=masks)
                preprocess_seconds += preprocess_time
                upload_seconds += upload_done - preprocess_done
                wait_seconds += wait_done - upload_done
                readback_seconds += readback_done - wait_done
                decode_seconds += time.monotonic() - readback_done
                total_cycles += cycles
                preview = job / "preview.jpg" if boxes and frames_detected == 0 else None
                frames_detected += bool(boxes)
                detection_count += len(boxes)
                if pending_write is not None:
                    pending_write.result()
                pending_write = pool.submit(write_frame, writer, log, preview, image, boxes, frame_index, cycles)
                frame_index += 1
                if frame_index == 1 or frame_index % 300 == 0:
                    elapsed = time.monotonic() - started
                    print(f"{frame_index}/{expected or '?'} frames | {frame_index / elapsed:.3f} fps | {frames_detected} with detections", flush=True)
            if pending_write is not None:
                pending_write.result()
        writer.stdin.close()
        encode_status = writer.wait()
    except BaseException:
        writer.kill()
        writer.wait()
        raise
    finally:
        cap.release()
    if encode_status or not frame_index or (expected is not None and frame_index != expected):
        raise RuntimeError(f"Encoding returned {encode_status}, processed {frame_index}/{expected} frames")
    elapsed = time.monotonic() - started
    report = {
        "source": f"Catapult V3 FPGA {board.transport}",
        "bdf": bdf,
        "video": source.name,
        "source_dimensions": [width, height],
        "model_input_shape": config["input"]["shape_nchw"],
        "processed_frames": frame_index,
        "frames_with_detections": frames_detected,
        "total_boxes": detection_count,
        "playback_fps": fps,
        "confidence_threshold": config["detection"]["confidence_threshold"],
        "wall_seconds": elapsed,
        "video_pipeline_fps": frame_index / elapsed,
        "average_ms": {
            name: seconds * 1000 / frame_index for name, seconds in (
                ("preprocess", preprocess_seconds), ("upload", upload_seconds),
                ("fpga_wait", wait_seconds), ("readback", readback_seconds),
                ("box_decode", decode_seconds),
            )
        },
        "required_video_pipeline_fps": args.require_fps,
        "passed_video_pipeline_fps": frame_index / elapsed >= args.require_fps,
        "core_fps": frame_index * board.clock_hz / total_cycles,
        "clock_hz": board.clock_hz,
    }
    (job / "encoding.mp4").rename(job / "detections.mp4")
    (job / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2), flush=True)
    if not report["passed_video_pipeline_fps"]:
        raise SystemExit(2)


if __name__ == "__main__":
    main()
