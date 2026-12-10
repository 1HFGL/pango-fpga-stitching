"""Synthetic UVC readback, viewport and single-eye calibration regressions."""
from fractions import Fraction
from pathlib import Path
import sys
from unittest.mock import patch

import cv2
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from hdmi_capture import (CaptureViewport, OSD_BGR, capture_device_info,
                          normalize_hdmi_capture_frame, open_capture_device)


GRID = (7, 5)


def native_frame():
    frame = np.zeros((600, 1024, 3), np.uint8)
    frame[:48], frame[528:] = OSD_BGR
    eye = frame[48:528, 192:832]
    eye[:] = 180
    for row in range(GRID[1]+1):
        for col in range(GRID[0]+1):
            px, py = 120+50*col, 90+50*row
            eye[py:py+50, px:px+50] = 230 if (row+col) % 2 else 15
    return frame


def captured(native, raw_size, box, black=0):
    w, h = raw_size
    x, y, bw, bh = box
    out = np.full((h, w, 3), black, np.uint8)
    out[y:y+bh, x:x+bw] = cv2.resize(native, (bw, bh), interpolation=cv2.INTER_LINEAR)
    return out


def eye_corners(band):
    assert band.shape == (480, 1024, 3)
    gray = cv2.cvtColor(band[:, 192:832], cv2.COLOR_BGR2GRAY)
    found, points = cv2.findChessboardCorners(gray, GRID)
    assert found, "single-eye chart corners missing"
    cv2.cornerSubPix(gray, points, (5, 5), (-1, -1),
                     (cv2.TERM_CRITERIA_EPS | cv2.TERM_CRITERIA_MAX_ITER, 30, 0.001))
    points = points.reshape(-1, 2)
    return points[::-1] if points[0, 1] > points[-1, 1] else points


def geometry_tests():
    native = native_frame()
    ref = eye_corners(native[48:528])
    cases = (
        ("native", (1024, 600), (0, 0, 1024, 600), "native", 0),
        ("pillarbox1080", (1920, 1080), (38, 0, 1844, 1080), "pillarbox-osd", 0),
        ("pillarbox720", (1280, 720), (26, 0, 1228, 720), "pillarbox-osd", 16),
        ("letterbox", (1280, 1024), (0, 137, 1280, 750), "letterbox-osd", 16),
        ("stretched1080", (1920, 1080), (0, 0, 1920, 1080), "full-osd", 0),
        ("pillarbox480", (1024, 480), (102, 0, 820, 480), "pillarbox-osd", 0),
        ("stretched480", (1024, 480), (0, 0, 1024, 480), "full-osd", 0),
    )
    for name, raw_size, box, mode, black in cases:
        lock = CaptureViewport()
        raw = captured(native, raw_size, box, black)
        pts = eye_corners(normalize_hdmi_capture_frame(raw, viewport=lock))
        assert lock.metadata["geometry_verified"] and lock.metadata["viewport_mode"] == mode, lock.metadata
        assert lock.metadata["viewport_xywh"] == list(box), lock.metadata
        # Independently project native half-pixel centers through the synthetic
        # card and back through the *detected* ROI. Exact rational arithmetic
        # separates coordinate-scale bias from image interpolation below.
        det = lock.metadata["viewport_xywh"]
        half = Fraction(1, 2)
        for corner in ref:
            for axis, (offset, extent) in enumerate(((192, 1024), (48, 600))):
                p = offset + round(2*float(corner[axis])) * half
                card = box[axis] + (p+half) * box[axis+2] / extent - half
                recovered = (card-det[axis]+half) * extent / det[axis+2] - half
                assert recovered == p, (name, axis, recovered, p)
        # The reference corners lie on half-pixel boundaries. Compare all
        # native half-pixel positions, then separately report subpixel residuals.
        grid_err = np.max(np.abs(np.rint(2*pts) - np.rint(2*ref))) / 2
        max_subpx = np.max(np.abs(pts-ref))
        pitch_delta = (np.ptp(pts, axis=0)-np.ptp(ref, axis=0)) / np.array([GRID[0]-1, GRID[1]-1])
        # A card undersampling the 1024 x 600 raster loses some edge precision.
        pitch_budget = 1/16 if min(box[2]/1024, box[3]/600) < 1 else 0.04
        assert grid_err == 0 and max_subpx < 0.16 and np.all(np.abs(pitch_delta) < pitch_budget), (name, grid_err, max_subpx, pitch_delta)
        print(f"{name}: viewport={box} corners={len(pts)} geometric_bias_px=0 half_pixel_grid_error_px={grid_err:.1f} "
              f"max_subpixel_residual_px={max_subpx:.5f} pitch_error_xy_px={pitch_delta.round(5).tolist()}")
        if name == "pillarbox1080":
            old = eye_corners(normalize_hdmi_capture_frame(raw, viewport="full"))
            bad = np.max(np.abs(old-ref))
            assert bad > 4, bad
            print(f"negative control full-frame resize on pillarbox: max_coordinate_error_px={bad:.4f}")
            ok, enc = cv2.imencode(".jpg", raw, [cv2.IMWRITE_JPEG_QUALITY, 85])
            assert ok
            jpeg = cv2.imdecode(enc, cv2.IMREAD_COLOR)
            jlock = CaptureViewport()
            decoded = eye_corners(normalize_hdmi_capture_frame(jpeg, viewport=jlock))
            jerr = np.max(np.abs(decoded-ref))
            assert jlock.metadata["viewport_xywh"] == list(box) and jerr < 0.25, (jlock.metadata, jerr)
            print(f"MJPEG Q85: viewport={box}, max_subpixel_residual_px={jerr:.5f}")
            dark = np.zeros_like(raw)
            normalize_hdmi_capture_frame(dark, viewport=lock)
            assert lock.metadata["viewport_mode"] == "pillarbox-osd-held"
            normalize_hdmi_capture_frame(dark[:720, :1280], viewport=lock)
            assert not lock.metadata["geometry_verified"], lock.metadata
            dark[100:980, 450:1470] = 180
            normalize_hdmi_capture_frame(dark, viewport=lock)
            assert not lock.metadata["geometry_verified"] and lock.metadata["viewport_xywh"] == [0,0,1920,1080]
    shifted = (65, 11, 1800, 1054)
    raw = captured(native, (1920,1080), shifted)
    auto = CaptureViewport()
    normalize_hdmi_capture_frame(raw, viewport=auto)
    assert not auto.metadata["geometry_verified"], auto.metadata
    manual = CaptureViewport(",".join(map(str, shifted)))
    rec = eye_corners(normalize_hdmi_capture_frame(raw, viewport=manual))
    assert manual.metadata["geometry_verified"] and np.abs(rec-ref).max() < 0.2
    try:
        normalize_hdmi_capture_frame(raw, viewport="100,0,2000,600")
    except ValueError:
        pass
    else:
        raise AssertionError("out-of-bounds manual viewport accepted")
    resized = cv2.resize(np.full_like(native, 90), (1024, 480))
    auto = CaptureViewport()
    normalize_hdmi_capture_frame(resized, viewport=auto)
    assert auto.metadata["viewport_mode"] == "unconfirmed" and not auto.metadata["geometry_verified"]
    active = CaptureViewport("active")
    assert np.array_equal(normalize_hdmi_capture_frame(native[48:528], viewport=active), native[48:528])
    assert active.metadata["geometry_verified"] and active.metadata["viewport_mode"] == "active-band"
    print("dark scene hold, geometry reset on size change, ambiguous matte, manual ROI and active-band passthrough PASS")


class FakeUVC:
    def __init__(self):
        self.codec = ""
        self.formats = []

    def isOpened(self):
        return True

    def getBackendName(self):
        return "synthetic-UVC"

    def set(self, key, val):
        if key == cv2.CAP_PROP_FOURCC:
            self.codec = int(val).to_bytes(4, "little").decode("ascii")
            self.formats.append(self.codec)
        return True

    def get(self, key):
        return {cv2.CAP_PROP_FOURCC: cv2.VideoWriter_fourcc(*self.codec),
                cv2.CAP_PROP_FRAME_WIDTH: 1920, cv2.CAP_PROP_FRAME_HEIGHT: 1080,
                cv2.CAP_PROP_FPS: 15 if self.codec == "YUY2" else 60}[key]


def format_tests():
    for requested, minimum, attempts in (("YUY2", None, ["YUY2"]),
                                         ("YUY2", 30, ["YUY2", "MJPG"]),
                                         ("MJPG", None, ["MJPG"])):
        cap = FakeUVC()
        with patch.object(cv2, "VideoCapture", return_value=cap):
            found = open_capture_device(7, fourcc=requested, min_fps=minimum)
        info = capture_device_info(found)
        assert attempts == cap.formats and info["reported_fourcc"] == attempts[-1], info
        assert (info["width"], info["height"]) == (1920, 1080), info
        assert info["fps"] == (15 if attempts[-1] == "YUY2" else 60), info
    print("format default, explicit MJPG, slow-YUY2 fallback and driver readback PASS (simulated UVC)")


if __name__ == "__main__":
    print(f"Synthetic HDMI geometry self-test OpenCV={cv2.__version__}")
    geometry_tests()
    format_tests()
    print("HDMI geometry self-test PASS")
