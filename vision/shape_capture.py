"""Recording a shape from the live shadow (the "record shape" feature).

The player holds a pose; Godot asks for a capture; this module turns the last few shadow
frames into one clean mask:

    vote      a pixel is shape if it is shadow in more than half of the frames, so a flicker
              or a hand that wobbles for a frame or two does not leave marks
    smooth    blur + threshold removes the staircase edges of the camera pixels
    pieces    keep every connected piece that covers at least MIN_AREA_FRACTION of the image
              (two hands are two pieces; only background speckle is dropped)
    holes     fill tiny enclosed holes (noise); real holes such as an "OK" ring stay

Everything works at the full working resolution and nothing is dilated: the shadow that is
streamed to Godot for the outline is downscaled and grown, which is fine for drawing but
would make a recorded shape too fat.
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Sequence

import cv2
import numpy as np

CAPTURE_FRAMES = 10           # newest frames that are voted over
CAPTURE_MIN_FRAMES = 5        # with fewer frames the vote means little
CAPTURE_MAX_AGE = 1.5         # seconds; older frames are ignored
MIN_AREA_FRACTION = 0.005     # a smaller shadow is treated as "nothing there"
MAX_AREA_FRACTION = 0.6       # a larger one means the threshold is probably wrong
MIN_HOLE_FRACTION = 0.0007    # enclosed holes up to this share of the image are filled
SMOOTH_SIGMA_FRACTION = 0.003  # blur sigma as a share of the width (2 px at 640)


class CaptureError(ValueError):
    """The frames cannot be turned into a shape; the message says why, in plain words."""


@dataclass(frozen=True)
class Capture:
    mask: np.ndarray        # bool (h, w), True = shape
    stability: float        # mean IoU of the frames against the voted mask, 0..1
    frames: int             # how many frames were voted over


def vote(frames: Sequence[np.ndarray]) -> np.ndarray:
    """Majority vote: True where more than half of the frames have shadow."""
    stack = np.stack([np.asarray(f, dtype=bool) for f in frames])
    return stack.sum(axis=0, dtype=np.int32) * 2 > len(stack)


def stability(frames: Sequence[np.ndarray], voted: np.ndarray) -> float:
    """How well the individual frames agree with the voted mask (1.0 = identical)."""
    scores = []
    for frame in frames:
        frame = np.asarray(frame, dtype=bool)
        union = np.count_nonzero(frame | voted)
        scores.append(np.count_nonzero(frame & voted) / union if union else 1.0)
    return float(np.mean(scores))


def drop_small_pieces(mask: np.ndarray, min_area: float) -> np.ndarray:
    """Keep the connected pieces with at least min_area pixels, drop the rest."""
    count, labels, stats, _ = cv2.connectedComponentsWithStats(
        mask.astype(np.uint8), connectivity=8)
    keep = [i for i in range(1, count) if stats[i, cv2.CC_STAT_AREA] >= min_area]
    if not keep:
        return np.zeros_like(mask, dtype=bool)
    return np.isin(labels, keep)


def fill_small_holes(mask: np.ndarray, max_area: float) -> np.ndarray:
    """Fill background regions that are enclosed by the shape and not larger than max_area."""
    h, w = mask.shape
    count, labels, stats, _ = cv2.connectedComponentsWithStats(
        (~mask).astype(np.uint8), connectivity=4)
    small = []
    for i in range(1, count):
        x, y, bw, bh, area = (int(v) for v in stats[i])
        touches_edge = x == 0 or y == 0 or x + bw == w or y + bh == h
        if not touches_edge and area <= max_area:
            small.append(i)
    if not small:
        return mask
    return mask | np.isin(labels, small)


def clean_shape(mask: np.ndarray) -> np.ndarray:
    """Smooth the edge, drop small pieces, fill noise holes. Same size in, same size out."""
    h, w = mask.shape
    sigma = SMOOTH_SIGMA_FRACTION * w
    smooth = cv2.GaussianBlur(mask.astype(np.float32), (0, 0), sigma) >= 0.5
    smooth = drop_small_pieces(smooth, MIN_AREA_FRACTION * h * w)
    return fill_small_holes(smooth, MIN_HOLE_FRACTION * h * w)


def capture_shape(frames: Sequence[np.ndarray]) -> Capture:
    """Turn the recent shadow frames into one clean shape mask, or raise CaptureError."""
    frames = list(frames)
    if len(frames) < CAPTURE_MIN_FRAMES:
        raise CaptureError("only %d recent frames; is vision calibrated and seeing the screen?"
                           % len(frames))
    voted = vote(frames)
    fraction = float(voted.mean())
    if fraction < MIN_AREA_FRACTION:
        raise CaptureError("no shadow in view")
    if fraction > MAX_AREA_FRACTION:
        raise CaptureError("the shadow covers most of the screen; check the threshold")
    mask = clean_shape(voted)
    if float(mask.mean()) < MIN_AREA_FRACTION:
        raise CaptureError("no shadow in view")
    return Capture(mask=mask, stability=stability(frames, voted), frames=len(frames))
