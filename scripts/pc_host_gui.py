"""Native desktop GUI studio for MES50HP / MES-HDMI-BASE V1.1 dual-camera real-time stitching.

Supports both USB HDMI capture-card / local UVC video input (with automatic 1024x600 -> 1024x480
active-band cropping for the MES-HDMI-BASE V1.1 video board) and legacy RGMII UDP 6102 half-line
RGB565 streams, plus UART 115200 calibration hot-reload (J16.15/16 USB-TTL or onboard USB-UART).

Built purely on stdlib tkinter/ttk + existing venv packages (Pillow, OpenCV, NumPy, pySerial)
with zero browser processes and zero extra pip dependencies. Directly reuses FrameReceiver,
blind-zone motion detection, strip-cache-safe calibration, and UART hot-update from
pc_host_terminal.py / calib_stereo_h.py / uart_push_params.py.
"""
import argparse
from collections import deque
import ctypes
from datetime import datetime
import json
import os
from pathlib import Path
import random
import socket
import struct
import sys
import threading
import time
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

if __name__ == "__main__" and sys.platform == "win32":
    # Avoid the OpenCL driver cold start on a time-limited calibration request.
    os.environ.setdefault("OPENCV_OPENCL_RUNTIME", "disabled")
import cv2
import numpy as np
from PIL import Image, ImageDraw, ImageTk

from hdmi_capture import BAND as HDMI_BAND, CaptureViewport, capture_device_info, normalize_hdmi_capture_frame, open_capture_device
from acceptance_io import write_frame_report
from calib_stereo_h import test_chart, textured_scene
from fixed_golden_model import expand565, luma8, rgb565
import opt_ctrl_bridge as opt_ctrl
import pc_host_terminal as host
from uart_push_params import mapping_safety, matrix_words, overlap_bounds, push as uart_push


# Optical-instrument dark palette
C_BG = "#0b1016"
C_PANEL = "#111821"
C_SURF = "#17212d"
C_ELEV = "#1f2d3d"
C_LINE = "#253445"
C_LINE_HI = "#364c64"
C_FG = "#edf3f9"
C_MUTED = "#94a8bd"
C_ACCENT = "#22bfd2"
C_ACCENT_HI = "#3cd4e6"
C_ACCENT_DARK = "#061419"
C_OK = "#2bc27d"
C_OK_BG = "#123226"
C_WARN = "#ebb038"
C_WARN_BG = "#362a11"
C_DANGER = "#ea4f56"
C_DANGER_BG = "#39171c"

PALETTE_BGR = None


def _get_palette():
    global PALETTE_BGR
    if PALETTE_BGR is None:
        PALETTE_BGR = expand565(np.arange(65536, dtype=np.uint16)).astype(np.uint8)[:, ::-1].copy()
    return PALETTE_BGR


def _ensure_std_streams():
    """Guard pythonw.exe where sys.stdout / sys.stderr are None."""
    if sys.stdout is None:
        sys.stdout = open(os.devnull, "w", encoding="utf-8", errors="replace")
    if sys.stderr is None:
        sys.stderr = open(os.devnull, "w", encoding="utf-8", errors="replace")


def render_app_icon_image(size=256):
    """Draw the MES50HP dual-camera cyan stitching emblem as an RGBA Pillow image."""
    s = int(size)
    img = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)
    pad = max(1, round(s * 0.04))
    radius = max(3, round(s * 0.22))
    bw = max(1, round(s * 0.05))
    # Dark optical slate rounded badge with cyan outline
    draw.rounded_rectangle(
        [pad, pad, s - pad - 1, s - pad - 1],
        radius=radius, fill=(14, 34, 44, 255), outline=(34, 191, 210, 255), width=bw,
    )
    # Left & right camera lens frames
    frame_w = max(1, round(s * 0.055))
    y_top, y_bot = round(s * 0.24), round(s * 0.76)
    draw.rounded_rectangle(
        [round(s * 0.17), y_top, round(s * 0.45), y_bot],
        radius=max(2, round(s * 0.05)), outline=(34, 191, 210, 255), width=frame_w,
    )
    draw.rounded_rectangle(
        [round(s * 0.55), y_top, round(s * 0.83), y_bot],
        radius=max(2, round(s * 0.05)), outline=(34, 191, 210, 255), width=frame_w,
    )
    # Bright vertical stitch seam center line (dashed)
    cx = s // 2
    lw = max(1, round(s * 0.045))
    for seg_y0, seg_y1 in ((0.16, 0.34), (0.42, 0.58), (0.66, 0.84)):
        draw.line(
            [(cx, round(s * seg_y0)), (cx, round(s * seg_y1))],
            fill=(115, 240, 250, 255), width=lw,
        )
    return img


def write_app_icon_ico(path: Path):
    """Export multi-resolution Windows .ico for Desktop shortcuts and Explorer."""
    out = Path(path)
    out.parent.mkdir(parents=True, exist_ok=True)
    base = render_app_icon_image(256)
    base.save(out, format="ICO", sizes=[(16, 16), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])
    return out


def enable_windows_hidpi():
    if sys.platform != "win32":
        return
    try:
        ctypes.windll.shcore.SetProcessDpiAwareness(1)
    except Exception:
        try:
            ctypes.windll.user32.SetProcessDPIAware()
        except Exception:
            pass


def enable_windows_dark_titlebar(window):
    if sys.platform != "win32":
        return
    try:
        window.update_idletasks()
        hwnd = ctypes.windll.user32.GetParent(window.winfo_id()) or window.winfo_id()
        val = ctypes.c_int(1)
        for attr in (20, 19):
            rc = ctypes.windll.dwmapi.DwmSetWindowAttribute(
                hwnd, attr, ctypes.byref(val), ctypes.sizeof(val)
            )
            if rc == 0:
                break
    except Exception:
        pass


def list_serial_ports():
    try:
        from serial.tools import list_ports
        ports = []
        for item in list_ports.comports():
            ports.append((item.device, item.description or item.device))
        ports.sort(key=lambda pair: pair[0])
        return ports
    except Exception:
        return []


SOURCE_MODE_CHOICES = [
    ("HDMI 采集卡", "capture"),
    ("UDP 6102", "udp"),
]

CAPTURE_CROP_CHOICES = [
    ("HDMI裁切 48..527", "hdmi_band"),
    ("全帧缩放到 1024×480", "full_frame"),
]


def inspect_params_file(path):
    """Inspect the calibration using the same geometry checks as serial dispatch."""
    p = Path(path)
    if not p.is_file():
        raise FileNotFoundError(f"找不到标定文件: {p}")
    data = json.loads(p.read_text(encoding="utf-8"))
    safety = mapping_safety(data)
    err_val = data.get("row_error_max_px") if "row_error_max_px" in data else data.get("max_row_error_px")
    return {
        "path": str(p),
        "method": data.get("method", "unknown"),
        "chessboard_grid": data.get("chessboard_grid"),
        "inliers": data.get("inliers"),
        "max_row_error_px": err_val,
        "ov_x_start": data.get("ov_x_start"),
        "ov_x_end": data.get("ov_x_end"),
        **safety,
    }


class DemoStreamSender:
    """In-process real UDP 6102 half-line RGB565 generator for offline demo & self-test."""

    def __init__(self, target_host="127.0.0.1", target_port=6102, frame_step=2, fps=24.0):
        self.target_host = target_host
        self.target_port = int(target_port)
        self.frame_step = int(frame_step)
        self.fps = float(fps)
        self._stop = threading.Event()
        self._thread = None
        self._lock = threading.Lock()
        self._scene_mode = "panorama"  # panorama | calib_left | calib_right
        self._inject_fault = None
        self._base_pano = None
        self._calib_left_frame = None
        self._calib_right_frame = None

    def _prepare_assets(self):
        if self._base_pano is not None:
            return
        scene = textured_scene(1024, 480)
        y_idx = np.linspace(0.0, 1.0, 480, dtype=np.float32)[:, None]
        tint = np.zeros((480, 1024, 3), dtype=np.float32)
        tint[:, :, 0] = 26.0 * (1.0 - y_idx) + 14.0
        tint[:, :, 1] = 20.0 * (1.0 - y_idx) + 16.0
        tint[:, :, 2] = 16.0 + 10.0 * y_idx
        base = np.clip(scene.astype(np.float32) * 0.78 + tint, 0, 255).astype(np.uint8)
        cv2.line(base, (192, 479), (440, 240), (195, 220, 235), 2, cv2.LINE_AA)
        cv2.line(base, (832, 479), (584, 240), (195, 220, 235), 2, cv2.LINE_AA)
        cv2.line(base, (0, 240), (1023, 240), (90, 115, 130), 1, cv2.LINE_AA)
        self._base_pano = base

        # Official Q12-50-3 (12x9 squares -> 11x8 inner corners) stereo demo pair centered in 640x480
        chart = test_chart(1024, 392, 20, cols=12, rows=9)
        lf = np.full((480, 1024, 3), (22, 26, 32), dtype=np.uint8)
        rf = np.full((480, 1024, 3), (22, 26, 32), dtype=np.uint8)
        lf[:, 192:832] = chart[:, :640]
        rf[:, 192:832] = chart[:, 384:]
        self._calib_left_frame = lf
        self._calib_right_frame = rf

    def set_scene(self, mode):
        if mode not in ("panorama", "calib_left", "calib_right"):
            raise ValueError(f"Unsupported demo scene: {mode}")
        with self._lock:
            self._scene_mode = mode

    def get_scene(self):
        with self._lock:
            return self._scene_mode

    def trigger_event(self, kind):
        with self._lock:
            self._inject_fault = kind

    @property
    def running(self):
        return self._thread is not None and self._thread.is_alive()

    def start(self):
        if self.running:
            return
        self._prepare_assets()
        self._stop.clear()
        self._thread = threading.Thread(target=self._run, name="DemoUdpSender", daemon=True)
        self._thread.start()

    def stop(self):
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=2.0)
            self._thread = None

    def _render_frame(self, tick, mode):
        if mode == "calib_left":
            return self._calib_left_frame
        if mode == "calib_right":
            return self._calib_right_frame
        frame = self._base_pano.copy()
        phase = tick % 180
        if 15 <= phase < 65:
            x = int(20 + (phase - 15) * 3.0)
            y = int(250 + 30 * np.sin(phase * 0.14))
            cv2.rectangle(frame, (x, y), (x + 48, y + 48), (60, 185, 250), -1)
            cv2.rectangle(frame, (x, y), (x + 48, y + 48), (240, 250, 255), 2)
        elif 95 <= phase < 145:
            x = int(950 - (phase - 95) * 2.8)
            y = int(260 + 25 * np.cos(phase * 0.14))
            cv2.rectangle(frame, (x, y), (x + 48, y + 48), (75, 220, 140), -1)
            cv2.rectangle(frame, (x, y), (x + 48, y + 48), (240, 255, 245), 2)
        cx = int(430 + 164 * (0.5 + 0.5 * np.sin(tick * 0.08)))
        cv2.circle(frame, (cx, 128), 11, (230, 210, 80), -1, cv2.LINE_AA)
        return frame

    def _run(self):
        fid = 100
        tick = 0
        period = 1.0 / max(1.0, self.fps)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as tx:
            while not self._stop.is_set():
                t0 = time.monotonic()
                with self._lock:
                    mode = self._scene_mode
                    fault = self._inject_fault
                    self._inject_fault = None
                if fault == "reboot_low":
                    fid = 0
                elif fault == "drop_one":
                    fid = (fid + self.frame_step) & 0xFFFF

                bgr = self._render_frame(tick, mode)
                be_rows = rgb565(bgr[:, :, ::-1]).astype(">u2")
                for row in range(480):
                    if self._stop.is_set():
                        break
                    rbytes = be_rows[row]
                    tx.sendto(struct.pack(">4H", 0xAA55, fid, row, 512) + rbytes[:512].tobytes(),
                              (self.target_host, self.target_port))
                    tx.sendto(struct.pack(">4H", 0xAA55, fid, row | 0x8000, 512) + rbytes[512:].tobytes(),
                              (self.target_host, self.target_port))
                    if (row & 31) == 31:
                        time.sleep(0.0004)
                fid = (fid + self.frame_step) & 0xFFFF
                tick += 1
                remain = period - (time.monotonic() - t0)
                if remain > 0:
                    self._stop.wait(remain)


VEG_OSD_GRID = (176, 48, 112, 128, 3, 6)  # GRID_X0, GRID_Y0, CELL_W, CELL_H, ROWS, COLS
VEG_OSD_COLORS_BGR = (
    ("R", (56, 56, 255)),     # Priority Red border (#ff3838, 3px)
    ("Y", (56, 206, 255)),    # Watch Yellow border (#ffce38, 3px)
    ("N", (136, 237, 56)),    # Normal Green border (#38ed88, 1px)
    ("G", (160, 152, 144)),   # Missing Gray border (#9098a0, 3px)
)
VEG_OSD_BADGE_BGR = (
    ("R", (56, 56, 255)),     # Priority Red badge_bg (#ff3838)
    ("Y", (56, 206, 255)),    # Watch Yellow badge_bg (#ffce38)
    ("N", (72, 49, 21)),      # Normal badge_bg (#153148)
    ("G", (112, 104, 96)),    # Missing Gray badge_bg (#606870)
)


def _write_png_safe(path: Path, bgr: np.ndarray) -> Path:
    """Atomically write BGR image to PNG supporting non-ASCII Windows paths."""
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    ok, buf = cv2.imencode(".png", bgr)
    if not ok:
        raise RuntimeError(f"PNG 编码失败: {p}")
    tmp = p.with_name(f".{p.name}.{os.getpid()}.{threading.get_ident()}.tmp")
    try:
        buf.tofile(str(tmp))
        os.replace(str(tmp), str(p))
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    return p


def _write_json_safe(path: Path, payload: dict) -> Path:
    """Atomically write UTF-8 JSON file."""
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_name(f".{p.name}.{os.getpid()}.{threading.get_ident()}.tmp")
    text = json.dumps(payload, ensure_ascii=False, indent=2)
    try:
        tmp.write_text(text, encoding="utf-8")
        os.replace(str(tmp), str(p))
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    return p


def classify_veg_osd_cells(frame_bgr: np.ndarray) -> dict:
    """Inspect the 18 OSD cell badges & borders (GRID_X0=176, CELL_W=112, CELL_H=128) on 1024x600 or 1024x480 frames.

    Matches rtl/display/osd_overlay.v (1px Normal green border + 3px Red/Yellow/Gray border + 56x16 cell badge_bg)
    and works identically under both OPT_CTRL_EN=1 and OPT_CTRL_EN=0 release bitstreams, even through UVC YUY2 scaling.
    """
    empty = {"valid": False, "detected": 0, "R": 0, "Y": 0, "G": 0, "N": 0, "cells": []}
    if frame_bgr is None or getattr(frame_bgr, "ndim", 0) != 3 or frame_bgr.shape[2] < 3:
        return empty
    h, w = frame_bgr.shape[:2]
    if w != 1024 or h not in (480, 600):
        return empty
    y_off = 48 if h == 600 else 0
    gx0, gy0, cw, ch, rows, cols = VEG_OSD_GRID
    border_ref_map = dict(VEG_OSD_COLORS_BGR)
    counts = {"R": 0, "Y": 0, "G": 0, "N": 0}
    cells = []
    detected = 0
    for r in range(rows):
        cy0 = y_off + gy0 + r * ch
        for c in range(cols):
            cx0 = gx0 + c * cw
            # 56x16 cell badge interior (lx=6..57, ly=5..18) + glyph-free bottom strip (ly=16..18)
            badge = frame_bgr[cy0 + 5 : cy0 + 19, cx0 + 6 : cx0 + 58, :3].reshape(-1, 3).astype(np.int32)
            b_med = np.median(badge, axis=0)
            best_lbl = "?"
            best_badge_d = 999
            for lbl, ref_bgr in VEG_OSD_BADGE_BGR:
                d = int(np.max(np.abs(b_med - ref_bgr)))
                if d < best_badge_d:
                    best_badge_d = d
                    best_lbl = lbl
            if best_badge_d > 42:
                cells.append("?")
                continue
            # Solid glyph-free bottom strip of badge (ly=18..19, lx=6..57) rejects checkerboards
            badge_bot = frame_bgr[cy0 + 18 : cy0 + 20, cx0 + 6 : cx0 + 58, :3].reshape(-1, 3).astype(np.int32)
            if float(np.max(np.median(np.abs(badge_bot - b_med), axis=0))) > 24.0:
                cells.append("?")
                continue
            # Cross-check horizontal top (ly=0..1, right of badge) and bottom (ly=126..127) border rows
            strips4 = (
                frame_bgr[cy0 + 0, cx0 + 64 : cx0 + cw - 8, :3].astype(np.int32),
                frame_bgr[cy0 + 1, cx0 + 64 : cx0 + cw - 8, :3].astype(np.int32),
                frame_bgr[cy0 + ch - 2, cx0 + 24 : cx0 + cw - 24, :3].astype(np.int32),
                frame_bgr[cy0 + ch - 1, cx0 + 24 : cx0 + cw - 24, :3].astype(np.int32),
            )
            bref = border_ref_map[best_lbl]
            border_ok = False
            for st in strips4:
                rm = np.median(st, axis=0)
                if int(np.max(np.abs(rm - bref))) <= 65:
                    if best_lbl == "G" and float(np.mean(rm) - np.mean(b_med)) < 20.0:
                        continue
                    border_ok = True
                    break
            if border_ok:
                counts[best_lbl] += 1
                detected += 1
                cells.append(best_lbl)
            else:
                cells.append("?")
    return {
        "valid": detected >= 9,
        "detected": detected,
        "R": counts["R"],
        "Y": counts["Y"],
        "G": counts["G"],
        "N": counts["N"],
        "cells": cells,
    }


class HostSession:
    """Thread-safe controller owning HDMI capture card, UDP 6102 receiver, seam profiler, calibration, and UART."""

    def __init__(self, bind="0.0.0.0", udp_port=6102, frame_step=2, com_port="",
                 params_path="", capture_dir=".", clamp_dp_window=False,
                 calib_method="auto", calib_grid=None,
                 source_mode="capture", capture_index=0, capture_crop_mode="hdmi_band",
                 capture_fourcc="YUY2", capture_viewport="auto", capture_fps=60, capture_min_fps=None,
                 auto_event_shot=True, snap_req_path=""):
        self._lock = threading.Lock()
        self.bind = bind
        self.udp_port = int(udp_port)
        self._udp_bind_port = self.udp_port
        self.frame_step = int(frame_step)
        self.com_port = com_port or ""
        self.params_path = params_path or ""
        self.capture_dir = str(Path(capture_dir).resolve())
        self.clamp_dp_window = bool(clamp_dp_window)
        self.calib_method = calib_method
        self.calib_grid = tuple(calib_grid) if calib_grid is not None else None
        self.source_mode = source_mode if source_mode in ("capture", "udp") else "capture"
        self.capture_fourcc = capture_fourcc
        self.capture_viewport = capture_viewport
        self.capture_fps = capture_fps
        self.capture_min_fps = capture_min_fps
        self._frame_metadata = {}
        self.capture_index = int(capture_index)
        self.capture_crop_mode = capture_crop_mode if capture_crop_mode in ("hdmi_band", "full_frame") else "hdmi_band"

        self.show_hud = False
        self.show_full_osd = False
        self.blind_enabled = True
        self.beep_enabled = False
        self.frozen = False
        self.seam_x = 512

        self._rx = host.FrameReceiver(frame_step=self.frame_step, assemble=True)
        self._rx_stop = threading.Event()
        self._rx_thread = None
        self._listening = False

        self._cap_stop = threading.Event()
        self._cap_thread = None
        self._capturing = False
        self._cap_frames = 0
        self._cap_dropped = 0
        self._cap_raw_size = None
        self._last_source = "idle"

        self._last_fid = None
        self._last_disc = 0
        self._current_bgr = None
        self._current_full_bgr = None
        self._current_id = None
        self._previous_gray = None
        self._frame_seq = 0

        self._opt_cond = threading.Condition(self._lock)
        self._opt_exec_lock = threading.Lock()
        self._opt_telemetry = None
        self._opt_telemetry_ts = 0.0
        self._opt_telemetry_frame = 0
        self._opt_valid_frames = 0
        self._opt_slots = {}
        self._opt_last_seq = None
        self._opt_busy = False

        self.auto_event_shot = bool(auto_event_shot)
        self.snap_req_path = str(Path(snap_req_path).resolve()) if str(snap_req_path or "").strip() else ""
        self._veg_cells_latest = None
        self._auto_evt_stable_ryg = None
        self._auto_evt_stable_phase = None
        self._auto_evt_cand_sig = None
        self._auto_evt_cand_streak = 0
        self._auto_evt_count = 0
        self._auto_evt_last = None

        self._boxes = []
        self._left_hold = 0
        self._right_hold = 0
        self._fps_ema = 0.0
        self._last_frame_ts = None
        self._last_beep_ts = 0.0
        self._fps_history = deque(maxlen=60)

        self._calib_left = None
        self._calib_right = None
        self._calib_busy = False
        self._last_calib_result = None

        self._events = deque(maxlen=120)
        self._event_seq = 0
        self._demo = None
        self._log("系统就绪。点击「打开采集卡」接入 HDMI-OUT（自动解码底栏 64-bit OPT 遥测条），"
                  "可在右侧「光学闭环」页签执行 PING / 切视图 / 调参 / 标定；旧底板仍支持 UDP 6102 与 UART。")

    def _log(self, msg, level="info"):
        entry = (datetime.now().strftime("%H:%M:%S"), level, str(msg))
        with self._lock:
            self._events.appendleft(entry)
            self._event_seq += 1

    def _reset_live_frame(self):
        """Reset the published sample under _lock when attaching a different source."""
        self._current_bgr = self._current_full_bgr = self._current_id = None
        self._frame_metadata = {}
        self._frame_seq += 1
        self._previous_gray = None
        self._opt_telemetry = None
        self._opt_telemetry_ts = 0.0
        self._opt_telemetry_frame = 0
        self._opt_valid_frames = 0
        self._opt_slots.clear()
        self._opt_last_seq = None
        self._veg_cells_latest = None
        self._auto_evt_stable_ryg = None
        self._auto_evt_stable_phase = None
        self._auto_evt_cand_sig = None
        self._auto_evt_cand_streak = 0
        self._opt_cond.notify_all()
        self._boxes = []
        self._left_hold = self._right_hold = 0
        self._fps_ema = 0.0
        self._last_frame_ts = None
        self._fps_history.clear()

    def _process_frame(self, bgr, fid, now, metadata=None, stop=None):
        with self._lock:
            if stop is not None and stop.is_set():
                return
            frozen = self.frozen
            blind_on = self.blind_enabled
            beep_on = self.beep_enabled
            prev_gray = self._previous_gray

        gray = cv2.cvtColor(bgr, cv2.COLOR_BGR2GRAY)
        if blind_on:
            boxes, left_hit, right_hit = host.detect_blind_motion(gray, prev_gray, bgr.shape[1])
        else:
            boxes, left_hit, right_hit = [], False, False

        beep = False
        with self._lock:
            # A driver can finish decoding after the operator switched devices.
            if stop is not None and stop.is_set():
                return
            if not frozen:
                beep = beep_on and (left_hit or right_hit) and now - self._last_beep_ts >= 1.0
                if beep:
                    self._last_beep_ts = now
                self._frame_metadata = dict(metadata or {"input": "udp-demo" if self._demo and self._demo.running else "udp"})
                self._frame_metadata.update(frame_id=fid, capture_fps=self._fps_ema or None)
                self._current_bgr = bgr
                self._current_id = fid
                self._boxes = boxes
                self._left_hold = 15 if left_hit else max(0, self._left_hold - 1)
                self._right_hold = 15 if right_hit else max(0, self._right_hold - 1)
                self._frame_seq += 1
            self._previous_gray = gray
        if beep:
            host.trigger_beep()

    def start_capture(self, device_index=None, crop_mode=None, frame_source=None):
        with self._lock:
            if device_index is not None:
                self.capture_index = int(device_index)
            if crop_mode in ("hdmi_band", "full_frame"):
                self.capture_crop_mode = crop_mode
            self.source_mode = "capture"
            idx = self.capture_index
        self.stop_all_sources()
        stop = threading.Event()
        with self._lock:
            self._cap_stop.set()
            self._cap_stop = stop
            self._cap_frames = 0
            self._cap_dropped = 0
            self._cap_raw_size = None
            self._reset_live_frame()

        started = threading.Event()
        err_holder = []

        def _worker():
            cap = None
            device_info = {}
            using_custom = frame_source is not None
            try:
                viewport = CaptureViewport(self.capture_viewport)
                if using_custom:
                    cap = frame_source
                else:
                    cap = open_capture_device(idx, fourcc=self.capture_fourcc, fps=self.capture_fps,
                                              min_fps=self.capture_min_fps, log=self._log)
                    if cap is None:
                        err_holder.append(f"无法打开采集卡/摄像头设备 #{idx}，请检查 USB 采集卡连接或切换设备编号。")
                        return
                if stop.is_set():
                    return
                if not using_custom:
                    device_info = capture_device_info(cap)
                with self._lock:
                    if stop.is_set():
                        return
                    self._capturing = True
                    self._last_source = "capture"
                started.set()
                last_hist_ts = time.monotonic()
                fid = 0

                while not stop.is_set():
                    try:
                        ret, raw = cap() if callable(cap) else cap.read()
                    except Exception:
                        ret, raw = False, None
                    now = time.monotonic()
                    if not ret or raw is None or getattr(raw, "size", 0) == 0:
                        with self._lock:
                            if stop.is_set():
                                return
                            self._cap_dropped += 1
                            if self._last_frame_ts and (now - self._last_frame_ts) > 1.0:
                                self._fps_ema = 0.0
                            if now - last_hist_ts >= 0.4:
                                self._fps_history.append(round(self._fps_ema, 1))
                                last_hist_ts = now
                        stop.wait(0.015)
                        continue

                    with self._lock:
                        if stop.is_set():
                            return
                        cmode = self.capture_crop_mode
                        self._cap_raw_size = (int(raw.shape[1]), int(raw.shape[0]))
                    if cmode == "hdmi_band" and self.capture_viewport != "active":
                        full_bgr = opt_ctrl.extract_full_1024x600(raw, viewport)
                        bgr = full_bgr[HDMI_BAND].copy()
                        opt_telem = opt_ctrl.decode_hdmi_telemetry(full_bgr)
                    else:
                        full_bgr = None
                        opt_telem = None
                        bgr = normalize_hdmi_capture_frame(raw, crop_mode=cmode, viewport=viewport)
                    metadata = {"input": "injected" if using_custom else "uvc", "device": device_info, **viewport.metadata}
                    fid = (fid + 1) & 0xFFFF
                    with self._lock:
                        if stop.is_set():
                            return
                        self._cap_frames += 1
                        frozen = self.frozen
                        if not frozen:
                            self._current_full_bgr = full_bgr
                        if opt_telem is not None:
                            self._opt_telemetry = opt_telem
                            self._opt_telemetry_ts = now
                            self._opt_telemetry_frame = self._cap_frames
                            self._opt_valid_frames += 1
                            self._opt_last_seq = opt_telem["seq"]
                            self._opt_slots[opt_telem["telem_sel"]] = dict(opt_telem["decoded"])
                        if self._last_frame_ts is not None and now > self._last_frame_ts:
                            inst = 1.0 / (now - self._last_frame_ts)
                            self._fps_ema = inst if self._fps_ema == 0.0 else self._fps_ema * 0.8 + inst * 0.2
                        self._last_frame_ts = now
                        if now - last_hist_ts >= 0.35:
                            self._fps_history.append(round(self._fps_ema, 1))
                            last_hist_ts = now
                        self._opt_cond.notify_all()
                    if not frozen:
                        self._evaluate_auto_event(full_bgr, bgr, opt_telem)
                    self._process_frame(bgr, fid, now, metadata, stop)
            except Exception as exc:
                err_holder.append(str(exc))
                if not stop.is_set():
                    self._log(f"HDMI 采集失败 {exc}", "error")
            finally:
                if cap is not None and not callable(cap) and hasattr(cap, "release"):
                    try:
                        cap.release()
                    except Exception:
                        pass
                with self._lock:
                    if self._cap_stop is stop:
                        self._capturing = False
                    self._opt_cond.notify_all()
                started.set()

        with self._lock:
            if stop.is_set():
                return False, "采集启动已取消。"
            self._cap_thread = threading.Thread(target=_worker, name="HdmiCaptureReceiver", daemon=True)
            self._cap_thread.start()
        if not started.wait(timeout=4.0):
            with self._lock:
                stop.set()
                if self._cap_stop is stop:
                    self._capturing = False
            return False, "打开 HDMI 采集卡超时。"
        if stop.is_set():
            return False, "采集启动已取消。"
        if err_holder:
            self._log(err_holder[0], "error")
            return False, err_holder[0]
        mode_txt = "HDMI 1024×600 裁切 48..527" if self.capture_crop_mode == "hdmi_band" else "全帧缩放到 1024×480"
        self._log(f"已打开 USB HDMI 采集卡 #{idx} ({mode_txt})。", "ok")
        return True, f"Capture #{idx} started ({self.capture_crop_mode})"

    def stop_capture(self):
        with self._lock:
            self._cap_stop.set()
            worker = self._cap_thread
            self._cap_thread = None
            self._capturing = False
            self._opt_cond.notify_all()
        if worker is not None:
            worker.join(timeout=2.5)

    def stop_all_sources(self):
        self.stop_capture()
        self.stop_listening()

    def start_listening(self, bind=None, frame_step=None, udp_port=None):
        self.stop_all_sources()
        if self._rx_thread is not None:
            return False, "Previous UDP receiver is still stopping"
        with self._lock:
            self._reset_live_frame()
            if bind is not None:
                self.bind = bind.strip() or "0.0.0.0"
            if frame_step is not None and int(frame_step) in (1, 2):
                self.frame_step = int(frame_step)
            if udp_port is not None:
                self._udp_bind_port = int(udp_port)
        # Bind the receiving socket itself. The OS retains ownership of an
        # ephemeral port from this point through shutdown, including startup.
        sock = None
        try:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
            sock.bind((self.bind, self._udp_bind_port))
            sock.settimeout(0.05)
        except (OSError, OverflowError) as exc:
            if sock is not None:
                sock.close()
            self._log(f"UDP bind {self.bind}:{self._udp_bind_port}: {exc}", "error")
            return False, str(exc)
        with self._lock:
            self.udp_port = sock.getsockname()[1]
            self._rx = host.FrameReceiver(frame_step=self.frame_step, assemble=True)
            self._last_fid = None
            self._last_disc = 0
            self._rx_stop.clear()
            self._listening = True
            self._last_source = "udp"

        def _worker():
            last_hist_ts = time.monotonic()

            try:
                with sock:
                    palette = _get_palette()
                    while not self._rx_stop.is_set():
                        try:
                            packet = sock.recv(2048)
                        except socket.timeout:
                            now = time.monotonic()
                            if now - last_hist_ts >= 0.4:
                                with self._lock:
                                    if self._last_frame_ts and (now - self._last_frame_ts) > 1.0:
                                        self._fps_ema = 0.0
                                    self._fps_history.append(round(self._fps_ema, 1))
                                last_hist_ts = now
                            continue
                        except OSError:
                            break

                        with self._lock:
                            rx = self._rx
                            result = rx.feed(packet)
                            disc_now = rx.discontinuities
                            disc_changed = (disc_now != self._last_disc)
                            if disc_changed:
                                self._last_fid = None
                                self._last_disc = disc_now

                        if disc_changed:
                            self._log(f"检测到板卡帧号复位/断流 (discontinuities={disc_now})，已自动同步恢复。", "warn")

                        if result is None:
                            continue

                        fid, img565 = result
                        now = time.monotonic()
                        with self._lock:
                            if self._last_fid is not None and not 0 < ((fid - self._last_fid) & 65535) < 32768:
                                continue
                            self._last_fid = fid
                            if self._last_frame_ts is not None and now > self._last_frame_ts:
                                inst = 1.0 / (now - self._last_frame_ts)
                                self._fps_ema = inst if self._fps_ema == 0.0 else self._fps_ema * 0.8 + inst * 0.2
                            self._last_frame_ts = now
                            if now - last_hist_ts >= 0.35:
                                self._fps_history.append(round(self._fps_ema, 1))
                                last_hist_ts = now

                        bgr = palette[img565]
                        self._process_frame(bgr, fid, now, stop=self._rx_stop)
            finally:
                with self._lock:
                    self._listening = False
                    self._rx.finish()

        self._rx_thread = threading.Thread(target=_worker, name="UdpHostReceiver", daemon=True)
        try:
            self._rx_thread.start()
        except RuntimeError as exc:
            sock.close()
            self._rx_thread = None
            with self._lock:
                self._listening = False
            return False, str(exc)
        self._log(f"开始监听 UDP {self.bind}:{self.udp_port} (frame_step={self.frame_step})。", "ok")
        return True, f"Listening on {self.bind}:{self.udp_port}"

    def stop_listening(self):
        self.stop_demo()
        self._rx_stop.set()
        if self._rx_thread is not None:
            self._rx_thread.join(timeout=2.0)
            if not self._rx_thread.is_alive():
                self._rx_thread = None
        with self._lock:
            self._listening = False
            self.udp_port = self._udp_bind_port

    def start_demo(self, scene="panorama"):
        if not self._listening:
            ok, msg = self.start_listening(bind="127.0.0.1", frame_step=self.frame_step)
            if not ok:
                return False, msg
        target_ip = "127.0.0.1" if self.bind in ("0.0.0.0", "", "127.0.0.1") else self.bind
        if self._demo is None:
            self._demo = DemoStreamSender(target_host=target_ip, target_port=self.udp_port,
                                          frame_step=self.frame_step, fps=24.0)
        else:
            self._demo.target_host = target_ip
            self._demo.target_port = self.udp_port
            self._demo.frame_step = self.frame_step
        self._demo.set_scene(scene)
        self._demo.start()
        self._log(f"已启动内置 UDP {self.udp_port} 模拟流 (场景: {scene})。", "ok")
        return True, "Demo stream started"

    def stop_demo(self):
        if self._demo is not None and self._demo.running:
            self._demo.stop()
            self._log("已停止内置模拟流。", "info")

    def set_demo_scene(self, scene):
        if self._demo is not None:
            self._demo.set_scene(scene)
            self._log(f"模拟流切换为场景: {scene}", "info")
            return True
        return False

    def trigger_demo_fault(self, kind):
        if self._demo is not None and self._demo.running:
            self._demo.trigger_event(kind)
            self._log(f"已在模拟流注入事件: {kind}", "warn")
            return True
        return False

    def reset_counters(self):
        with self._lock:
            prev = self._rx.summary()
            cap_prev = self._cap_frames
            self._rx.finish()
            self._rx = host.FrameReceiver(frame_step=self.frame_step, assemble=True)
            self._cap_frames = 0
            self._cap_dropped = 0
            self._last_fid = None
            self._last_disc = 0
            self._previous_gray = None
            self._boxes = []
            self._left_hold = self._right_hold = 0
            self._fps_ema = 0.0
            self._last_frame_ts = None
            self._fps_history.clear()
        self._log(f"计数区间已重置。上一区间: {prev} | capture_frames={cap_prev}", "info")

    def get_full_osd_frame(self):
        """Return (frame_seq, full_1024x600_bgr_or_None) for optional full-raster preview."""
        with self._lock:
            seq = self._frame_seq
            if self._current_full_bgr is None:
                return seq, None
            return seq, self._current_full_bgr.copy()

    def get_opt_telemetry(self):
        """Return (cap_frame, telemetry_dict_or_None, age_s)."""
        now = time.monotonic()
        with self._lock:
            if self._opt_telemetry is None:
                return self._cap_frames, None, float("inf")
            return self._opt_telemetry_frame, dict(self._opt_telemetry), max(0.0, now - self._opt_telemetry_ts)

    def wait_opt_frame(self, after_frame, timeout_s=0.35, cancel_event=None):
        """Wait until a newer HDMI capture frame arrives and return (cap_frame, fresh_telem_or_None)."""
        deadline = time.monotonic() + max(0.02, float(timeout_s))
        with self._opt_cond:
            while True:
                if cancel_event is not None and cancel_event.is_set():
                    return self._cap_frames, None
                if not self._capturing:
                    return self._cap_frames, None
                if self._cap_frames > after_frame:
                    t = dict(self._opt_telemetry) if (self._opt_telemetry is not None and self._opt_telemetry_frame == self._cap_frames) else None
                    return self._cap_frames, t
                rem = deadline - time.monotonic()
                if rem <= 0:
                    return self._cap_frames, None
                self._opt_cond.wait(timeout=min(0.05, rem))

    def _poll_opt_telemetry(self, timeout_s=0.45, cancel_event=None):
        deadline = time.monotonic() + timeout_s
        with self._lock:
            cur_f = self._cap_frames
            if self._opt_telemetry is not None and (time.monotonic() - self._opt_telemetry_ts) < 0.25:
                return dict(self._opt_telemetry)
        while time.monotonic() < deadline:
            if cancel_event is not None and cancel_event.is_set():
                return None
            cur_f, telem = self.wait_opt_frame(cur_f, timeout_s=min(0.15, max(0.02, deadline - time.monotonic())),
                                               cancel_event=cancel_event)
            if telem is not None:
                return telem
        return None

    def _opt_send_locked(self, display_cb, op_addr, data, seq=None, force=False, expect_fn=None,
                         timeout_s=0.9, retries=3, card_scale=0.85, cancel_event=None):
        if not (0 <= op_addr <= 0xFF):
            raise ValueError(f"op_addr must be in [0..0xFF], got {op_addr}")
        if force and op_addr != 0x0F:
            raise ValueError(f"force_exec is restricted to NOP_PING (0x0F); refused for op=0x{op_addr:02x}")
        if seq is not None and not (1 <= seq <= 63):
            raise ValueError(f"seq must be in [1..63], got {seq}")
        if not self.telemetry()["capturing"]:
            raise RuntimeError("请先打开 USB HDMI 采集卡，再执行光学闭环指令。")

        if op_addr != 0x0F:
            prior_t = self._poll_opt_telemetry(timeout_s=0.4, cancel_event=cancel_event)
            if prior_t is None:
                # Try one PING sync if baseline telemetry was unavailable
                self._opt_send_locked(
                    display_cb, 0x0F, random.getrandbits(32), force=True,
                    timeout_s=timeout_s, retries=retries, card_scale=card_scale, cancel_event=cancel_event,
                )
                prior_t = self._poll_opt_telemetry(timeout_s=0.35, cancel_event=cancel_event)
            if prior_t is None:
                raise TimeoutError("无法读取底栏 64-bit OPT 遥测条，请确认烧录了 -LabOptCtrl 位流且采图模式为 HDMI 裁切。")
            prior_seq = prior_t["seq"]
            if seq is None:
                seq = (prior_seq % 63) + 1
            if seq == prior_seq:
                raise ValueError(f"seq={seq} 与当前 FPGA last_seq 相同，拒绝重复下发非 PING 指令 0x{op_addr:02x}")
            same_or_unknown = False
        else:
            cookie = data & 0xFFFFFFFF
            base_expect = expect_fn
            expect_fn = lambda t, c=cookie, fn=base_expect: (
                t["telem_sel"] == 0xFF and t["telem_data"] == c and (fn is None or fn(t))
            )
            init_t = self._poll_opt_telemetry(timeout_s=0.2, cancel_event=cancel_event)
            prior_seq = None if init_t is None else init_t["seq"]
            if seq is None:
                seq = 1 if prior_seq is None else ((prior_seq % 63) + 1)
            if seq == prior_seq and not force:
                raise ValueError(f"PING seq={seq} 与当前 FPGA last_seq 相同")
            same_or_unknown = (prior_seq is None) or (seq == prior_seq)

        t0 = time.monotonic()
        for attempt in range(1, max(1, int(retries)) + 1):
            if cancel_event is not None and cancel_event.is_set():
                raise RuntimeError("光学指令已取消。")
            if force and (attempt > 1 or same_or_unknown):
                display_cb("blank", None, card_scale)
                end_b = time.monotonic() + 0.12
                while time.monotonic() < end_b:
                    if cancel_event is not None and cancel_event.is_set():
                        raise RuntimeError("光学指令已取消。")
                    time.sleep(0.015)

            pkt64 = opt_ctrl.encode_packet(seq, op_addr, data, force=force)
            with self._lock:
                start_frame = self._cap_frames
            display_cb("card", pkt64, card_scale)
            if same_or_unknown:
                # Wait at least 2 frames after card paint before evaluating fresh ACK
                cur_f = start_frame
                for _ in range(2):
                    cur_f, _ = self.wait_opt_frame(cur_f, timeout_s=0.12, cancel_event=cancel_event)
            else:
                cur_f = start_frame

            deadline = time.monotonic() + timeout_s
            while time.monotonic() < deadline:
                if cancel_event is not None and cancel_event.is_set():
                    raise RuntimeError("光学指令已取消。")
                cur_f, telem = self.wait_opt_frame(cur_f, timeout_s=min(0.12, max(0.02, deadline - time.monotonic())),
                                                   cancel_event=cancel_event)
                if telem is not None and telem["seq"] == seq:
                    if expect_fn is None or expect_fn(telem):
                        rtt_ms = (time.monotonic() - t0) * 1000.0
                        return {
                            "ok": (telem["status"] == "OK"),
                            "rtt_ms": round(rtt_ms, 1),
                            "attempt": attempt,
                            **telem,
                        }
            # Re-check one fresh frame before retrying non-force command
            _, check = self.wait_opt_frame(cur_f, timeout_s=0.12, cancel_event=cancel_event)
            if check is not None and check["seq"] == seq and (expect_fn is None or expect_fn(check)):
                rtt_ms = (time.monotonic() - t0) * 1000.0
                return {
                    "ok": (check["status"] == "OK"),
                    "rtt_ms": round(rtt_ms, 1),
                    "attempt": attempt,
                    **check,
                }
        with self._lock:
            self._opt_last_seq = None
        raise TimeoutError(f"光学指令 op=0x{op_addr:02x} seq={seq} 超时（重试 {retries} 次未收到 HDMI 回执）")

    def opt_send_command(self, display_cb, op_addr, data, seq=None, force=False, expect_fn=None,
                         timeout_s=0.9, retries=3, card_scale=0.85, cancel_event=None, hide_after=True):
        if not self._opt_exec_lock.acquire(blocking=False):
            raise RuntimeError("另一条光学闭环任务正在执行中，请稍候。")
        with self._lock:
            self._opt_busy = True
        try:
            res = self._opt_send_locked(
                display_cb, op_addr, data, seq=seq, force=force, expect_fn=expect_fn,
                timeout_s=timeout_s, retries=retries, card_scale=card_scale, cancel_event=cancel_event,
            )
            return res
        finally:
            if hide_after:
                try:
                    display_cb("hide", None, card_scale)
                except Exception:
                    pass
            with self._lock:
                self._opt_busy = False
            self._opt_exec_lock.release()

    def opt_ping(self, display_cb, cookie=None, timeout_s=0.9, retries=3, card_scale=0.85,
                 cancel_event=None, hide_after=True):
        val = (random.getrandbits(32) if cookie is None else int(cookie)) & 0xFFFFFFFF
        res = self.opt_send_command(
            display_cb, 0x0F, val, force=True,
            timeout_s=timeout_s, retries=retries, card_scale=card_scale,
            cancel_event=cancel_event, hide_after=hide_after,
        )
        res["cookie"] = val
        res["cookie_matched"] = bool(res["telem_sel"] == 0xFF and res["telem_data"] == val)
        return res

    def opt_read_slots(self, display_cb, slot_ids, timeout_s=0.9, retries=3, card_scale=0.85,
                       cancel_event=None, hide_after=True):
        if not self._opt_exec_lock.acquire(blocking=False):
            raise RuntimeError("另一条光学闭环任务正在执行中，请稍候。")
        with self._lock:
            self._opt_busy = True
        try:
            out = {}
            for sid in slot_ids:
                res = self._opt_send_locked(
                    display_cb, 0x60, sid, expect_fn=lambda t, s=sid: t["telem_sel"] == s,
                    timeout_s=timeout_s, retries=retries, card_scale=card_scale, cancel_event=cancel_event,
                )
                out[f"0x{sid:02x}"] = res["decoded"]
            return out
        finally:
            if hide_after:
                try:
                    display_cb("hide", None, card_scale)
                except Exception:
                    pass
            with self._lock:
                self._opt_busy = False
            self._opt_exec_lock.release()

    def opt_push_calib(self, display_cb, params_path=None, timeout_s=0.9, retries=3,
                       card_scale=0.85, cancel_event=None, progress_cb=None):
        p = Path(params_path or self.params_path)
        if not p.is_file():
            raise FileNotFoundError(f"找不到标定 JSON 文件: {p}")
        params = json.loads(p.read_text(encoding="utf-8"))
        metrics = mapping_safety(params)
        if not metrics["safe_for_uart"]:
            raise ValueError(f"安全闸门拦截光学下发: {metrics.get('quality_reason')} / {metrics.get('video_window_reason')}")
        hl = matrix_words(params, "h_l", "h_left")
        hr = matrix_words(params, "h_r", "h_right")
        ov_s, ov_e = overlap_bounds(params, 1024)
        write_cmds = [(i, v & 0x0FFFFFFF) for i, v in enumerate(hl)] + \
                     [(16 + i, v & 0x0FFFFFFF) for i, v in enumerate(hr)] + \
                     [(0x20, ov_s), (0x21, ov_e)]
        expected_live = [(0x10 + i, v & 0x0FFFFFFF) for i, v in enumerate(hl)] + \
                        [(0x19 + i, v & 0x0FFFFFFF) for i, v in enumerate(hr)] + \
                        [(0x22, ((ov_e & 0x7FF) << 16) | (ov_s & 0x7FF))]

        if not self._opt_exec_lock.acquire(blocking=False):
            raise RuntimeError("另一条光学闭环任务正在执行中，请稍候。")
        with self._lock:
            self._opt_busy = True
        staged = False
        t0 = time.monotonic()
        total_steps = len(write_cmds) + 2 + len(expected_live)
        step = 0
        try:
            pre = self._opt_send_locked(display_cb, 0xFE, 0, timeout_s=timeout_s, retries=retries,
                                        card_scale=card_scale, cancel_event=cancel_event)
            if not pre["ok"]:
                raise RuntimeError(f"FPGA 拒绝预清理 CALIB_ABORT (0xFE): {pre}")
            step += 1
            if progress_cb:
                progress_cb(step, total_steps, "预清理完成")
            for op, val in write_cmds:
                staged = True
                res = self._opt_send_locked(display_cb, op, val, timeout_s=timeout_s, retries=retries,
                                            card_scale=card_scale, cancel_event=cancel_event)
                if not res["ok"]:
                    raise RuntimeError(f"FPGA 拒绝 op=0x{op:02x}: {res}")
                step += 1
                if progress_cb:
                    progress_cb(step, total_steps, f"已写入 0x{op:02x}")
            commit = self._opt_send_locked(display_cb, 0xFF, 0, timeout_s=timeout_s, retries=retries,
                                           card_scale=card_scale, cancel_event=cancel_event)
            if not commit["ok"]:
                raise RuntimeError(f"FPGA 拒绝 CALIB_COMMIT (0xFF): {commit}")
            step += 1
            if progress_cb:
                progress_cb(step, total_steps, "已 COMMIT，正在回读校验")
            time.sleep(0.05)
            mismatches = []
            for sid, exp_val in expected_live:
                r = self._opt_send_locked(display_cb, 0x60, sid, expect_fn=lambda t, s=sid: t["telem_sel"] == s,
                                          timeout_s=timeout_s, retries=retries, card_scale=card_scale,
                                          cancel_event=cancel_event)
                if (r["telem_data"] & 0xFFFFFFFF) != exp_val:
                    mismatches.append((f"0x{sid:02x}", f"0x{exp_val:08x}", f"0x{r['telem_data']:08x}"))
                step += 1
                if progress_cb:
                    progress_cb(step, total_steps, f"回读 0x{sid:02x}")
            if mismatches:
                raise RuntimeError(f"光学回读校验不一致: {mismatches[:3]}")
            staged = False
            self._opt_send_locked(display_cb, 0x60, 0x00, expect_fn=lambda t: t["telem_sel"] == 0x00,
                                  timeout_s=timeout_s, retries=retries, card_scale=card_scale, cancel_event=cancel_event)
            elapsed = round(time.monotonic() - t0, 2)
            self._log(f"光学下发标定成功: 20 词 + COMMIT + 19 槽回读一致 ({elapsed}s, ov={ov_s}..{ov_e})", "ok")
            return {"ok": True, "elapsed_s": elapsed, "ov_x_start": ov_s, "ov_x_end": ov_e, "verified_live_slots": 19}
        except Exception as exc:
            if staged:
                try:
                    self._opt_send_locked(display_cb, 0x0F, random.getrandbits(32), force=True,
                                          timeout_s=timeout_s, retries=retries, card_scale=card_scale,
                                          cancel_event=cancel_event)
                    self._opt_send_locked(display_cb, 0xFE, 0, timeout_s=timeout_s, retries=retries,
                                          card_scale=card_scale, cancel_event=cancel_event)
                except Exception:
                    pass
            self._log(f"光学下发标定失败: {exc}", "error")
            raise
        finally:
            try:
                display_cb("hide", None, card_scale)
            except Exception:
                pass
            with self._lock:
                self._opt_busy = False
            self._opt_exec_lock.release()

    def opt_capture_pair(self, display_cb, settle_s=0.45, timeout_s=0.9, retries=3,
                         card_scale=0.85, cancel_event=None, progress_cb=None):
        """Switch VIEW 1 -> grab Left -> VIEW 2 -> grab Right -> release HMI override."""
        if not self._opt_exec_lock.acquire(blocking=False):
            raise RuntimeError("另一条光学闭环任务正在执行中，请稍候。")
        with self._lock:
            self._opt_busy = True
        overridden = False
        crops = {}
        try:
            for side, view_id, label in (("left", 1, "左目 VIEW 1"), ("right", 2, "右目 VIEW 2")):
                if progress_cb:
                    progress_cb(f"光学切换至 {label}...")
                word = opt_ctrl.build_hmi_override_word(view=view_id, blend=2, color=1, dp=1, osd=0, ovr_en=1)
                res = self._opt_send_locked(display_cb, 0x30, word, timeout_s=timeout_s, retries=retries,
                                            card_scale=card_scale, cancel_event=cancel_event)
                if not res["ok"]:
                    raise RuntimeError(f"切换 {label} 被拒绝: {res}")
                overridden = True
                display_cb("hide", None, card_scale)
                end_s = time.monotonic() + max(0.15, float(settle_s))
                while time.monotonic() < end_s:
                    if cancel_event is not None and cancel_event.is_set():
                        raise RuntimeError("光学采图已取消。")
                    time.sleep(0.02)
                ok_c, msg_c, crop = self.capture_calib_eye(side)
                if not ok_c or crop is None:
                    raise RuntimeError(f"抓取 {label} 失败: {msg_c}")
                crops[side] = crop
            if progress_cb:
                progress_cb("恢复全景并归还物理按键...")
            self._opt_send_locked(display_cb, 0x30, 0, timeout_s=timeout_s, retries=retries,
                                  card_scale=card_scale, cancel_event=cancel_event)
            overridden = False
            return crops
        finally:
            if overridden and (cancel_event is None or not cancel_event.is_set()):
                try:
                    self._opt_send_locked(display_cb, 0x30, 0, timeout_s=timeout_s, retries=2,
                                          card_scale=card_scale, cancel_event=None)
                except Exception:
                    pass
            try:
                display_cb("hide", None, card_scale)
            except Exception:
                pass
            with self._lock:
                self._opt_busy = False
            self._opt_exec_lock.release()

    def get_display_frame(self):
        """Return (frame_seq, display_bgr, boxes, blind_l, blind_r, hud_baked)."""
        with self._lock:
            seq = self._frame_seq
            if self._current_bgr is None:
                return seq, None, [], False, False, False
            bgr = self._current_bgr.copy()
            show_hud = self.show_hud
            boxes = list(self._boxes)
            left_alert = self._left_hold > 0
            right_alert = self._right_hold > 0
            fps = self._fps_ema
            seam_x = self.seam_x
            frozen = self.frozen
            l_ready = self._calib_left is not None
            r_ready = self._calib_right is not None
            rx = self._rx
        if show_hud:
            out = host.render_cockpit_hud(
                bgr, boxes, left_alert, right_alert, fps, rx, seam_x,
                status_msg="", frozen=frozen, left_ready=l_ready, right_ready=r_ready,
            )
            return seq, out, boxes, left_alert, right_alert, True
        return seq, bgr, boxes, left_alert, right_alert, False

    def get_seam_data(self, crop_w=372, crop_h=196):
        with self._lock:
            sx = self.seam_x
            frame = None if self._current_bgr is None else self._current_bgr.copy()
        if frame is None:
            return None
        h, w = frame.shape[:2]
        metrics = host.selected_column_metrics(frame, sx)
        sx = metrics["seam_x"]
        start, end = max(0, sx - 48), min(w, sx + 48)
        y0, y1 = max(0, h // 2 - 30), min(h, h // 2 + 30)
        cw = max(96, int(crop_w))
        ch = max(60, int(crop_h))
        crop = cv2.resize(frame[y0:y1, start:end], (cw, ch), interpolation=cv2.INTER_NEAREST)
        if end - start > 1:
            mx = int(round((sx - start) / (end - start - 1) * (cw - 1)))
            cv2.line(crop, (mx, 0), (mx, ch - 1), (210, 191, 34), 1)
        profile = frame[h // 2, start:end]
        return {
            **metrics,
            "start_x": int(start),
            "crop_bgr": crop,
            "b": profile[:, 0].astype(int),
            "g": profile[:, 1].astype(int),
            "r": profile[:, 2].astype(int),
            "y": luma8(profile).astype(int),
        }

    def save_screenshot(self):
        with self._lock:
            frame = None if self._current_bgr is None else self._current_bgr.copy()
            fid = self._current_id or 0
            cdir = self.capture_dir
        if frame is None:
            return False, "当前无可用帧，请先启动监听或开启模拟流。", None
        path = host.save_capture(frame, fid, cdir)
        self._log(f"已保存居中 640×480 无损截图: {path}", "ok")
        return True, f"已保存截图: {path.name}", str(path)

    def export_acceptance(self, view_mode="panorama", evidence_file=None):
        with self._lock:
            frame = self._current_bgr
            metadata = self._frame_metadata.copy()
            params = self.params_path
            folder = self.capture_dir
            left, right = self._calib_left, self._calib_right
        if frame is None:
            raise ValueError("请先采集视频帧。")
        if metadata.get("geometry_verified") is False:
            raise ValueError("有效视口尚未锁定，请核对画面并指定视口。")
        base = Path(folder) / datetime.now().strftime("acceptance_%Y%m%d_%H%M%S_%f")
        return write_frame_report(frame, base, params=params or None, evidence=evidence_file,
                                  view_mode=view_mode, source=metadata,
                                  left_bgr=left, right_bgr=right, fps=metadata.get("capture_fps"))

    def capture_calib_eye(self, side, from_file=None):
        if side not in ("left", "right"):
            return False, "Invalid eye side", None
        if from_file:
            p = Path(from_file)
            img = cv2.imdecode(np.fromfile(str(p), dtype=np.uint8), cv2.IMREAD_COLOR)
            if img is None:
                return False, f"无法读取图片: {p}", None
            if img.shape[:2] == (480, 640):
                crop = img
            else:
                lock = CaptureViewport(self.capture_viewport)
                normalized = normalize_hdmi_capture_frame(img, viewport=lock)
                if not lock.metadata.get("geometry_verified"):
                    return False, "无法确认文件中的 HDMI 有效视口，请指定 --capture-viewport x,y,w,h。", None
                crop = host.extract_center_camera(normalized)
            desc = p.name
        else:
            with self._lock:
                frame = None if self._current_bgr is None else self._current_bgr.copy()
                cdir = self.capture_dir
                metadata = self._frame_metadata.copy()
            if metadata.get("input") in ("uvc", "injected") and not metadata.get("geometry_verified"):
                return False, "HDMI 有效视口尚未锁定，请核对画面并设置 --capture-viewport。", None
            if frame is None:
                return False, "当前无视频帧，请先启动监听或开启模拟流。", None
            crop = host.extract_center_camera(frame)
            saved = host.save_named_crop(crop, Path(cdir) / f"calib_{side}.png")
            desc = saved.name

        with self._lock:
            if side == "left":
                self._calib_left = crop
            else:
                self._calib_right = crop
        label = "左目" if side == "left" else "右目"
        self._log(f"已锁存{label} 640×480 标定图 ({desc})。", "ok")
        return True, f"已锁存{label} ({desc})", crop

    def run_calibration(self, push_uart=True):
        with self._lock:
            if self._calib_busy:
                return False, "标定计算中，请稍候。", None
            left = None if self._calib_left is None else self._calib_left.copy()
            right = None if self._calib_right is None else self._calib_right.copy()
            out_path = Path(self.params_path) if self.params_path else (Path(self.capture_dir) / "calibration.json")
            com = self.com_port if push_uart else None
            grid = self.calib_grid
            clamp = self.clamp_dp_window
            method = self.calib_method
            self._calib_busy = True

        try:
            ok, msg, data = host.run_live_calibration(
                left, right, out_path, port=com or None,
                grid=grid, pano_width=1024, clamp_dp_window=clamp, method=method,
            )
            summary = None
            if data is not None:
                summary = {
                    "ok": ok,
                    "message": msg,
                    "calibration_ms": data.get("calibration_ms"),
                    "model": data.get("model"),
                    "quality_reason": data.get("quality_reason"),
                    "path": str(out_path),
                    "method": data.get("method"),
                    "chessboard_grid": data.get("chessboard_grid"),
                    "inliers": data.get("inliers"),
                    "max_row_error_px": round(float(data.get("row_error_max_px", 0.0)), 4),
                    "ov_x_start": data.get("ov_x_start"),
                    "ov_x_end": data.get("ov_x_end"),
                    "required_source_rows": data.get("required_source_rows"),
                    "cache_safe": bool(data.get("cache_safe", True)),
                    "cache_miss_pixels": int(data.get("cache_miss_pixels", 0)),
                    "covered_mid_columns": data["covered_mid_columns"],
                    "panorama_width": data["panorama_width"],
                    "safe_for_uart": data["safe_for_uart"],
                    "uart_pushed": ("UART OK" in msg),
                    "uart_blocked": ("BLOCKED UART" in msg),
                }
            with self._lock:
                self._last_calib_result = summary
                if ok:
                    self.params_path = str(out_path)
                    if summary and summary.get("ov_x_start") is not None and summary.get("ov_x_end") is not None:
                        self.seam_x = (int(summary["ov_x_start"]) + int(summary["ov_x_end"])) // 2
            level = "warn" if (summary and summary["uart_blocked"]) else ("ok" if ok else "error")
            self._log(msg, level)
            return ok, msg, summary
        except Exception as exc:
            self._log(f"标定异常: {exc}", "error")
            return False, str(exc), None
        finally:
            with self._lock:
                self._calib_busy = False

    def push_uart_params(self, params_path=None, com_port=None):
        with self._lock:
            p = (params_path or self.params_path or "").strip()
            port = (com_port or self.com_port or "").strip()
        if not p:
            return False, "请先指定或生成标定 JSON 文件。"
        if not port:
            return False, "请先在顶栏选择目标串口 (COM)。"
        try:
            blob = uart_push(p, port)
            msg = f"已向 {port} 下发 {len(blob)} 字节 ({len(blob) // 8} 包)，将在下一场消隐原子生效。"
            with self._lock:
                self.params_path = p
                self.com_port = port
            self._log(msg, "ok")
            return True, msg
        except ValueError as exc:
            msg = f"安全闸门拦截 UART 下发：{exc}"
            self._log(msg, "warn")
            return False, msg
        except Exception as exc:
            msg = f"UART 下发 {port} 失败: {exc}"
            self._log(msg, "error")
            return False, msg

    def set_auto_event_shot(self, enabled: bool):
        with self._lock:
            self.auto_event_shot = bool(enabled)
            if not self.auto_event_shot:
                self._auto_evt_cand_sig = None
                self._auto_evt_cand_streak = 0
                self._auto_evt_stable_ryg = None
                self._auto_evt_stable_phase = None
        self._log(f"植被状态变化自动事件截图已{'开启' if enabled else '暂停'}。", "info")

    def _evaluate_auto_event(self, full_bgr, active_bgr, opt_telem):
        """Inspect 18 OSD cell borders (+ live slot 0x04 when available), debounce 3 frames, save PNG on change."""
        inspect_img = full_bgr if full_bgr is not None else active_bgr
        if inspect_img is None:
            return None
        osd_info = classify_veg_osd_cells(inspect_img)
        telem04 = (
            opt_telem.get("decoded")
            if (opt_telem is not None and opt_telem.get("telem_sel") == 0x04)
            else None
        )
        if telem04 is not None:
            phase_obs = int(telem04.get("veg_phase", 0))
            r_cnt = int(telem04.get("veg_red_cnt", 0))
            y_cnt = int(telem04.get("veg_yel_cnt", 0))
            g_cnt = int(telem04.get("veg_gry_cnt", 0))
            src = "telem04+osd" if osd_info["valid"] else "telem04"
        elif osd_info["valid"]:
            phase_obs = None
            r_cnt = int(osd_info["R"])
            y_cnt = int(osd_info["Y"])
            g_cnt = int(osd_info["G"])
            src = "osd18"
        else:
            return None

        latest_summary = {
            "R": r_cnt,
            "Y": y_cnt,
            "G": g_cnt,
            "N": int(osd_info["N"]),
            "osd_detected": int(osd_info["detected"]),
            "osd_valid": bool(osd_info["valid"]),
            "phase": phase_obs,
            "source": src,
        }

        trigger_info = None
        with self._lock:
            self._veg_cells_latest = latest_summary
            if not self.auto_event_shot:
                return None
            # When phase was never observed yet, silently adopt first slot-0x04 phase if R/Y/G is unchanged
            if (
                phase_obs is not None
                and self._auto_evt_stable_phase is None
                and self._auto_evt_stable_ryg == (r_cnt, y_cnt, g_cnt)
            ):
                self._auto_evt_stable_phase = phase_obs
                return None

            eff_phase = phase_obs if phase_obs is not None else self._auto_evt_stable_phase
            sig = (eff_phase, r_cnt, y_cnt, g_cnt)
            cur_stable = (
                None
                if self._auto_evt_stable_ryg is None
                else (self._auto_evt_stable_phase, *self._auto_evt_stable_ryg)
            )
            if sig == cur_stable:
                self._auto_evt_cand_sig = None
                self._auto_evt_cand_streak = 0
                return None

            if sig == self._auto_evt_cand_sig:
                self._auto_evt_cand_streak += 1
            else:
                self._auto_evt_cand_sig = sig
                self._auto_evt_cand_streak = 1

            if self._auto_evt_cand_streak < 3:
                return None

            prev_ryg = self._auto_evt_stable_ryg
            prev_phase = self._auto_evt_stable_phase
            self._auto_evt_stable_ryg = (r_cnt, y_cnt, g_cnt)
            if phase_obs is not None:
                self._auto_evt_stable_phase = phase_obs
            self._auto_evt_cand_sig = None
            self._auto_evt_cand_streak = 0
            if prev_ryg is None:
                return None

            cdir = self.capture_dir
            trigger_info = (prev_phase, prev_ryg, eff_phase, (r_cnt, y_cnt, g_cnt), src, cdir)

        prev_p, (prev_r, prev_y, prev_g), cur_p, (cur_r, cur_y, cur_g), src, cdir = trigger_info
        if cur_p is not None and prev_p is not None and cur_p != prev_p:
            if cur_p == 2 and prev_p in (0, 1):
                tag = "base_lock"
            elif cur_p == 1:
                tag = "rebase"
            else:
                tag = f"phase{cur_p}"
        elif cur_r > prev_r or (cur_r > 0 and prev_r == 0):
            tag = "priority"
        elif cur_y > prev_y or (cur_y > 0 and prev_y == 0 and cur_r == 0):
            tag = "watch"
        elif cur_r == 0 and cur_y == 0 and (prev_r > 0 or prev_y > 0):
            tag = "recover"
        elif cur_r < prev_r or cur_y < prev_y:
            tag = "improve"
        elif cur_g != prev_g:
            tag = "gray"
        else:
            tag = "change"

        now_dt = datetime.now()
        auto_dir = Path(cdir) / "auto_events"
        fname = f"{now_dt.strftime('%Y%m%d_%H%M%S')}_R{cur_r:02d}_Y{cur_y:02d}_G{cur_g:02d}_{tag}.png"
        out_path = auto_dir / fname
        if out_path.exists():
            fname = f"{now_dt.strftime('%Y%m%d_%H%M%S_%f')[:19]}_R{cur_r:02d}_Y{cur_y:02d}_G{cur_g:02d}_{tag}.png"
            out_path = auto_dir / fname
        try:
            _write_png_safe(out_path, inspect_img.copy())
        except Exception as exc:
            self._log(f"自动事件截图写入失败: {exc}", "error")
            return None

        evt_rec = {
            "ts": now_dt.strftime("%H:%M:%S"),
            "timestamp": now_dt.isoformat(timespec="milliseconds"),
            "filename": out_path.name,
            "path": str(out_path),
            "tag": tag,
            "R": cur_r,
            "Y": cur_y,
            "G": cur_g,
            "phase": cur_p,
            "source": src,
        }
        with self._lock:
            self._auto_evt_count += 1
            self._auto_evt_last = evt_rec
        lvl = "warn" if tag in ("priority", "watch") else "ok"
        self._log(
            f"自动事件截图 [{tag}] R{cur_r:02d} Y{cur_y:02d} G{cur_g:02d} ({src}) -> auto_events/{out_path.name}",
            lvl,
        )
        return evt_rec

    def get_snap_req_path(self) -> Path:
        with self._lock:
            custom = self.snap_req_path
            cdir = self.capture_dir
        return Path(custom) if custom else (Path(cdir) / "_snap_req.json")

    def poll_snap_request(self):
        """Poll _snap_req.json and save latest full 1024x600 PNG + .meta.json without closing GUI or capture."""
        req_path = self.get_snap_req_path()
        if not req_path.is_file():
            return None
        try:
            raw_txt = req_path.read_text(encoding="utf-8-sig").strip()
        except OSError:
            return None

        if not raw_txt:
            req_obj = {}
        else:
            try:
                parsed = json.loads(raw_txt)
                req_obj = parsed if isinstance(parsed, dict) else {}
            except json.JSONDecodeError:
                try:
                    age = time.time() - req_path.stat().st_mtime
                except OSError:
                    age = 1.0
                if age < 0.5:
                    return None
                req_obj = {}

        now_mono = time.monotonic()
        with self._lock:
            cdir = self.capture_dir
            full_f = None if self._current_full_bgr is None else self._current_full_bgr.copy()
            act_f = None if self._current_bgr is None else self._current_bgr.copy()
            fps = round(float(self._fps_ema), 1)
            cap_frames = int(self._cap_frames)
            active_src = "capture" if self._capturing else ("udp" if self._listening else "idle")
            opt_fresh = self._opt_telemetry is not None and (now_mono - self._opt_telemetry_ts) < 2.0
            opt_t = dict(self._opt_telemetry) if opt_fresh else None
            opt_slots = {k: dict(v) for k, v in self._opt_slots.items()} if opt_fresh else {}
            auto_en = bool(self.auto_event_shot)
            auto_cnt = int(self._auto_evt_count)
            auto_last = dict(self._auto_evt_last) if self._auto_evt_last else None

        out_raw = str(req_obj.get("out") or "").strip()
        if out_raw:
            out_path = Path(out_raw)
            if not out_path.is_absolute():
                out_path = Path(cdir) / out_path
        else:
            out_path = Path(cdir) / datetime.now().strftime("live_snap_%Y%m%d_%H%M%S_%f.png")
        meta_path = Path(str(out_path) + ".meta.json")

        frame = full_f if full_f is not None else act_f
        if frame is None:
            try:
                age = time.time() - req_path.stat().st_mtime
            except OSError:
                age = 5.0
            if age < 2.0:
                return None
            meta = {
                "ok": False,
                "error": "no_frame_available",
                "timestamp": datetime.now().isoformat(timespec="milliseconds"),
                "pid": os.getpid(),
                "fps": fps,
                "telem": {"locked": False, "slots": {}},
                "veg_cells_ryg": {"R": 0, "Y": 0, "G": 0, "N": 0, "osd_detected": 0, "osd_valid": False},
            }
            try:
                _write_json_safe(meta_path, meta)
            finally:
                req_path.unlink(missing_ok=True)
            return meta

        veg_cells = classify_veg_osd_cells(frame)
        veg_ryg = {
            "R": int(veg_cells["R"]),
            "Y": int(veg_cells["Y"]),
            "G": int(veg_cells["G"]),
            "N": int(veg_cells["N"]),
            "osd_detected": int(veg_cells["detected"]),
            "osd_valid": bool(veg_cells["valid"]),
            "cells": veg_cells["cells"],
        }
        if 0x04 in opt_slots:
            s04 = opt_slots[0x04]
            veg_ryg["telem04"] = {
                "veg_phase": s04.get("veg_phase"),
                "R": s04.get("veg_red_cnt"),
                "Y": s04.get("veg_yel_cnt"),
                "G": s04.get("veg_gry_cnt"),
            }
        telem_payload = (
            {
                "locked": True,
                "seq": opt_t.get("seq"),
                "status": opt_t.get("status"),
                "telem_sel": f"0x{opt_t.get('telem_sel', 0):02x}",
                "telem_hex": opt_t.get("telem_hex"),
                "contrast": round(float(opt_t.get("contrast", 0.0)), 1),
                "decoded": opt_t.get("decoded"),
                "slots": {f"0x{k:02x}": v for k, v in opt_slots.items()},
            }
            if (opt_fresh and opt_t is not None)
            else {"locked": False, "slots": {}}
        )

        meta = {
            "ok": True,
            "timestamp": datetime.now().isoformat(timespec="milliseconds"),
            "pid": os.getpid(),
            "out": str(out_path),
            "width": int(frame.shape[1]),
            "height": int(frame.shape[0]),
            "is_full_osd": bool(full_f is not None),
            "source": active_src,
            "capture_frames": cap_frames,
            "fps": fps,
            "telem": telem_payload,
            "veg_cells_ryg": veg_ryg,
            "auto_event_shot_enabled": auto_en,
            "auto_event_count": auto_cnt,
            "auto_event_last": auto_last,
        }
        try:
            _write_png_safe(out_path, frame)
            _write_json_safe(meta_path, meta)
        except Exception as exc:
            self._log(f"IPC 无感取帧写入失败: {exc}", "error")
            return None
        finally:
            try:
                req_path.unlink(missing_ok=True)
            except OSError:
                pass
        self._log(
            f"IPC 无感取帧完成 ({frame.shape[1]}×{frame.shape[0]}, R{veg_ryg['R']:02d} Y{veg_ryg['Y']:02d} G{veg_ryg['G']:02d}) -> {out_path.name}",
            "ok",
        )
        return meta

    def telemetry(self):
        now = time.monotonic()
        with self._lock:
            rx = self._rx
            demo_on = self._demo is not None and self._demo.running
            if self._capturing:
                active = "capture"
            elif demo_on:
                active = "demo"
            elif self._listening:
                active = "udp"
            else:
                active = "idle"
            opt_fresh = self._opt_telemetry is not None and (now - self._opt_telemetry_ts) < 2.0
            opt_t = dict(self._opt_telemetry) if opt_fresh else None
            return {
                "active_source": active,
                "last_source": self._last_source,
                "listening": self._listening,
                "capturing": self._capturing,
                "capture_index": self.capture_index,
                "capture_crop_mode": self.capture_crop_mode,
                "capture_frames": self._cap_frames,
                "capture_dropped": self._cap_dropped,
                "capture_raw_size": self._cap_raw_size,
                "viewport_mode": self._frame_metadata.get("viewport_mode", "--"),
                "demo_running": demo_on,
                "demo_scene": self._demo.get_scene() if self._demo is not None else "panorama",
                "has_frame": self._current_bgr is not None,
                "has_full_osd": self._current_full_bgr is not None,
                "fps": round(self._fps_ema, 1),
                "fps_history": list(self._fps_history),
                "complete_frames": rx.complete_frames,
                "partial_frames": rx.dropped,
                "missing_frames": rx.missing_frames,
                "unique_halves": rx.unique_halves,
                "interior_missing_halves": rx.missing_halves - rx.edge_missing_halves,
                "duplicates": rx.duplicates,
                "late_halves": rx.late_halves,
                "discontinuities": rx.discontinuities,
                "blind_left": self._left_hold > 0,
                "blind_right": self._right_hold > 0,
                "left_ready": self._calib_left is not None,
                "right_ready": self._calib_right is not None,
                "opt_locked": opt_fresh,
                "opt_telemetry": opt_t,
                "opt_valid_frames": self._opt_valid_frames,
                "opt_slots": {k: dict(v) for k, v in self._opt_slots.items()},
                "opt_busy": self._opt_busy,
                "auto_event_shot": self.auto_event_shot,
                "auto_event_count": self._auto_evt_count,
                "auto_event_last": dict(self._auto_evt_last) if self._auto_evt_last else None,
                "veg_cells_latest": dict(self._veg_cells_latest) if self._veg_cells_latest else None,
                "event_seq": self._event_seq,
                "events": list(self._events)[:60],
            }


class LatencyStopwatchWindow(tk.Toplevel):
    """High-contrast 60Hz millisecond stopwatch window for phone-camera end-to-end latency proof."""

    def __init__(self, master, on_close, scale=1.0):
        super().__init__(master)
        self._on_close = on_close
        S = lambda v: max(1, int(round(v * scale)))
        self.title("MES50HP 毫秒级光学延时秒表")
        self.configure(bg="#0a0e13")
        w_win, h_win = S(680), S(260)
        self.geometry(f"{w_win}x{h_win}")
        self.resizable(False, False)
        enable_windows_dark_titlebar(self)
        self.protocol("WM_DELETE_WINDOW", self.close)
        self.bind("<Escape>", lambda _e: self.close())

        top = tk.Frame(self, bg="#0a0e13")
        top.pack(fill="x", padx=S(18), pady=(S(12), 0))
        tk.Label(top, text="端到端光学延时留证秒表 (60 Hz 刷新)", bg="#0a0e13", fg=C_MUTED,
                 font=("Microsoft YaHei UI", -S(13))).pack(side="left")
        self._topmost_var = tk.BooleanVar(value=True)
        self.attributes("-topmost", True)
        ttk.Checkbutton(top, text="窗口置顶", variable=self._topmost_var,
                        command=lambda: self.attributes("-topmost", self._topmost_var.get())).pack(side="right")

        self._wall_lbl = tk.Label(self, text="00:00:00.000", bg="#0a0e13", fg="#ffffff",
                                  font=("Consolas", -S(62), "bold"))
        self._wall_lbl.pack(pady=(S(6), 0))
        self._meta_lbl = tk.Label(self, text="MONO 000000000 ms   SEQ 0000", bg="#0a0e13", fg="#f3d769",
                                  font=("Consolas", -S(18), "bold"))
        self._meta_lbl.pack(pady=(0, S(14)))

        bar_w, bar_h = S(640), S(46)
        self._bar = tk.Canvas(self, width=bar_w, height=bar_h, bg="#0a0e13", highlightthickness=0)
        self._bar.pack(padx=S(20), pady=(0, S(14)))
        self._rects = []
        cell_w = S(73)
        step_x = S(81)
        for idx in range(8):
            x0 = idx * step_x
            self._rects.append(self._bar.create_rectangle(x0, S(2), x0 + cell_w, bar_h - S(2),
                                                          fill="#222a33", outline="#44505e"))

        self._seq = 0
        self._after_id = None
        self._tick()

    def _tick(self):
        now = datetime.now()
        mono = int(time.monotonic() * 1000) % 1_000_000_000
        self._wall_lbl.configure(text=f"{now:%H:%M:%S}.{now.microsecond // 1000:03d}")
        self._meta_lbl.configure(text=f"MONO {mono:09d} ms   SEQ {self._seq % 10000:04d}")
        active = self._seq & 7
        fill_on = "#38e37c" if (self._seq & 1) == 0 else "#e84ce0"
        for idx, rid in enumerate(self._rects):
            self._bar.itemconfigure(rid, fill=fill_on if idx == active else "#222a33")
        self._seq += 1
        self._after_id = self.after(16, self._tick)

    def close(self):
        if self._after_id:
            try:
                self.after_cancel(self._after_id)
            except Exception:
                pass
            self._after_id = None
        self.destroy()
        # Drop the Tcl variable on its owning Tk thread. A reference cycle
        # collected later by the UDP worker cannot safely call Tcl.
        self._topmost_var = None
        self._on_close()


class OpticalCardOverlay:
    """Thread-safe borderless topmost Toplevel displaying 4-strip BMC optical command cards."""

    def __init__(self, master: tk.Tk, on_cancel=None, monitor_index: int = 0):
        self.master = master
        self._on_cancel = on_cancel
        self.monitor_index = int(monitor_index)
        self._monitors = []
        self._win = None
        self._label = None
        self._photo = None
        self._visible = False
        self._closed = False
        self.refresh_monitors()

    def refresh_monitors(self):
        try:
            mons = opt_ctrl.list_windows_monitors()
        except Exception:
            mons = []
        if not mons:
            mons = [{"index": 0, "x": 0, "y": 0, "width": 1920, "height": 1080, "primary": True}]
        self._monitors = mons
        if self.monitor_index < 0:
            self.monitor_index = next((m["index"] for m in mons if not m.get("primary")), 0)
        elif self.monitor_index >= len(mons):
            self.monitor_index = 0
        return list(self._monitors)

    def current_monitor(self):
        if not self._monitors:
            self.refresh_monitors()
        idx = max(0, min(len(self._monitors) - 1, self.monitor_index))
        return self._monitors[idx]

    def set_monitor_index(self, idx: int):
        if not self._monitors:
            self.refresh_monitors()
        self.monitor_index = max(0, min(len(self._monitors) - 1, int(idx)))

    def _ensure_window(self):
        if self._win is not None and self._win.winfo_exists():
            return
        win = tk.Toplevel(self.master)
        win.withdraw()
        win.overrideredirect(True)
        win.attributes("-topmost", True)
        win.configure(bg="white")
        lbl = tk.Label(win, borderwidth=0, highlightthickness=0, bg="white")
        lbl.pack(fill="both", expand=True)

        def _abort(_event=None):
            self._hide_ui()
            if self._on_cancel:
                self._on_cancel()

        win.bind("<Escape>", _abort)
        lbl.bind("<Escape>", _abort)
        win.bind("<Button-3>", _abort)
        lbl.bind("<Button-3>", _abort)
        self._win = win
        self._label = lbl

    def _show_bgr_ui(self, bgr: np.ndarray):
        self._ensure_window()
        mon = self.current_monitor()
        w, h, x, y = mon["width"], mon["height"], mon["x"], mon["y"]
        if bgr.shape[1] != w or bgr.shape[0] != h:
            bgr = cv2.resize(bgr, (w, h), interpolation=cv2.INTER_AREA)
        rgb = cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)
        self._photo = ImageTk.PhotoImage(Image.fromarray(rgb))
        self._win.geometry(f"{w}x{h}+{x}+{y}")
        self._label.configure(image=self._photo)
        if not self._visible:
            self._win.deiconify()
            self._visible = True
        self._win.attributes("-topmost", True)
        self._win.lift()
        self._win.update_idletasks()
        self._win.update()

    def _hide_ui(self):
        if self._win is not None and self._win.winfo_exists():
            try:
                self._win.withdraw()
                self._win.update_idletasks()
                self._win.update()
            except Exception:
                pass
        self._visible = False

    def dispatch(self, action: str, payload=None, card_scale: float = 0.85):
        """Called from worker or main thread: paints card/blank or hides overlay synchronously."""
        if self._closed:
            return
        if threading.current_thread() is threading.main_thread():
            self._apply(action, payload, card_scale)
            return
        done = threading.Event()
        err = []

        def _run():
            try:
                if not self._closed:
                    self._apply(action, payload, card_scale)
            except Exception as exc:
                err.append(exc)
            finally:
                done.set()

        try:
            self.master.after(0, _run)
        except Exception:
            return
        done.wait(timeout=2.5)
        if err:
            raise err[0]

    def _apply(self, action: str, payload, card_scale: float):
        if action == "hide":
            self._hide_ui()
            return
        mon = self.current_monitor()
        w, h = mon["width"], mon["height"]
        if action == "blank":
            bgr = opt_ctrl.render_blank_card(width=w, height=h)
            self._show_bgr_ui(bgr)
        elif action == "card":
            bgr = opt_ctrl.render_optical_card(int(payload), width=w, height=h, card_scale=float(card_scale))
            self._show_bgr_ui(bgr)
        elif action == "image":
            self._show_bgr_ui(payload)

    def close(self):
        self._closed = True
        if self._win is not None:
            try:
                if self._win.winfo_exists():
                    self._win.destroy()
            except Exception:
                pass
            self._win = None
            self._label = None
            self._photo = None
            self._visible = False


GRID_CHOICES = [
    ("自动 (11×8 Q12 / 7×5)", None),
    ("11×8 内角点 (Q12-50-3 12×9格)", (11, 8)),
    ("7×5 内角点 (8×6格)", (7, 5)),
    ("9×6 内角点 (10×7格)", (9, 6)),
    ("8×6 内角点 (9×7格)", (8, 6)),
]


class StitchStudioApp:
    """Native tkinter/ttk desktop workspace for MES50HP stereo stitching."""

    def S(self, px):
        return max(1, int(round(px * self._scale)))

    def __init__(self, root: tk.Tk, session: HostSession, opt_monitor: int = -1,
                 opt_scale: float = 0.85, show_osd: bool = False):
        self.root = root
        self.session = session
        self.session.show_full_osd = bool(show_osd)
        self.root.title("MES50HP 双目拼接 & 光学闭环工作台")
        self.root.configure(bg=C_BG)

        sw = self.root.winfo_screenwidth()
        sh = self.root.winfo_screenheight()
        try:
            self._scale = max(1.0, float(self.root.winfo_fpixels("1i")) / 96.0)
        except Exception:
            self._scale = 1.0
        win_w = min(sw - self.S(40), self.S(1480))
        win_h = min(sh - self.S(72), self.S(860))
        px = max(0, (sw - win_w) // 2)
        py = max(0, (sh - win_h) // 2 - self.S(12))
        self.root.geometry(f"{win_w}x{win_h}+{px}+{py}")
        self.root.minsize(min(sw - self.S(40), self.S(1160)), min(sh - self.S(72), self.S(700)))

        self._f_ui = ("Microsoft YaHei UI", -self.S(13))
        self._f_ui_sm = ("Microsoft YaHei UI", -self.S(12))
        self._f_ui_bold = ("Microsoft YaHei UI", -self.S(13), "bold")
        self._f_brand = ("Microsoft YaHei UI", -self.S(16), "bold")
        self._f_stage = ("Microsoft YaHei UI", -self.S(18), "bold")
        self._f_mono = ("Consolas", -self.S(12))
        self._f_mono_bold = ("Consolas", -self.S(13), "bold")
        self._f_metric = ("Consolas", -self.S(17), "bold")
        self._f_fps = ("Consolas", -self.S(28), "bold")

        self._setup_styles()
        enable_windows_dark_titlebar(self.root)
        try:
            self._app_icon_photo = ImageTk.PhotoImage(render_app_icon_image(64))
            self.root.iconphoto(True, self._app_icon_photo)
        except Exception:
            self._app_icon_photo = None

        self._last_rendered_seq = -1
        self._force_redraw = True
        self._last_event_seq = -1
        self._photo_video = None
        self._photo_seam = None
        self._photo_left = None
        self._photo_right = None
        self._video_rect = (0, 0, 1024, 480)
        self._stopwatch = None
        self._closing = False

        self._opt_cancel = threading.Event()
        self._opt_overlay = OpticalCardOverlay(self.root, on_cancel=self._on_opt_cancel, monitor_index=opt_monitor)
        self._opt_action_widgets = []

        self.var_source = tk.StringVar(
            value=next((lbl for lbl, val in SOURCE_MODE_CHOICES if val == session.source_mode), SOURCE_MODE_CHOICES[0][0])
        )
        self.var_cap_idx = tk.StringVar(value=str(session.capture_index))
        self.var_cap_crop = tk.StringVar(
            value=next((lbl for lbl, val in CAPTURE_CROP_CHOICES if val == session.capture_crop_mode), CAPTURE_CROP_CHOICES[0][0])
        )
        self.var_bind = tk.StringVar(value=session.bind)
        self.var_step = tk.StringVar(value=f"步进 {session.frame_step}")
        self.var_com = tk.StringVar(value=session.com_port)
        self.var_show_osd = tk.BooleanVar(value=bool(show_osd))
        self.var_hud = tk.BooleanVar(value=session.show_hud)
        self.var_blind = tk.BooleanVar(value=session.blind_enabled)
        self.var_beep = tk.BooleanVar(value=session.beep_enabled)
        self.var_freeze = tk.BooleanVar(value=session.frozen)
        self.var_crop_guide = tk.BooleanVar(value=False)
        self.var_seam_x = tk.IntVar(value=session.seam_x)
        self.var_method = tk.StringVar(value=session.calib_method)
        default_grid_label = next((lbl for lbl, g in GRID_CHOICES if g == session.calib_grid), GRID_CHOICES[0][0])
        self.var_grid_choice = tk.StringVar(value=default_grid_label)
        self.var_clamp_dp = tk.BooleanVar(value=session.clamp_dp_window)
        self.var_params = tk.StringVar(value=session.params_path)
        self.var_capture_dir = tk.StringVar(value=session.capture_dir)
        self.var_status = tk.StringVar(value="就绪  |  P 光学 PING，O 切换含 OSD 预览，Space 冻结，1/2/C 标定")

        # Optical closed-loop control state variables
        self.var_opt_monitor = tk.StringVar(value="")
        self.var_opt_scale = tk.StringVar(value=f"{max(0.35, min(0.96, float(opt_scale))):.2f}")
        self.var_opt_view = tk.IntVar(value=0)
        self.var_opt_blend = tk.IntVar(value=2)
        self.var_opt_color = tk.BooleanVar(value=True)
        self.var_opt_dp = tk.BooleanVar(value=True)
        self.var_opt_osd = tk.BooleanVar(value=True)
        self.var_opt_wb_r = tk.StringVar(value="0x528")
        self.var_opt_wb_b = tk.StringVar(value="0x485")
        self.var_opt_sccb_tgt = tk.StringVar(value="both")
        self.var_opt_sccb_reg = tk.StringVar(value="0x3406")
        self.var_opt_sccb_val = tk.StringVar(value="0x01")
        self.var_opt_veg_exg = tk.StringVar(value="24")
        self.var_opt_veg_min = tk.StringVar(value="28")
        self.var_opt_veg_max = tk.StringVar(value="235")
        self.var_auto_event = tk.BooleanVar(value=session.auto_event_shot)

        self._build_ui()
        self._bind_shortcuts()
        self._refresh_ports()
        self._refresh_opt_monitors(select_index=opt_monitor)
        self._draw_standby_frame()
        self._draw_empty_thumb("left")
        self._draw_empty_thumb("right")

        self.root.protocol("WM_DELETE_WINDOW", self.on_close)
        self._after_video = self.root.after(30, self._tick_video)
        self._after_tele = self.root.after(180, self._tick_telemetry)

    def _setup_styles(self):
        style = ttk.Style(self.root)
        try:
            style.theme_use("clam")
        except Exception:
            pass
        S = self.S
        style.configure(".", background=C_PANEL, foreground=C_FG, font=self._f_ui)
        style.configure("TFrame", background=C_PANEL)
        style.configure("TLabel", background=C_PANEL, foreground=C_FG)
        style.configure("TCheckbutton", background=C_PANEL, foreground=C_FG, indicatorcolor=C_ELEV,
                        font=self._f_ui_sm)
        style.map("TCheckbutton",
                  background=[("active", C_PANEL)],
                  indicatorcolor=[("selected", C_ACCENT), ("pressed", C_ACCENT_HI)])
        style.configure("Card.TCheckbutton", background=C_SURF, foreground=C_FG, indicatorcolor=C_ELEV,
                        font=self._f_ui_sm)
        style.map("Card.TCheckbutton",
                  background=[("active", C_SURF)],
                  indicatorcolor=[("selected", C_ACCENT), ("pressed", C_ACCENT_HI)])
        style.configure("TEntry", fieldbackground=C_SURF, foreground=C_FG, insertcolor=C_FG,
                        bordercolor=C_LINE, lightcolor=C_LINE, darkcolor=C_LINE, padding=(S(6), S(3)))
        style.configure("TCombobox", fieldbackground=C_SURF, foreground=C_FG, background=C_ELEV,
                        arrowcolor=C_FG, bordercolor=C_LINE, lightcolor=C_LINE, darkcolor=C_LINE, padding=(S(6), S(3)))
        style.map("TCombobox",
                  fieldbackground=[("readonly", C_SURF)],
                  foreground=[("readonly", C_FG)],
                  selectbackground=[("readonly", C_ELEV)],
                  selectforeground=[("readonly", C_FG)])
        style.configure("TButton", background=C_SURF, foreground=C_FG, bordercolor=C_LINE_HI,
                        padding=(S(11), S(5)), relief="flat", font=self._f_ui_sm)
        style.map("TButton", background=[("active", C_ELEV), ("disabled", C_PANEL)],
                  foreground=[("disabled", "#5c6d80")])
        style.configure("Card.TButton", background=C_ELEV, foreground=C_FG, bordercolor=C_LINE_HI,
                        borderwidth=1, padding=(S(6), S(4)), relief="solid", font=self._f_ui_sm)
        style.map("Card.TButton", background=[("active", "#2a3d52"), ("disabled", C_PANEL)],
                  foreground=[("disabled", "#5c6d80")])
        style.configure("Accent.TButton", background=C_ACCENT, foreground=C_ACCENT_DARK,
                        bordercolor=C_ACCENT, padding=(S(12), S(5)), font=("Microsoft YaHei UI", -S(13), "bold"))
        style.map("Accent.TButton", background=[("active", C_ACCENT_HI), ("disabled", "#1b5862")],
                  foreground=[("disabled", "#8bb0b8")])
        style.configure("Danger.TButton", background=C_DANGER_BG, foreground="#ff9da2",
                        bordercolor=C_DANGER, padding=(S(12), S(5)), font=("Microsoft YaHei UI", -S(13), "bold"))
        style.map("Danger.TButton", background=[("active", "#552028")])
        style.configure("DemoOn.TButton", background=C_OK_BG, foreground="#8ef0c0",
                        bordercolor=C_OK, padding=(S(11), S(5)), font=("Microsoft YaHei UI", -S(13), "bold"))
        style.map("DemoOn.TButton", background=[("active", "#1b4a37")])
        style.configure("TNotebook", background=C_PANEL, borderwidth=0, tabmargins=(0, 0, 0, 0))
        style.configure("TNotebook.Tab", background=C_SURF, foreground=C_MUTED, padding=(S(14), S(7)),
                        borderwidth=0, font=self._f_ui)
        style.map("TNotebook.Tab",
                  background=[("selected", C_ELEV), ("active", "#1b2837")],
                  foreground=[("selected", C_FG), ("active", C_FG)])
        style.configure("Horizontal.TScale", background=C_PANEL, troughcolor=C_SURF)

    def _build_ui(self):
        S = self.S
        # 1. Top Connection Bar + explicit separator reference
        topbar = tk.Frame(self.root, bg=C_PANEL, height=S(56))
        topbar.pack(fill="x", side="top")
        topbar.pack_propagate(False)
        self._topbar_sep = tk.Frame(self.root, bg=C_LINE, height=1)
        self._topbar_sep.pack(fill="x", side="top")

        brand = tk.Frame(topbar, bg=C_PANEL)
        brand.pack(side="left", padx=(S(16), S(12)))
        bsize = S(26)
        badge = tk.Canvas(brand, width=bsize, height=bsize, bg=C_PANEL, highlightthickness=0)
        badge.pack(side="left", padx=(0, S(9)))
        badge.create_rectangle(1, 1, bsize - 1, bsize - 1, fill="#102a33", outline=C_ACCENT)
        badge.create_rectangle(S(5), S(6), S(12), S(20), outline=C_ACCENT, width=max(1, S(1.5)))
        badge.create_rectangle(S(14), S(6), S(21), S(20), outline=C_ACCENT, width=max(1, S(1.5)))
        badge.create_line(S(13), S(4), S(13), S(22), fill=C_ACCENT_HI, dash=(2, 2))
        tk.Label(brand, text="MES50HP 双目拼接 & 光学闭环工作台", bg=C_PANEL, fg=C_FG,
                 font=self._f_brand).pack(side="left")

        ctrl = tk.Frame(topbar, bg=C_PANEL)
        ctrl.pack(side="right", padx=S(12))

        tk.Label(ctrl, text="输入源", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm).pack(side="left", padx=(0, S(4)))
        self.cmb_source = ttk.Combobox(
            ctrl, textvariable=self.var_source,
            values=[lbl for lbl, _ in SOURCE_MODE_CHOICES],
            state="readonly", width=11, font=self._f_ui_sm,
        )
        self.cmb_source.pack(side="left", padx=(0, S(8)))
        self.cmb_source.bind("<<ComboboxSelected>>", lambda _e: self._on_source_changed())

        # Dynamic source-specific bar (HDMI capture card vs legacy UDP 6102)
        self._src_holder = tk.Frame(ctrl, bg=C_PANEL)
        self._src_holder.pack(side="left", padx=(0, S(8)))

        self._cap_bar = tk.Frame(self._src_holder, bg=C_PANEL)
        tk.Label(self._cap_bar, text="设备", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm).pack(side="left", padx=(0, S(4)))
        self.cmb_cap_idx = ttk.Combobox(
            self._cap_bar, textvariable=self.var_cap_idx,
            values=[str(i) for i in range(6)], width=3, font=self._f_mono,
        )
        self.cmb_cap_idx.pack(side="left", padx=(0, S(6)))
        self.cmb_cap_crop = ttk.Combobox(
            self._cap_bar, textvariable=self.var_cap_crop,
            values=[lbl for lbl, _ in CAPTURE_CROP_CHOICES],
            state="readonly", width=15, font=self._f_ui_sm,
        )
        self.cmb_cap_crop.pack(side="left", padx=(0, S(6)))
        self.cmb_cap_crop.bind("<<ComboboxSelected>>", lambda _e: self._on_crop_changed())
        self.btn_capture = ttk.Button(
            self._cap_bar, text="打开采集卡", style="Accent.TButton", command=self.toggle_capture
        )
        self.btn_capture.pack(side="left")

        self._udp_bar = tk.Frame(self._src_holder, bg=C_PANEL)
        tk.Label(self._udp_bar, text="IP", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm).pack(side="left", padx=(0, S(4)))
        ttk.Entry(self._udp_bar, textvariable=self.var_bind, width=11, font=self._f_mono).pack(side="left", padx=(0, S(6)))
        self.cmb_step = ttk.Combobox(self._udp_bar, textvariable=self.var_step, values=["步进 2", "步进 1"],
                                     state="readonly", width=6, font=self._f_ui_sm)
        self.cmb_step.pack(side="left", padx=(0, S(6)))
        self.btn_listen = ttk.Button(self._udp_bar, text=f"监听 UDP {self.session.udp_port}",
                                     style="Accent.TButton", command=self.toggle_listen)
        self.btn_listen.pack(side="left")

        self.btn_demo = ttk.Button(ctrl, text="内置模拟流", command=self.toggle_demo)
        self.btn_demo.pack(side="left")

        self._apply_source_bar()

        # 2. Demo sub-bar (packed after self._topbar_sep only while demo_running is True)
        self.demo_bar = tk.Frame(self.root, bg="#10252d", height=S(42))
        self.demo_bar_sep = tk.Frame(self.root, bg="#1e4d5c", height=1)
        tk.Label(self.demo_bar, text="内置真实 UDP 6102 模拟流运行中", bg="#10252d", fg="#9cecf5",
                 font=self._f_ui_bold).pack(side="left", padx=(S(16), S(12)))
        self._demo_scene_btns = {}
        for mode, label in [("panorama", "全景 + 盲区"), ("calib_left", "左目棋盘格 (VIEW 1)"), ("calib_right", "右目棋盘格 (VIEW 2)")]:
            b = ttk.Button(self.demo_bar, text=label, command=lambda m=mode: self._set_demo_scene(m))
            b.pack(side="left", padx=S(3), pady=S(4))
            self._demo_scene_btns[mode] = b
        ttk.Button(self.demo_bar, text="模拟单帧丢失",
                   command=lambda: self._inject_fault("drop_one")).pack(side="right", padx=(S(4), S(14)), pady=S(4))
        ttk.Button(self.demo_bar, text="演练板卡复位 (ID归零)",
                   command=lambda: self._inject_fault("reboot_low")).pack(side="right", padx=S(4), pady=S(4))

        # 3. Bottom Status Bar
        tk.Frame(self.root, bg=C_LINE, height=1).pack(fill="x", side="bottom")
        statusbar = tk.Frame(self.root, bg=C_PANEL, height=S(30))
        statusbar.pack(fill="x", side="bottom")
        statusbar.pack_propagate(False)
        tk.Label(statusbar, textvariable=self.var_status, bg=C_PANEL, fg=C_MUTED,
                 font=self._f_ui_sm, anchor="w").pack(side="left", padx=S(14), fill="x", expand=True)
        self.lbl_link_badge = tk.Label(statusbar, text="USB HDMI + 64-bit OPT 光学闭环  |  旧底板支持 UDP/UART",
                                       bg=C_PANEL, fg="#6d8299", font=self._f_mono)
        self.lbl_link_badge.pack(side="right", padx=S(14))

        # 4. Main Workspace Split
        main = tk.Frame(self.root, bg=C_BG)
        main.pack(fill="both", expand=True)

        right = tk.Frame(main, bg=C_PANEL, width=S(480))
        right.pack(side="right", fill="y")
        right.pack_propagate(False)
        tk.Frame(main, bg=C_LINE, width=1).pack(side="right", fill="y")

        left = tk.Frame(main, bg=C_BG)
        left.pack(side="left", fill="both", expand=True)

        vwrap = tk.Frame(left, bg=C_BG)
        vwrap.pack(fill="both", expand=True, padx=S(14), pady=(S(12), S(8)))
        self.video_canvas = tk.Canvas(vwrap, bg="#070b0f", highlightthickness=1, highlightbackground=C_LINE,
                                      cursor="crosshair")
        self.video_canvas.pack(fill="both", expand=True)
        self.video_canvas.bind("<Configure>", lambda _e: self._mark_redraw())
        self.video_canvas.bind("<ButtonPress-1>", self._on_canvas_seam)
        self.video_canvas.bind("<B1-Motion>", self._on_canvas_seam)

        tk.Frame(left, bg=C_LINE, height=1).pack(fill="x")
        toolbar = tk.Frame(left, bg=C_PANEL, height=S(46))
        toolbar.pack(fill="x")
        toolbar.pack_propagate(False)

        sw_frame = tk.Frame(toolbar, bg=C_PANEL)
        sw_frame.pack(side="left", padx=S(12))
        for text, var, cb in [
            ("含 OSD (O)", self.var_show_osd, self._sync_flags),
            ("冻结 (Space)", self.var_freeze, self._sync_flags),
            ("640×480 框", self.var_crop_guide, self._mark_redraw),
            ("座舱 HUD", self.var_hud, self._sync_flags),
            ("盲区检测", self.var_blind, self._sync_flags),
            ("提示音", self.var_beep, self._sync_flags),
        ]:
            ttk.Checkbutton(sw_frame, text=text, variable=var, command=cb).pack(side="left", padx=(0, S(7)))

        act_frame = tk.Frame(toolbar, bg=C_PANEL)
        act_frame.pack(side="right", padx=S(12))
        ttk.Button(act_frame, text="截图 (S)", command=self.save_screenshot).pack(side="left", padx=S(2))
        ttk.Button(act_frame, text="秒表 (T)", command=self.toggle_stopwatch).pack(side="left", padx=S(2))
        ttk.Button(act_frame, text="重置 (R)", command=self.reset_counters).pack(side="left", padx=S(2))

        tk.Frame(left, bg=C_LINE, height=1).pack(fill="x")
        tele = tk.Frame(left, bg=C_PANEL, height=S(112))
        tele.pack(fill="x")
        tele.pack_propagate(False)
        for col_i in range(4):
            tele.columnconfigure(col_i, weight=1, uniform="tele")
        tele.rowconfigure(0, weight=1)

        c0 = tk.Frame(tele, bg=C_PANEL)
        c0.grid(row=0, column=0, sticky="nsew", padx=(S(14), S(10)), pady=S(10))
        tk.Label(c0, text="实时接收帧率", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm).pack(anchor="w")
        fps_row = tk.Frame(c0, bg=C_PANEL)
        fps_row.pack(fill="x", pady=(S(6), 0))
        self.lbl_fps = tk.Label(fps_row, text="0.0", bg=C_PANEL, fg=C_FG, font=self._f_fps)
        self.lbl_fps.pack(side="left")
        tk.Label(fps_row, text="FPS", bg=C_PANEL, fg=C_MUTED, font=self._f_mono).pack(side="left", padx=(S(4), 0), pady=(S(8), 0))
        self.spark_canvas = tk.Canvas(fps_row, width=S(96), height=S(34), bg=C_PANEL, highlightthickness=0)
        self.spark_canvas.pack(side="right", pady=(S(4), 0))

        c1 = tk.Frame(tele, bg=C_PANEL)
        c1.grid(row=0, column=1, sticky="nsew", padx=S(10), pady=S(10))
        tk.Frame(tele, bg=C_LINE, width=1).place(relx=0.25, rely=0.1, relheight=0.8)
        self.lbl_c1_title = tk.Label(c1, text="帧完整度统计", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm)
        self.lbl_c1_title.pack(anchor="w", pady=(0, S(4)))
        self.lbl_k_complete, self.lbl_complete = self._kv_row(c1, "完整帧", "0", C_OK)
        self.lbl_k_partial, self.lbl_partial = self._kv_row(c1, "残缺帧", "0", C_FG)
        self.lbl_k_missing, self.lbl_missing = self._kv_row(c1, "整帧丢", "0", C_FG)

        c2 = tk.Frame(tele, bg=C_PANEL)
        c2.grid(row=0, column=2, sticky="nsew", padx=S(10), pady=S(10))
        tk.Frame(tele, bg=C_LINE, width=1).place(relx=0.50, rely=0.1, relheight=0.8)
        self.lbl_c2_title = tk.Label(c2, text="半行分片与链路", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm)
        self.lbl_c2_title.pack(anchor="w", pady=(0, S(4)))
        self.lbl_k_halves, self.lbl_halves = self._kv_row(c2, "有效半行", "0", C_FG)
        self.lbl_k_intmiss, self.lbl_intmiss = self._kv_row(c2, "内部缺片", "0", C_FG)
        self.lbl_k_duplate, self.lbl_duplate = self._kv_row(c2, "重复/逾期/复位", "0 / 0 / 0", C_FG)

        c3 = tk.Frame(tele, bg=C_PANEL)
        c3.grid(row=0, column=3, sticky="nsew", padx=(S(10), S(14)), pady=S(10))
        tk.Frame(tele, bg=C_LINE, width=1).place(relx=0.75, rely=0.1, relheight=0.8)
        self.lbl_c3_title = tk.Label(c3, text="侧方盲区状态", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm)
        self.lbl_c3_title.pack(anchor="w", pady=(0, S(6)))
        self.lbl_blind_l = tk.Label(c3, text="左盲区  正常", bg=C_SURF, fg="#8ee6bb", anchor="w", padx=S(10), pady=S(3),
                                    font=self._f_ui_bold, relief="flat")
        self.lbl_blind_l.pack(fill="x", pady=(0, S(5)))
        self.lbl_blind_r = tk.Label(c3, text="右盲区  正常", bg=C_SURF, fg="#8ee6bb", anchor="w", padx=S(10), pady=S(3),
                                    font=self._f_ui_bold, relief="flat")
        self.lbl_blind_r.pack(fill="x")

        # 5. Right Notebook Tabs
        self.notebook = ttk.Notebook(right)
        self.notebook.pack(fill="both", expand=True, padx=S(10), pady=S(10))

        self.tab_opt = tk.Frame(self.notebook, bg=C_PANEL)
        self.tab_seam = tk.Frame(self.notebook, bg=C_PANEL)
        self.tab_calib = tk.Frame(self.notebook, bg=C_PANEL)
        self.tab_logs = tk.Frame(self.notebook, bg=C_PANEL)
        self.notebook.add(self.tab_opt, text=" 光学闭环 ")
        self.notebook.add(self.tab_seam, text=" 接缝质检 ")
        self.notebook.add(self.tab_calib, text=" 标定 & 刷参 ")
        self.notebook.add(self.tab_logs, text=" 诊断日志 ")

        self._build_opt_tab(self.tab_opt)
        self._build_seam_tab(self.tab_seam)
        self._build_calib_tab(self.tab_calib)
        self._build_logs_tab(self.tab_logs)
        if self.session.source_mode == "udp":
            self.notebook.select(self.tab_seam)
        else:
            self.notebook.select(self.tab_opt)

    def _kv_row(self, parent, key, init_val, color):
        row = tk.Frame(parent, bg=C_PANEL)
        row.pack(fill="x", pady=1)
        klbl = tk.Label(row, text=key, bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm)
        klbl.pack(side="left")
        val = tk.Label(row, text=init_val, bg=C_PANEL, fg=color, font=self._f_mono_bold)
        val.pack(side="right")
        return klbl, val

    def _build_opt_tab(self, parent):
        S = self.S
        outer = tk.Frame(parent, bg=C_PANEL)
        outer.pack(fill="both", expand=True)
        canvas = tk.Canvas(outer, bg=C_PANEL, highlightthickness=0, borderwidth=0)
        sb = ttk.Scrollbar(outer, orient="vertical", command=canvas.yview)
        canvas.configure(yscrollcommand=sb.set)
        sb.pack(side="right", fill="y")
        canvas.pack(side="left", fill="both", expand=True)

        pad = tk.Frame(canvas, bg=C_PANEL)
        win_id = canvas.create_window((0, 0), window=pad, anchor="nw")

        def _sync_scroll(_e=None):
            canvas.configure(scrollregion=canvas.bbox("all"))

        def _sync_width(event):
            canvas.itemconfigure(win_id, width=max(100, event.width))

        pad.bind("<Configure>", _sync_scroll)
        canvas.bind("<Configure>", _sync_width)

        def _on_wheel(event):
            if self.notebook.select() == str(self.tab_opt):
                canvas.yview_scroll(int(-event.delta / 120), "units")

        canvas.bind_all("<MouseWheel>", _on_wheel, add="+")

        body = tk.Frame(pad, bg=C_PANEL)
        body.pack(fill="both", expand=True, padx=S(8), pady=S(6))

        # Card 1: Live OPT Telemetry & Ping
        card1 = tk.Frame(body, bg=C_SURF, padx=S(9), pady=S(7), highlightbackground=C_LINE, highlightthickness=1)
        card1.pack(fill="x", pady=(0, S(6)))
        c1h = tk.Frame(card1, bg=C_SURF)
        c1h.pack(fill="x", pady=(0, S(4)))
        tk.Label(c1h, text="1. OPT 光学链路与实时回执", bg=C_SURF, fg=C_FG, font=self._f_ui_bold).pack(side="left")
        self.lbl_opt_badge = tk.Label(c1h, text="未锁定", bg=C_ELEV, fg=C_MUTED, padx=S(8), pady=S(1),
                                      font=self._f_mono_bold)
        self.lbl_opt_badge.pack(side="right")

        self.lbl_opt_summary = tk.Label(
            card1, text="SEQ --  |  STATUS --  |  SLOT --  |  对比度 --\nVIEW -- · BLEND -- · SYNC -- · 亮差 --",
            bg=C_SURF, fg=C_MUTED, font=self._f_mono, anchor="w", justify="left",
        )
        self.lbl_opt_summary.pack(fill="x", pady=(0, S(5)))

        mrow = tk.Frame(card1, bg=C_SURF)
        mrow.pack(fill="x", pady=(0, S(5)))
        tk.Label(mrow, text="发卡屏", bg=C_SURF, fg=C_MUTED, font=self._f_ui_sm).pack(side="left", padx=(0, S(4)))
        self.cmb_opt_mon = ttk.Combobox(mrow, textvariable=self.var_opt_monitor, state="readonly", width=16,
                                        font=self._f_mono)
        self.cmb_opt_mon.pack(side="left", fill="x", expand=True, padx=(0, S(4)))
        self.cmb_opt_mon.bind("<<ComboboxSelected>>", lambda _e: self._on_opt_monitor_changed())
        ttk.Button(mrow, text="刷新", style="Card.TButton", width=4, command=self._refresh_opt_monitors).pack(side="left", padx=(0, S(5)))
        tk.Label(mrow, text="缩放", bg=C_SURF, fg=C_MUTED, font=self._f_ui_sm).pack(side="left", padx=(0, S(3)))
        ttk.Entry(mrow, textvariable=self.var_opt_scale, width=5, font=self._f_mono).pack(side="left")

        prow = tk.Frame(card1, bg=C_SURF)
        prow.pack(fill="x", pady=(0, S(3)))
        self.btn_opt_ping = ttk.Button(prow, text="光学 PING (P)", style="Accent.TButton", command=self.opt_ping_now)
        self.btn_opt_ping.pack(side="left", fill="x", expand=True, padx=(0, S(4)))
        self.btn_opt_read = ttk.Button(prow, text="读全量遥测", style="Card.TButton", command=self.opt_read_all_now)
        self.btn_opt_read.pack(side="left", fill="x", expand=True, padx=(0, S(4)))
        self.btn_opt_cancel = ttk.Button(prow, text="取消/收卡", style="Danger.TButton", command=self._on_opt_cancel)
        self.btn_opt_cancel.pack(side="left")
        self._opt_action_widgets.extend([self.btn_opt_ping, self.btn_opt_read])

        self.lbl_opt_result = tk.Label(card1, text="提示：发卡时全屏弹出黑白码，收到 HDMI 回执自动收起（Esc 可中断）。",
                                       bg=C_SURF, fg=C_MUTED, font=self._f_ui_sm, anchor="w",
                                       wraplength=S(410), justify="left")
        self.lbl_opt_result.pack(fill="x", pady=(S(2), 0))

        erow = tk.Frame(card1, bg=C_SURF)
        erow.pack(fill="x", pady=(S(5), 0))
        ttk.Checkbutton(
            erow, text="自动事件截图", variable=self.var_auto_event,
            style="Card.TCheckbutton", command=self._on_toggle_auto_event,
        ).pack(side="left", padx=(0, S(6)))
        self.lbl_auto_event = tk.Label(
            erow, text="待监测（OSD 18格 / 槽0x04）", bg=C_SURF, fg=C_MUTED,
            font=self._f_mono, anchor="w", justify="left",
        )
        self.lbl_auto_event.pack(side="left", fill="x", expand=True)

        # Card 2: HMI Override (0x30)
        card2 = tk.Frame(body, bg=C_SURF, padx=S(9), pady=S(7), highlightbackground=C_LINE, highlightthickness=1)
        card2.pack(fill="x", pady=(0, S(6)))
        tk.Label(card2, text="2. 视图与融合远程控制 (0x30 HMI)", bg=C_SURF, fg=C_FG,
                 font=self._f_ui_bold).pack(anchor="w", pady=(0, S(4)))

        vrow = tk.Frame(card2, bg=C_SURF)
        vrow.pack(fill="x", pady=(0, S(3)))
        vrow.columnconfigure(0, minsize=S(46))
        for ci in range(1, 5):
            vrow.columnconfigure(ci, weight=1, uniform="v4")
        tk.Label(vrow, text="VIEW", bg=C_SURF, fg=C_MUTED, font=self._f_mono, anchor="w").grid(row=0, column=0, sticky="w")
        for ci, (vid, vtxt) in enumerate(((0, "0 全景"), (1, "1 左眼"), (2, "2 右眼"), (3, "3 调试")), start=1):
            b = ttk.Button(vrow, text=vtxt, style="Card.TButton", command=lambda v=vid: self.opt_quick_view(v))
            b.grid(row=0, column=ci, sticky="ew", padx=S(2))
            self._opt_action_widgets.append(b)

        brow = tk.Frame(card2, bg=C_SURF)
        brow.pack(fill="x", pady=(0, S(4)))
        brow.columnconfigure(0, minsize=S(46))
        for ci in range(1, 5):
            brow.columnconfigure(ci, weight=1, uniform="b4")
        tk.Label(brow, text="BLEND", bg=C_SURF, fg=C_MUTED, font=self._f_mono, anchor="w").grid(row=0, column=0, sticky="w")
        for ci, (bid, btxt) in enumerate(((0, "0 硬切"), (1, "1 宽羽"), (2, "2 DP窄"), (3, "3 双频")), start=1):
            b = ttk.Button(brow, text=btxt, style="Card.TButton", command=lambda m=bid: self.opt_quick_blend(m))
            b.grid(row=0, column=ci, sticky="ew", padx=S(2))
            self._opt_action_widgets.append(b)

        trow = tk.Frame(card2, bg=C_SURF)
        trow.pack(fill="x", pady=(0, S(4)))
        for txt, var in (("色彩均衡", self.var_opt_color), ("DP 拼接缝", self.var_opt_dp), ("OSD 叠字", self.var_opt_osd)):
            ttk.Checkbutton(trow, text=txt, variable=var, style="Card.TCheckbutton").pack(side="left", padx=(0, S(10)))

        hrow = tk.Frame(card2, bg=C_SURF)
        hrow.pack(fill="x")
        hrow.columnconfigure(0, weight=1, uniform="h2")
        hrow.columnconfigure(1, weight=1, uniform="h2")
        b_apply = ttk.Button(hrow, text="应用 HMI 接管", style="Accent.TButton", command=self.opt_apply_hmi_now)
        b_apply.grid(row=0, column=0, sticky="ew", padx=(0, S(3)))
        b_rel = ttk.Button(hrow, text="归还物理按键", style="Card.TButton", command=self.opt_release_hmi_now)
        b_rel.grid(row=0, column=1, sticky="ew", padx=(S(3), 0))
        self._opt_action_widgets.extend([b_apply, b_rel])

        # Card 3: One-Shot Board Actions (0x31)
        card3 = tk.Frame(body, bg=C_SURF, padx=S(9), pady=S(7), highlightbackground=C_LINE, highlightthickness=1)
        card3.pack(fill="x", pady=(0, S(6)))
        tk.Label(card3, text="3. 一键板载动作 (0x31) 与光学标定", bg=C_SURF, fg=C_FG,
                 font=self._f_ui_bold).pack(anchor="w", pady=(0, S(4)))

        ar1 = tk.Frame(card3, bg=C_SURF)
        ar1.pack(fill="x", pady=(0, S(3)))
        for ci in range(4):
            ar1.columnconfigure(ci, weight=1, uniform="a4")
        for ci, (act_key, lbl) in enumerate((("auto_calib", "片上自标定"), ("auto_cancel", "取消标定"),
                                             ("veg_base", "植被建档"), ("preset", "切预设"))):
            b = ttk.Button(ar1, text=lbl, style="Card.TButton", command=lambda k=act_key, t=lbl: self.opt_action_now(k, t))
            b.grid(row=0, column=ci, sticky="ew", padx=S(2))
            self._opt_action_widgets.append(b)

        ar2 = tk.Frame(card3, bg=C_SURF)
        ar2.pack(fill="x", pady=(0, S(5)))
        for ci in range(3):
            ar2.columnconfigure(ci, weight=1, uniform="a3")
        for ci, (act_key, lbl) in enumerate((("clr_err", "清错"), ("hdmi_reinit", "重连 HDMI"), ("release_all", "释放全部覆盖"))):
            b = ttk.Button(ar2, text=lbl, style="Card.TButton", command=lambda k=act_key, t=lbl: self.opt_action_now(k, t))
            b.grid(row=0, column=ci, sticky="ew", padx=S(2))
            self._opt_action_widgets.append(b)

        cal_row = tk.Frame(card3, bg=C_SURF)
        cal_row.pack(fill="x")
        cal_row.columnconfigure(0, weight=1, uniform="c2")
        cal_row.columnconfigure(1, weight=1, uniform="c2")
        b_pair = ttk.Button(cal_row, text="一键光学采左/右目", style="Accent.TButton", command=self.opt_capture_pair_now)
        b_pair.grid(row=0, column=0, sticky="ew", padx=(0, S(3)))
        b_push = ttk.Button(cal_row, text="光学下发当前 JSON", style="Card.TButton", command=self.opt_push_calib_now)
        b_push.grid(row=0, column=1, sticky="ew", padx=(S(3), 0))
        self._opt_action_widgets.extend([b_pair, b_push])

        # Card 4: WB / SCCB / VEG Tuning
        card4 = tk.Frame(body, bg=C_SURF, padx=S(9), pady=S(7), highlightbackground=C_LINE, highlightthickness=1)
        card4.pack(fill="x", pady=(0, S(6)))
        tk.Label(card4, text="4. 手动 WB / SCCB / 植被门限联调", bg=C_SURF, fg=C_FG,
                 font=self._f_ui_bold).pack(anchor="w", pady=(0, S(4)))

        wb_r = tk.Frame(card4, bg=C_SURF)
        wb_r.pack(fill="x", pady=(0, S(3)))
        tk.Label(wb_r, text="WB R", bg=C_SURF, fg=C_MUTED, font=self._f_mono).pack(side="left", padx=(0, S(3)))
        ttk.Entry(wb_r, textvariable=self.var_opt_wb_r, width=7, font=self._f_mono).pack(side="left", padx=(0, S(6)))
        tk.Label(wb_r, text="B", bg=C_SURF, fg=C_MUTED, font=self._f_mono).pack(side="left", padx=(0, S(3)))
        ttk.Entry(wb_r, textvariable=self.var_opt_wb_b, width=7, font=self._f_mono).pack(side="left", padx=(0, S(6)))
        b_wb = ttk.Button(wb_r, text="写手动 WB", style="Card.TButton", command=self.opt_write_wb_now)
        b_wb.pack(side="right")
        self._opt_action_widgets.append(b_wb)

        sc_r = tk.Frame(card4, bg=C_SURF)
        sc_r.pack(fill="x", pady=(0, S(3)))
        ttk.Combobox(sc_r, textvariable=self.var_opt_sccb_tgt, values=["both", "l", "r"], state="readonly",
                     width=5, font=self._f_mono).pack(side="left", padx=(0, S(4)))
        ttk.Entry(sc_r, textvariable=self.var_opt_sccb_reg, width=7, font=self._f_mono).pack(side="left", padx=(0, S(4)))
        ttk.Entry(sc_r, textvariable=self.var_opt_sccb_val, width=5, font=self._f_mono).pack(side="left", padx=(0, S(4)))
        b_sc = ttk.Button(sc_r, text="写 SCCB", style="Card.TButton", command=self.opt_write_sccb_now)
        b_sc.pack(side="right")
        self._opt_action_widgets.append(b_sc)

        vg_r = tk.Frame(card4, bg=C_SURF)
        vg_r.pack(fill="x")
        tk.Label(vg_r, text="ExG", bg=C_SURF, fg=C_MUTED, font=self._f_mono).pack(side="left", padx=(0, S(2)))
        ttk.Entry(vg_r, textvariable=self.var_opt_veg_exg, width=4, font=self._f_mono).pack(side="left", padx=(0, S(4)))
        tk.Label(vg_r, text="Y", bg=C_SURF, fg=C_MUTED, font=self._f_mono).pack(side="left", padx=(0, S(2)))
        ttk.Entry(vg_r, textvariable=self.var_opt_veg_min, width=4, font=self._f_mono).pack(side="left", padx=(0, S(2)))
        ttk.Entry(vg_r, textvariable=self.var_opt_veg_max, width=4, font=self._f_mono).pack(side="left", padx=(0, S(4)))
        b_vg_off = ttk.Button(vg_r, text="默认", style="Card.TButton", width=5, command=lambda: self.opt_write_veg_now(disable=True))
        b_vg_off.pack(side="right", padx=(S(3), 0))
        b_vg_on = ttk.Button(vg_r, text="覆盖", style="Card.TButton", width=5, command=lambda: self.opt_write_veg_now(disable=False))
        b_vg_on.pack(side="right")
        self._opt_action_widgets.extend([b_vg_on, b_vg_off])

        # Card 5: Decoded Telemetry Slots Dump
        card5 = tk.Frame(body, bg=C_SURF, padx=S(9), pady=S(7), highlightbackground=C_LINE, highlightthickness=1)
        card5.pack(fill="x")
        tk.Label(card5, text="5. 片上遥测回读摘要", bg=C_SURF, fg=C_FG,
                 font=self._f_ui_bold).pack(anchor="w", pady=(0, S(3)))
        self.txt_opt_slots = tk.Text(card5, height=4, bg="#0a1017", fg=C_FG, font=self._f_mono,
                                     wrap="word", state="disabled", relief="flat", padx=S(6), pady=S(4))
        self.txt_opt_slots.pack(fill="x")

    def _build_seam_tab(self, parent):
        S = self.S
        pad = tk.Frame(parent, bg=C_PANEL)
        pad.pack(fill="both", expand=True, padx=S(10), pady=S(10))

        head = tk.Frame(pad, bg=C_PANEL)
        head.pack(fill="x", pady=(0, S(6)))
        tk.Label(head, text="接缝局部放大 (96×60)", bg=C_PANEL, fg=C_FG,
                 font=self._f_ui_bold).pack(side="left")
        self.lbl_seam_x = tk.Label(head, text="x = 512", bg=C_PANEL, fg=C_ACCENT,
                                   font=self._f_mono_bold)
        self.lbl_seam_x.pack(side="right")

        self.seam_crop_canvas = tk.Canvas(pad, width=S(388), height=S(182), bg="#070b0f",
                                          highlightthickness=1, highlightbackground=C_LINE)
        self.seam_crop_canvas.pack(fill="x", pady=(0, S(8)))

        self.seam_plot_canvas = tk.Canvas(pad, width=S(388), height=S(142), bg="#0a1017",
                                          highlightthickness=1, highlightbackground=C_LINE)
        self.seam_plot_canvas.pack(fill="x", pady=(0, S(10)))

        metrics = tk.Frame(pad, bg=C_SURF, padx=S(10), pady=S(8))
        metrics.pack(fill="x", pady=(0, S(10)))
        for i in range(3):
            metrics.columnconfigure(i, weight=1)
        tk.Label(metrics, text="中心灰阶跳变", bg=C_SURF, fg=C_MUTED, font=self._f_ui_sm).grid(row=0, column=0, sticky="w")
        tk.Label(metrics, text="全列最大值 / 行号", bg=C_SURF, fg=C_MUTED, font=self._f_ui_sm).grid(row=0, column=1, sticky="w")
        tk.Label(metrics, text="所选列 (≤5)", bg=C_SURF, fg=C_MUTED, font=self._f_ui_sm).grid(row=0, column=2, sticky="w")
        self.lbl_seam_jump = tk.Label(metrics, text="--", bg=C_SURF, fg=C_FG, font=self._f_metric)
        self.lbl_seam_jump.grid(row=1, column=0, sticky="w", pady=(S(2), 0))
        self.lbl_seam_band = tk.Label(metrics, text="--", bg=C_SURF, fg=C_FG, font=self._f_metric)
        self.lbl_seam_band.grid(row=1, column=1, sticky="w", pady=(S(2), 0))
        self.lbl_seam_verdict = tk.Label(metrics, text="--", bg=C_SURF, fg=C_MUTED, font=self._f_metric)
        self.lbl_seam_verdict.grid(row=1, column=2, sticky="w", pady=(S(2), 0))

        tk.Frame(pad, bg=C_LINE, height=1).pack(fill="x", pady=(0, S(10)))
        tk.Label(pad, text="接缝列位置控制 (可拖动或点击左侧画面)", bg=C_PANEL, fg=C_FG,
                 font=self._f_ui_bold).pack(anchor="w", pady=(0, S(8)))

        srow = tk.Frame(pad, bg=C_PANEL)
        srow.pack(fill="x", pady=(0, S(8)))
        ttk.Button(srow, text="-8", width=4, command=lambda: self.set_seam_x(self.var_seam_x.get() - 8)).pack(side="left")
        self.seam_scale = ttk.Scale(srow, from_=1, to=1023, variable=self.var_seam_x,
                                    command=lambda v: self.set_seam_x(int(float(v))))
        self.seam_scale.pack(side="left", fill="x", expand=True, padx=S(8))
        ttk.Button(srow, text="+8", width=4, command=lambda: self.set_seam_x(self.var_seam_x.get() + 8)).pack(side="left")

        prow = tk.Frame(pad, bg=C_PANEL)
        prow.pack(fill="x")
        tk.Label(prow, text="快捷预设", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm).pack(side="left")
        review = tk.Frame(pad, bg=C_PANEL)
        review.pack(fill="x", pady=S(4))
        self.report_view = ttk.Combobox(review, width=9, state="readonly", values=("未确认视图", "全景", "调试标线", "左目", "右目"))
        self.report_view.current(0)
        self.report_view.pack(side="left")
        self.evidence_file = None
        ttk.Button(review, text="载入测量证据", command=self.choose_evidence).pack(side="left")
        ttk.Button(review, text="导出 JSON / Markdown", command=self.export_acceptance).pack(side="right")
        for xval in (640, 512, 384):
            ttk.Button(prow, text=str(xval), width=5, command=lambda x=xval: self.set_seam_x(x)).pack(side="right", padx=S(2))

    def _build_calib_tab(self, parent):
        S = self.S
        pad = tk.Frame(parent, bg=C_PANEL)
        pad.pack(fill="both", expand=True, padx=S(10), pady=S(10))

        tk.Label(pad, text="1. 采集左右单目 640×480", bg=C_PANEL, fg=C_FG,
                 font=self._f_ui_bold).pack(anchor="w", pady=(0, S(6)))

        eyes = tk.Frame(pad, bg=C_PANEL)
        eyes.pack(fill="x", pady=(0, S(10)))
        eyes.columnconfigure(0, weight=1)
        eyes.columnconfigure(1, weight=1)

        lf = tk.Frame(eyes, bg=C_PANEL)
        lf.grid(row=0, column=0, sticky="nsew", padx=(0, S(5)))
        self.thumb_l = tk.Canvas(lf, width=S(180), height=S(108), bg="#070b0f", highlightthickness=1, highlightbackground=C_LINE)
        self.thumb_l.pack(fill="x", pady=(0, S(5)))
        lbtns = tk.Frame(lf, bg=C_PANEL)
        lbtns.pack(fill="x")
        ttk.Button(lbtns, text="采左目 (1)", command=lambda: self.capture_eye("left")).pack(side="left", fill="x", expand=True, padx=(0, S(3)))
        ttk.Button(lbtns, text="载入", command=lambda: self.load_eye_file("left")).pack(side="left")

        rf = tk.Frame(eyes, bg=C_PANEL)
        rf.grid(row=0, column=1, sticky="nsew", padx=(S(5), 0))
        self.thumb_r = tk.Canvas(rf, width=S(180), height=S(108), bg="#070b0f", highlightthickness=1, highlightbackground=C_LINE)
        self.thumb_r.pack(fill="x", pady=(0, S(5)))
        rbtns = tk.Frame(rf, bg=C_PANEL)
        rbtns.pack(fill="x")
        ttk.Button(rbtns, text="采右目 (2)", command=lambda: self.capture_eye("right")).pack(side="left", fill="x", expand=True, padx=(0, S(3)))
        ttk.Button(rbtns, text="载入", command=lambda: self.load_eye_file("right")).pack(side="left")

        tk.Frame(pad, bg=C_LINE, height=1).pack(fill="x", pady=(0, S(8)))
        tk.Label(pad, text="2. 单应计算与 strip_cache_4b 门禁", bg=C_PANEL, fg=C_FG,
                 font=self._f_ui_bold).pack(anchor="w", pady=(0, S(6)))

        form = tk.Frame(pad, bg=C_PANEL)
        form.pack(fill="x", pady=(0, S(6)))
        form.columnconfigure(1, weight=1)

        tk.Label(form, text="特征算法", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm).grid(row=0, column=0, sticky="w", pady=S(2))
        cmb_m = ttk.Combobox(form, textvariable=self.var_method, values=["auto", "chessboard", "orb"],
                             state="readonly", font=self._f_ui_sm)
        cmb_m.grid(row=0, column=1, sticky="ew", padx=(S(8), 0), pady=S(2))
        cmb_m.bind("<<ComboboxSelected>>", lambda _e: self._sync_calib_opts())

        tk.Label(form, text="棋盘规格", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm).grid(row=1, column=0, sticky="w", pady=S(2))
        cmb_g = ttk.Combobox(form, textvariable=self.var_grid_choice,
                             values=[lbl for lbl, _ in GRID_CHOICES],
                             state="readonly", font=self._f_ui_sm)
        cmb_g.grid(row=1, column=1, sticky="ew", padx=(S(8), 0), pady=S(2))
        cmb_g.bind("<<ComboboxSelected>>", lambda _e: self._sync_calib_opts())

        tk.Label(form, text="DP 窗口", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm).grid(row=2, column=0, sticky="w", pady=S(2))
        ttk.Checkbutton(form, text="裁为 256 px 居中窗口", variable=self.var_clamp_dp,
                        command=self._sync_calib_opts).grid(row=2, column=1, sticky="w", padx=(S(8), 0), pady=S(2))

        tk.Label(form, text="输出 JSON", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm).grid(row=3, column=0, sticky="w", pady=S(2))
        prow = tk.Frame(form, bg=C_PANEL)
        prow.grid(row=3, column=1, sticky="ew", padx=(S(8), 0), pady=S(2))
        ttk.Entry(prow, textvariable=self.var_params, font=self._f_mono).pack(side="left", fill="x", expand=True, padx=(0, S(4)))
        ttk.Button(prow, text="浏览", command=self.browse_params).pack(side="left")

        cta = tk.Frame(pad, bg=C_PANEL)
        cta.pack(fill="x", pady=(S(2), S(8)))
        self.btn_calib_run = ttk.Button(cta, text="标定并下发 FPGA (C)", style="Accent.TButton",
                                        command=lambda: self.run_calibration(True))
        self.btn_calib_run.pack(side="left", fill="x", expand=True, padx=(0, S(6)))
        ttk.Button(cta, text="仅计算", command=lambda: self.run_calibration(False)).pack(side="left")

        self.gate_box = tk.Frame(pad, bg=C_SURF, padx=S(10), pady=S(8), highlightbackground=C_LINE, highlightthickness=1)
        self.gate_box.pack(fill="x", pady=(0, S(10)))
        self.lbl_gate_head = tk.Label(self.gate_box, text="等待采集左右单目图像后运行标定。", bg=C_SURF, fg=C_FG,
                                      font=self._f_ui_bold, anchor="w", wraplength=S(365), justify="left")
        self.lbl_gate_head.pack(fill="x", pady=(0, S(3)))
        self.lbl_gate_detail = tk.Label(self.gate_box, text="行对齐误差: --   |   重叠: --\n滑窗: -- / 32   |   缓存门禁: --",
                                        bg=C_SURF, fg=C_MUTED, font=self._f_mono, anchor="w", justify="left")
        self.lbl_gate_detail.pack(fill="x")

        tk.Frame(pad, bg=C_LINE, height=1).pack(fill="x", pady=(0, S(8)))
        tk.Label(pad, text="3. 已有 JSON 校验与热更新（光学 / 串口）", bg=C_PANEL, fg=C_FG,
                 font=self._f_ui_bold).pack(anchor="w", pady=(0, S(6)))
        com_row = tk.Frame(pad, bg=C_PANEL)
        com_row.pack(fill="x", pady=(0, S(5)))
        tk.Label(com_row, text="串口", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm).pack(side="left", padx=(0, S(6)))
        self.cmb_com = ttk.Combobox(com_row, textvariable=self.var_com, width=16, font=self._f_mono)
        self.cmb_com.pack(side="left", fill="x", expand=True, padx=(0, S(4)))
        self.cmb_com.bind("<<ComboboxSelected>>", lambda _e: self._on_com_selected())
        self.cmb_com.bind("<FocusOut>", lambda _e: self._on_com_selected())
        ttk.Button(com_row, text="刷新", width=5, command=self._refresh_ports).pack(side="left")

        urow = tk.Frame(pad, bg=C_PANEL)
        urow.pack(fill="x", pady=(0, S(5)))
        ttk.Button(urow, text="校验门禁", command=self.inspect_params).pack(side="left", fill="x", expand=True, padx=(0, S(4)))
        b_opt_cal = ttk.Button(urow, text="光学下发", style="Accent.TButton", command=self.opt_push_calib_now)
        b_opt_cal.pack(side="left", fill="x", expand=True, padx=(0, S(4)))
        self._opt_action_widgets.append(b_opt_cal)
        ttk.Button(urow, text="UART (U)", command=self.push_uart_now).pack(side="left", fill="x", expand=True)
        self.lbl_uart_msg = tk.Label(pad, text="视频底板推荐光学闭环下发；旧底板支持 UART 115200 (21 包 168 B)",
                                     bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm, anchor="w", wraplength=S(405), justify="left")
        self.lbl_uart_msg.pack(fill="x")

    def _build_logs_tab(self, parent):
        S = self.S
        pad = tk.Frame(parent, bg=C_PANEL)
        pad.pack(fill="both", expand=True, padx=S(10), pady=S(10))

        head = tk.Frame(pad, bg=C_PANEL)
        head.pack(fill="x", pady=(0, S(6)))
        tk.Label(head, text="截图与输出目录", bg=C_PANEL, fg=C_FG,
                 font=self._f_ui_bold).pack(side="left")
        ttk.Button(head, text="打开目录", command=self.open_capture_dir).pack(side="right")

        drow = tk.Frame(pad, bg=C_PANEL)
        drow.pack(fill="x", pady=(0, S(12)))
        ttk.Entry(drow, textvariable=self.var_capture_dir, font=self._f_mono).pack(side="left", fill="x", expand=True, padx=(0, S(4)))
        ttk.Button(drow, text="选择", command=self.browse_capture_dir).pack(side="left")

        tk.Label(pad, text="运行事件日志", bg=C_PANEL, fg=C_FG,
                 font=self._f_ui_bold).pack(anchor="w", pady=(0, S(6)))
        log_wrap = tk.Frame(pad, bg=C_LINE, padx=1, pady=1)
        log_wrap.pack(fill="both", expand=True, pady=(0, S(10)))
        self.txt_log = tk.Text(log_wrap, bg="#0a1017", fg=C_FG, font=self._f_mono,
                               wrap="word", state="disabled", relief="flat", padx=S(8), pady=S(6))
        self.txt_log.pack(fill="both", expand=True)
        self.txt_log.tag_configure("ok", foreground=C_OK)
        self.txt_log.tag_configure("warn", foreground=C_WARN)
        self.txt_log.tag_configure("error", foreground=C_DANGER)
        self.txt_log.tag_configure("info", foreground=C_FG)
        self.txt_log.tag_configure("ts", foreground=C_MUTED)

        tk.Label(pad, text="快捷键: P 光学PING | O 含OSD全画面 | Space 冻结 | S 截图 | 1/2 采左右目 | C 标定 | ,/. 移接缝 | T 秒表 | R 重置",
                 bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm, wraplength=S(410), justify="left").pack(anchor="w")

    def _bind_shortcuts(self):
        def guard(fn):
            def _wrapped(event):
                if isinstance(event.widget, (tk.Entry, ttk.Entry, ttk.Combobox, tk.Text)):
                    return
                fn()
            return _wrapped

        self.root.bind("<space>", guard(self._toggle_freeze_key))
        self.root.bind("p", guard(self.opt_ping_now))
        self.root.bind("P", guard(self.opt_ping_now))
        self.root.bind("o", guard(self._toggle_osd_key))
        self.root.bind("O", guard(self._toggle_osd_key))
        self.root.bind("s", guard(self.save_screenshot))
        self.root.bind("S", guard(self.save_screenshot))
        self.root.bind("1", guard(lambda: (self.notebook.select(self.tab_calib), self.capture_eye("left"))))
        self.root.bind("2", guard(lambda: (self.notebook.select(self.tab_calib), self.capture_eye("right"))))
        self.root.bind("c", guard(lambda: (self.notebook.select(self.tab_calib), self.run_calibration(True))))
        self.root.bind("C", guard(lambda: (self.notebook.select(self.tab_calib), self.run_calibration(True))))
        self.root.bind("u", guard(lambda: (self.notebook.select(self.tab_calib), self.push_uart_now())))
        self.root.bind("U", guard(lambda: (self.notebook.select(self.tab_calib), self.push_uart_now())))
        self.root.bind("t", guard(self.toggle_stopwatch))
        self.root.bind("T", guard(self.toggle_stopwatch))
        self.root.bind("r", guard(self.reset_counters))
        self.root.bind("R", guard(self.reset_counters))
        self.root.bind("h", guard(self._toggle_hud_key))
        self.root.bind("H", guard(self._toggle_hud_key))
        self.root.bind(",", guard(lambda: self.set_seam_x(self.var_seam_x.get() - 8)))
        self.root.bind(".", guard(lambda: self.set_seam_x(self.var_seam_x.get() + 8)))
        self.root.bind("[", guard(lambda: self.set_seam_x(self.var_seam_x.get() - 8)))
        self.root.bind("]", guard(lambda: self.set_seam_x(self.var_seam_x.get() + 8)))

    def _toggle_osd_key(self):
        self.var_show_osd.set(not self.var_show_osd.get())
        self._sync_flags()

    def _toggle_freeze_key(self):
        self.var_freeze.set(not self.var_freeze.get())
        self._sync_flags()

    def _toggle_hud_key(self):
        self.var_hud.set(not self.var_hud.get())
        self._sync_flags()

    def _mark_redraw(self):
        self._force_redraw = True

    def _sync_flags(self):
        with self.session._lock:
            self.session.show_full_osd = bool(self.var_show_osd.get())
            self.session.show_hud = bool(self.var_hud.get())
            self.session.blind_enabled = bool(self.var_blind.get())
            self.session.beep_enabled = bool(self.var_beep.get())
            self.session.frozen = bool(self.var_freeze.get())
        self._force_redraw = True

    def _sync_calib_opts(self):
        selected_label = self.var_grid_choice.get()
        grid_val = dict(GRID_CHOICES).get(selected_label, None)
        with self.session._lock:
            self.session.calib_method = self.var_method.get()
            self.session.calib_grid = grid_val
            self.session.clamp_dp_window = bool(self.var_clamp_dp.get())
            self.session.params_path = self.var_params.get().strip()

    def _refresh_ports(self):
        ports = list_serial_ports()
        vals = [f"{dev} - {desc[:18]}" if desc != dev else dev for dev, desc in ports]
        self.cmb_com["values"] = vals
        if self.session.com_port:
            self.var_com.set(self.session.com_port)
        elif vals and not self.var_com.get():
            self.var_com.set(ports[0][0])
            self._on_com_selected()

    def _on_com_selected(self):
        raw = self.var_com.get().strip()
        dev = raw.split(" - ", 1)[0].strip() if raw else ""
        with self.session._lock:
            self.session.com_port = dev

    def _current_source_mode(self):
        return dict(SOURCE_MODE_CHOICES).get(self.var_source.get(), "capture")

    def _current_crop_mode(self):
        return dict(CAPTURE_CROP_CHOICES).get(self.var_cap_crop.get(), "hdmi_band")

    def _apply_source_bar(self):
        mode = self._current_source_mode()
        self._cap_bar.pack_forget()
        self._udp_bar.pack_forget()
        if mode == "udp":
            self._udp_bar.pack(side="left")
        else:
            self._cap_bar.pack(side="left")

    def _on_source_changed(self):
        mode = self._current_source_mode()
        with self.session._lock:
            self.session.source_mode = mode
        self._apply_source_bar()
        self._force_redraw = True
        self.var_status.set("已切换输入源: USB HDMI 采集卡" if mode == "capture" else "已切换输入源: UDP 6102 图像流")

    def _on_crop_changed(self):
        cmode = self._current_crop_mode()
        with self.session._lock:
            self.session.capture_crop_mode = cmode
        self.var_status.set("采集裁切模式: HDMI 1024×600 裁切 48..527" if cmode == "hdmi_band" else "采集裁切模式: 全帧缩放到 1024×480")

    def toggle_capture(self):
        if self.session.telemetry()["capturing"]:
            self.session.stop_capture()
            self.var_status.set("已停止 HDMI 采集卡。")
        else:
            try:
                idx = int(self.var_cap_idx.get().strip() or "0")
            except ValueError:
                self.var_status.set("采集卡设备编号需为非负整数 (0..5)。")
                return
            ok, msg = self.session.start_capture(device_index=idx, crop_mode=self._current_crop_mode())
            self.var_status.set(f"HDMI 采集卡 #{idx} 运行中" if ok else msg)
        self._force_redraw = True

    def toggle_listen(self):
        if self.session.telemetry()["listening"]:
            self.session.stop_listening()
            self.var_status.set("已停止 UDP 监听。")
        else:
            step = 1 if "1" in self.var_step.get() else 2
            ok, msg = self.session.start_listening(bind=self.var_bind.get().strip(), frame_step=step)
            self.var_status.set(f"正在监听 UDP {self.session.udp_port}" if ok else f"监听失败: {msg}")
        self._force_redraw = True

    def toggle_demo(self):
        if self.session.telemetry()["demo_running"]:
            self.session.stop_demo()
            self.var_status.set("已关闭内置模拟流。")
        else:
            ok, msg = self.session.start_demo("panorama")
            self.var_status.set("内置 UDP 6102 模拟流运行中" if ok else f"模拟流启动失败: {msg}")
        self._force_redraw = True

    def _set_demo_scene(self, mode):
        self.session.set_demo_scene(mode)
        self.var_status.set(f"模拟流已切换为场景: {mode}")

    def _inject_fault(self, kind):
        self.session.trigger_demo_fault(kind)
        self.var_status.set("已注入板卡低 ID 复位，观察自动恢复" if kind == "reboot_low" else "已注入模拟丢帧")

    def reset_counters(self):
        self.session.reset_counters()
        self.var_status.set("统计计数区间已重置。")

    def set_seam_x(self, val):
        sx = max(1, min(1023, int(val)))
        self.var_seam_x.set(sx)
        with self.session._lock:
            self.session.seam_x = sx
        if hasattr(self, "lbl_seam_x"):
            self.lbl_seam_x.configure(text=f"x = {sx}")
        self._force_redraw = True

    def _on_canvas_seam(self, event):
        ox, oy, dw, dh = self._video_rect
        if dw <= 1:
            return
        sx = int(round((event.x - ox) / dw * 1023.0))
        self.set_seam_x(sx)

    def save_screenshot(self):
        with self.session._lock:
            self.session.capture_dir = self.var_capture_dir.get().strip() or self.session.capture_dir
        ok, msg, _ = self.session.save_screenshot()
        self.var_status.set(msg)

    def choose_evidence(self):
        selected = filedialog.askopenfilename(title="同场景测量证据", filetypes=[("JSON", "*.json")])
        if selected:
            self.evidence_file = selected
            self.var_status.set(f"测量证据 {Path(selected).name}")

    def export_acceptance(self):
        self._sync_calib_opts()
        mode = ("unknown", "panorama", "debug", "left", "right")[self.report_view.current()]
        with self.session._lock:
            self.session.capture_dir = self.var_capture_dir.get().strip() or self.session.capture_dir
        try:
            paths = self.session.export_acceptance(mode, self.evidence_file)
            self.var_status.set(f"已导出 {paths[0]} 和 {paths[1].name}")
        except (OSError, ValueError, KeyError, TypeError) as exc:
            self.var_status.set(f"导出失败 {exc}")

    def _render_thumb(self, side, bgr):
        canvas = self.thumb_l if side == "left" else self.thumb_r
        cw = max(160, canvas.winfo_width() if canvas.winfo_width() > 20 else self.S(180))
        ch = max(100, canvas.winfo_height() if canvas.winfo_height() > 20 else self.S(108))
        rgb = cv2.cvtColor(cv2.resize(bgr, (cw, ch), interpolation=cv2.INTER_AREA), cv2.COLOR_BGR2RGB)
        photo = ImageTk.PhotoImage(Image.fromarray(rgb))
        if side == "left":
            self._photo_left = photo
        else:
            self._photo_right = photo
        canvas.delete("all")
        canvas.create_image(0, 0, anchor="nw", image=photo)
        canvas.configure(highlightbackground=C_OK)

    def _draw_empty_thumb(self, side):
        canvas = self.thumb_l if side == "left" else self.thumb_r
        canvas.delete("all")
        cw = self.S(180)
        ch = self.S(108)
        label = "左目 640×480" if side == "left" else "右目 640×480"
        canvas.create_text(cw // 2, int(ch * 0.42), text=label, fill=C_MUTED, font=self._f_ui_bold)
        canvas.create_text(cw // 2, int(ch * 0.65), text="尚未采集", fill="#5b6d80", font=self._f_ui_sm)

    def capture_eye(self, side):
        ok, msg, crop = self.session.capture_calib_eye(side)
        self.var_status.set(msg)
        if ok and crop is not None:
            self._render_thumb(side, crop)

    def load_eye_file(self, side):
        chosen = filedialog.askopenfilename(
            parent=self.root, initialdir=self.var_capture_dir.get() or ".",
            title="选择 640×480 单目标定图",
            filetypes=[("图像文件", "*.png;*.bmp;*.jpg;*.jpeg"), ("所有文件", "*.*")],
        )
        if not chosen:
            return
        ok, msg, crop = self.session.capture_calib_eye(side, from_file=chosen)
        self.var_status.set(msg)
        if ok and crop is not None:
            self._render_thumb(side, crop)

    def browse_params(self):
        chosen = filedialog.askopenfilename(
            parent=self.root, initialdir=self.var_capture_dir.get() or ".",
            title="选择标定参数 JSON",
            filetypes=[("JSON 标定文件", "*.json"), ("所有文件", "*.*")],
        )
        if chosen:
            self.var_params.set(chosen)
            self._sync_calib_opts()
            self.inspect_params()

    def browse_capture_dir(self):
        chosen = filedialog.askdirectory(
            parent=self.root, initialdir=self.var_capture_dir.get() or ".",
            title="选择截图与标定保存目录",
        )
        if chosen:
            self.var_capture_dir.set(chosen)
            with self.session._lock:
                self.session.capture_dir = chosen
            self.var_status.set(f"输出目录已设为: {chosen}")

    def open_capture_dir(self):
        target = Path(self.var_capture_dir.get().strip() or ".")
        target.mkdir(parents=True, exist_ok=True)
        if sys.platform == "win32":
            os.startfile(str(target))

    def _update_gate_box(self, headline, detail, state="neutral"):
        bg, border, fg = C_SURF, C_LINE, C_FG
        if state == "pass":
            bg, border, fg = C_OK_BG, C_OK, "#9bf4c6"
        elif state == "blocked":
            bg, border, fg = C_DANGER_BG, C_DANGER, "#ffb2b6"
        elif state == "warn":
            bg, border, fg = C_WARN_BG, C_WARN, "#f7d47c"
        self.gate_box.configure(bg=bg, highlightbackground=border)
        self.lbl_gate_head.configure(text=headline, bg=bg, fg=fg)
        self.lbl_gate_detail.configure(text=detail, bg=bg, fg=C_FG if state != "neutral" else C_MUTED)

    def run_calibration(self, push_uart=True):
        self._sync_calib_opts()
        self._on_com_selected()
        self.btn_calib_run.configure(state="disabled", text="标定计算中...")

        def _job():
            ok, msg, res = self.session.run_calibration(push_uart=push_uart)

            def _done():
                if self._closing:
                    return
                self.btn_calib_run.configure(state="normal", text="标定并下发 FPGA (C)")
                self.var_status.set(msg)
                if res:
                    self.var_params.set(res["path"])
                    safe = res["safe_for_uart"]
                    ov = f"{res['ov_x_start']}..{res['ov_x_end']}"
                    grid_txt = f" {res['chessboard_grid'][0]}×{res['chessboard_grid'][1]}" if res.get("chessboard_grid") else ""
                    detail = (f"算法: {str(res['method']).upper()}{grid_txt} (内点 {res['inliers']}) | 误差: {res['max_row_error_px']:.3f} px\n"
                              f"重叠 {ov} | 滑窗 {res['required_source_rows']}/32 | 缺页 {res['cache_miss_pixels']} px | "
                              f"中行覆盖 {res['covered_mid_columns']}/{res['panorama_width']}")
                    self._update_gate_box(msg, detail, "pass" if safe else "blocked")
                    self.set_seam_x(self.session.seam_x)
                else:
                    self._update_gate_box(msg, "请确认左右目图像已采集且存在足够纹理/棋盘格角点。", "warn")

            self.root.after(0, _done)

        threading.Thread(target=_job, name="CalibWorker", daemon=True).start()

    def inspect_params(self):
        p = self.var_params.get().strip()
        if not p:
            self.var_status.set("请先选择标定 JSON 文件。")
            return
        try:
            info = inspect_params_file(p)
        except Exception as exc:
            self._update_gate_box(f"文件读取失败: {exc}", "--", "blocked")
            return
        ov = f"{info['ov_x_start']}..{info['ov_x_end']}" if info["ov_x_start"] is not None else "--"
        err = f"{info['max_row_error_px']:.3f} px" if info["max_row_error_px"] is not None else "--"
        grid_txt = f" {info['chessboard_grid'][0]}×{info['chessboard_grid'][1]}" if info.get("chessboard_grid") else ""
        detail = (f"算法: {str(info['method']).upper()}{grid_txt} (内点 {info['inliers']}) | 误差: {err}\n"
                  f"重叠 {ov} | 滑窗 {info['required_source_rows']}/32 | 缺页 {info['cache_miss_pixels']} px | "
                  f"中行覆盖 {info['covered_mid_columns']}/{info['panorama_width']}")
        if info["safe_for_uart"]:
            head = "标定下发门禁通过。"
        else:
            reasons = (info.get("quality_reason"), info.get("video_window_reason"))
            detail_reason = " / ".join(r for r in reasons if r and r != "OK")
            head = "下发已拦截：" + (detail_reason or "请检查缓存与视野覆盖。")
        self._update_gate_box(head, detail, "pass" if info["safe_for_uart"] else "blocked")
        self.var_status.set(head)

    def push_uart_now(self):
        self._on_com_selected()
        ok, msg = self.session.push_uart_params(params_path=self.var_params.get().strip(),
                                                com_port=self.session.com_port)
        self.lbl_uart_msg.configure(text=msg, fg=C_OK if ok else C_DANGER)
        self.var_status.set(msg)

    def toggle_stopwatch(self):
        if self._stopwatch is not None and self._stopwatch.winfo_exists():
            self._stopwatch.close()
        else:
            self._stopwatch = LatencyStopwatchWindow(
                self.root, on_close=lambda: setattr(self, "_stopwatch", None), scale=self._scale
            )

    # ------------------------------------------------------------------
    # Optical Closed-Loop Control Handlers (in-process zero-contention)
    # ------------------------------------------------------------------
    def _refresh_opt_monitors(self, select_index=None):
        mons = self._opt_overlay.refresh_monitors()
        labels = [
            f"显示器 {m['index']}: {m['width']}×{m['height']}" + (" [主]" if m.get("primary") else " [外接/HDMI]")
            for m in mons
        ]
        self.cmb_opt_mon["values"] = labels
        if select_index is None:
            idx = self._opt_overlay.monitor_index
        elif int(select_index) < 0:
            idx = next((m["index"] for m in mons if not m.get("primary")), 0)
        else:
            idx = int(select_index)
        idx = max(0, min(len(labels) - 1, idx))
        self._opt_overlay.set_monitor_index(idx)
        self.var_opt_monitor.set(labels[idx])

    def _on_opt_monitor_changed(self):
        sel = self.cmb_opt_mon.current()
        if sel >= 0:
            self._opt_overlay.set_monitor_index(sel)
            self.var_status.set(f"光学发卡目标屏幕: {self.var_opt_monitor.get()}")

    def _get_opt_scale(self):
        try:
            v = float(self.var_opt_scale.get().strip())
        except ValueError:
            v = 0.85
        v = max(0.35, min(0.96, v))
        self.var_opt_scale.set(f"{v:.2f}")
        return v

    def _set_opt_busy_ui(self, busy: bool):
        state = "disabled" if busy else "normal"
        for w in self._opt_action_widgets:
            try:
                w.configure(state=state)
            except Exception:
                pass

    def _on_opt_cancel(self):
        self._opt_cancel.set()
        try:
            self._opt_overlay.dispatch("hide")
        except Exception:
            pass
        self.lbl_opt_result.configure(text="已中断当前光学发卡并收起窗口。", fg=C_WARN)
        self.var_status.set("已中断光学发卡。")

    def _format_slots_text(self, slots: dict) -> str:
        if not slots:
            return "尚未执行全量回读。点击「读全量遥测」可依次读取状态/帧率/WB/植被/自标定/SCCB。"
        lines = []
        order = (0x00, 0x05, 0x03, 0x04, 0x01, 0x02, 0x30, 0x22, 0xFF)
        seen = set()
        for sid in order:
            if sid in slots:
                seen.add(sid)
                d = slots[sid]
                slot_name = d.get("slot", f"0x{sid:02x}")
                pairs = ", ".join(f"{k}={v}" for k, v in d.items() if k != "slot")
                lines.append(f"[0x{sid:02x} {slot_name}] {pairs}")
        for sid, d in sorted(slots.items()):
            if sid in seen:
                continue
            slot_name = d.get("slot", f"0x{sid:02x}")
            pairs = ", ".join(f"{k}={v}" for k, v in d.items() if k != "slot")
            lines.append(f"[0x{sid:02x} {slot_name}] {pairs}")
        return "\n".join(lines)

    def _update_opt_slots_box(self, slots: dict):
        txt = self._format_slots_text(slots)
        self.txt_opt_slots.configure(state="normal")
        self.txt_opt_slots.delete("1.0", "end")
        self.txt_opt_slots.insert("end", txt)
        self.txt_opt_slots.configure(state="disabled")

    def _run_opt_worker(self, title: str, fn, on_success=None):
        if self.session.telemetry()["opt_busy"]:
            self.lbl_opt_result.configure(text="另一条光学任务正在执行，请稍候或点击「取消/收卡」。", fg=C_WARN)
            return
        self._opt_cancel.clear()
        self._set_opt_busy_ui(True)
        self.lbl_opt_result.configure(text=f"正在执行：{title}（Esc 或右键可中断）...", fg=C_ACCENT)
        self.var_status.set(f"光学闭环：{title}...")

        def _job():
            try:
                res = fn()
            except Exception as exc:
                err_msg = str(exc)

                def _fail():
                    if self._closing:
                        return
                    self._set_opt_busy_ui(False)
                    self.lbl_opt_result.configure(text=f"{title} 失败：{err_msg}", fg=C_DANGER)
                    self.var_status.set(f"光学闭环失败：{err_msg}")
                    self.session._log(f"光学闭环 {title} 失败: {err_msg}", "error")

                self.root.after(0, _fail)
                return

            def _done():
                if self._closing:
                    return
                self._set_opt_busy_ui(False)
                if on_success:
                    on_success(res)

            self.root.after(0, _done)

        threading.Thread(target=_job, name="OptCtrlWorker", daemon=True).start()

    def opt_ping_now(self):
        scale = self._get_opt_scale()

        def _do():
            return self.session.opt_ping(
                self._opt_overlay.dispatch, card_scale=scale, cancel_event=self._opt_cancel
            )

        def _ok(res):
            matched = res.get("cookie_matched", False)
            msg = (f"PING {'PASS' if (res['ok'] and matched) else 'MISMATCH'} | "
                   f"RTT {res['rtt_ms']:.1f} ms (第 {res['attempt']} 次) | "
                   f"seq={res['seq']} cookie=0x{res['cookie']:08x} contrast={res['contrast']}")
            self.lbl_opt_result.configure(text=msg, fg=C_OK if (res["ok"] and matched) else C_WARN)
            self.var_status.set(msg)
            self.session._log(msg, "ok" if (res["ok"] and matched) else "warn")

        self._run_opt_worker("光学 NOP_PING", _do, _ok)

    def opt_read_all_now(self):
        scale = self._get_opt_scale()
        slots = [0x00, 0x05, 0x03, 0x04, 0x01, 0x02, 0x30, 0x22, 0x00]

        def _do():
            return self.session.opt_read_slots(
                self._opt_overlay.dispatch, slots, card_scale=scale, cancel_event=self._opt_cancel
            )

        def _ok(res):
            t = self.session.telemetry()
            self._update_opt_slots_box(t["opt_slots"])
            msg = f"已光学回读 {len(res)} 组片上遥测槽并切回状态槽 0x00。"
            self.lbl_opt_result.configure(text=msg, fg=C_OK)
            self.var_status.set(msg)
            self.session._log(msg, "ok")

        self._run_opt_worker("读取全量遥测", _do, _ok)

    def opt_quick_view(self, view_id: int):
        self.var_opt_view.set(int(view_id))
        self.opt_apply_hmi_now(label=f"切换 VIEW {view_id}")

    def opt_quick_blend(self, blend_id: int):
        self.var_opt_blend.set(int(blend_id))
        self.opt_apply_hmi_now(label=f"切换 BLEND {blend_id}")

    def opt_apply_hmi_now(self, label="应用 HMI 接管"):
        scale = self._get_opt_scale()
        word = opt_ctrl.build_hmi_override_word(
            view=self.var_opt_view.get(),
            blend=self.var_opt_blend.get(),
            color=1 if self.var_opt_color.get() else 0,
            dp=1 if self.var_opt_dp.get() else 0,
            osd=1 if self.var_opt_osd.get() else 0,
            ovr_en=1,
        )

        def _do():
            return self.session.opt_send_command(
                self._opt_overlay.dispatch, 0x30, word, card_scale=scale, cancel_event=self._opt_cancel
            )

        def _ok(res):
            msg = f"{label} {'OK' if res['ok'] else res['status']} | RTT {res['rtt_ms']:.1f} ms | seq={res['seq']} (0x{word:02x})"
            self.lbl_opt_result.configure(text=msg, fg=C_OK if res["ok"] else C_WARN)
            self.var_status.set(msg)
            self.session._log(msg, "ok" if res["ok"] else "warn")

        self._run_opt_worker(label, _do, _ok)

    def opt_release_hmi_now(self):
        scale = self._get_opt_scale()

        def _do():
            return self.session.opt_send_command(
                self._opt_overlay.dispatch, 0x30, 0, card_scale=scale, cancel_event=self._opt_cancel
            )

        def _ok(res):
            msg = f"已归还物理按键 | RTT {res['rtt_ms']:.1f} ms | seq={res['seq']} status={res['status']}"
            self.lbl_opt_result.configure(text=msg, fg=C_OK if res["ok"] else C_WARN)
            self.var_status.set(msg)
            self.session._log(msg, "ok" if res["ok"] else "warn")

        self._run_opt_worker("归还物理按键", _do, _ok)

    def opt_action_now(self, action_key: str, label: str):
        code = opt_ctrl.ACTION_MAP[action_key]
        scale = self._get_opt_scale()

        def _do():
            return self.session.opt_send_command(
                self._opt_overlay.dispatch, 0x31, code, card_scale=scale, cancel_event=self._opt_cancel
            )

        def _ok(res):
            msg = f"动作「{label}」{res['status']} | RTT {res['rtt_ms']:.1f} ms | seq={res['seq']}"
            self.lbl_opt_result.configure(text=msg, fg=C_OK if res["ok"] else C_WARN)
            self.var_status.set(msg)
            self.session._log(msg, "ok" if res["ok"] else "warn")

        self._run_opt_worker(f"动作 {label}", _do, _ok)

    def opt_capture_pair_now(self):
        scale = self._get_opt_scale()

        def _progress(msg):
            self.root.after(0, lambda m=msg: self.lbl_opt_result.configure(text=m, fg=C_ACCENT))

        def _do():
            return self.session.opt_capture_pair(
                self._opt_overlay.dispatch, settle_s=0.45, card_scale=scale,
                cancel_event=self._opt_cancel, progress_cb=_progress,
            )

        def _ok(crops):
            if "left" in crops:
                self._render_thumb("left", crops["left"])
            if "right" in crops:
                self._render_thumb("right", crops["right"])
            msg = "光学采左右目 640×480 完成并已恢复全景，可切至「标定 & 刷参」计算矩阵。"
            self.lbl_opt_result.configure(text=msg, fg=C_OK)
            self.var_status.set(msg)
            self.session._log(msg, "ok")

        self._run_opt_worker("光学采左/右目", _do, _ok)

    def opt_push_calib_now(self):
        p = self.var_params.get().strip()
        if not p:
            self.lbl_opt_result.configure(text="请先在「标定 & 刷参」中选择或生成标定 JSON。", fg=C_WARN)
            self.var_status.set("未选择标定 JSON 文件。")
            return
        scale = self._get_opt_scale()

        def _progress(step, total, note):
            self.root.after(0, lambda s=step, t=total, n=note: self.lbl_opt_result.configure(
                text=f"光学下发标定进度 {s}/{t}：{n}...", fg=C_ACCENT))

        def _do():
            return self.session.opt_push_calib(
                self._opt_overlay.dispatch, params_path=p, card_scale=scale,
                cancel_event=self._opt_cancel, progress_cb=_progress,
            )

        def _ok(res):
            msg = f"光学下发标定成功 ({res['elapsed_s']}s, 19/19 活寄存器回读一致, ov={res['ov_x_start']}..{res['ov_x_end']})"
            self.lbl_opt_result.configure(text=msg, fg=C_OK)
            self.lbl_uart_msg.configure(text=msg, fg=C_OK)
            self.var_status.set(msg)

        self._run_opt_worker("光学下发标定矩阵", _do, _ok)

    def opt_write_wb_now(self):
        spec = f"{self.var_opt_wb_r.get().strip()}:{self.var_opt_wb_b.get().strip()}"
        try:
            word = opt_ctrl.parse_wb_spec(spec)
        except Exception as exc:
            self.lbl_opt_result.configure(text=f"WB 参数无效：{exc}", fg=C_DANGER)
            return
        scale = self._get_opt_scale()

        def _do():
            return self.session.opt_send_command(
                self._opt_overlay.dispatch, 0x41, word, card_scale=scale, cancel_event=self._opt_cancel
            )

        def _ok(res):
            msg = f"写手动 WB ({spec}) -> {res['status']} | RTT {res['rtt_ms']:.1f} ms | seq={res['seq']}"
            self.lbl_opt_result.configure(text=msg, fg=C_OK if res["ok"] else C_DANGER)
            self.var_status.set(msg)
            self.session._log(msg, "ok" if res["ok"] else "error")

        self._run_opt_worker(f"写手动 WB {spec}", _do, _ok)

    def opt_write_sccb_now(self):
        spec = f"{self.var_opt_sccb_tgt.get().strip()}:{self.var_opt_sccb_reg.get().strip()}:{self.var_opt_sccb_val.get().strip()}"
        try:
            word = opt_ctrl.parse_sccb_spec(spec)
        except Exception as exc:
            self.lbl_opt_result.configure(text=f"SCCB 参数无效：{exc}", fg=C_DANGER)
            return
        scale = self._get_opt_scale()

        def _do():
            return self.session.opt_send_command(
                self._opt_overlay.dispatch, 0x40, word, card_scale=scale, cancel_event=self._opt_cancel
            )

        def _ok(res):
            msg = f"写 SCCB ({spec}) -> {res['status']} | RTT {res['rtt_ms']:.1f} ms | seq={res['seq']}"
            self.lbl_opt_result.configure(text=msg, fg=C_OK if res["ok"] else C_DANGER)
            self.var_status.set(msg)
            self.session._log(msg, "ok" if res["ok"] else "error")

        self._run_opt_worker(f"写 SCCB {spec}", _do, _ok)

    def opt_write_veg_now(self, disable=False):
        spec = "off" if disable else f"{self.var_opt_veg_exg.get().strip()}:{self.var_opt_veg_min.get().strip()}:{self.var_opt_veg_max.get().strip()}"
        try:
            word = opt_ctrl.parse_veg_spec(spec)
        except Exception as exc:
            self.lbl_opt_result.configure(text=f"植被门限无效：{exc}", fg=C_DANGER)
            return
        scale = self._get_opt_scale()

        def _do():
            return self.session.opt_send_command(
                self._opt_overlay.dispatch, 0x50, word, card_scale=scale, cancel_event=self._opt_cancel
            )

        def _ok(res):
            msg = f"植被门限 ({spec}) -> {res['status']} | RTT {res['rtt_ms']:.1f} ms | seq={res['seq']}"
            self.lbl_opt_result.configure(text=msg, fg=C_OK if res["ok"] else C_DANGER)
            self.var_status.set(msg)
            self.session._log(msg, "ok" if res["ok"] else "error")

        self._run_opt_worker(f"植被门限 {spec}", _do, _ok)

    def schedule_live_opt_test(self, out_json_path: str, screenshot_path: str = ""):
        """Run a non-destructive live hardware optical closed-loop verification after GUI opens."""
        def _job():
            report = {"started_at": datetime.now().isoformat(), "steps": {}, "ok": False}
            try:
                deadline = time.monotonic() + 8.0
                while time.monotonic() < deadline and not self._closing:
                    t = self.session.telemetry()
                    if t["capturing"] and t["opt_locked"]:
                        break
                    time.sleep(0.1)
                t0 = self.session.telemetry()
                report["initial_telemetry"] = {
                    "capturing": t0["capturing"],
                    "capture_index": t0["capture_index"],
                    "capture_raw_size": t0["capture_raw_size"],
                    "viewport_mode": t0["viewport_mode"],
                    "fps": t0["fps"],
                    "opt_locked": t0["opt_locked"],
                    "opt_telemetry": t0["opt_telemetry"],
                }
                if not t0["opt_locked"]:
                    raise RuntimeError("等待 8s 仍未锁定底栏 64-bit OPT 遥测条。")

                scale = self._get_opt_scale()
                # 1. Optical NOP_PING
                ping_res = self.session.opt_ping(
                    self._opt_overlay.dispatch, card_scale=scale, cancel_event=self._opt_cancel,
                    timeout_s=1.2, retries=3,
                )
                report["steps"]["ping"] = ping_res
                if not (ping_res["ok"] and ping_res["cookie_matched"]):
                    raise RuntimeError(f"PING cookie mismatch: {ping_res}")

                # 2. Read multiple telemetry slots via 0x60
                slots = self.session.opt_read_slots(
                    self._opt_overlay.dispatch, [0x00, 0x05, 0x03, 0x04, 0x30],
                    card_scale=scale, cancel_event=self._opt_cancel, timeout_s=1.2, retries=3,
                )
                report["steps"]["read_slots"] = slots

                # 3. Reversible HMI override round-trip: VIEW 1 -> Release (0x30 data=0)
                w_v1 = opt_ctrl.build_hmi_override_word(view=1, blend=2, color=1, dp=1, osd=1, ovr_en=1)
                v1_res = self.session.opt_send_command(
                    self._opt_overlay.dispatch, 0x30, w_v1, card_scale=scale,
                    cancel_event=self._opt_cancel, timeout_s=1.2, retries=3,
                )
                time.sleep(0.15)
                chk_v1 = self.session.opt_read_slots(
                    self._opt_overlay.dispatch, [0x00], card_scale=scale,
                    cancel_event=self._opt_cancel, timeout_s=1.2, retries=3,
                )
                rel_res = self.session.opt_send_command(
                    self._opt_overlay.dispatch, 0x30, 0, card_scale=scale,
                    cancel_event=self._opt_cancel, timeout_s=1.2, retries=3,
                )
                chk_rel = self.session.opt_read_slots(
                    self._opt_overlay.dispatch, [0x00], card_scale=scale,
                    cancel_event=self._opt_cancel, timeout_s=1.2, retries=3,
                )
                report["steps"]["hmi_roundtrip"] = {
                    "view1_ack": v1_res,
                    "view1_status": chk_v1.get("0x00"),
                    "release_ack": rel_res,
                    "release_status": chk_rel.get("0x00"),
                }
                v1_ok = (v1_res["ok"] and chk_v1.get("0x00", {}).get("view_mode") == 1
                         and chk_v1.get("0x00", {}).get("hmi_ovr") == 1)
                rel_ok = (rel_res["ok"] and chk_rel.get("0x00", {}).get("hmi_ovr") == 0)
                report["ok"] = bool(ping_res["ok"] and ping_res["cookie_matched"] and v1_ok and rel_ok)
            except Exception as exc:
                report["error"] = str(exc)
                report["ok"] = False
            finally:
                try:
                    self._opt_overlay.dispatch("hide")
                except Exception:
                    pass
                report["finished_at"] = datetime.now().isoformat()

                def _finish_ui():
                    if self._closing:
                        return
                    t_end = self.session.telemetry()
                    self._update_opt_slots_box(t_end["opt_slots"])
                    if report["ok"]:
                        rtt = report["steps"]["ping"]["rtt_ms"]
                        msg = f"自动光学闭环自测 PASS | PING RTT {rtt:.1f} ms | 5 槽回读 & VIEW1/释放 均一致"
                        self.lbl_opt_result.configure(text=msg, fg=C_OK)
                        self.var_status.set(msg)
                        self.session._log(msg, "ok")
                    else:
                        msg = f"自动光学闭环自测未通过：{report.get('error', '请检查镜头是否对准屏幕')}"
                        self.lbl_opt_result.configure(text=msg, fg=C_DANGER)
                        self.var_status.set(msg)
                        self.session._log(msg, "error")
                    if screenshot_path:
                        try:
                            self.root.update_idletasks()
                            self.root.update()
                            time.sleep(0.2)
                            self.root.update()
                            report["screenshot_saved"] = capture_window_png(self.root, Path(screenshot_path))
                        except Exception as s_exc:
                            report["screenshot_error"] = str(s_exc)
                    out_p = Path(out_json_path)
                    out_p.parent.mkdir(parents=True, exist_ok=True)
                    out_p.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")

                self.root.after(200, _finish_ui)

        threading.Thread(target=_job, name="OptAutoTestWorker", daemon=True).start()

    def _draw_standby_frame(self):
        c = self.video_canvas
        cw = max(self.S(320), c.winfo_width())
        ch = max(self.S(180), c.winfo_height())
        c.delete("all")
        scale = min(cw / 1024.0, ch / 480.0)
        dw, dh = int(1024 * scale), int(480 * scale)
        ox, oy = (cw - dw) // 2, (ch - dh) // 2
        self._video_rect = (ox, oy, dw, dh)
        c.create_rectangle(ox, oy, ox + dw, oy + dh, fill="#0c1219", outline=C_LINE)
        for i in range(1, 16):
            gx = ox + int(dw * i / 16)
            c.create_line(gx, oy, gx, oy + dh, fill="#15202b")
        for j in range(1, 8):
            gy = oy + int(dh * j / 8)
            c.create_line(ox, gy, ox + dw, gy, fill="#15202b")
        c.create_line(ox + dw // 2, oy, ox + dw // 2, oy + dh, fill="#223648", dash=(4, 4))
        c.create_text(ox + dw // 2, oy + dh // 2 - self.S(16), text="MES50HP  1024 × 480  双目实时全景视口",
                      fill=C_FG, font=self._f_stage)
        t = self.session.telemetry()
        if t["capturing"]:
            sub = f"正在读取 USB HDMI 采集卡 #{t['capture_index']}，等待首帧..."
        elif t["listening"]:
            sub = f"正在监听 UDP {self.session.udp_port}，等待 FPGA 半行图像流..."
        elif self._current_source_mode() == "capture":
            sub = "待机中  ·  点击右上角「打开采集卡」接入视频底板 HDMI-OUT，或开启「内置模拟流」"
        else:
            sub = f"待机中  ·  点击右上角「监听 UDP {self.session.udp_port}」或开启「内置模拟流」"
        c.create_text(ox + dw // 2, oy + dh // 2 + self.S(18), text=sub, fill=C_MUTED, font=self._f_ui)

    def _tick_video(self):
        if self._closing:
            return
        try:
            seq, bgr, boxes, blind_l, blind_r, hud_baked = self.session.get_display_frame()
            show_osd = bool(self.var_show_osd.get()) and not hud_baked
            full_bgr = self.session.get_full_osd_frame()[1] if show_osd else None
            if bgr is None:
                if self._force_redraw:
                    self._draw_standby_frame()
                    self._force_redraw = False
            elif seq != self._last_rendered_seq or self._force_redraw:
                self._last_rendered_seq = seq
                self._force_redraw = False
                c = self.video_canvas
                cw = max(self.S(320), c.winfo_width())
                ch = max(self.S(180), c.winfo_height())
                if full_bgr is not None:
                    src = full_bgr
                    src_w, src_h = 1024, 600
                else:
                    src = bgr
                    src_w, src_h = 1024, 480
                scale = min(cw / float(src_w), ch / float(src_h))
                dw, dh = max(64, int(src_w * scale)), max(30, int(src_h * scale))
                ox, oy = (cw - dw) // 2, (ch - dh) // 2
                self._video_rect = (ox, oy, dw, dh)

                rgb = cv2.cvtColor(src, cv2.COLOR_BGR2RGB)
                if dw != src_w or dh != src_h:
                    rgb = cv2.resize(rgb, (dw, dh), interpolation=cv2.INTER_LINEAR)
                self._photo_video = ImageTk.PhotoImage(Image.fromarray(rgb))
                c.delete("all")
                c.create_image(ox, oy, anchor="nw", image=self._photo_video)
                S = self.S

                # Map active 1024x480 vertical band inside either 1024x600 or 1024x480 canvas
                if src_h == 600:
                    band_y0 = oy + int(48 / 600.0 * dh)
                    band_y1 = oy + int(528 / 600.0 * dh)
                else:
                    band_y0, band_y1 = oy, oy + dh
                band_h = max(1, band_y1 - band_y0)

                if self.var_crop_guide.get():
                    gx0 = ox + int(192 / 1024.0 * dw)
                    gx1 = ox + int(832 / 1024.0 * dw)
                    c.create_rectangle(gx0, band_y0 + 2, gx1, band_y1 - 2, outline=C_WARN, width=2, dash=(7, 5))
                    c.create_rectangle(gx0 + S(4), band_y0 + S(6), gx0 + S(190), band_y0 + S(28), fill="#0b1016", outline=C_WARN)
                    c.create_text(gx0 + S(97), band_y0 + S(17), text="640×480 采图区 [192..831]", fill="#f5d27a",
                                  font=self._f_mono)

                if not hud_baked and self.var_blind.get() and src_h == 480:
                    for bx, by, bw, bh in boxes:
                        x0 = ox + int(bx / 1024.0 * dw)
                        y0 = band_y0 + int(by / 480.0 * band_h)
                        x1 = ox + int((bx + bw) / 1024.0 * dw)
                        y1 = band_y0 + int((by + bh) / 480.0 * band_h)
                        c.create_rectangle(x0, y0, x1, y1, outline="#f5a623", width=max(2, S(2)))
                    if blind_l:
                        c.create_rectangle(ox, band_y0, ox + S(7), band_y1, fill=C_DANGER, outline="")
                        c.create_rectangle(ox + S(12), band_y0 + S(12), ox + S(124), band_y0 + S(38), fill=C_DANGER, outline="")
                        c.create_text(ox + S(68), band_y0 + S(25), text="左盲区入侵", fill="#ffffff", font=self._f_ui_bold)
                    if blind_r:
                        c.create_rectangle(ox + dw - S(7), band_y0, ox + dw, band_y1, fill=C_DANGER, outline="")
                        c.create_rectangle(ox + dw - S(124), band_y0 + S(12), ox + dw - S(12), band_y0 + S(38), fill=C_DANGER, outline="")
                        c.create_text(ox + dw - S(68), band_y0 + S(25), text="右盲区入侵", fill="#ffffff", font=self._f_ui_bold)

                sx = self.var_seam_x.get()
                cx = ox + int(sx / 1023.0 * dw)
                c.create_line(cx, band_y0, cx, band_y1, fill=C_ACCENT, width=max(1, S(1.5)), dash=(6, 4))
                tx = max(ox + S(34), min(ox + dw - S(34), cx))
                c.create_rectangle(tx - S(30), band_y1 - S(26), tx + S(30), band_y1 - S(4), fill="#0b1016", outline=C_ACCENT)
                c.create_text(tx, band_y1 - S(15), text=f"x={sx}", fill="#8ef0fa", font=self._f_mono_bold)
        except Exception as exc:
            self.session._log(f"视频渲染异常: {exc}", "error")
        self._after_video = self.root.after(33, self._tick_video)

    def _draw_sparkline(self, hist):
        c = self.spark_canvas
        c.delete("all")
        if len(hist) < 2:
            return
        w = max(self.S(60), c.winfo_width() if c.winfo_width() > 20 else self.S(96))
        h = max(self.S(24), c.winfo_height() if c.winfo_height() > 12 else self.S(34))
        peak = max(35.0, max(hist))
        pts = []
        for idx, val in enumerate(hist):
            x = 2 + idx * (w - 4) / (len(hist) - 1)
            y = h - 3 - (val / peak) * (h - 6)
            pts.extend((x, y))
        c.create_line(*pts, fill=C_ACCENT, width=max(1, self.S(1.6)), smooth=False)

    def _update_seam_panel(self):
        cw = self.seam_crop_canvas.winfo_width()
        ch = self.seam_crop_canvas.winfo_height()
        if cw < 50:
            cw, ch = self.S(388), self.S(182)
        data = self.session.get_seam_data(crop_w=cw, crop_h=ch)
        if data is None:
            return
        rgb = cv2.cvtColor(data["crop_bgr"], cv2.COLOR_BGR2RGB)
        self._photo_seam = ImageTk.PhotoImage(Image.fromarray(rgb))
        self.seam_crop_canvas.delete("all")
        self.seam_crop_canvas.create_image(0, 0, anchor="nw", image=self._photo_seam)

        self.lbl_seam_jump.configure(text=str(data["mid_jump"]))
        self.lbl_seam_band.configure(text=f"{data['column_max']} / {data['peak_y']}")
        self.lbl_seam_verdict.configure(text="PASS" if data["pass"] else "FAIL",
                                        fg=C_OK if data["pass"] else C_DANGER)

        pc = self.seam_plot_canvas
        pc.delete("all")
        w = pc.winfo_width() if pc.winfo_width() > 50 else self.S(388)
        h = pc.winfo_height() if pc.winfo_height() > 50 else self.S(142)
        for frac in (0.25, 0.5, 0.75):
            gy = int(8 + (h - 16) * frac)
            pc.create_line(0, gy, w, gy, fill="#1b2633")
        n = len(data["y"])
        if n < 2:
            return
        mx = int((data["seam_x"] - data["start_x"]) / (n - 1) * w)
        pc.create_line(mx, 0, mx, h, fill=C_ACCENT, dash=(3, 3))

        for arr, col, width in (
            (data["b"], "#509bfa", 1.2),
            (data["g"], "#41d782", 1.2),
            (data["r"], "#f25f5c", 1.2),
            (data["y"], "#edf3f9", 1.8),
        ):
            pts = []
            for i, v in enumerate(arr):
                pts.extend((i / (n - 1) * w, h - 8 - (v / 255.0) * (h - 16)))
            pc.create_line(*pts, fill=col, width=max(1, self.S(width)))

    def _on_toggle_auto_event(self):
        en = bool(self.var_auto_event.get())
        self.session.set_auto_event_shot(en)
        self.var_status.set(f"状态变化自动事件截图已{'开启' if en else '暂停'}")

    def _tick_telemetry(self):
        if self._closing:
            return
        try:
            self.session.poll_snap_request()
            t = self.session.telemetry()
            if t["capturing"]:
                self.btn_capture.configure(text=f"停止采集卡 #{t['capture_index']}", style="Danger.TButton")
            else:
                self.btn_capture.configure(text="打开采集卡", style="Accent.TButton")
            if t["listening"]:
                self.btn_listen.configure(text=f"停止 UDP {self.session.udp_port}", style="Danger.TButton")
            else:
                self.btn_listen.configure(text=f"监听 UDP {self.session.udp_port}", style="Accent.TButton")
            if t["demo_running"]:
                self.btn_demo.configure(text="关闭模拟流", style="DemoOn.TButton")
                if not self.demo_bar.winfo_ismapped():
                    self.demo_bar.pack(fill="x", after=self._topbar_sep)
                    self.demo_bar_sep.pack(fill="x", after=self.demo_bar)
                for mode, btn in self._demo_scene_btns.items():
                    btn.configure(style="Accent.TButton" if mode == t["demo_scene"] else "TButton")
            else:
                self.btn_demo.configure(text="内置模拟流", style="TButton")
                if self.demo_bar.winfo_ismapped():
                    self.demo_bar.pack_forget()
                    self.demo_bar_sep.pack_forget()

            self.lbl_fps.configure(text=f"{t['fps']:.1f}")
            self._draw_sparkline(t["fps_history"])

            show_capture_stats = (t["active_source"] == "capture") or (
                t["active_source"] == "idle" and t["last_source"] == "capture" and t["capture_frames"] > 0
            )
            opt_t = t["opt_telemetry"]
            opt_locked = bool(t["opt_locked"] and opt_t is not None)
            if show_capture_stats:
                raw_sz = t["capture_raw_size"]
                raw_txt = f"{raw_sz[0]}×{raw_sz[1]}" if raw_sz else "--"
                self.lbl_c1_title.configure(text="HDMI 采集与视口")
                self.lbl_k_complete.configure(text="已采帧数")
                self.lbl_k_partial.configure(text="原始输入")
                self.lbl_k_missing.configure(text="视口 / 丢帧")
                self.lbl_complete.configure(text=str(t["capture_frames"]), fg=C_OK)
                self.lbl_partial.configure(text=raw_txt, fg=C_FG)
                self.lbl_missing.configure(
                    text=f"{t['viewport_mode']} / {t['capture_dropped']}",
                    fg=C_WARN if t["capture_dropped"] else C_ACCENT,
                )

                self.lbl_c2_title.configure(text="OPT 64-bit 遥测")
                self.lbl_k_halves.configure(text="链路状态")
                self.lbl_k_intmiss.configure(text="SEQ / 回执")
                self.lbl_k_duplate.configure(text="对比度 / 槽位")
                if opt_locked:
                    self.lbl_halves.configure(text="已锁定", fg=C_OK)
                    self.lbl_intmiss.configure(
                        text=f"#{opt_t['seq']:02d} {opt_t['status']}",
                        fg=C_OK if opt_t["status"] in ("OK", "IDLE") else C_DANGER,
                    )
                    self.lbl_duplate.configure(
                        text=f"{opt_t['contrast']:.0f} / 0x{opt_t['telem_sel']:02x}", fg=C_ACCENT
                    )
                else:
                    self.lbl_halves.configure(text="未检测到", fg=C_MUTED)
                    self.lbl_intmiss.configure(text="--", fg=C_MUTED)
                    self.lbl_duplate.configure(text="--", fg=C_MUTED)
            else:
                self.lbl_c1_title.configure(text="帧完整度统计")
                self.lbl_k_complete.configure(text="完整帧")
                self.lbl_k_partial.configure(text="残缺帧")
                self.lbl_k_missing.configure(text="整帧丢")
                self.lbl_complete.configure(text=str(t["complete_frames"]), fg=C_OK)
                self.lbl_partial.configure(text=str(t["partial_frames"]), fg=C_WARN if t["partial_frames"] else C_FG)
                self.lbl_missing.configure(text=str(t["missing_frames"]), fg=C_DANGER if t["missing_frames"] else C_FG)

                self.lbl_c2_title.configure(text="半行分片与链路")
                self.lbl_k_halves.configure(text="有效半行")
                self.lbl_k_intmiss.configure(text="内部缺片")
                self.lbl_k_duplate.configure(text="重复/逾期/复位")
                self.lbl_halves.configure(text=str(t["unique_halves"]), fg=C_FG)
                self.lbl_intmiss.configure(text=str(t["interior_missing_halves"]),
                                           fg=C_WARN if t["interior_missing_halves"] else C_FG)
                self.lbl_duplate.configure(text=f"{t['duplicates']} / {t['late_halves']} / {t['discontinuities']}", fg=C_FG)

            # Update Right Tab 0 (OPT Live Card) and Bottom C3 Pill
            if opt_locked:
                self.lbl_opt_badge.configure(
                    text=f"已锁定 · {opt_t['contrast']:.0f}", bg=C_OK_BG, fg="#8ef0c0"
                )
                st0 = t["opt_slots"].get(0x00)
                if st0:
                    sync_ok = bool(st0.get("cam_sync_ok")) and not st0.get("cam_drop_l") and not st0.get("cam_drop_r")
                    line2 = (f"VIEW {st0.get('view_mode')} · BLEND {st0.get('blend_mode')} · "
                             f"OVR {st0.get('hmi_ovr')} · C{st0.get('en_color')} D{st0.get('en_dp')} O{st0.get('en_osd')} · "
                             f"SYNC {'OK' if sync_ok else 'ERR'} · 亮差 {st0.get('stat_luma_diff')}")
                else:
                    line2 = f"SLOT 0x{opt_t['telem_sel']:02x} ({opt_t['decoded'].get('slot', '--')}) = {opt_t['telem_hex']}"
                self.lbl_opt_summary.configure(
                    text=f"SEQ {opt_t['seq']:02d}  |  STATUS {opt_t['status']}  |  SLOT 0x{opt_t['telem_sel']:02x}  |  有效帧 {t['opt_valid_frames']}\n{line2}",
                    fg=C_FG,
                )
            else:
                self.lbl_opt_badge.configure(text="未锁定", bg=C_ELEV, fg=C_MUTED)
                self.lbl_opt_summary.configure(
                    text="SEQ --  |  STATUS --  |  SLOT --  |  对比度 --\n等待含 64-bit 遥测条的 1024×600 HDMI 帧（-LabOptCtrl）",
                    fg=C_MUTED,
                )

            if not t["auto_event_shot"]:
                self.lbl_auto_event.configure(text="已暂停（手动勾选恢复）", fg=C_MUTED)
            elif t["auto_event_last"] is not None:
                ae = t["auto_event_last"]
                self.lbl_auto_event.configure(
                    text=f"已存 {t['auto_event_count']} 张 · {ae['ts']} {ae['tag']} R{ae['R']:02d} Y{ae['Y']:02d} G{ae['G']:02d}",
                    fg=C_WARN if ae["tag"] in ("priority", "watch") else C_OK,
                )
            elif t["veg_cells_latest"] is not None:
                vc = t["veg_cells_latest"]
                self.lbl_auto_event.configure(
                    text=f"监测中 · R{vc['R']:02d} Y{vc['Y']:02d} G{vc['G']:02d} ({vc['source']})",
                    fg=C_ACCENT,
                )
            else:
                self.lbl_auto_event.configure(text="待监测（OSD 18格 / 槽0x04）", fg=C_MUTED)

            if show_capture_stats and opt_locked and (0x00 in t["opt_slots"]):
                st0 = t["opt_slots"][0x00]
                sync_ok = bool(st0.get("cam_sync_ok")) and not st0.get("cam_drop_l") and not st0.get("cam_drop_r")
                self.lbl_c3_title.configure(text="FPGA 片上运行状态")
                if sync_ok and not st0.get("sccb_err"):
                    self.lbl_blind_l.configure(
                        text=f"双目同步 OK  ·  亮差 {st0.get('stat_luma_diff', 0)}", bg=C_SURF, fg="#8ee6bb"
                    )
                else:
                    self.lbl_blind_l.configure(
                        text=f"双目告警  drop={st0.get('cam_drop_l')}/{st0.get('cam_drop_r')} sccb={st0.get('sccb_err')}",
                        bg=C_DANGER_BG, fg="#ffb2b6",
                    )
                ovr_tag = "接管" if st0.get("hmi_ovr") else "按键"
                self.lbl_blind_r.configure(
                    text=f"V{st0.get('view_mode')} B{st0.get('blend_mode')} · C{st0.get('en_color')} D{st0.get('en_dp')} O{st0.get('en_osd')} · {ovr_tag}",
                    bg=C_SURF, fg=C_ACCENT_HI if st0.get("hmi_ovr") else "#cfe6ff",
                )
            else:
                self.lbl_c3_title.configure(text="侧方盲区状态")
                if t["blind_left"]:
                    self.lbl_blind_l.configure(text="左盲区  入侵告警", bg=C_DANGER_BG, fg="#ffb2b6")
                else:
                    self.lbl_blind_l.configure(text="左盲区  正常", bg=C_SURF, fg="#8ee6bb")
                if t["blind_right"]:
                    self.lbl_blind_r.configure(text="右盲区  入侵告警", bg=C_DANGER_BG, fg="#ffb2b6")
                else:
                    self.lbl_blind_r.configure(text="右盲区  正常", bg=C_SURF, fg="#8ee6bb")

            if t["event_seq"] != self._last_event_seq:
                self._last_event_seq = t["event_seq"]
                self.txt_log.configure(state="normal")
                self.txt_log.delete("1.0", "end")
                for ts, level, msg in t["events"]:
                    self.txt_log.insert("end", f"[{ts}] ", "ts")
                    self.txt_log.insert("end", msg + "\n", level if level in ("ok", "warn", "error") else "info")
                self.txt_log.configure(state="disabled")

            if self.notebook.select() == str(self.tab_seam) and t["has_frame"]:
                self._update_seam_panel()
        except Exception as exc:
            self.session._log(f"遥测刷新异常: {exc}", "error")
        self._after_tele = self.root.after(200, self._tick_telemetry)

    def on_close(self):
        self._closing = True
        self._opt_cancel.set()
        for aid in (self._after_video, self._after_tele):
            try:
                self.root.after_cancel(aid)
            except Exception:
                pass
        if self._opt_overlay is not None:
            self._opt_overlay.close()
        if self._stopwatch is not None and self._stopwatch.winfo_exists():
            self._stopwatch.close()
        self.session.stop_all_sources()
        self.root.destroy()


def capture_window_png(window: tk.Tk, out_path: Path):
    """Capture a crisp PNG screenshot of the rendered native Win32 tkinter window via PrintWindow."""
    if sys.platform != "win32":
        return False
    window.update()
    hwnd = ctypes.windll.user32.GetParent(window.winfo_id()) or window.winfo_id()

    class RECT(ctypes.Structure):
        _fields_ = [("left", ctypes.c_long), ("top", ctypes.c_long),
                    ("right", ctypes.c_long), ("bottom", ctypes.c_long)]

    class BITMAPINFOHEADER(ctypes.Structure):
        _fields_ = [
            ("biSize", ctypes.c_uint32), ("biWidth", ctypes.c_int32), ("biHeight", ctypes.c_int32),
            ("biPlanes", ctypes.c_uint16), ("biBitCount", ctypes.c_uint16), ("biCompression", ctypes.c_uint32),
            ("biSizeImage", ctypes.c_uint32), ("biXPelsPerMeter", ctypes.c_int32),
            ("biYPelsPerMeter", ctypes.c_int32), ("biClrUsed", ctypes.c_uint32), ("biClrImportant", ctypes.c_uint32),
        ]

    rect = RECT()
    ctypes.windll.user32.GetWindowRect(hwnd, ctypes.byref(rect))
    w, h = rect.right - rect.left, rect.bottom - rect.top
    if w <= 0 or h <= 0:
        return False
    user32 = ctypes.windll.user32
    gdi32 = ctypes.windll.gdi32
    hdc_win = user32.GetWindowDC(hwnd)
    hdc_mem = gdi32.CreateCompatibleDC(hdc_win)
    hbmp = gdi32.CreateCompatibleBitmap(hdc_win, w, h)
    old = gdi32.SelectObject(hdc_mem, hbmp)
    try:
        ok = user32.PrintWindow(hwnd, hdc_mem, 2)
        if not ok:
            ok = user32.PrintWindow(hwnd, hdc_mem, 0)
        bmi = BITMAPINFOHEADER()
        bmi.biSize = ctypes.sizeof(BITMAPINFOHEADER)
        bmi.biWidth = w
        bmi.biHeight = -h
        bmi.biPlanes = 1
        bmi.biBitCount = 32
        buf = ctypes.create_string_buffer(w * h * 4)
        gdi32.GetDIBits(hdc_mem, hbmp, 0, h, buf, ctypes.byref(bmi), 0)
        arr = np.frombuffer(buf, dtype=np.uint8).reshape((h, w, 4))
        img = Image.fromarray(arr[:, :, [2, 1, 0]], mode="RGB")
        out_path.parent.mkdir(parents=True, exist_ok=True)
        img.save(out_path)
        return True
    finally:
        gdi32.SelectObject(hdc_mem, old)
        gdi32.DeleteObject(hbmp)
        gdi32.DeleteDC(hdc_mem)
        user32.ReleaseDC(hwnd, hdc_win)


def _check_hdmi_capture(app, screenshot_dir=None):
    """Exercise the capture worker and native controls with synthetic HDMI frames."""
    from unittest.mock import patch

    session = app.session
    template = np.zeros((600, 1024, 3), np.uint8)
    template[:48] = (72, 49, 21)
    template[528:] = (72, 57, 32)
    template[:48, 511] = 200
    template[528:, 511] = 200
    active = template

    def read_frame():
        time.sleep(0.02)
        return True, active.copy()

    def show_frame(frame):
        nonlocal active
        active = frame
        target = session.telemetry()["capture_frames"] + 3
        deadline = time.monotonic() + 5
        while session.telemetry()["capture_frames"] < target and time.monotonic() < deadline:
            app.root.update()
            time.sleep(0.01)
        telemetry = session.telemetry()
        assert telemetry["capturing"] and telemetry["capture_frames"] >= target, telemetry
        assert telemetry["capture_raw_size"] == frame.shape[1::-1], telemetry

    app.var_source.set(SOURCE_MODE_CHOICES[0][0])
    app._on_source_changed()
    ok, msg = session.start_capture(device_index=0, crop_mode="hdmi_band", frame_source=read_frame)
    assert ok, msg
    try:
        app.set_seam_x(512)
        for row, jump in ((235, 80), (20, 5), (1, 220), (479, 6)):
            raw = template.copy()
            raw[48 + row, 512] = jump
            show_frame(raw)
            app._update_seam_panel()
            expected = "PASS" if jump <= 5 else "FAIL"
            assert app.lbl_seam_verdict.cget("text") == expected, (row, jump)
            assert app.lbl_seam_band.cget("text") == f"{jump} / {row}", (row, jump)
            print(f"HDMI column x=512: {expected}, max={jump} at y={row}")

        chart = test_chart(1024, 392, 20, cols=12, rows=9)
        app.notebook.select(app.tab_calib)
        for side, view in (("left", chart[:, :640]), ("right", chart[:, 384:])):
            raw = template.copy()
            raw[48:528, 192:832] = view
            show_frame(raw)
            app.capture_eye(side)
        with patch("serial.Serial") as port:
            link = port.return_value.__enter__.return_value
            link.write.side_effect = len
            ok, msg, result = session.run_calibration(push_uart=True)
            assert ok and result["safe_for_uart"] and result["uart_pushed"], (msg, result)
            assert result["chessboard_grid"] == [11, 8] and result["inliers"] == 88, result
            assert result["max_row_error_px"] < 0.25 and result["covered_mid_columns"] >= 1023, result
            port.assert_called_once()
            link.write.assert_called_once()
            payload = link.write.call_args.args[0]
            assert len(payload) == 168 and payload[-6] == 0xff
        print(f"HDMI Q12: inliers={result['inliers']}, max_row_error_px={result['max_row_error_px']}, "
              f"coverage={result['covered_mid_columns']}/{result['panorama_width']}, mock UART={len(payload)} bytes")

        raw = template.copy()
        raw[148:452, 256:768] = (60, 72, 90)
        show_frame(cv2.resize(raw, (1920, 1080), interpolation=cv2.INTER_LINEAR))
        with session._lock:
            normalized = session._current_bgr.copy()
        assert normalized.shape == (480, 1024, 3)
        assert tuple(normalized[240, 512]) == (60, 72, 90)
        assert not normalized[3, 511].any()
        app.report_view.current(1)
        app.export_acceptance()
        summaries = sorted(Path(session.capture_dir).glob("acceptance_*.json"))
        assert summaries, app.var_status.get()
        summary = json.loads(summaries[-1].read_text(encoding="utf-8"))
        assert summary["view_mode"] == "panorama" and summary["resolution"]["active_width"] == 1024
        assert summary["seam"]["trace_rows"] == 0 and summaries[-1].with_suffix(".md").exists()
        assert summaries[-1].with_suffix(".png").exists()
        print("GUI frame export PASS: injected HDMI, lossless PNG + JSON + Markdown, missing seam trace reported")

        # Verify in-process 64-bit OPT telemetry decoding + closed-loop PING & TELEM_SELECT round-trip
        def embed_opt_bar(frame_600, seq_val, status_code, sel_val, data_val):
            out_f = frame_600.copy()
            payload56 = (0xA5 << 48) | ((seq_val & 0x3F) << 42) | ((status_code & 3) << 40) | \
                        ((sel_val & 0xFF) << 32) | (data_val & 0xFFFFFFFF)
            w64 = (payload56 << 8) | opt_ctrl.crc8_07(payload56)
            out_f[564:580, 116:128] = (255, 255, 255)
            out_f[564:580, 896:908] = (8, 12, 16)
            for b_i in range(64):
                bit = (w64 >> (63 - b_i)) & 1
                x0 = 128 + b_i * 12
                out_f[564:580, x0:x0 + 12] = (255, 255, 255) if bit else (8, 12, 16)
            return out_f

        mock_fpga = {"seq": 0, "status": 0, "sel": 0x00, "data": 0x0BA02C00}
        active = embed_opt_bar(template, mock_fpga["seq"], mock_fpga["status"], mock_fpga["sel"], mock_fpga["data"])
        show_frame(active)
        t_opt = session.telemetry()
        assert t_opt["opt_locked"] and t_opt["opt_telemetry"]["seq"] == 0, t_opt
        assert t_opt["opt_slots"][0x00]["cam_sync_ok"] == 1 and t_opt["opt_slots"][0x00]["stat_luma_diff"] == 44

        def mock_display(action, payload=None, card_scale=0.85):
            nonlocal active
            if action == "card":
                pkt64 = int(payload)
                seq_rx = (pkt64 >> 56) & 0x3F
                op_rx = (pkt64 >> 48) & 0xFF
                dat_rx = (pkt64 >> 16) & 0xFFFFFFFF
                mock_fpga["seq"] = seq_rx
                mock_fpga["status"] = 1
                if op_rx == 0x0F:
                    mock_fpga["sel"] = 0xFF
                    mock_fpga["data"] = dat_rx
                elif op_rx == 0x60:
                    mock_fpga["sel"] = dat_rx & 0xFF
                    mock_fpga["data"] = 0x3C3C3C02 if (dat_rx & 0xFF) == 0x05 else 0x0BA02C00
                active = embed_opt_bar(template, mock_fpga["seq"], mock_fpga["status"], mock_fpga["sel"], mock_fpga["data"])

        ping_r = session.opt_ping(mock_display, cookie=0xCAFEBABE, timeout_s=1.0, retries=2)
        assert ping_r["ok"] and ping_r["cookie_matched"] and ping_r["seq"] == 1, ping_r
        slots_r = session.opt_read_slots(mock_display, [0x05, 0x00], timeout_s=1.0, retries=2)
        assert slots_r["0x05"]["out_fps"] == 60 and slots_r["0x00"]["cam_sync_ok"] == 1, slots_r
        print(f"GUI OPT closed-loop self-test PASS: PING RTT={ping_r['rtt_ms']}ms, slots 0x05/0x00 verified")

        # Verify 18-cell OSD border+badge classifier + 3-frame debounced auto-event PNG + non-closing IPC snapshot
        def build_veg_osd_frame(cell_codes):
            assert len(cell_codes) == 18
            color_map = dict(VEG_OSD_COLORS_BGR)
            badge_map = dict(VEG_OSD_BADGE_BGR)
            f = template.copy()
            f[48:528, :] = (32, 48, 34)
            gx0, gy0, cw, ch, rows, cols = VEG_OSD_GRID
            for idx_c, code in enumerate(cell_codes):
                rr, cc = divmod(idx_c, cols)
                cx0 = gx0 + cc * cw
                cy0 = 48 + gy0 + rr * ch
                col = color_map[code]
                bw = 1 if code == "N" else 3
                f[cy0 : cy0 + bw, cx0 : cx0 + cw] = col
                f[cy0 + ch - bw : cy0 + ch, cx0 : cx0 + cw] = col
                f[cy0 : cy0 + ch, cx0 : cx0 + bw] = col
                f[cy0 : cy0 + ch, cx0 + cw - bw : cx0 + cw] = col
                # Top-left 56x16 cell badge matching rtl/display/osd_overlay.v
                f[cy0 + 4 : cy0 + 20, cx0 + 4 : cx0 + 60] = badge_map[code]
            return f

        mix_codes = ["R"] * 3 + ["Y"] * 2 + ["G"] * 3 + ["N"] * 10
        f_mix = build_veg_osd_frame(mix_codes)
        cls_full = classify_veg_osd_cells(f_mix)
        cls_act = classify_veg_osd_cells(f_mix[48:528])
        cls_plain = classify_veg_osd_cells(template)
        assert cls_full["valid"] and cls_full["detected"] == 18 and (cls_full["R"], cls_full["Y"], cls_full["G"], cls_full["N"]) == (3, 2, 3, 10), cls_full
        assert cls_act["valid"] and cls_act["detected"] == 18 and (cls_act["R"], cls_act["Y"], cls_act["G"], cls_act["N"]) == (3, 2, 3, 10), cls_act
        assert not cls_plain["valid"] and cls_plain["detected"] == 0, cls_plain

        # Deterministic exact 3-frame debounce check (OPT_CTRL_EN=0 / no telemetry strip!)
        deb_dir = Path(session.capture_dir) / "debounce_unit"
        deb_sess = HostSession(capture_dir=str(deb_dir), auto_event_shot=True)
        f_all_green = build_veg_osd_frame(["N"] * 18)
        f_alert = build_veg_osd_frame(["R"] * 3 + ["Y"] * 2 + ["G"] * 1 + ["N"] * 12)
        for _ in range(3):
            assert deb_sess._evaluate_auto_event(f_all_green, f_all_green[48:528], None) is None
        assert not (deb_dir / "auto_events").exists()
        # 2 frames of alert must NOT trigger yet, and 1 green frame resets streak
        assert deb_sess._evaluate_auto_event(f_alert, f_alert[48:528], None) is None
        assert deb_sess._evaluate_auto_event(f_alert, f_alert[48:528], None) is None
        assert deb_sess._evaluate_auto_event(f_all_green, f_all_green[48:528], None) is None
        assert deb_sess._evaluate_auto_event(f_alert, f_alert[48:528], None) is None
        assert deb_sess._evaluate_auto_event(f_alert, f_alert[48:528], None) is None
        assert deb_sess.telemetry()["auto_event_count"] == 0
        evt1 = deb_sess._evaluate_auto_event(f_alert, f_alert[48:528], None)
        assert evt1 is not None and evt1["tag"] == "priority" and Path(evt1["path"]).is_file(), evt1
        assert "_R03_Y02_G01_priority.png" in evt1["filename"], evt1
        saved_evt_img = cv2.imdecode(np.fromfile(evt1["path"], dtype=np.uint8), cv2.IMREAD_COLOR)
        assert saved_evt_img is not None and saved_evt_img.shape == (600, 1024, 3)
        # Recover back to all green after 3 consecutive frames
        assert deb_sess._evaluate_auto_event(f_all_green, f_all_green[48:528], None) is None
        assert deb_sess._evaluate_auto_event(f_all_green, f_all_green[48:528], None) is None
        evt2 = deb_sess._evaluate_auto_event(f_all_green, f_all_green[48:528], None)
        assert evt2 is not None and evt2["tag"] == "recover" and "_R00_Y00_G00_recover.png" in evt2["filename"], evt2

        # Live capture-loop Auto-Event + Non-Closing _snap_req.json IPC via GUI _tick_telemetry()
        show_frame(f_all_green)
        base_ae_cnt = session.telemetry()["auto_event_count"]
        show_frame(f_mix)
        deadline_ae = time.monotonic() + 2.0
        while session.telemetry()["auto_event_count"] <= base_ae_cnt and time.monotonic() < deadline_ae:
            app.root.update()
            time.sleep(0.02)
        t_ae = session.telemetry()
        assert t_ae["auto_event_count"] > base_ae_cnt and t_ae["auto_event_last"]["tag"] == "priority", t_ae

        ipc_png = Path(session.capture_dir) / "ipc_live_snap.png"
        req_file = session.get_snap_req_path()
        req_file.write_text(json.dumps({"out": str(ipc_png)}), encoding="utf-8")
        deadline_ipc = time.monotonic() + 2.5
        while req_file.exists() and time.monotonic() < deadline_ipc:
            app.root.update()
            time.sleep(0.02)
        assert not req_file.exists(), "IPC _snap_req.json was not consumed"
        assert ipc_png.is_file(), "IPC snapshot PNG missing"
        meta_file = Path(str(ipc_png) + ".meta.json")
        assert meta_file.is_file(), "IPC snapshot .meta.json missing"
        ipc_meta = json.loads(meta_file.read_text(encoding="utf-8"))
        ipc_img = cv2.imdecode(np.fromfile(str(ipc_png), dtype=np.uint8), cv2.IMREAD_COLOR)
        assert ipc_img is not None and ipc_img.shape == (600, 1024, 3)
        assert ipc_meta["ok"] and ipc_meta["pid"] == os.getpid() and ipc_meta["width"] == 1024 and ipc_meta["height"] == 600, ipc_meta
        assert ipc_meta["veg_cells_ryg"]["R"] == 3 and ipc_meta["veg_cells_ryg"]["Y"] == 2 and ipc_meta["veg_cells_ryg"]["G"] == 3, ipc_meta
        assert session.telemetry()["capturing"], "Capture card unexpectedly closed during IPC snapshot"
        print(f"GUI Auto-Event + IPC Snapshot self-test PASS: events={t_ae['auto_event_count']}, ipc_pid={ipc_meta['pid']}, R/Y/G=3/2/3")

        if screenshot_dir:
            app.notebook.select(app.tab_opt)
            app.root.update()
            capture_window_png(app.root, Path(screenshot_dir) / "gui_tab0_opt.png")
            app.notebook.select(app.tab_seam)
            app.root.update()
            capture_window_png(app.root, Path(screenshot_dir) / "gui_hdmi_capture.png")
        print("HDMI capture self-test PASS: 1024x600 and 1920x1080 -> 1024x480")
    finally:
        session.stop_capture()


def self_test(screenshot_dir=None, hdmi_only=False):
    """End-to-end automated check of native tkinter GUI + real UDP demo + 1/2/C calib + P0-1 safety gate."""
    import tempfile
    from unittest.mock import patch

    enable_windows_hidpi()

    with tempfile.TemporaryDirectory(prefix="mes50hp_tk_gui_test_") as tmp:
        session = HostSession(bind="127.0.0.1", udp_port=0, frame_step=2,
                              com_port="MOCK", capture_dir=tmp)
        root = tk.Tk()
        if hdmi_only and not screenshot_dir:
            root.withdraw()
        app = StitchStudioApp(root, session)

        def pump(seconds):
            end = time.monotonic() + seconds
            while time.monotonic() < end:
                root.update()
                time.sleep(0.02)

        def capture_udp_chart(side):
            # Wait for the requested chart to traverse the socket and decoder.
            # A fixed sleep can capture the preceding scene under CPU load.
            scene = "calib_" + side
            session.set_demo_scene(scene)
            chart = session._demo._render_frame(0, scene)
            expected = _get_palette()[rgb565(chart[:, :, ::-1])]
            deadline = time.monotonic() + 8.0
            while time.monotonic() < deadline:
                root.update()
                _, actual, *_ = session.get_display_frame()
                if actual is not None and np.array_equal(actual, expected):
                    app.capture_eye(side)
                    return
                time.sleep(0.02)
            raise AssertionError(f"UDP {scene} not decoded before deadline: {session.telemetry()}")

        try:
            if hdmi_only:
                _check_hdmi_capture(app, screenshot_dir)
                return
            # 1. Start real UDP demo stream and pump live GUI rendering (wait for blind-zone box too)
            ok, msg = session.start_demo("panorama")
            assert ok, msg
            deadline = time.monotonic() + 8.0
            while time.monotonic() < deadline and session.telemetry()["complete_frames"] < 18:
                root.update()
                time.sleep(0.02)
            assert session.telemetry()["complete_frames"] >= 10, session.telemetry()
            print(f"UDP loopback {session.bind}:{session.udp_port} "
                  f"complete_frames={session.telemetry()['complete_frames']} "
                  f"unique_halves={session.telemetry()['unique_halves']}")
            app.notebook.select(app.tab_seam)
            app.set_seam_x(512)
            pump(0.45)

            if screenshot_dir:
                capture_window_png(root, Path(screenshot_dir) / "gui_tab1_seam.png")

            # 2. Live 1/2/C chessboard calibration via real UDP stream + mocked UART
            app.notebook.select(app.tab_calib)
            capture_udp_chart("left")
            capture_udp_chart("right")
            with patch.object(host, "push", return_value=b"") as mocked_push:
                ok, msg, res = session.run_calibration(push_uart=True)
                assert ok and res["cache_safe"] and res["uart_pushed"], (ok, msg, res)
                assert res["chessboard_grid"] == [11, 8] and res["inliers"] == 88, res
                mocked_push.assert_called_once()
                app.var_params.set(res["path"])
                inspected = inspect_params_file(res["path"])
                assert inspected["safe_for_uart"] and inspected["required_source_rows"] <= 32, inspected
                ov = f"{res['ov_x_start']}..{res['ov_x_end']}"
                app._update_gate_box(
                    msg,
                    f"算法: {str(res['method']).upper()} 11×8 (内点 {res['inliers']}) | 误差: {res['max_row_error_px']:.3f} px\n"
                    f"重叠: {ov} | 滑窗: {res['required_source_rows']}/32 | 门禁: PASS (0 缺页)",
                    "pass",
                )
            pump(0.3)
            if screenshot_dir:
                capture_window_png(root, Path(screenshot_dir) / "gui_tab2_calib.png")

            # 3. Verify screenshot save + Tab 3 logs + Stopwatch Toplevel open/close
            ok_s, _, saved = session.save_screenshot()
            assert ok_s and Path(saved).is_file()
            app.notebook.select(app.tab_logs)
            pump(0.3)
            if screenshot_dir:
                capture_window_png(root, Path(screenshot_dir) / "gui_tab3_logs.png")

            app.toggle_stopwatch()
            pump(0.25)
            assert app._stopwatch is not None and app._stopwatch.winfo_exists()
            if screenshot_dir:
                capture_window_png(app._stopwatch, Path(screenshot_dir) / "gui_stopwatch.png")
            app.toggle_stopwatch()
            pump(0.1)

            # 4. Verify low-ID FPGA reboot discontinuity recovery inside GUI session
            session.set_demo_scene("panorama")
            session.trigger_demo_fault("reboot_low")
            deadline = time.monotonic() + 6.0
            while time.monotonic() < deadline and session.telemetry()["discontinuities"] < 1:
                root.update()
                time.sleep(0.02)
            assert session.telemetry()["discontinuities"] >= 1, session.telemetry()
            print(f"UDP reboot recovery discontinuities={session.telemetry()['discontinuities']}")

            # 5. Verify P0-1 cache_safe UART block on +35 vertical shift calibration JSON
            bad_json = Path(tmp) / "unsafe_shift.json"
            bad_json.write_text(json.dumps({
                "camera_width": 640, "camera_height": 480, "panorama_width": 1024,
                "ov_x_start": 384, "ov_x_end": 639,
                "h_left": [65536, 0, 0, 0, 65536, 0, 0, 0, 65536],
                "h_right": [65536, 0, 0, 0, 65536, 35 * 65536, 0, 0, 65536],
            }), encoding="utf-8")
            ok_u, msg_u = session.push_uart_params(params_path=str(bad_json), com_port="MOCK")
            assert (not ok_u) and "安全闸门拦截" in msg_u, (ok_u, msg_u)

            _check_hdmi_capture(app, screenshot_dir)
        finally:
            app.on_close()

    print("native tkinter GUI self-test PASS: HiDPI UI + HDMI capture card (1024x600/1080p) + real UDP demo + seam profiler + 1/2/C calib + stopwatch + reboot recovery + cache-safe UART block")


def main():
    _ensure_std_streams()
    parser = argparse.ArgumentParser(description="MES50HP / MES-HDMI-BASE V1.1 双目实时拼接原生桌面客户端")
    parser.add_argument("--source", default="capture", choices=("capture", "udp"),
                        help="默认输入源: capture (USB HDMI 采集卡) 或 udp (旧底板 RGMII UDP 6102)")
    parser.add_argument("--capture-index", type=int, default=0, help="USB HDMI 采集卡/摄像头编号 (默认 0)")
    parser.add_argument("--capture-fourcc", default="YUY2", choices=("YUY2", "MJPG"))
    parser.add_argument("--capture-viewport", default="auto", help="auto / full / active / x,y,w,h (UVC input coordinates)")
    parser.add_argument("--capture-fps", type=float, default=60)
    parser.add_argument("--capture-min-fps", type=float,
                        help="若驱动回报 YUY2 帧率低于此值，尝试协商 MJPG")
    parser.add_argument("--capture-crop", default="hdmi_band", choices=("hdmi_band", "full_frame"),
                        help="采集卡裁切模式: hdmi_band (1024x600->y=48..527) 或 full_frame")
    parser.add_argument("--auto-capture", action="store_true", help="启动后自动打开 USB HDMI 采集卡")
    parser.add_argument("--show-osd", action="store_true", help="启动时默认开启 1024×600 含 OSD 全画面预览")
    parser.add_argument("--opt-monitor", type=int, default=-1, help="光学编码卡弹出目标显示器编号 (-1=自动优先外接 HDMI_IN1, 0=主屏)")
    parser.add_argument("--opt-scale", type=float, default=0.85, help="光学编码卡缩放占比 0.35..0.96 (默认 0.85)")
    parser.add_argument("--no-auto-event-shot", action="store_true", help="禁用植被状态变化自动事件截图（默认开启）")
    parser.add_argument("--snap-req-path", default="", help="无感取帧 IPC 请求 JSON 路径（默认 <capture-dir>/_snap_req.json）")
    parser.add_argument("--run-opt-test", default="", help="启动并锁定采集卡后执行一次实机光学闭环自测并写入 JSON")
    parser.add_argument("--screenshot-path", default="", help="配合 --run-opt-test 保存主窗口实拍渲染 PNG")
    parser.add_argument("--bind", default="0.0.0.0", help="UDP 监听网卡 IP (默认 0.0.0.0)")
    parser.add_argument("--udp-port", type=int, default=6102, help="UDP 图像端口 (默认 6102)")
    parser.add_argument("--frame-step", type=int, default=2, choices=(1, 2), help="FPGA 帧号步进")
    parser.add_argument("--port", default="", help="默认串口号 (如 COM7)")
    parser.add_argument("--params", default="", help="默认标定参数 JSON 路径")
    parser.add_argument("--capture-dir", default=".", help="截图与标定文件保存目录")
    parser.add_argument("--clamp-dp-window", action="store_true", help="默认裁为 256px 居中 DP 窗口")
    parser.add_argument("--demo", action="store_true", help="启动后立即运行内置 UDP 模拟流")
    parser.add_argument("--auto-listen", action="store_true", help="启动后自动开始监听 UDP 6102")
    parser.add_argument("--write-icon", default="", help="导出多分辨率 .ico 图标后退出")
    parser.add_argument("--self-test", action="store_true", help="运行原生界面与完整闭环自检")
    parser.add_argument("--self-test-hdmi", action="store_true", help="用合成视频帧自检 HDMI 采集、接缝判分及标定下发")
    parser.add_argument("--screenshot-dir", default="", help="自检时将窗口截图导出到指定目录")
    args = parser.parse_args()

    if args.write_icon:
        out = write_app_icon_ico(Path(args.write_icon))
        print(f"Wrote app icon: {out}")
        return

    if args.self_test or args.self_test_hdmi:
        self_test(screenshot_dir=args.screenshot_dir or None, hdmi_only=args.self_test_hdmi)
        return

    try:
        enable_windows_hidpi()
        source_mode = "udp" if (args.auto_listen or args.demo) else args.source
        session = HostSession(
            bind=args.bind, udp_port=args.udp_port, frame_step=args.frame_step,
            com_port=args.port, params_path=args.params, capture_dir=args.capture_dir,
            clamp_dp_window=args.clamp_dp_window,
            source_mode=source_mode, capture_index=args.capture_index, capture_crop_mode=args.capture_crop,
            capture_fourcc=args.capture_fourcc, capture_viewport=args.capture_viewport, capture_fps=args.capture_fps,
            capture_min_fps=args.capture_min_fps,
            auto_event_shot=not args.no_auto_event_shot,
            snap_req_path=args.snap_req_path,
        )
        if args.demo:
            session.start_demo("panorama")
        elif args.auto_listen:
            session.start_listening()
        elif args.auto_capture:
            session.start_capture()

        root = tk.Tk()
        app = StitchStudioApp(root, session, opt_monitor=args.opt_monitor, opt_scale=args.opt_scale, show_osd=args.show_osd)
        if args.run_opt_test:
            app.schedule_live_opt_test(args.run_opt_test, screenshot_path=args.screenshot_path)
        root.mainloop()
    except Exception as exc:
        try:
            err_root = tk.Tk()
            err_root.withdraw()
            messagebox.showerror("MES50HP 上位机启动失败", str(exc), parent=err_root)
            err_root.destroy()
        except Exception:
            pass
        raise


if __name__ == "__main__":
    main()
