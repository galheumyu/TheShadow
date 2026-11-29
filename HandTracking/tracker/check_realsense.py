"""Read aligned color and depth from a RealSense camera."""

import argparse

import cv2
import numpy as np
import pyrealsense2 as rs


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--preview", action="store_true", help="Show live depth readings; Q quits")
    args = parser.parse_args()
    pipeline = rs.pipeline()
    config = rs.config()
    config.enable_stream(rs.stream.color, 640, 480, rs.format.bgr8, 30)
    config.enable_stream(rs.stream.depth, 640, 480, rs.format.z16, 30)

    pipeline.start(config)
    try:
        align = rs.align(rs.stream.color)
        # 预热相机后，把深度帧对齐到彩色帧的像素坐标。
        # After warming up the camera, align depth to the color pixel coordinates.
        for _ in range(20):
            pipeline.wait_for_frames(5000)

        window = "RealSense depth check (Q to quit)"
        while True:
            aligned = align.process(pipeline.wait_for_frames(5000))
            color = aligned.get_color_frame()
            depth = aligned.get_depth_frame()
            if not color or not depth:
                raise RuntimeError("Missing color or aligned depth frame")

            x, y = color.get_width() // 2, color.get_height() // 2
            # 用中心小窗口的中位数避开个别无效像素。
            # Use the median in a small central window to avoid isolated invalid pixels.
            depth_pixels = np.asanyarray(depth.get_data())
            center_pixels = depth_pixels[y - 10:y + 11, x - 10:x + 11]
            valid_center = center_pixels[center_pixels > 0]
            frame_status = f"Valid depth: {np.count_nonzero(depth_pixels) / depth_pixels.size:.1%} of frame"
            center_status = f"Valid center samples: {valid_center.size}/{center_pixels.size}"
            if valid_center.size:
                distance = float(np.median(valid_center)) * depth.get_units()
                distance_status = f"Center distance: {distance:.3f} m"
            else:
                distance_status = "No valid depth in the center window"

            if not args.preview:
                print(f"Color: {color.get_width()}x{color.get_height()}")
                print(f"Aligned depth: {depth.get_width()}x{depth.get_height()}")
                print(frame_status, center_status, distance_status, sep="\n")
                break

            image = np.asanyarray(color.get_data()).copy()
            cv2.rectangle(image, (x - 10, y - 10), (x + 10, y + 10), (0, 220, 255), 2)
            for row, status in enumerate((frame_status, center_status, distance_status)):
                origin = (12, 26 + 24 * row)
                cv2.putText(image, status, origin, cv2.FONT_HERSHEY_SIMPLEX, 0.55, (0, 0, 0), 3)
                cv2.putText(image, status, origin, cv2.FONT_HERSHEY_SIMPLEX, 0.55, (255, 255, 255), 1)
            cv2.imshow(window, image)
            if cv2.waitKey(1) & 0xFF in (ord("q"), ord("Q")) or cv2.getWindowProperty(window, cv2.WND_PROP_VISIBLE) < 1:
                break
    finally:
        pipeline.stop()
        if args.preview:
            cv2.destroyAllWindows()


if __name__ == "__main__":
    main()
