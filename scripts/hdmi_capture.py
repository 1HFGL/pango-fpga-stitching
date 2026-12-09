"""UVC format readback and geometry of the MES-HDMI-BASE 1024 x 600 raster."""
import math
import sys

import cv2
import numpy as np


RASTER = (1024, 600)
BAND = slice(48, 528)
# osd_overlay.v bar_rgb, expressed in OpenCV BGR channel order.
OSD_BGR = ((72, 49, 21), (72, 57, 32))


def capture_device_info(cap):
    """Return the driver's reported format. Missing driver properties stay unknown."""
    def prop(code):
        try:
            value = float(cap.get(code))
            return value if math.isfinite(value) and value > 0 else None
        except (AttributeError, TypeError, ValueError, cv2.error):
            return None

    code = prop(cv2.CAP_PROP_FOURCC)
    fourcc = int(code).to_bytes(4, "little").decode("ascii", errors="replace") if code and code <= 0xFFFFFFFF else ""
    try:
        backend = cap.getBackendName()
    except (AttributeError, cv2.error):
        backend = None
    return dict(reported_fourcc=fourcc if len(fourcc) == 4 and fourcc.isprintable() else None,
                width=int(prop(cv2.CAP_PROP_FRAME_WIDTH) or 0) or None,
                height=int(prop(cv2.CAP_PROP_FRAME_HEIGHT) or 0) or None,
                fps=prop(cv2.CAP_PROP_FPS), backend=backend)


def open_capture_device(device_index, fourcc="YUY2", fps=60, min_fps=None, log=print):
    """Request YUY2 (or MJPG explicitly). Optional min_fps tries MJPG on slow YUY2."""
    if fourcc not in ("YUY2", "MJPG"):
        raise ValueError("capture FOURCC must be YUY2 or MJPG")
    if fps <= 0 or (min_fps is not None and min_fps <= 0):
        raise ValueError("capture FPS must be positive")
    backends = [cv2.CAP_DSHOW, cv2.CAP_ANY] if sys.platform == "win32" else [cv2.CAP_ANY]
    for backend in backends:
        cap = cv2.VideoCapture(int(device_index), backend)
        if not cap.isOpened():
            cap.release()
            continue

        def negotiate(codec):
            for key, value in [(cv2.CAP_PROP_FOURCC, cv2.VideoWriter_fourcc(*codec)),
                               (cv2.CAP_PROP_FRAME_WIDTH, RASTER[0]),
                               (cv2.CAP_PROP_FRAME_HEIGHT, RASTER[1]),
                               (cv2.CAP_PROP_FPS, fps), (cv2.CAP_PROP_BUFFERSIZE, 1)]:
                try:
                    cap.set(key, value)
                except cv2.error:
                    pass  # UVC drivers may omit controls; the readback is authoritative.
            got = capture_device_info(cap)
            if log is not None:
                log(f"UVC device={device_index} requested={codec} {RASTER[0]}x{RASTER[1]}@{fps} "
                    f"actual={got['reported_fourcc']} {got['width']}x{got['height']}@{got['fps']} "
                    f"backend={got['backend']}")
            return got

        first = negotiate(fourcc)
        if fourcc == "YUY2" and min_fps and first["fps"] and first["fps"] < min_fps:
            second = negotiate("MJPG")
            if (second["fps"] or 0) <= first["fps"]:
                negotiate(fourcc)
        return cap
    return None


def _osd_pixels(bgr):
    # Allow YUV conversion, video-range offsets and a little JPEG ringing.
    # Requiring the FPGA's blue-green tint excludes black camera content / matte.
    samples = bgr.astype(np.int16)
    blue, green, red = np.moveaxis(samples, -1, 0)
    tinted = (blue - red > 15) & (green - red > 7)
    top = np.max(np.abs(samples - OSD_BGR[0]), axis=-1) <= 22
    bottom = np.max(np.abs(samples - OSD_BGR[1]), axis=-1) <= 22
    return tinted & (top | bottom)


def _detect_viewport(bgr):
    """Identify a centered aspect-fit matte, or verify OSD touches the full raster."""
    h, w = bgr.shape[:2]
    full = (0, 0, w, h)
    # Top/bottom stripes outside the RTL's character rows. A blank single-eye
    # scene with 192-pixel side padding cannot imitate these OSD samples.
    y_probe = np.clip(np.rint(np.array([5, 9, 40, 44, 534, 537, 586, 593]) * h / 600).astype(int), 0, h-1)
    x_probe = np.linspace(0.08 * (w-1), 0.92 * (w-1), 23).astype(int)
    # Sample in decoded coordinates to preserve the exact edge positions.
    if w * 600 > h * 1024:
        axis = 1
        mask = np.count_nonzero(_osd_pixels(bgr[y_probe, :, :]), axis=0) >= 5
        expected_pad = (w - h * 1024 / 600) / 2
    else:
        axis = 0
        mask = np.count_nonzero(_osd_pixels(bgr[:, x_probe, :]), axis=1) >= 14
        expected_pad = (h - w * 600 / 1024) / 2
    # Reject isolated color specks from capture-card ringing.
    runs = np.flatnonzero(mask[:-2] & mask[1:-1] & mask[2:])
    if not runs.size:
        return full, "unconfirmed"
    start, stop = int(runs[0]), int(runs[-1]+3)
    length = bgr.shape[axis]
    if start <= 1 and length - stop <= 1:
        return full, "full-osd"
    # Edges inconsistent with an aspect-preserving fit may belong to the scene.
    # A shifted, windowboxed or cropped card can be explicitly calibrated by ROI.
    if expected_pad < 2 or max(abs(start-expected_pad), abs(length-stop-expected_pad)) > 3:
        return full, "unconfirmed"
    # Confirm black (including legal-range 16) on both sides of the proposed
    # viewport, at positions excluding the resampling/JPEG edge.
    if min(start, length-stop) <= 1:
        return full, "unconfirmed"
    if axis == 1:
        strips = (bgr[::max(1,h//48), 0:start-1:2], bgr[::max(1,h//48), stop+1::2])
        box = (start, 0, stop-start, h)
    else:
        strips = (bgr[0:start-1:2, ::max(1,w//64)], bgr[stop+1::2, ::max(1,w//64)])
        box = (0, start, w, stop-start)
    if any(not strip.size or np.percentile(strip, 95) > 26 for strip in strips):
        return full, "unconfirmed"
    return box, "pillarbox-osd" if axis == 1 else "letterbox-osd"


class CaptureViewport:
    """Remember a positively identified viewport across dark frames in one UVC session."""
    def __init__(self, viewport="auto"):
        self.mode = viewport
        self.manual = None
        if viewport not in ("auto", "full", "active"):
            try:
                box = tuple(map(int, viewport.split(",")))
            except (AttributeError, ValueError) as exc:
                raise ValueError("viewport must be auto, full, active, or x,y,width,height") from exc
            if len(box) != 4 or min(box[:2]) < 0 or min(box[2:]) < 2:
                raise ValueError("invalid viewport x,y,width,height")
            self.manual = box
        self.metadata = {}
        self._shape = None
        self._locked = None

    def resolve(self, bgr, crop_mode):
        h, w = bgr.shape[:2]
        if self._shape != (h, w, crop_mode):
            self._locked = None
            self._shape = (h, w, crop_mode)
        full = (0, 0, w, h)
        if self.mode == "active":
            if (w, h) != (1024, 480):
                raise ValueError("An already-cropped active frame must be 1024x480")
            box, status = full, "active-band"
        elif self.manual:
            x, y, bw, bh = self.manual
            if x + bw > w or y + bh > h:
                raise ValueError(f"manual viewport {self.manual} exceeds captured raster {w}x{h}")
            box, status = self.manual, "manual"
        elif crop_mode != "hdmi_band":
            box, status = full, "direct-resize"
        elif self.mode == "full":
            box, status = full, "manual-full"
        elif (w, h) == RASTER:
            box, status = full, "native"
        else:
            box, status = _detect_viewport(bgr)
            if status == "unconfirmed" and self._locked:
                if np.percentile(bgr[::16, ::16], 99) <= 26:
                    box, prior = self._locked
                    status = prior + "-held"
                else:
                    self._locked = None  # New bright content contradicts the previous lock.
            elif status != "unconfirmed":
                self._locked = (box, status)
            if status == "unconfirmed" and (w, h) == (1024, 480):
                status = "active-band"
        self.metadata = dict(raw_size=[w, h], viewport_xywh=list(box), viewport_mode=status,
                             geometry_verified=status not in ("unconfirmed", "direct-resize"))
        return box


def normalize_hdmi_capture_frame(raw_bgr, crop_mode="hdmi_band", viewport=None):
    """Map the source viewport to FPGA coordinates, then remove the OSD scanlines."""
    if raw_bgr is None or getattr(raw_bgr, "size", 0) == 0:
        raise ValueError("Empty capture frame")
    if raw_bgr.ndim == 2:
        bgr = cv2.cvtColor(raw_bgr, cv2.COLOR_GRAY2BGR)
    elif raw_bgr.ndim == 3 and raw_bgr.shape[2] == 4:
        bgr = cv2.cvtColor(raw_bgr, cv2.COLOR_BGRA2BGR)
    elif raw_bgr.ndim == 3 and raw_bgr.shape[2] == 2:
        bgr = cv2.cvtColor(raw_bgr, cv2.COLOR_YUV2BGR_YUY2)
    elif raw_bgr.ndim == 3 and raw_bgr.shape[2] == 3:
        bgr = raw_bgr
    else:
        raise ValueError("Expected grayscale, YUY2, BGR or BGRA capture pixels")
    lock = viewport if isinstance(viewport, CaptureViewport) else CaptureViewport(viewport or "auto")
    x, y, w, h = lock.resolve(bgr, crop_mode)
    image = bgr[y:y+h, x:x+w]
    if lock.metadata["viewport_mode"] == "active-band":
        return image.copy()
    target = RASTER if crop_mode == "hdmi_band" else (1024, 480)
    if (w, h) != target:
        interp = cv2.INTER_AREA if w > target[0] or h > target[1] else cv2.INTER_LINEAR
        image = cv2.resize(image, target, interpolation=interp)
    return image[BAND].copy() if crop_mode == "hdmi_band" else image.copy()
