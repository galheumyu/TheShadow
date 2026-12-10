"""Full camera preview with editable projection corners."""

import cv2
import numpy as np

from .calibration import Calibration, draw_quad
from .pipeline import render_debug


class CameraPreview:
    def __init__(self, pipeline, present=None):
        self.pipeline = pipeline
        self.present = present
        self.background = None
        self.region = None
        self.active_at_render = None
        self.drag_index = None
        self.changed = False

    def render(self, frame, out):
        active = self.pipeline.calibration
        height, width = frame.shape[:2]
        size = (width, height)
        if active is not self.active_at_render or (self.region and self.region.camera_size != size):
            self.drag_index = None
            self.region = None
        self.active_at_render = active
        if self.drag_index is None and active is not None and active.matches_frame(frame):
            self.region = active
        elif self.region is None:
            # Offer handles before the first calibration without using a guessed ROI for scoring.
            corners = np.array([[.1, .1], [.9, .1], [.9, .9], [.1, .9]], np.float32)
            corners *= (width - 1, height - 1)
            self.region = Calibration(corners, size)
            self.drag_index = None

        vis = frame.copy()
        if self.drag_index is None and out is not None and out.screen is not None:
            overlay = render_debug(out.screen, out.shadow, self.pipeline.target_mask, out.rejected)
            cv2.warpPerspective(overlay, active.homography(self.pipeline.work_size), size,
                                dst=vis, flags=cv2.INTER_LINEAR | cv2.WARP_INVERSE_MAP,
                                borderMode=cv2.BORDER_TRANSPARENT)
        label = "Drag a corner to calibrate"
        if out is not None and out.result["valid"]:
            label = "IoU %.2f%s   |   %s" % (
                out.result["iou"], "  MATCHED" if out.result["matched"] else "", label)
        cv2.putText(vis, label, (10, 28), cv2.FONT_HERSHEY_SIMPLEX, 0.7, (0, 255, 255), 2)
        self.background = vis
        return self.draw_handles()

    def draw_handles(self):
        image = self.background.copy()
        draw_quad(image, self.region.corners)
        return image

    def on_mouse(self, event, x, y, flags, param):
        if self.region is None:
            return
        if event == cv2.EVENT_LBUTTONDOWN:
            distances = np.linalg.norm(self.region.corners - (x, y), axis=1)
            nearest = int(np.argmin(distances))
            self.drag_index = nearest if distances[nearest] <= 16 else None
            self.changed = False
            return
        if self.drag_index is None or event not in (cv2.EVENT_MOUSEMOVE, cv2.EVENT_LBUTTONUP):
            return

        w, h = self.region.camera_size
        corners = self.region.corners.copy()
        corners[self.drag_index] = (np.clip(x, 0, w - 1), np.clip(y, 0, h - 1))
        if (not np.array_equal(corners, self.region.corners)
                and cv2.isContourConvex(corners) and cv2.contourArea(corners, oriented=True) > 16):
            self.region = Calibration(corners, (w, h))
            self.changed = True
            if self.present is not None:
                self.present(self.draw_handles())
        if event == cv2.EVENT_LBUTTONUP:
            self.drag_index = None
            if self.changed:
                self.pipeline.apply_calibration(self.region)
