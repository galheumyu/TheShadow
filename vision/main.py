"""Command line entry point.

Run from the repository root:
    python -m vision.main calibrate --source webcam:0
    python -m vision.main run --source webcam:0 --show

Demo without a camera or Godot (two terminals):
    python -m vision.main run --source synthetic --synthetic-shadow circle --show
    python -m vision.tools.mock_godot --shape circle
"""
from __future__ import annotations

import argparse
import logging
import os
import sys
from typing import Optional, Tuple

import cv2
import numpy as np

from .calibration import Calibration, calibrate
from .config import Config
from .frame_source import FrameSource, SyntheticSource, VideoFileSource, WebcamSource
from .matcher import MatchTracker
from .pipeline import VisionPipeline
from .preview import CameraPreview
from .segmenter import ShadowSegmenter
from .shapes import SHAPE_NAMES, make_shape_mask, shift_mask
from .transport import UdpTransport

log = logging.getLogger("vision")


def parse_addr(text: str) -> Tuple[str, int]:
    host, _, port = text.rpartition(":")
    if not host or not port.isdigit():
        raise argparse.ArgumentTypeError("expected HOST:PORT, got %r" % text)
    return host, int(port)


def parse_size(text: str) -> Tuple[int, int]:
    w, _, h = text.lower().partition("x")
    if not w.isdigit() or not h.isdigit():
        raise argparse.ArgumentTypeError("expected WxH, got %r" % text)
    return int(w), int(h)


def build_source(spec: str, cfg: Config, shadow: str = "none", shift: float = 0.0,
                 size: Optional[Tuple[int, int]] = None) -> FrameSource:
    if spec == "synthetic":
        src = SyntheticSource(screen_size=cfg.work_size)
        if shadow != "none":
            mask = make_shape_mask(shadow, cfg.work_size)
            src.set_shadow(shift_mask(mask, shift, 0.0))
        return src
    if spec == "webcam" or spec.startswith("webcam:"):
        index = int(spec.split(":", 1)[1]) if ":" in spec else 0
        return WebcamSource(index, size)
    if spec.startswith("video:"):
        return VideoFileSource(spec[len("video:"):])
    raise SystemExit("unknown --source %r (use webcam[:N], video:PATH or synthetic)" % spec)


def cmd_calibrate(args: argparse.Namespace) -> int:
    cfg = Config()
    source = build_source(args.source, cfg, size=args.size)
    try:
        calib = calibrate(source, mode=args.mode, confirm=not args.no_confirm)
    finally:
        source.close()
    if calib is None:
        print("Calibration failed or was cancelled.")
        return 1
    calib.save(args.out)
    print("Saved calibration to %s" % args.out)
    return 0


def cmd_run(args: argparse.Namespace) -> int:
    cfg = Config()
    if args.listen:
        cfg.listen_addr = args.listen
    if args.godot:
        cfg.godot_addr = args.godot
    if args.threshold is not None:
        cfg.threshold = args.threshold

    camera_picker = None
    cameras = []
    starting_camera = None
    camera_index = None
    if args.show and args.source.split(":", 1)[0] == "webcam":
        import tkinter as tk
        from tkinter import ttk
        from cv2_enumerate_cameras import enumerate_cameras

        # On macOS Tk must initialize Cocoa before OpenCV creates its first window.
        camera_picker = tk.Tk()
        camera_picker.title("Shadow camera")
        camera_picker.protocol("WM_DELETE_WINDOW", camera_picker.withdraw)

        camera_index = int(args.source.partition(":")[2] or "0")
        backend = cv2.CAP_MSMF if sys.platform == "win32" else cv2.CAP_ANY
        cameras = list(enumerate_cameras(backend))
        starting_camera = next((camera for camera in cameras if camera.index == camera_index), None)
        if starting_camera is not None:
            backend = starting_camera.backend
        source = WebcamSource(camera_index, args.size, allow_unavailable=True, backend=backend)
    else:
        source = build_source(args.source, cfg, args.synthetic_shadow, args.synthetic_shift,
                              args.size)
    calib: Optional[Calibration] = None
    if args.session_calibration:
        log.info("Waiting for in-game calibration")
    elif args.source == "synthetic" and not os.path.exists(args.calibration):
        # Demo convenience: calibrate against the synthetic white screen automatically.
        shadow_free = SyntheticSource(screen_size=cfg.work_size)
        calib = calibrate(shadow_free, mode="auto", confirm=False)
        log.info("synthetic source: auto-calibrated")
    elif os.path.exists(args.calibration):
        calib = Calibration.load(args.calibration)
    else:
        log.warning("no calibration file at %s; results will be invalid. "
                    "Run 'calibrate' first.", args.calibration)

    segmenter = ShadowSegmenter(cfg.threshold, cfg.blur_ksize, cfg.open_ksize,
                                cfg.close_ksize, cfg.border_margin, min_area=cfg.min_area)
    tracker = MatchTracker(cfg.match_enter, cfg.match_exit, cfg.iou_smoothing)
    transport = UdpTransport(cfg.listen_addr, cfg.godot_addr)
    pipeline = VisionPipeline(source, calib, segmenter, tracker, transport,
                              cfg.work_size, cfg.target_fps,
                              None if args.session_calibration else args.calibration)
    log.info("listening on %s:%d, sending to %s:%d", cfg.listen_addr[0],
             transport.listen_port, cfg.godot_addr[0], cfg.godot_addr[1])

    on_step = None
    if args.show:
        window = "Shadow preview (O: cameras, Q: quit)" if camera_index is not None else "vision debug (q = quit)"
        cv2.namedWindow(window)
        cv2.createTrackbar("threshold", window, segmenter.threshold, 255,
                           lambda v: setattr(segmenter, "threshold", v))

        cv2.createTrackbar("min shadow area (px)", window, segmenter.min_area, 1024,
                           lambda v: setattr(segmenter, "min_area", v))

        preview = CameraPreview(pipeline, lambda image: cv2.imshow(window, image))
        cv2.setMouseCallback(window, preview.on_mouse)

        selected_camera = starting_camera
        if camera_index is not None:
            idle_image = np.zeros((360, 640, 3), dtype=np.uint8)
            row = ttk.Frame(camera_picker, padding=12)
            row.pack()
            ttk.Label(row, text="Camera").pack(anchor="w", pady=(0, 5))
            names = [camera.name for camera in cameras]
            camera_labels = [
                f"{camera.name} ({camera.index})" if names.count(camera.name) > 1 else camera.name
                for camera in cameras
            ]
            choices = ttk.Combobox(row, state="readonly", width=42, values=camera_labels)
            choices.pack(fill="x")
            if starting_camera is not None:
                choices.current(cameras.index(starting_camera))
            else:
                choices.set("Choose a camera" if cameras else "No cameras found")

        def on_step(out):
            nonlocal selected_camera, preview
            if camera_picker is not None:
                camera_picker.update()
                selection = choices.get()
                choice = camera_labels.index(selection) if selection in camera_labels else -1
                if choice >= 0 and cameras[choice] is not selected_camera:
                    selected_camera = cameras[choice]
                    index = selected_camera.index
                    pipeline.source.close()
                    pipeline.source = WebcamSource(index, args.size, allow_unavailable=True,
                                                   backend=selected_camera.backend)
                    # Keep each camera's calibration separate.
                    path = args.calibration
                    if index != camera_index:
                        stem, extension = os.path.splitext(path)
                        path = f"{stem}.camera-{index}{extension}"
                    pipeline.calibration_path = None if args.session_calibration else path
                    pipeline.calibration = None
                    if pipeline.calibration_path and os.path.exists(path):
                        pipeline.calibration = Calibration.load(path)
                    pipeline.tracker.reset()
                    pipeline.camera_frame = None
                    preview = CameraPreview(pipeline, lambda image: cv2.imshow(window, image))
                    cv2.setMouseCallback(window, preview.on_mouse)

            if pipeline.camera_frame is not None:
                cv2.imshow(window, preview.render(pipeline.camera_frame, out))
            elif camera_picker is not None:
                image = idle_image.copy()
                cv2.putText(image, "No camera image. Choose a device in Shadow camera.",
                            (15, 45), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (255, 255, 255), 1)
                cv2.imshow(window, image)
            key = cv2.waitKey(1) & 0xFF
            if key == ord("o") and camera_picker is not None:
                camera_picker.deiconify()
                camera_picker.lift()
            return key != ord("q")

    try:
        pipeline.run(on_step=on_step)
    except KeyboardInterrupt:
        pass
    finally:
        pipeline.source.close()
        transport.close()
        if camera_picker is not None:
            camera_picker.destroy()
        if args.show:
            cv2.destroyAllWindows()
    return 0


def main(argv=None) -> int:
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    cfg = Config()
    parser = argparse.ArgumentParser(prog="python -m vision.main", description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    p_cal = sub.add_parser("calibrate", help="calibrate camera -> projected screen")
    p_cal.add_argument("--source", default="webcam:0", help="webcam[:N], video:PATH or synthetic")
    p_cal.add_argument("--mode", choices=("auto", "color", "manual", "auto_then_manual"),
                       default="auto_then_manual",
                       help="color = project a plain green screen for standalone calibration")
    p_cal.add_argument("--size", type=parse_size, help="camera capture WxH, e.g. 1280x720")
    p_cal.add_argument("--out", default=cfg.calibration_path)
    p_cal.add_argument("--no-confirm", action="store_true",
                       help="accept the auto result without showing a window")
    p_cal.set_defaults(func=cmd_calibrate)

    p_run = sub.add_parser("run", help="detect shadows and talk to Godot")
    p_run.add_argument("--source", default="webcam:0", help="webcam[:N], video:PATH or synthetic")
    p_run.add_argument("--calibration", default=cfg.calibration_path)
    p_run.add_argument("--session-calibration", action="store_true",
                       help="start uncalibrated and keep calibration in memory")
    p_run.add_argument("--show", action="store_true", help="debug window with threshold slider")
    p_run.add_argument("--listen", type=parse_addr, help="HOST:PORT to receive from Godot")
    p_run.add_argument("--godot", type=parse_addr, help="HOST:PORT to send results to")
    p_run.add_argument("--threshold", type=int, help="shadow gray-level threshold")
    p_run.add_argument("--size", type=parse_size,
                       help="camera capture WxH; must match the resolution used to calibrate")
    p_run.add_argument("--synthetic-shadow", choices=("none",) + SHAPE_NAMES, default="none",
                       help="(synthetic source) shape the fake shadow has")
    p_run.add_argument("--synthetic-shift", type=float, default=0.0,
                       help="(synthetic source) shift the fake shadow right by this many pixels")
    p_run.set_defaults(func=cmd_run)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
