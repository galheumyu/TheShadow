"""Webcam or RealSense palm distance -> localhost UDP. Q exits; N/F calibrate near/far."""
import argparse
from contextlib import ExitStack
import json
import math
from pathlib import Path
import socket
import time
import urllib.request

MODEL_URL = "https://storage.googleapis.com/mediapipe-models/hand_landmarker/hand_landmarker/float16/1/hand_landmarker.task"
FINGERTIP_NEAR_METERS = 0.06


# 用手腕和四个手指根部的平均位置估算掌心。
# Estimate each palm center by averaging the wrist and four finger bases.
def palm_centers(hands):
    indices = (0, 5, 9, 13, 17)
    return [(sum(hand[i].x for i in indices) / len(indices),
             sum(hand[i].y for i in indices) / len(indices)) for hand in hands]


def fingertips(hand):
    return [(hand[i].x, hand[i].y) for i in (4, 8, 12, 16, 20)]


def find_missing_palm(rgb, visible, previous_palms, detect_crop):
    height, width = rgb.shape[:2]
    # 找出离当前手更远的旧掌心，在它附近裁图再识别一次。
    # Crop around the previous palm farther from the visible hand and detect again.
    missing = max(previous_palms, key=lambda palm: math.dist(palm, visible))
    x, y = int(missing[0] * width), int(missing[1] * height)
    radius = height // 4
    left, right = max(0, x - radius), min(width, x + radius)
    top, bottom = max(0, y - radius), min(height, y + radius)
    crop = rgb[top:bottom, left:right].copy()

    def full_frame_point(point):
        crop_x, crop_y = point
        return ((left + crop_x * (right - left)) / width,
                (top + crop_y * (bottom - top)) / height)

    for hand in detect_crop(crop):
        candidate = full_frame_point(palm_centers([hand])[0])
        # 两次识别可能看到同一只手，掌心太近时跳过。
        # Skip detections that are too close to the hand already found.
        if math.dist(candidate, visible) > 0.04 and math.dist(candidate, missing) < math.dist(candidate, visible):
            return candidate, [full_frame_point(tip) for tip in fingertips(hand)]
    return None


def points_3d(depth, pixels, radius):
    import numpy as np
    import pyrealsense2 as rs

    depth_image = np.asanyarray(depth.get_data())
    height, width = depth_image.shape
    intrinsics = depth.profile.as_video_stream_profile().intrinsics
    scale = depth.get_units()
    points = []
    for x, y in pixels:
        if not (0 <= x < width and 0 <= y < height):
            continue
        # 在采样点附近取有效深度的中位数，指尖用更小的窗口。
        # Use the median of valid nearby depth samples, with a smaller window for fingertips.
        patch = depth_image[max(0, y - radius):y + radius + 1,
                            max(0, x - radius):x + radius + 1]
        samples = patch[patch > 0]
        if not samples.size:
            continue
        meters = float(np.median(samples)) * scale
        # 用对齐帧的内参，把像素和深度转成相机坐标系里的三维点。
        # Use the aligned frame intrinsics to turn pixel and depth into a 3D camera point.
        points.append(rs.rs2_deproject_pixel_to_point(intrinsics, [x, y], meters))
    return points


def distance_3d(depth, pixels):
    palms = points_3d(depth, pixels, radius=5)
    return math.dist(*palms) if len(palms) == 2 else None


def fingertip_distance(depth, hand_tips, width, height):
    first, second = [
        points_3d(depth, [(math.floor(x * width), math.floor(y * height)) for x, y in tips], radius=2)
        for tips in hand_tips
    ]
    # 只比较不同手的指尖，取最近三对的平均值。
    # Compare fingertips across hands and average the three closest pairs.
    closest = sorted(math.dist(a, b) for a in first for b in second)[:3]
    return sum(closest) / len(closest) if closest else None


# 将校准近端映射为 1、远端映射为 0；超出端点的值限制在 0 到 1。
# Map the calibrated near endpoint to 1 and far endpoint to 0; clamp to this range.
def proximity(distance, near, far):
    # Map near -> 1 and far -> 0. Keep values outside calibration in range.
    return max(0.0, min(1.0, (far - distance) / (far - near)))


def main():
    # 命令行参数：相机编号、UDP 端口、近远端，以及无摄像头的模拟模式。
    # CLI options select the camera, UDP port, calibration endpoints, and simulation mode.
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--camera", type=int, default=0)
    parser.add_argument("--port", type=int, default=4242)
    parser.add_argument("--near", type=float, default=0.12, help="Near distance in meters for RealSense, otherwise in image widths")
    parser.add_argument("--far", type=float, default=0.65, help="Far distance in meters for RealSense, otherwise in image widths")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--simulate", action="store_true", help="Send fake data without camera/dependencies")
    modes.add_argument("--realsense", action="store_true", help="Measure 3D distance with a RealSense camera")
    args = parser.parse_args()
    # Ordered endpoints avoid division by zero and reversed interaction.
    if not 0 <= args.near < args.far or not math.isfinite(args.far):
        parser.error("Require 0 <= near < far")
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)

    # valid 表示有可用的颜色反馈，distance_m 始终表示掌心距离。
    # valid marks usable color feedback; distance_m always means palm distance.
    def send(valid, distance=None, centers=None, fingertips_near=False):
        # UDP sends one JSON message to Godot on the same computer.
        # Invalid measurements use null distance and a neutral target.
        mode = "realsense" if args.realsense else "simulation" if args.simulate else "webcam"
        color_proximity = proximity(distance, args.near, args.far) if distance is not None else 0.0
        if fingertips_near:
            color_proximity = 1.0
        payload = dict(version=1, mode=mode, valid=valid, hand_count=len(centers or []),
                       distance_norm=None if args.realsense else distance,
                       distance_m=distance if args.realsense else None,
                       proximity=color_proximity,
                       centers=centers or [])
        # JSON 转为 UTF-8 字节发往本机；127.0.0.1 不经过互联网。
        # Encode JSON as UTF-8 bytes and send locally; 127.0.0.1 does not use the internet.
        sock.sendto(json.dumps(payload).encode(), ("127.0.0.1", args.port))

    # Simulation exercises the Godot connection without a camera or model.
    # 模拟模式用正弦波生成远近变化，单独验证通信和颜色效果。
    # Simulation generates near/far changes with a sine wave to test transport and colors.
    if args.simulate:
        print("Simulating -> UDP 127.0.0.1:%d. Ctrl+C to stop." % args.port)
        try:
            while True:
                d = args.near + (args.far - args.near) * (math.sin(time.monotonic()) + 1) / 2
                send(True, d, [(0.5 - d / 2, 0.5), (0.5 + d / 2, 0.5)])
                time.sleep(1 / 30)
        except KeyboardInterrupt:
            pass
        finally:
            send(False)
            sock.close()
        return

    import cv2
    import mediapipe as mp
    # 模型和当前脚本放在同一目录；识别模型来自 MediaPipe，并非自行训练。
    # The model sits beside this script; it is a pretrained MediaPipe model.
    model = Path(__file__).with_name("hand_landmarker.task")
    # Download once, then reuse the local model on later runs.
    if not model.exists():
        print("Downloading official MediaPipe hand model...")
        temporary = model.with_suffix(".download")
        urllib.request.urlretrieve(MODEL_URL, temporary)
        temporary.replace(model)
    # VIDEO mode tracks hands across frames; at most two hands are detected.
    # 视频模式最多检测两只手，每只手输出 21 个关键点。
    # Video mode detects at most two hands and returns 21 landmarks per hand.
    # RealSense 彩色画面较暗时，允许置信度稍低的手部检测结果。
    # Allow slightly lower-confidence detections on dim RealSense color frames.
    hand_confidence = 0.2 if args.realsense else 0.45
    options = mp.tasks.vision.HandLandmarkerOptions(
        base_options=mp.tasks.BaseOptions(model_asset_path=str(model)),
        running_mode=mp.tasks.vision.RunningMode.VIDEO, num_hands=2,
        min_hand_detection_confidence=hand_confidence,
        min_hand_presence_confidence=hand_confidence,
        min_tracking_confidence=0.5)
    cap = None
    pipeline = None
    label = "RealSense 3D" if args.realsense else "Webcam 2D"
    unit = "m" if args.realsense else "image widths"
    print("Q: quit | N: set near distance | F: set far distance")
    last_timestamp = -1
    last_pair_time = -1000
    last_pair = []
    try:
        if args.realsense:
            import numpy as np
            try:
                import pyrealsense2 as rs
            except ImportError as error:
                raise RuntimeError("Install pyrealsense2 in the HandTracking virtual environment") from error
            config = rs.config()
            config.enable_stream(rs.stream.color, 640, 480, rs.format.bgr8, 30)
            config.enable_stream(rs.stream.depth, 640, 480, rs.format.z16, 30)
            camera = rs.pipeline()
            try:
                camera.start(config)
            except RuntimeError as error:
                raise RuntimeError(f"Cannot start RealSense. Close Viewer and check the USB connection. {error}") from error
            pipeline = camera
            align = rs.align(rs.stream.color)
        else:
            cap = cv2.VideoCapture(args.camera)
            if not cap.isOpened():
                raise RuntimeError("Cannot open camera. Close other camera apps or try --camera 1")
            cap.set(cv2.CAP_PROP_FRAME_WIDTH, 640)
            cap.set(cv2.CAP_PROP_FRAME_HEIGHT, 480)

        with ExitStack() as detectors:
            detector = detectors.enter_context(mp.tasks.vision.HandLandmarker.create_from_options(options))
            if args.realsense:
                crop_options = mp.tasks.vision.HandLandmarkerOptions(
                    base_options=options.base_options, num_hands=2,
                    min_hand_detection_confidence=hand_confidence,
                    min_hand_presence_confidence=hand_confidence)
                crop_detector = detectors.enter_context(mp.tasks.vision.HandLandmarker.create_from_options(crop_options))

                def detect_crop(crop):
                    image = mp.Image(image_format=mp.ImageFormat.SRGB, data=crop)
                    return crop_detector.detect(image).hand_landmarks

            while True:
                depth = None
                if pipeline is not None:
                    # 彩色图和深度图都保持原方向，让掌心像素能直接查深度。
                    # Keep color and depth unmirrored so palm pixels directly index depth.
                    frames = align.process(pipeline.wait_for_frames(5000))
                    color = frames.get_color_frame()
                    depth = frames.get_depth_frame()
                    if not color or not depth:
                        send(False)
                        if cv2.waitKey(1) & 0xFF == ord("q"):
                            break
                        continue
                    frame = np.asanyarray(color.get_data()).copy()
                else:
                    ok, frame = cap.read()
                    if not ok:
                        raise RuntimeError("Camera stopped delivering frames")
                    frame = cv2.flip(frame, 1)
                height, width = frame.shape[:2]
                # OpenCV supplies BGR pixels; MediaPipe expects RGB pixels.
                rgb = cv2.cvtColor(frame, cv2.COLOR_BGR2RGB)
                # VIDEO mode requires strictly increasing millisecond timestamps.
                timestamp = max(last_timestamp + 1, time.monotonic_ns() // 1_000_000)
                last_timestamp = timestamp
                # The model returns 21 landmarks for each detected hand.
                # 输入 RGB 图像和递增时间戳，获得本帧手部关键点。
                # Pass an RGB image and increasing timestamp to obtain this frame's hand landmarks.
                result = detector.detect_for_video(mp.Image(image_format=mp.ImageFormat.SRGB, data=rgb), timestamp)
                centers = palm_centers(result.hand_landmarks)
                hand_tips = [fingertips(hand) for hand in result.hand_landmarks] if args.realsense else []
                recovered = False
                if args.realsense:
                    if len(centers) == 2:
                        last_pair = centers
                        last_pair_time = timestamp
                    elif len(centers) == 1 and timestamp - last_pair_time <= 500:
                        candidate = find_missing_palm(rgb, centers[0], last_pair, detect_crop)
                        if candidate is not None:
                            center, tips = candidate
                            centers.append(center)
                            hand_tips.append(tips)
                            recovered = True
                pixels = [(math.floor(x * width), math.floor(y * height)) for x, y in centers]
                distance = None
                fingertips_near = False
                status = "Show both hands"
                if len(centers) == 2:
                    if depth is not None:
                        distance = distance_3d(depth, pixels)
                        status = "Missing palm depth"
                        if distance is None:
                            tip_gap = fingertip_distance(depth, hand_tips, width, height)
                            if tip_gap is not None:
                                fingertips_near = tip_gap <= FINGERTIP_NEAR_METERS
                                label_near = "near" if fingertips_near else "outside near range"
                                status = f"Fingertips: {tip_gap:.3f} m ({label_near})"
                    else:
                        a, b = centers
                        distance = math.hypot(a[0] - b[0], (a[1] - b[1]) * height / width)
                valid = distance is not None
                send(valid or fingertips_near, distance, centers, fingertips_near)
                # Convert normalized centers to pixels only for drawing.
                # 黄色掌心点、连线和文字只是调试显示，不参与距离计算。
                # Palm markers, lines, and text are debug visuals and do not affect measurement.
                for point in pixels:
                    cv2.circle(frame, point, 9, (0, 220, 255), -1)
                if valid:
                    cv2.line(frame, pixels[0], pixels[1], (0, 220, 255), 2)
                if valid:
                    status = f"{distance:.3f} {unit}  proximity: {proximity(distance, args.near, args.far):.2f}"
                hands_label = f"Hands: {len(centers)}/2" + (" (crop)" if recovered else "")
                lines = [f"{label} | {hands_label} | {status}",
                         f"Near: {args.near:.3f}  Far: {args.far:.3f} {unit} | N/F calibrate | Q quit"]
                for i, line in enumerate(lines):
                    cv2.putText(frame, line, (12, 28 + 28 * i), cv2.FONT_HERSHEY_SIMPLEX, 0.5, (255, 255, 255), 1)
                cv2.imshow(label, frame)
                key = cv2.waitKey(1) & 0xFF
                if key == ord("q"):
                    break
                # Calibration keeps a small gap between the two endpoints.
                # These values last for this run; printed values can be reused
                # with --near and --far on the next run.
                # N/F 记录当前距离为近/远端；只在本次运行保存，且端点间隔至少 0.02。
                # N/F calibrate near/far for this run, keeping a minimum endpoint gap of 0.02.
                if valid and key == ord("n") and distance < args.far - 0.02:
                    args.near = distance
                    print(f"Near calibrated: {args.near:.4f} {unit}")
                if valid and key == ord("f") and distance > args.near + 0.02:
                    args.far = distance
                    print(f"Far calibrated: {args.far:.4f} {unit}")
    finally:
        # Tell Godot tracking ended and release the camera for other apps.
        # 退出时通知 Godot 追踪结束，并释放摄像头、窗口和网络连接。
        # On exit, report tracking loss and release the camera, windows, and socket.
        send(False)
        if cap is not None:
            cap.release()
        if pipeline is not None:
            pipeline.stop()
        cv2.destroyAllWindows()
        sock.close()


if __name__ == "__main__":
    main()
