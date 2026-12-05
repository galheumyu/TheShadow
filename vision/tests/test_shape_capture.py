import socket
import unittest

import cv2
import numpy as np

from vision.calibration import Calibration, find_corners_auto
from vision.frame_source import SyntheticSource
from vision.matcher import MatchTracker, compute_scores
from vision.pipeline import VisionPipeline
from vision.protocol import (SAFE_DATAGRAM, decode_message, encode_message, make_shape_capture,
                             make_shape_capture_error, png_b64_to_mask)
from vision.segmenter import ShadowSegmenter
from vision.shape_capture import (CaptureError, capture_shape, clean_shape, drop_small_pieces,
                                  fill_small_holes, vote)
from vision.transport import UdpTransport

WORK = (640, 360)


def hand_shape(size=WORK):
    """A rough hand: palm, five fingers of different lengths, a thumb and a forearm."""
    w, h = size
    img = np.zeros((h, w), dtype=np.uint8)
    cv2.ellipse(img, (w // 2, int(h * 0.58)), (int(w * 0.10), int(h * 0.17)), 0, 0, 360, 255, -1)
    base_y = int(h * 0.50)
    for dx, length in ((-0.075, 0.28), (-0.035, 0.36), (0.005, 0.38), (0.045, 0.34), (0.08, 0.26)):
        x = int(w * (0.5 + dx))
        cv2.line(img, (x, base_y), (x, int(h * (0.50 - length))), 255, 13)
    cv2.line(img, (int(w * 0.40), int(h * 0.62)), (int(w * 0.33), int(h * 0.45)), 255, 14)
    cv2.rectangle(img, (int(w * 0.46), int(h * 0.70)), (int(w * 0.54), int(h * 0.97)), 255, -1)
    return img > 0


def iou(a, b):
    return compute_scores(a, b).iou


class VoteAndCleanTest(unittest.TestCase):
    def test_vote_is_a_strict_majority(self):
        a = np.zeros((4, 4), dtype=bool)
        a[0, 0] = True
        frames = [a, a, np.zeros((4, 4), dtype=bool)]
        self.assertTrue(vote(frames)[0, 0])                       # 2 of 3
        self.assertFalse(vote([a, np.zeros((4, 4), dtype=bool)])[0, 0])   # 1 of 2: a tie is out

    def test_vote_ignores_a_flicker(self):
        shape = hand_shape()
        glitch = shape.copy()
        glitch[100:140, 500:560] = True
        frames = [shape] * 6 + [glitch] * 2
        self.assertTrue(np.array_equal(vote(frames), shape))

    def test_small_pieces_are_dropped_big_ones_stay(self):
        mask = np.zeros((100, 100), dtype=bool)
        mask[10:60, 10:60] = True       # 2500 px
        mask[70:90, 70:90] = True       # 400 px: big enough, a second piece
        mask[80:84, 5:9] = True         # 16 px: speckle
        kept = drop_small_pieces(mask, min_area=100)
        self.assertTrue(kept[30, 30])
        self.assertTrue(kept[80, 80])
        self.assertFalse(kept[81, 6])

    def test_small_holes_are_filled_big_ones_stay(self):
        mask = np.zeros((200, 200), dtype=bool)
        mask[20:180, 20:180] = True
        mask[50:53, 50:53] = False          # 9 px: noise
        mask[100:140, 100:140] = False      # 1600 px: a real gap (an "OK" ring)
        filled = fill_small_holes(mask, max_area=100)
        self.assertTrue(filled[51, 51])
        self.assertFalse(filled[120, 120])

    def test_hole_touching_the_edge_is_not_a_hole(self):
        mask = np.ones((50, 50), dtype=bool)
        mask[0:3, 0:3] = False
        self.assertFalse(fill_small_holes(mask, max_area=100)[1, 1])

    def test_clean_keeps_size_and_shape(self):
        shape = hand_shape()
        cleaned = clean_shape(shape)
        self.assertEqual(cleaned.shape, shape.shape)
        self.assertGreater(iou(cleaned, shape), 0.93)
        ratio = cleaned.sum() / shape.sum()
        self.assertTrue(0.95 < ratio < 1.05, ratio)       # smoothed, not grown or shrunk

    def test_clean_smooths_a_ragged_edge(self):
        rng = np.random.default_rng(1)
        shape = np.zeros((360, 640), dtype=bool)
        cv2.circle(shape.view(np.uint8), (320, 180), 90, 1, -1)
        ragged = shape.copy()
        ragged ^= (rng.random(shape.shape) < 0.04) & cv2.dilate(
            shape.astype(np.uint8), np.ones((9, 9), np.uint8)).astype(bool)
        self.assertGreater(iou(clean_shape(ragged), shape), iou(ragged, shape))


class CaptureShapeTest(unittest.TestCase):
    def test_two_hands_are_both_kept(self):
        hand = hand_shape()
        two = np.roll(hand, -150, axis=1) | np.roll(hand, 150, axis=1)
        capture = capture_shape([two] * 10)
        pieces = cv2.connectedComponents(capture.mask.astype(np.uint8), connectivity=8)[0] - 1
        self.assertEqual(pieces, 2)
        self.assertGreater(iou(capture.mask, two), 0.93)

    def test_a_speck_next_to_a_hand_is_dropped(self):
        hand = hand_shape()
        speck = hand.copy()
        speck[20:30, 20:30] = True      # 100 px, about 0.04 % of the image
        capture = capture_shape([speck] * 10)
        self.assertFalse(capture.mask[24, 24])
        self.assertGreater(iou(capture.mask, hand), 0.93)

    def test_a_piece_at_the_area_limit_is_kept(self):
        hand = hand_shape()
        small = hand.copy()
        small[300:315, 20:70] = True    # 750 px = 0.33 %: below 0.5 %, dropped
        small[200:222, 20:100] = True   # 1760 px = 0.76 %: kept
        capture = capture_shape([small] * 10)
        self.assertFalse(capture.mask[307, 45])
        self.assertTrue(capture.mask[211, 60])

    def test_a_steady_shape_is_captured(self):
        shape = hand_shape()
        capture = capture_shape([shape] * 10)
        self.assertGreater(iou(capture.mask, shape), 0.93)
        self.assertAlmostEqual(capture.stability, 1.0, places=3)
        self.assertEqual(capture.frames, 10)

    def test_a_moving_hand_has_low_stability(self):
        shape = hand_shape()
        frames = [np.roll(shape, 14 * (i % 3), axis=1) for i in range(10)]
        self.assertLess(capture_shape(frames).stability, 0.9)

    def test_too_few_frames(self):
        with self.assertRaises(CaptureError):
            capture_shape([hand_shape()] * 2)

    def test_nothing_in_view(self):
        with self.assertRaises(CaptureError):
            capture_shape([np.zeros((360, 640), dtype=bool)] * 10)

    def test_whole_screen_dark(self):
        with self.assertRaises(CaptureError):
            capture_shape([np.ones((360, 640), dtype=bool)] * 10)


class ShapeCaptureMessageTest(unittest.TestCase):
    def test_round_trip_is_lossless(self):
        mask = clean_shape(hand_shape())
        msg = make_shape_capture(7, mask, 0.91)
        self.assertEqual((msg["w"], msg["h"]), (640, 360))
        self.assertTrue(msg["ok"])
        self.assertEqual(msg["request_id"], 7)
        decoded = png_b64_to_mask(msg["mask_png_b64"])
        self.assertTrue(np.array_equal(decoded, mask))      # shape dark, same orientation

    def test_a_detailed_shape_still_fits_one_datagram(self):
        rng = np.random.default_rng(2)
        mask = clean_shape(hand_shape())
        mask ^= (rng.random(mask.shape) < 0.02) & cv2.dilate(
            mask.astype(np.uint8), np.ones((7, 7), np.uint8)).astype(bool)
        msg = make_shape_capture(1, mask, 1.0)
        self.assertLessEqual(len(encode_message(msg)), SAFE_DATAGRAM)

    def test_a_typical_hand_is_sent_at_full_size(self):
        msg = make_shape_capture(1, clean_shape(hand_shape()), 1.0)
        self.assertEqual((msg["w"], msg["h"]), (640, 360))
        self.assertLess(len(encode_message(msg)), SAFE_DATAGRAM)

    def test_error_message(self):
        msg = make_shape_capture_error(3, "no shadow in view")
        self.assertFalse(msg["ok"])
        self.assertEqual(msg["error"], "no shadow in view")
        self.assertNotIn("mask_png_b64", msg)
        decode_message(encode_message(msg))


class PipelineCaptureTest(unittest.TestCase):
    def setUp(self):
        self.godot = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.godot.bind(("127.0.0.1", 0))
        self.godot.settimeout(0.3)
        self.transport = UdpTransport(("127.0.0.1", 0), self.godot.getsockname())
        self.source = SyntheticSource(screen_size=WORK)
        corners = find_corners_auto(self.source.read())
        self.calib = Calibration(corners=corners, camera_size=(960, 540))
        self.pipeline = VisionPipeline(self.source, self.calib, ShadowSegmenter(),
                                       MatchTracker(smoothing=1.0), self.transport, WORK)

    def tearDown(self):
        self.godot.close()
        self.transport.close()

    def request_capture(self, request_id=5):
        msg = encode_message({"type": "capture_shape", "request_id": request_id})
        self.godot.sendto(msg, ("127.0.0.1", self.transport.listen_port))

    def captures(self):
        found = []
        try:
            while True:
                data, _ = self.godot.recvfrom(65535)
                msg = decode_message(data)
                if msg["type"] == "shape_capture":
                    found.append(msg)
        except socket.timeout:
            pass
        return found

    def test_captures_the_recent_shadow_at_full_resolution(self):
        shape = hand_shape()
        self.source.set_shadow(shape)
        for _ in range(12):
            self.pipeline.step()
        self.request_capture(5)
        import time
        time.sleep(0.05)
        self.pipeline.step()
        replies = self.captures()
        self.assertEqual(len(replies), 1)
        reply = replies[0]
        self.assertTrue(reply["ok"], reply)
        self.assertEqual(reply["request_id"], 5)
        mask = png_b64_to_mask(reply["mask_png_b64"])
        self.assertEqual(mask.shape, (360, 640))
        self.assertGreater(iou(mask, shape), 0.85)
        ratio = mask.sum() / shape.sum()
        self.assertTrue(0.9 < ratio < 1.1, ratio)       # not the fat 320x180 outline copy
        self.assertGreater(reply["stability"], 0.95)

    def test_before_any_frame_it_says_why(self):
        self.request_capture(9)
        import time
        time.sleep(0.05)
        self.pipeline.step()
        replies = self.captures()
        self.assertEqual(len(replies), 1)
        self.assertFalse(replies[0]["ok"])
        self.assertEqual(replies[0]["request_id"], 9)
        self.assertTrue(replies[0]["error"])

    def test_empty_screen_says_no_shadow(self):
        self.source.set_shadow(None)
        for _ in range(12):
            self.pipeline.step()
        self.request_capture(2)
        import time
        time.sleep(0.05)
        self.pipeline.step()
        reply = self.captures()[0]
        self.assertFalse(reply["ok"])
        self.assertIn("no shadow", reply["error"])


if __name__ == "__main__":
    unittest.main()
