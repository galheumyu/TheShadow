"""Wire protocol between the Godot game and the vision process.

Transport: UDP, one UTF-8 JSON object per datagram.

Godot -> vision
    ping        {"type": "ping"}
        Sent every second. Vision exits once it stops arriving, so the process never
        outlives the game (killing it from Godot only works on a graceful quit).
    calibrate   {"type": "calibrate", "pattern": "board_v1"}
        The game displays a white board with four coded markers.
        Requests without a pattern use the legacy green screen. Vision replies with calibrate_ack.
    set_target  {"type": "set_target", "target_id": int, "w": int, "h": int,
                 "mask_png_b64": str}
        The target shape in *projected screen coordinates*, as a PNG (base64).
        Grayscale or RGB(A); only the first channel is read. Convention, the same as
        the existing hole_mask textures in the Godot project:
            shape = dark (< 128), background = light.
        w/h must equal the decoded image size. Send once per round; resend until a
        target_ack arrives (UDP can drop packets).
    capture_shape {"type": "capture_shape", "request_id": int}
        Record the shape the player is making: vision votes over its last ~10 shadow frames
        (shape_capture.py) and answers with one shape_capture. Used by the record-shape key.

vision -> Godot
    calibrate_ack {"type": "calibrate_ack", "ok": bool, "error": str}
    target_ack  {"type": "target_ack", "target_id": int|null, "ok": bool, "error": str}
    match       {"type": "match", "target_id": int|null, "frame_id": int, "t": float,
                 "iou": float, "iou_raw": float, "coverage": float, "overflow": float,
                 "matched": bool, "valid": bool, "shadow_png_b64": str}
        Sent once per camera frame.
        iou       smoothed intersection-over-union of shadow and target
        iou_raw   unsmoothed IoU of this frame
        coverage  fraction of the target covered by shadow
        overflow  fraction of the shadow lying outside the target
        matched   iou passed the enter threshold (with hysteresis); Godot owns the hold timer
        valid     False if there is no calibration or no target yet; ignore the scores then
        target_id lets Godot discard results that belong to the previous round.
        shadow_png_b64 is the shadow found in this frame, in projected-screen coordinates,
        downscaled, as a PNG where the shadow is opaque and everything else is transparent.
        Godot reads the alpha as a mask: Image.load_png_from_buffer() + ImageTexture, then
        the particle shader pulls particles onto its contour.
        It is missing when valid is false.
    shape_capture {"type": "shape_capture", "request_id": int, "ok": bool, "error": str,
                   "w": int, "h": int, "stability": float, "mask_png_b64": str}
        Reply to capture_shape. On success the mask is the cleaned shape in *projected screen
        coordinates* (row 0 at the top), full working resolution, not dilated, as a PNG with
        the shape dark on a light background (the same convention as set_target). w/h may be
        smaller than the working size if the PNG would not fit in one datagram.
        stability is 0..1: how well the voted frames agreed (low = the hand was moving).
        On failure ok is false and error says why; the mask fields are absent.
"""
from __future__ import annotations

import base64
import json
from typing import Any, Dict, Optional, Tuple

import cv2
import numpy as np

MAX_DATAGRAM = 60000      # stay below the 65507-byte UDP payload limit
SHAPE_THRESHOLD = 128     # pixel values below this count as "shape"
SHADOW_MAX_SIZE = (320, 180)   # sent shadow is downscaled to this: a full-size mask
                               # does not compress well and can exceed the datagram size
SHADOW_SIZES = ((320, 180), (160, 90))   # tried in order until the message fits
SHADOW_DILATE_PX = 2      # small grow so outline stays visible; large dilate made a
                          # ring around the hole that sucked far-wall particles inward
CAPTURE_SCALES = (1.0, 0.75, 0.5)   # a recorded shape is sent at full size unless it will not fit
SAFE_DATAGRAM = 8000      # some setups drop UDP datagrams well below the 64 KB limit
                          # (this machine: anything over ~9 KB fails with EMSGSIZE)


def encode_message(msg: Dict[str, Any]) -> bytes:
    data = json.dumps(msg, separators=(",", ":")).encode("utf-8")
    if len(data) > MAX_DATAGRAM:
        raise ValueError("message too large for one UDP datagram (%d bytes)" % len(data))
    return data


def decode_message(data: bytes) -> Dict[str, Any]:
    msg = json.loads(data.decode("utf-8"))
    if not isinstance(msg, dict) or "type" not in msg:
        raise ValueError("message must be a JSON object with a 'type' field")
    return msg


def mask_to_png_b64(shape_mask: np.ndarray, compression: Optional[int] = None) -> str:
    """Bool mask (True = shape) -> base64 PNG using the Godot convention (shape dark).

    compression is the PNG level 0-9 (OpenCV's default is low); higher is smaller and slower.
    """
    gray = np.where(np.asarray(shape_mask, dtype=bool), 0, 255).astype(np.uint8)
    params = [] if compression is None else [cv2.IMWRITE_PNG_COMPRESSION, int(compression)]
    ok, buf = cv2.imencode(".png", gray, params)
    if not ok:
        raise ValueError("PNG encoding failed")
    return base64.b64encode(buf.tobytes()).decode("ascii")


def shadow_to_png_b64(shadow: np.ndarray, max_size: Tuple[int, int] = SHADOW_MAX_SIZE,
                      dilate_px: int = SHADOW_DILATE_PX) -> str:
    """Bool shadow mask -> base64 PNG, shadow opaque white, the rest transparent.

    Downscaled to max_size (nearest) so the datagram stays small, then grown by dilate_px
    so the outline the particles gather on sits in the lit area around the shadow.
    """
    shadow = np.asarray(shadow, dtype=bool)
    h, w = shadow.shape
    scale = min(max_size[0] / w, max_size[1] / h)
    if scale < 1.0:
        shadow = cv2.resize(shadow.astype(np.uint8) * 255,
                            (int(w * scale), int(h * scale)),
                            interpolation=cv2.INTER_NEAREST) > 0
    if dilate_px > 0:
        k = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2 * dilate_px + 1, 2 * dilate_px + 1))
        shadow = cv2.dilate(shadow.astype(np.uint8), k) > 0
    rgba = np.zeros((shadow.shape[0], shadow.shape[1], 4), dtype=np.uint8)
    rgba[:, :, 0:3] = 255
    rgba[shadow, 3] = 255                    # opaque where the shadow is
    ok, buf = cv2.imencode(".png", rgba)
    if not ok:
        raise ValueError("PNG encoding failed")
    return base64.b64encode(buf.tobytes()).decode("ascii")


def png_b64_to_mask(b64: str) -> np.ndarray:
    """Base64 PNG -> bool mask (True = shape)."""
    try:
        raw = base64.b64decode(b64, validate=True)
    except Exception as exc:
        raise ValueError("mask_png_b64 is not valid base64") from exc
    img = cv2.imdecode(np.frombuffer(raw, dtype=np.uint8), cv2.IMREAD_UNCHANGED)
    if img is None:
        raise ValueError("mask_png_b64 is not a decodable PNG")
    if img.ndim == 3:
        img = img[:, :, 0]
    if img.dtype == np.uint16:
        img = (img >> 8).astype(np.uint8)
    return img < SHAPE_THRESHOLD


def make_set_target(target_id: int, shape_mask: np.ndarray) -> Dict[str, Any]:
    h, w = shape_mask.shape[:2]
    return {
        "type": "set_target",
        "target_id": int(target_id),
        "w": int(w),
        "h": int(h),
        "mask_png_b64": mask_to_png_b64(shape_mask),
    }


def parse_set_target(msg: Dict[str, Any]) -> Tuple[int, np.ndarray]:
    """Validate a set_target message and return (target_id, bool shape mask)."""
    if msg.get("type") != "set_target":
        raise ValueError("not a set_target message")
    try:
        target_id = int(msg["target_id"])
        w = int(msg["w"])
        h = int(msg["h"])
        b64 = msg["mask_png_b64"]
    except (KeyError, TypeError, ValueError) as exc:
        raise ValueError("set_target has a missing or malformed field: %r" % (exc,)) from exc
    mask = png_b64_to_mask(b64)
    if mask.shape != (h, w):
        raise ValueError("decoded mask is %dx%d but the message says %dx%d"
                         % (mask.shape[1], mask.shape[0], w, h))
    return target_id, mask


def make_ack(target_id: Optional[int], ok: bool, error: str = "") -> Dict[str, Any]:
    return {"type": "target_ack", "target_id": target_id, "ok": bool(ok), "error": error}


def make_calibrate() -> Dict[str, Any]:
    return {"type": "calibrate"}


def make_calibrate_ack(ok: bool, error: str = "") -> Dict[str, Any]:
    return {"type": "calibrate_ack", "ok": bool(ok), "error": error}


def make_match(target_id: Optional[int], frame_id: int, t: float, iou: float, iou_raw: float,
               coverage: float, overflow: float, matched: bool, valid: bool,
               shadow: Optional[np.ndarray] = None) -> Dict[str, Any]:
    msg = {
        "type": "match",
        "target_id": target_id,
        "frame_id": int(frame_id),
        "t": round(float(t), 3),
        "iou": round(float(iou), 4),
        "iou_raw": round(float(iou_raw), 4),
        "coverage": round(float(coverage), 4),
        "overflow": round(float(overflow), 4),
        "matched": bool(matched),
        "valid": bool(valid),
    }
    if shadow is not None:
        # A busy shadow (background speckle included) can push the message past what the
        # network accepts. Step the mask resolution down, and drop it if even that fails:
        # the score matters more than the outline.
        for size in SHADOW_SIZES:
            msg["shadow_png_b64"] = shadow_to_png_b64(shadow, size)
            try:
                fits = len(encode_message(msg)) <= SAFE_DATAGRAM
            except ValueError:
                fits = False
            if fits:
                break
        else:
            msg.pop("shadow_png_b64", None)
    return msg


def parse_capture_shape(msg: Dict[str, Any]) -> int:
    """Return the request_id of a capture_shape message (0 if it has none)."""
    try:
        return int(msg.get("request_id", 0))
    except (TypeError, ValueError):
        return 0


def make_shape_capture(request_id: int, mask: np.ndarray, stability: float) -> Dict[str, Any]:
    """A successful shape_capture reply. Raises ValueError if the shape cannot be sent."""
    mask = np.asarray(mask, dtype=bool)
    h, w = mask.shape
    for scale in CAPTURE_SCALES:
        sent = mask
        if scale < 1.0:
            size = (max(1, int(round(w * scale))), max(1, int(round(h * scale))))
            sent = cv2.resize(mask.astype(np.uint8) * 255, size,
                              interpolation=cv2.INTER_AREA) >= 128
        msg = {
            "type": "shape_capture",
            "request_id": int(request_id),
            "ok": True,
            "error": "",
            "w": int(sent.shape[1]),
            "h": int(sent.shape[0]),
            "stability": round(float(stability), 3),
            "mask_png_b64": mask_to_png_b64(sent, compression=9),
        }
        try:
            if len(encode_message(msg)) <= SAFE_DATAGRAM:
                return msg
        except ValueError:
            pass
    raise ValueError("the shape is too detailed to send in one datagram")


def make_shape_capture_error(request_id: int, error: str) -> Dict[str, Any]:
    return {"type": "shape_capture", "request_id": int(request_id), "ok": False,
            "error": str(error)}
