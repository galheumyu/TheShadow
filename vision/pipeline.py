"""Glue: Godot target -> camera frame -> calibrated screen image -> shadow -> scores -> Godot."""
from __future__ import annotations

from collections import deque
import logging
import time
from dataclasses import dataclass
from typing import Callable, Optional, Tuple

import cv2
import numpy as np

from .calibration import Calibration, find_board_corners, find_corners_auto_color
from .frame_source import FrameSource
from .matcher import MatchTracker, compute_scores
from .protocol import (make_ack, make_calibrate_ack, make_match, make_shape_capture,
                       make_shape_capture_error, parse_capture_shape, parse_set_target)
from .segmenter import ShadowSegmenter
from .shape_capture import CAPTURE_FRAMES, CAPTURE_MAX_AGE, capture_shape
from .transport import UdpTransport

log = logging.getLogger(__name__)

HEARTBEAT_TIMEOUT = 6.0     # seconds without a message from Godot before exiting


@dataclass
class StepResult:
    result: dict                          # the match message that was sent
    screen: Optional[np.ndarray]          # calibrated camera image (None if not valid)
    shadow: Optional[np.ndarray]          # retained shadow mask
    rejected: Optional[np.ndarray] = None  # preview only


class VisionPipeline:
    def __init__(self, source: FrameSource, calibration: Optional[Calibration],
                 segmenter: ShadowSegmenter, tracker: MatchTracker,
                 transport: UdpTransport, work_size: Tuple[int, int] = (640, 360),
                 target_fps: float = 30.0, calibration_path: Optional[str] = None,
                 heartbeat_timeout: float = HEARTBEAT_TIMEOUT):
        self.camera_frame: Optional[np.ndarray] = None
        self.source = source
        self.calibration = calibration
        self.segmenter = segmenter
        self.tracker = tracker
        self.transport = transport
        self.work_size = (int(work_size[0]), int(work_size[1]))
        self.target_fps = target_fps
        self.target_id: Optional[int] = None
        self.target_mask: Optional[np.ndarray] = None     # bool (h, w) at work_size
        self.frame_id = 0
        self.calibration_path = calibration_path
        self._calibrate_until = 0.0     # nonzero while a calibrate request is pending
        self._marker_inset = 0.0
        self._sample_after = 0.0
        self._corner_samples = deque()
        self._use_board = False
        self._detections = 0
        # Newest raw shadow masks with their time, for the record-shape vote.
        self._recent_shadows = deque(maxlen=CAPTURE_FRAMES)
        self._last_log = 0.0
        # Watchdog: once Godot has sent a heartbeat, exit when it stops. Killing the
        # process from Godot only works on a graceful quit.
        self._heartbeat_seen = False
        self._last_contact = time.monotonic()
        self.heartbeat_timeout = heartbeat_timeout
        self._t0 = time.monotonic()

    def _handle_messages(self) -> None:
        for msg in self.transport.poll():
            kind = msg.get("type")
            self._last_contact = time.monotonic()
            if kind == "ping":
                self._heartbeat_seen = True
            elif kind == "set_target":
                self._handle_set_target(msg)
            elif kind == "capture_shape":
                self._handle_capture_shape(msg)
            elif kind == "calibrate":
                inset = msg.get("inset", 0.0)
                if not isinstance(inset, (int, float)) or not 0 <= inset < 0.5:
                    self.transport.send(make_calibrate_ack(False, "invalid marker inset"))
                    continue
                self._use_board = msg.get("pattern") == "board_v1"
                self._detections = 0
                self._marker_inset = inset
                now = time.monotonic()
                self._sample_after = now + 1.0   # allow exposure and the projector to settle
                self._calibrate_until = now + 8.0
                self._corner_samples.clear()
                log.info("calibration requested")
            else:
                log.debug("ignoring message of type %r", kind)

    def _handle_set_target(self, msg: dict) -> None:
        try:
            target_id, mask = parse_set_target(msg)
        except ValueError as exc:
            log.warning("bad set_target: %s", exc)
            raw_id = msg.get("target_id")
            self.transport.send(make_ack(raw_id if isinstance(raw_id, int) else None,
                                         False, str(exc)))
            return
        w, h = self.work_size
        if mask.shape != (h, w):
            src_aspect = mask.shape[1] / mask.shape[0]
            if abs(src_aspect - w / h) > 0.01:
                log.warning("target mask aspect %.3f differs from work aspect %.3f; "
                            "it will be stretched", src_aspect, w / h)
            mask = cv2.resize(mask.astype(np.uint8), (w, h),
                              interpolation=cv2.INTER_NEAREST) > 0
        self.target_id = target_id
        self.target_mask = mask
        self.tracker.reset()
        self.transport.send(make_ack(target_id, True))
        log.info("target %d set (%d shape pixels)", target_id, int(mask.sum()))

    def _handle_capture_shape(self, msg: dict) -> None:
        """Vote over the newest shadow frames and send the cleaned shape back."""
        request_id = parse_capture_shape(msg)
        now = time.monotonic()
        frames = [shadow for t, shadow in self._recent_shadows if now - t <= CAPTURE_MAX_AGE]
        try:
            capture = capture_shape(frames)
            reply = make_shape_capture(request_id, capture.mask, capture.stability)
            log.info("shape captured from %d frames (stability %.2f, %d shape pixels)",
                     capture.frames, capture.stability, int(capture.mask.sum()))
        except ValueError as exc:       # CaptureError is a ValueError
            log.warning("shape capture failed: %s", exc)
            reply = make_shape_capture_error(request_id, str(exc))
        self.transport.send(reply)

    def _try_calibrate(self, frame: np.ndarray) -> None:
        """Calibrate from a camera frame showing the coloured screen, or give up.

        The corners have to stay put for a few frames before they are accepted, so a
        frame caught mid-transition (or a hand moving through the shot) does not get
        baked into the calibration.
        """
        now = time.monotonic()
        if now >= self._calibrate_until:
            self._calibrate_until = 0.0
            reason = "no stable green screen in view"
            if self._use_board:
                reason = ("keep the calibration board still" if self._detections >= 12
                          else "keep at least three corner markers visible and in focus")
            log.warning("Calibration timed out: %s (%d detected frames)", reason, self._detections)
            self.transport.send(make_calibrate_ack(False, reason))
            return
        if now < self._sample_after:
            return
        h, w = frame.shape[:2]
        corners = find_board_corners(frame) if self._use_board else find_corners_auto_color(frame)
        if corners is None:
            return
        self._detections += 1
        while self._corner_samples and self._corner_samples[0][0] < now - 3.0:
            self._corner_samples.popleft()
        self._corner_samples.append((now, corners))
        if len(self._corner_samples) < 12 or now - self._corner_samples[0][0] < 2.0:
            return
        samples = np.stack([points for _, points in self._corner_samples])
        median = np.median(samples, axis=0)
        stable = np.max(np.abs(samples - median), axis=(1, 2)) < 8
        if stable.sum() < max(12, 0.8 * len(samples)) or not stable[-1]:
            return
        corners = np.median(samples[stable], axis=0)
        if self._marker_inset:
            unit = np.array([[0, 0], [1, 0], [1, 1], [0, 1]], dtype=np.float32)
            marker = self._marker_inset + unit * (1 - 2 * self._marker_inset)
            transform = cv2.getPerspectiveTransform(marker, corners)
            corners = cv2.perspectiveTransform(unit[None], transform)[0]
        self._calibrate_until = 0.0
        self.apply_calibration(Calibration(corners=corners, camera_size=(w, h)))
        self.transport.send(make_calibrate_ack(True))
        log.info("calibrated from the projected pattern (%dx%d)", w, h)

    def apply_calibration(self, calibration: Calibration) -> None:
        self.calibration = calibration
        self.tracker.reset()
        self._recent_shadows.clear()     # shadows from the old calibration are in other coordinates
        if self.calibration_path:
            try:
                calibration.save(self.calibration_path)
            except OSError:
                log.exception("Calibration applied but could not be saved to %s", self.calibration_path)

    def step(self) -> Optional[StepResult]:
        """Process one camera frame. Returns None if the camera gave no frame."""
        self._handle_messages()
        frame = self.source.read()
        self.camera_frame = frame
        if frame is None:
            if self._calibrate_until and time.monotonic() > self._calibrate_until:
                self._calibrate_until = 0.0
                self.transport.send(make_calibrate_ack(False, "no camera frame"))
            return None

        if self._calibrate_until:
            self._try_calibrate(frame)
            if self._calibrate_until:
                return None     # still looking for the colour screen
        self.frame_id += 1
        t = time.monotonic() - self._t0

        calibrated = self.calibration is not None and self.calibration.matches_frame(frame)
        screen = shadow = rejected = None
        if calibrated:
            screen = self.calibration.warp(frame, self.work_size)
            shadow, rejected = self.segmenter.segment_with_rejected(screen)
            # Kept even without a target, so a shape can be recorded at any time.
            self._recent_shadows.append((time.monotonic(), shadow))
        valid = calibrated and self.target_mask is not None
        if not valid:
            if self.calibration is not None and not calibrated:
                log.warning("camera resolution changed since calibration; recalibrate")
            result = make_match(self.target_id, self.frame_id, t, 0.0, 0.0, 0.0, 0.0,
                                False, False)
            self.transport.send(result)
            return StepResult(result, screen, shadow, rejected)

        scores = compute_scores(shadow, self.target_mask)
        now = time.monotonic()
        if now - self._last_log > 2.0:
            self._last_log = now
            log.info("shadow %.1f%%  iou %.2f  coverage %.2f  overflow %.2f",
                     100.0 * shadow.mean(), scores.iou, scores.coverage, scores.overflow)
        iou_smoothed, matched = self.tracker.update(scores.iou)
        result = make_match(self.target_id, self.frame_id, t, iou_smoothed, scores.iou,
                            scores.coverage, scores.overflow, matched, True, shadow)
        self.transport.send(result)
        return StepResult(result, screen, shadow, rejected)

    def run(self, on_step: Optional[Callable[[Optional[StepResult]], Optional[bool]]] = None,
            max_frames: Optional[int] = None) -> None:
        """Loop until max_frames iterations, or until on_step returns False."""
        period = 1.0 / self.target_fps if self.target_fps > 0 else 0.0
        count = 0
        while max_frames is None or count < max_frames:
            started = time.monotonic()
            out = self.step()
            count += 1
            if self._heartbeat_seen and \
                    time.monotonic() - self._last_contact > self.heartbeat_timeout:
                log.warning("no heartbeat from Godot for %.0f s; exiting",
                            self.heartbeat_timeout)
                break
            if on_step is not None and on_step(out) is False:
                break
            if out is None:
                time.sleep(0.01)      # no frame; avoid a busy loop
            elapsed = time.monotonic() - started
            if elapsed < period:
                time.sleep(period - elapsed)


def render_debug(screen: Optional[np.ndarray], shadow: Optional[np.ndarray],
                 target: Optional[np.ndarray], rejected: Optional[np.ndarray] = None) -> Optional[np.ndarray]:
    """Calibrated image dimmed, retained shadows red, rejected islands light blue, target outline green."""
    if screen is None:
        return None
    vis = cv2.convertScaleAbs(screen, alpha=0.6)
    for mask, tint in ((rejected, (128, 104, 68, 0)), (shadow, (0, 0, 128, 0))):
        if mask is not None:
            tinted = cv2.convertScaleAbs(vis, alpha=0.5)
            cv2.add(tinted, tint, dst=tinted)
            cv2.copyTo(tinted, mask.astype(np.uint8), vis)
    if target is not None:
        contours, _ = cv2.findContours(target.astype(np.uint8), cv2.RETR_EXTERNAL,
                                       cv2.CHAIN_APPROX_SIMPLE)
        cv2.drawContours(vis, contours, -1, (0, 255, 0), 2)
    return vis
