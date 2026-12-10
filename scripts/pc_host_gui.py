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

from hdmi_capture import CaptureViewport, capture_device_info, normalize_hdmi_capture_frame, open_capture_device
from acceptance_io import write_frame_report
from calib_stereo_h import test_chart, textured_scene
from fixed_golden_model import expand565, luma8, rgb565
import pc_host_terminal as host
from uart_push_params import mapping_safety, push as uart_push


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


class HostSession:
    """Thread-safe controller owning HDMI capture card, UDP 6102 receiver, seam profiler, calibration, and UART."""

    def __init__(self, bind="0.0.0.0", udp_port=6102, frame_step=2, com_port="",
                 params_path="", capture_dir=".", clamp_dp_window=False,
                 calib_method="auto", calib_grid=None,
                 source_mode="capture", capture_index=0, capture_crop_mode="hdmi_band",
                 capture_fourcc="YUY2", capture_viewport="auto", capture_fps=60, capture_min_fps=None):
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
        self._current_id = None
        self._previous_gray = None
        self._frame_seq = 0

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
        self._log("系统就绪。视频底板可点击「打开采集卡」接入 HDMI-OUT (1024×600 自动裁切 1024×480)，"
                  "或切换 UDP 6102 / 开启「内置模拟流」演练；标定热更新走 UART 115200 (J16.15/16)。")

    def _log(self, msg, level="info"):
        entry = (datetime.now().strftime("%H:%M:%S"), level, str(msg))
        with self._lock:
            self._events.appendleft(entry)
            self._event_seq += 1

    def _reset_live_frame(self):
        """Reset the published sample under _lock when attaching a different source."""
        self._current_bgr = self._current_id = None
        self._frame_metadata = {}
        self._frame_seq += 1
        self._previous_gray = None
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
                    bgr = normalize_hdmi_capture_frame(raw, crop_mode=cmode, viewport=viewport)
                    metadata = {"input": "injected" if using_custom else "uvc", "device": device_info, **viewport.metadata}
                    fid = (fid + 1) & 0xFFFF
                    with self._lock:
                        if stop.is_set():
                            return
                        self._cap_frames += 1
                        if self._last_frame_ts is not None and now > self._last_frame_ts:
                            inst = 1.0 / (now - self._last_frame_ts)
                            self._fps_ema = inst if self._fps_ema == 0.0 else self._fps_ema * 0.8 + inst * 0.2
                        self._last_frame_ts = now
                        if now - last_hist_ts >= 0.35:
                            self._fps_history.append(round(self._fps_ema, 1))
                            last_hist_ts = now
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

    def telemetry(self):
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
                "demo_running": demo_on,
                "demo_scene": self._demo.get_scene() if self._demo is not None else "panorama",
                "has_frame": self._current_bgr is not None,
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

    def __init__(self, root: tk.Tk, session: HostSession):
        self.root = root
        self.session = session
        self.root.title("MES50HP 双目实时拼接上位机")
        self.root.configure(bg=C_BG)

        sw = self.root.winfo_screenwidth()
        sh = self.root.winfo_screenheight()
        try:
            self._scale = max(1.0, float(self.root.winfo_fpixels("1i")) / 96.0)
        except Exception:
            self._scale = 1.0
        win_w = min(sw - self.S(48), self.S(1420))
        win_h = min(sh - self.S(80), self.S(840))
        px = max(0, (sw - win_w) // 2)
        py = max(0, (sh - win_h) // 2 - self.S(12))
        self.root.geometry(f"{win_w}x{win_h}+{px}+{py}")
        self.root.minsize(min(sw - self.S(48), self.S(1160)), min(sh - self.S(80), self.S(700)))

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
        self.var_status = tk.StringVar(value="就绪  |  点击画面可拖动接缝检视列，按 Space 冻结，1/2/C 现场标定")

        self._build_ui()
        self._bind_shortcuts()
        self._refresh_ports()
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
        tk.Label(brand, text="MES50HP 双目实时拼接工作台", bg=C_PANEL, fg=C_FG,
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

        tk.Label(ctrl, text="串口", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm).pack(side="left", padx=(0, S(4)))
        self.cmb_com = ttk.Combobox(ctrl, textvariable=self.var_com, width=11, font=self._f_mono)
        self.cmb_com.pack(side="left", padx=(0, S(4)))
        self.cmb_com.bind("<<ComboboxSelected>>", lambda _e: self._on_com_selected())
        self.cmb_com.bind("<FocusOut>", lambda _e: self._on_com_selected())
        ttk.Button(ctrl, text="刷新", command=self._refresh_ports).pack(side="left", padx=(0, S(6)))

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
        tk.Label(statusbar, text="输入: USB HDMI 采集卡 / UDP 6102  |  UART 115200 (J16.15/16)", bg=C_PANEL, fg="#6d8299",
                 font=self._f_mono).pack(side="right", padx=S(14))

        # 4. Main Workspace Split
        main = tk.Frame(self.root, bg=C_BG)
        main.pack(fill="both", expand=True)

        right = tk.Frame(main, bg=C_PANEL, width=S(436))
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
            ("座舱 HUD", self.var_hud, self._sync_flags),
            ("盲区检测", self.var_blind, self._sync_flags),
            ("提示音", self.var_beep, self._sync_flags),
            ("冻结 (Space)", self.var_freeze, self._sync_flags),
            ("640×480 框", self.var_crop_guide, self._mark_redraw),
        ]:
            ttk.Checkbutton(sw_frame, text=text, variable=var, command=cb).pack(side="left", padx=(0, S(8)))

        act_frame = tk.Frame(toolbar, bg=C_PANEL)
        act_frame.pack(side="right", padx=S(12))
        ttk.Button(act_frame, text="保存截图 (S)", command=self.save_screenshot).pack(side="left", padx=S(2))
        ttk.Button(act_frame, text="延时秒表 (T)", command=self.toggle_stopwatch).pack(side="left", padx=S(2))
        ttk.Button(act_frame, text="重置计数 (R)", command=self.reset_counters).pack(side="left", padx=S(2))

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
        tk.Label(c3, text="侧方盲区状态", bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm).pack(anchor="w", pady=(0, S(6)))
        self.lbl_blind_l = tk.Label(c3, text="左盲区  正常", bg=C_SURF, fg="#8ee6bb", anchor="w", padx=S(10), pady=S(3),
                                    font=self._f_ui_bold, relief="flat")
        self.lbl_blind_l.pack(fill="x", pady=(0, S(5)))
        self.lbl_blind_r = tk.Label(c3, text="右盲区  正常", bg=C_SURF, fg="#8ee6bb", anchor="w", padx=S(10), pady=S(3),
                                    font=self._f_ui_bold, relief="flat")
        self.lbl_blind_r.pack(fill="x")

        # 5. Right Notebook Tabs
        self.notebook = ttk.Notebook(right)
        self.notebook.pack(fill="both", expand=True, padx=S(10), pady=S(10))

        self.tab_seam = tk.Frame(self.notebook, bg=C_PANEL)
        self.tab_calib = tk.Frame(self.notebook, bg=C_PANEL)
        self.tab_logs = tk.Frame(self.notebook, bg=C_PANEL)
        self.notebook.add(self.tab_seam, text=" 接缝质检 ")
        self.notebook.add(self.tab_calib, text=" 现场标定 & 刷参 ")
        self.notebook.add(self.tab_logs, text=" 诊断日志 ")

        self._build_seam_tab(self.tab_seam)
        self._build_calib_tab(self.tab_calib)
        self._build_logs_tab(self.tab_logs)

    def _kv_row(self, parent, key, init_val, color):
        row = tk.Frame(parent, bg=C_PANEL)
        row.pack(fill="x", pady=1)
        klbl = tk.Label(row, text=key, bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm)
        klbl.pack(side="left")
        val = tk.Label(row, text=init_val, bg=C_PANEL, fg=color, font=self._f_mono_bold)
        val.pack(side="right")
        return klbl, val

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
        tk.Label(pad, text="3. 已有 JSON 校验与串口热更新", bg=C_PANEL, fg=C_FG,
                 font=self._f_ui_bold).pack(anchor="w", pady=(0, S(6)))
        urow = tk.Frame(pad, bg=C_PANEL)
        urow.pack(fill="x", pady=(0, S(5)))
        ttk.Button(urow, text="校验缓存安全性", command=self.inspect_params).pack(side="left", fill="x", expand=True, padx=(0, S(6)))
        ttk.Button(urow, text="下发 UART (U)", style="Accent.TButton", command=self.push_uart_now).pack(side="left", fill="x", expand=True)
        self.lbl_uart_msg = tk.Label(pad, text="115200 8N1 · 21 包 168 字节 · 场消隐原子生效",
                                     bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm, anchor="w", wraplength=S(385), justify="left")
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

        tk.Label(pad, text="快捷键: Space 冻结 | S 截图 | 1/2 采左右目 | C 标定下发 | U 刷参 | ,/. 移接缝 | T 秒表 | R 重置",
                 bg=C_PANEL, fg=C_MUTED, font=self._f_ui_sm, wraplength=S(385), justify="left").pack(anchor="w")

    def _bind_shortcuts(self):
        def guard(fn):
            def _wrapped(event):
                if isinstance(event.widget, (tk.Entry, ttk.Entry, ttk.Combobox, tk.Text)):
                    return
                fn()
            return _wrapped

        self.root.bind("<space>", guard(self._toggle_freeze_key))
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
                scale = min(cw / 1024.0, ch / 480.0)
                dw, dh = max(64, int(1024 * scale)), max(30, int(480 * scale))
                ox, oy = (cw - dw) // 2, (ch - dh) // 2
                self._video_rect = (ox, oy, dw, dh)

                rgb = cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)
                if dw != 1024 or dh != 480:
                    rgb = cv2.resize(rgb, (dw, dh), interpolation=cv2.INTER_LINEAR)
                self._photo_video = ImageTk.PhotoImage(Image.fromarray(rgb))
                c.delete("all")
                c.create_image(ox, oy, anchor="nw", image=self._photo_video)
                S = self.S

                if self.var_crop_guide.get():
                    gx0 = ox + int(192 / 1024.0 * dw)
                    gx1 = ox + int(832 / 1024.0 * dw)
                    c.create_rectangle(gx0, oy + 2, gx1, oy + dh - 2, outline=C_WARN, width=2, dash=(7, 5))
                    c.create_rectangle(gx0 + S(4), oy + S(6), gx0 + S(190), oy + S(28), fill="#0b1016", outline=C_WARN)
                    c.create_text(gx0 + S(97), oy + S(17), text="640×480 采图区 [192..831]", fill="#f5d27a",
                                  font=self._f_mono)

                if not hud_baked and self.var_blind.get():
                    for bx, by, bw, bh in boxes:
                        x0 = ox + int(bx / 1024.0 * dw)
                        y0 = oy + int(by / 480.0 * dh)
                        x1 = ox + int((bx + bw) / 1024.0 * dw)
                        y1 = oy + int((by + bh) / 480.0 * dh)
                        c.create_rectangle(x0, y0, x1, y1, outline="#f5a623", width=max(2, S(2)))
                    if blind_l:
                        c.create_rectangle(ox, oy, ox + S(7), oy + dh, fill=C_DANGER, outline="")
                        c.create_rectangle(ox + S(12), oy + S(12), ox + S(124), oy + S(38), fill=C_DANGER, outline="")
                        c.create_text(ox + S(68), oy + S(25), text="左盲区入侵", fill="#ffffff", font=self._f_ui_bold)
                    if blind_r:
                        c.create_rectangle(ox + dw - S(7), oy, ox + dw, oy + dh, fill=C_DANGER, outline="")
                        c.create_rectangle(ox + dw - S(124), oy + S(12), ox + dw - S(12), oy + S(38), fill=C_DANGER, outline="")
                        c.create_text(ox + dw - S(68), oy + S(25), text="右盲区入侵", fill="#ffffff", font=self._f_ui_bold)

                sx = self.var_seam_x.get()
                cx = ox + int(sx / 1023.0 * dw)
                c.create_line(cx, oy, cx, oy + dh, fill=C_ACCENT, width=max(1, S(1.5)), dash=(6, 4))
                tx = max(ox + S(34), min(ox + dw - S(34), cx))
                c.create_rectangle(tx - S(30), oy + dh - S(26), tx + S(30), oy + dh - S(4), fill="#0b1016", outline=C_ACCENT)
                c.create_text(tx, oy + dh - S(15), text=f"x={sx}", fill="#8ef0fa", font=self._f_mono_bold)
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

    def _tick_telemetry(self):
        if self._closing:
            return
        try:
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
            if show_capture_stats:
                self.lbl_c1_title.configure(text="HDMI 采集统计")
                self.lbl_k_complete.configure(text="已采帧数")
                self.lbl_k_partial.configure(text="读取丢帧")
                self.lbl_k_missing.configure(text="输出规格")
                self.lbl_complete.configure(text=str(t["capture_frames"]), fg=C_OK)
                self.lbl_partial.configure(text=str(t["capture_dropped"]), fg=C_WARN if t["capture_dropped"] else C_FG)
                self.lbl_missing.configure(text="1024×480", fg=C_ACCENT)

                raw_sz = t["capture_raw_size"]
                raw_txt = f"{raw_sz[0]}×{raw_sz[1]}" if raw_sz else "--"
                crop_txt = "y=48..527" if t["capture_crop_mode"] == "hdmi_band" else "全帧缩放"
                self.lbl_c2_title.configure(text="采集卡与裁切")
                self.lbl_k_halves.configure(text="采集设备")
                self.lbl_k_intmiss.configure(text="原始输入")
                self.lbl_k_duplate.configure(text="裁切方式")
                self.lbl_halves.configure(text=f"HDMI #{t['capture_index']}", fg=C_FG)
                self.lbl_intmiss.configure(text=raw_txt, fg=C_FG)
                self.lbl_duplate.configure(text=crop_txt, fg=C_ACCENT)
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
        self._after_tele = self.root.after(220, self._tick_telemetry)

    def on_close(self):
        self._closing = True
        for aid in (self._after_video, self._after_tele):
            try:
                self.root.after_cancel(aid)
            except Exception:
                pass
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
        if screenshot_dir:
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
        )
        if args.demo:
            session.start_demo("panorama")
        elif args.auto_listen:
            session.start_listening()
        elif args.auto_capture:
            session.start_capture()

        root = tk.Tk()
        StitchStudioApp(root, session)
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
