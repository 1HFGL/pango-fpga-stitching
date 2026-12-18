"""Optical closed-loop lab bridge for MES50HP (OPT_CTRL_EN=1 DevFast builds).

Encodes 64-bit register/control commands into 4-strip Biphase-Mark (BMC) black-and-white
cards displayed on a monitor facing the left OV5640 camera, and decodes the 64-bit B&W
telemetry/ACK strip embedded at y=564..579 of the 1024x600 HDMI capture stream.
"""
import argparse
import ctypes
import json
import os
from pathlib import Path
import random
import shlex
import subprocess
import sys
import tempfile
import time

import cv2
import numpy as np

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import hdmi_capture
import uart_push_params


# -----------------------------------------------------------------------------
# 1. Bit-exact CRC & Optical Packet / BMC Card Codec (matches rtl/lab/opt_ctrl_rx.v)
# -----------------------------------------------------------------------------
STATUS_NAMES = {0: "IDLE", 1: "OK", 2: "BAD_ARG", 3: "SCCB_ERR"}

ACTION_MAP = {
    "clr_err": 0x01,
    "hdmi_reinit": 0x02,
    "auto_calib": 0x03,
    "auto_cancel": 0x04,
    "preset": 0x05,
    "veg_base": 0x06,
    "release_all": 0x07,
}

TELEM_NAMED = {
    "status": [0x00],
    "auto_xy": [0x01],
    "auto_tilt": [0x02],
    "wb": [0x03],
    "veg": [0x04],
    "fps": [0x05],
    "sccb": [0x30],
    "ping": [0xFF],
    "hl": list(range(0x10, 0x19)),
    "hr": list(range(0x19, 0x22)),
    "ov": [0x22],
    "geom": [*range(0x10, 0x23)],
    "all": [0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x30, 0x22],
}


def crc4_18(bits18: int) -> int:
    c = 0xF
    for k in range(17, -1, -1):
        bit = (bits18 >> k) & 1
        if ((c >> 3) ^ bit) & 1:
            c = ((c << 1) & 0xF) ^ 0x3
        else:
            c = (c << 1) & 0xF
    return c


def crc16_ccitt_false(body48: int) -> int:
    c = 0xFFFF
    for k in range(47, -1, -1):
        bit = (body48 >> k) & 1
        if ((c >> 15) ^ bit) & 1:
            c = ((c << 1) & 0xFFFF) ^ 0x1021
        else:
            c = (c << 1) & 0xFFFF
    return c


def crc8_07(payload56: int) -> int:
    c = 0x00
    for k in range(55, -1, -1):
        bit = (payload56 >> k) & 1
        if ((c >> 7) ^ bit) & 1:
            c = ((c << 1) & 0xFF) ^ 0x07
        else:
            c = (c << 1) & 0xFF
    return c


def encode_packet(seq: int, op_addr: int, data: int, force: bool = False) -> int:
    if not (0 <= seq <= 63):
        raise ValueError("seq must be in 0..63")
    if not (0 <= op_addr <= 255):
        raise ValueError("op_addr must be in 0..255")
    flags = 1 if force else 0
    body48 = (flags << 46) | ((seq & 0x3F) << 40) | ((op_addr & 0xFF) << 32) | (data & 0xFFFFFFFF)
    return (body48 << 16) | crc16_ccitt_false(body48)


def packet_slices(pkt64: int):
    return [(pkt64 >> 48) & 0xFFFF, (pkt64 >> 32) & 0xFFFF, (pkt64 >> 16) & 0xFFFF, pkt64 & 0xFFFF]


def encode_strip_runs(strip_id: int, slice16: int):
    """Return [(is_white, units)] totaling 66u matching opt_ctrl_rx.v."""
    word18 = ((strip_id & 0x3) << 16) | (slice16 & 0xFFFF)
    bits22 = (word18 << 4) | crc4_18(word18)
    runs = [
        (False, 2),  # 2u black envelope primer
        (True, 4),   # 4u white quiet zone
        (False, 4),  # Start Sync 4B : 1W : 2B : 1W (8u)
        (True, 1),
        (False, 2),
        (True, 1),
    ]
    cur_white = False  # Forced flip after White r3 -> Bit 0 always starts Black
    for k in range(21, -1, -1):
        bit = (bits22 >> k) & 1
        if bit == 0:
            runs.append((cur_white, 2))
            cur_white = not cur_white
        else:
            runs.append((cur_white, 1))
            cur_white = not cur_white
            runs.append((cur_white, 1))
            cur_white = not cur_white
    # Stop Sync: 3u opposite + 1u explicit closing flip + 4u white trailing quiet
    runs.append((cur_white, 3))
    runs.append((not cur_white, 1))
    runs.append((True, 4))
    return runs


def render_optical_card(
    pkt64: int,
    width: int = 1920,
    height: int = 1080,
    card_scale: float = 0.88,
    white_val: int = 245,
    black_val: int = 10,
) -> np.ndarray:
    """Render a 4-strip BMC black-and-white command card as BGR uint8."""
    if not (0.35 <= card_scale <= 0.96):
        raise ValueError("card_scale must be in [0.35, 0.96]")
    img = np.full((height, width, 3), white_val, dtype=np.uint8)
    box_w = width * card_scale
    box_h = height * min(0.92, card_scale * 1.045)
    x0 = (width - box_w) * 0.5
    y0 = (height - box_h) * 0.5
    u_px = box_w / 66.0

    slices = packet_slices(pkt64)
    # 4 strips each 22% of box_h with 4% white gaps (4*0.22 + 3*0.04 = 1.00)
    for sid, sl in enumerate(slices):
        sy0 = int(round(y0 + sid * 0.26 * box_h))
        sy1 = int(round(y0 + (sid * 0.26 + 0.22) * box_h))
        runs = encode_strip_runs(sid, sl)
        acc_u = 0
        for is_white, units in runs:
            rx0 = int(round(x0 + acc_u * u_px))
            acc_u += units
            rx1 = int(round(x0 + acc_u * u_px))
            if not is_white:
                img[sy0:sy1, rx0:rx1] = black_val
    return img


def render_blank_card(width: int = 1920, height: int = 1080, val: int = 245) -> np.ndarray:
    return np.full((height, width, 3), val, dtype=np.uint8)


# -----------------------------------------------------------------------------
# 2. HDMI Bottom-Bar 64-bit Telemetry Decoder (matches osd_overlay.v y=564..579)
# -----------------------------------------------------------------------------
def _signed(val: int, bits: int) -> int:
    sign = 1 << (bits - 1)
    return (val - (1 << bits)) if (val & sign) else val


def interpret_telemetry_slot(sel: int, data: int) -> dict:
    if sel == 0x00:
        return dict(
            slot="status",
            auto_status=(data >> 30) & 3,
            view_mode=(data >> 28) & 3,
            blend_mode=(data >> 26) & 3,
            en_color=(data >> 25) & 1,
            en_dp=(data >> 24) & 1,
            en_osd=(data >> 23) & 1,
            hmi_ovr=(data >> 22) & 1,
            cam_sync_ok=(data >> 21) & 1,
            cam_drop_l=(data >> 20) & 1,
            cam_drop_r=(data >> 19) & 1,
            sccb_err=(data >> 18) & 1,
            stat_luma_diff=(data >> 8) & 0xFF,
            cam_sync_line_err=data & 0xFF,
        )
    if sel == 0x01:
        dx_q4 = _signed((data >> 16) & 0x1FFF, 13)
        dy_q4 = _signed(data & 0x7FF, 11)
        return dict(slot="auto_xy", dx_q4=dx_q4, dx_px=dx_q4 / 16.0, dy_q4=dy_q4, dy_px=dy_q4 / 16.0)
    if sel == 0x02:
        tilt = _signed((data >> 16) & 0xFFFF, 16)
        shear = _signed(data & 0xFFFF, 16)
        return dict(slot="auto_tilt", tilt_q16=tilt, shear_q16=shear)
    if sel == 0x03:
        wb_r = (data >> 16) & 0xFFF
        wb_b = data & 0x7FF
        return dict(slot="wb", wb_r_hex=f"0x{wb_r:03x}", wb_b_hex=f"0x{wb_b:03x}", wb_r=wb_r, wb_b=wb_b)
    if sel == 0x04:
        return dict(
            slot="veg",
            veg_phase=(data >> 30) & 3,
            veg_paused=(data >> 29) & 1,
            veg_period=(data >> 22) & 0x7F,
            veg_red_cnt=(data >> 17) & 0x1F,
            veg_yel_cnt=(data >> 12) & 0x1F,
            veg_gry_cnt=(data >> 7) & 0x1F,
        )
    if sel == 0x05:
        return dict(
            slot="fps",
            out_fps=(data >> 24) & 0xFF,
            pair_fps=(data >> 16) & 0xFF,
            cam_fps=(data >> 8) & 0xFF,
            opt_rx_cnt=data & 0xFF,
        )
    if 0x10 <= sel <= 0x18:
        val28 = _signed(data & 0x0FFFFFFF, 28)
        return dict(slot=f"h_l_{sel - 0x10}", q12_16=val28, value=val28 / 65536.0)
    if 0x19 <= sel <= 0x21:
        val28 = _signed(data & 0x0FFFFFFF, 28)
        return dict(slot=f"h_r_{sel - 0x19}", q12_16=val28, value=val28 / 65536.0)
    if sel == 0x22:
        return dict(slot="ov", ov_x_start=data & 0x7FF, ov_x_end=(data >> 16) & 0x7FF)
    if sel == 0x30:
        word24 = data & 0xFFFFFF
        return dict(
            slot="sccb",
            sccb_busy=(data >> 31) & 1,
            sccb_l_ok=(data >> 30) & 1,
            sccb_r_ok=(data >> 29) & 1,
            last_reg=f"0x{(word24 >> 8) & 0xFFFF:04x}",
            last_val=f"0x{word24 & 0xFF:02x}",
        )
    if sel == 0xFF:
        return dict(slot="ping", cookie_hex=f"0x{data:08x}")
    return dict(slot=f"0x{sel:02x}", raw_hex=f"0x{data:08x}")


def extract_full_1024x600(raw_bgr: np.ndarray, viewport=None) -> np.ndarray:
    """Map raw UVC capture frame to exact 1024x600 FPGA raster without cropping OSD bars."""
    if raw_bgr is None or getattr(raw_bgr, "size", 0) == 0:
        raise ValueError("Empty capture frame")
    if raw_bgr.ndim == 2:
        bgr = cv2.cvtColor(raw_bgr, cv2.COLOR_GRAY2BGR)
    elif raw_bgr.ndim == 3 and raw_bgr.shape[2] == 4:
        bgr = cv2.cvtColor(raw_bgr, cv2.COLOR_BGRA2BGR)
    elif raw_bgr.ndim == 3 and raw_bgr.shape[2] == 2:
        bgr = cv2.cvtColor(raw_bgr, cv2.COLOR_YUV2BGR_YUY2)
    else:
        bgr = raw_bgr
    lock = viewport if isinstance(viewport, hdmi_capture.CaptureViewport) else hdmi_capture.CaptureViewport(viewport or "auto")
    x, y, w, h = lock.resolve(bgr, "hdmi_band")
    cropped = bgr[y : y + h, x : x + w]
    if (w, h) != hdmi_capture.RASTER:
        interp = cv2.INTER_AREA if w > 1024 or h > 600 else cv2.INTER_LINEAR
        cropped = cv2.resize(cropped, hdmi_capture.RASTER, interpolation=interp)
    return cropped


def decode_hdmi_telemetry(full_1024x600_bgr: np.ndarray):
    """Decode the 64-bit B&W telemetry strip at y=564..579, x=116..907. Returns dict or None."""
    if full_1024x600_bgr.shape[:2] != (600, 1024):
        full_1024x600_bgr = extract_full_1024x600(full_1024x600_bgr)
    # Use integer luma approximation matching FPGA Y8 = (R + 2G + B) >> 2
    strip = full_1024x600_bgr[566:578, :, :].astype(np.int32)
    luma = (strip[:, :, 2] + 2 * strip[:, :, 1] + strip[:, :, 0]) >> 2

    anchor_l = float(np.mean(luma[:, 118:126]))
    anchor_r = float(np.mean(luma[:, 898:906]))
    contrast = anchor_l - anchor_r
    if contrast < 60.0:
        return None
    thr = 0.5 * (anchor_l + anchor_r)

    word64 = 0
    for i in range(64):
        x0 = 128 + i * 12 + 3
        val = float(np.mean(luma[:, x0 : x0 + 6]))
        bit = 1 if val > thr else 0
        word64 = (word64 << 1) | bit

    magic = (word64 >> 56) & 0xFF
    rx_crc = word64 & 0xFF
    payload56 = word64 >> 8
    if magic != 0xA5 or crc8_07(payload56) != rx_crc:
        return None

    last_seq = (word64 >> 50) & 0x3F
    last_status = (word64 >> 48) & 0x03
    telem_sel = (word64 >> 40) & 0xFF
    telem_data = (word64 >> 8) & 0xFFFFFFFF
    return dict(
        seq=last_seq,
        status_code=last_status,
        status=STATUS_NAMES.get(last_status, f"UNK({last_status})"),
        telem_sel=telem_sel,
        telem_data=telem_data,
        telem_hex=f"0x{telem_data:08x}",
        decoded=interpret_telemetry_slot(telem_sel, telem_data),
        raw_hex=f"0x{word64:016x}",
        contrast=round(contrast, 1),
    )


# -----------------------------------------------------------------------------
# 3. Windows Monitor Enumeration & Display Backends
# -----------------------------------------------------------------------------
def list_windows_monitors():
    """Return list of monitor dicts [{index, x, y, width, height, primary}]."""
    if sys.platform != "win32":
        return [dict(index=0, x=0, y=0, width=1920, height=1080, primary=True)]
    user32 = ctypes.windll.user32
    try:
        user32.SetProcessDPIAware()
    except Exception:
        pass

    class RECT(ctypes.Structure):
        _fields_ = [("left", ctypes.c_long), ("top", ctypes.c_long),
                    ("right", ctypes.c_long), ("bottom", ctypes.c_long)]

    class MONITORINFO(ctypes.Structure):
        _fields_ = [("cbSize", ctypes.c_ulong), ("rcMonitor", RECT),
                    ("rcWork", RECT), ("dwFlags", ctypes.c_ulong)]

    monitors = []
    cb_type = ctypes.WINFUNCTYPE(
        ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p,
        ctypes.POINTER(RECT), ctypes.c_ssize_t,
    )
    user32.GetMonitorInfoW.argtypes = [ctypes.c_void_p, ctypes.POINTER(MONITORINFO)]
    user32.GetMonitorInfoW.restype = ctypes.c_int
    user32.EnumDisplayMonitors.argtypes = [
        ctypes.c_void_p, ctypes.c_void_p, cb_type, ctypes.c_ssize_t,
    ]
    user32.EnumDisplayMonitors.restype = ctypes.c_int

    def _cb(hmon, _hdc, _lprect, _lparam):
        info = MONITORINFO()
        info.cbSize = ctypes.sizeof(MONITORINFO)
        if user32.GetMonitorInfoW(hmon, ctypes.byref(info)):
            r = info.rcMonitor
            monitors.append(dict(
                x=int(r.left), y=int(r.top),
                width=int(r.right - r.left), height=int(r.bottom - r.top),
                primary=bool(info.dwFlags & 1),
            ))
        return 1

    user32.EnumDisplayMonitors(None, None, cb_type(_cb), 0)
    monitors.sort(key=lambda m: (not m["primary"], m["x"], m["y"]))
    for idx, m in enumerate(monitors):
        m["index"] = idx
    return monitors


def read_bgr_unicode(path: Path, flags=cv2.IMREAD_COLOR):
    data = np.fromfile(str(path), dtype=np.uint8)
    return cv2.imdecode(data, flags) if data.size else None


def write_image_unicode(path: Path, img: np.ndarray):
    path.parent.mkdir(parents=True, exist_ok=True)
    ext = path.suffix or ".png"
    ok, buf = cv2.imencode(ext, img)
    if not ok:
        raise OSError(f"Failed to encode image {path}")
    buf.tofile(str(path))


def _build_display_argv(template: str, path: Path) -> list:
    raw_tokens = shlex.split(template, posix=(os.name != "nt"))
    argv = []
    path_s = str(path)
    for tok in raw_tokens:
        if os.name == "nt" and len(tok) >= 2 and tok[0] == tok[-1] and tok[0] in ('"', "'"):
            tok = tok[1:-1]
        argv.append(tok.replace("{path}", path_s))
    if not argv:
        raise ValueError("--display-cmd produced an empty command")
    return argv


class CardDisplay:
    """Display optical B&W cards or test scenes on a monitor, file, or external command."""

    def __init__(self, mode="monitor", monitor_index=1, card_out=None, display_cmd=None, width=1920, height=1080):
        self.mode = mode
        self.card_out = Path(card_out) if card_out else None
        self.display_cmd = display_cmd
        self.width = width
        self.height = height
        self._root = None
        self._label = None
        self._photo = None
        self._tmp_dir = None
        self._hidden = False

        if mode == "monitor":
            mons = list_windows_monitors()
            if not mons:
                raise RuntimeError("No displays detected")
            if monitor_index < 0 or monitor_index >= len(mons):
                raise ValueError(f"monitor_index {monitor_index} out of range (found {len(mons)} monitors)")
            mon = mons[monitor_index]
            self.width, self.height = mon["width"], mon["height"]
            import tkinter as tk
            self._root = tk.Tk()
            self._root.overrideredirect(True)
            self._root.attributes("-topmost", True)
            self._root.geometry(f"{mon['width']}x{mon['height']}+{mon['x']}+{mon['y']}")
            self._root.configure(bg="white")
            self._label = tk.Label(self._root, borderwidth=0, highlightthickness=0, bg="white")
            self._label.pack(fill="both", expand=True)
            self._root.update()
        elif mode == "cmd":
            if not display_cmd or "{path}" not in display_cmd:
                raise ValueError("--display-cmd must contain {path}")
            self._tmp_dir = tempfile.TemporaryDirectory(prefix="mes50hp_opt_")

    def show_bgr(self, bgr: np.ndarray):
        if bgr.shape[1] != self.width or bgr.shape[0] != self.height:
            bgr = cv2.resize(bgr, (self.width, self.height), interpolation=cv2.INTER_AREA)
        if self.mode == "monitor":
            from PIL import Image, ImageTk
            if self._hidden:
                self._root.deiconify()
                self._root.attributes("-topmost", True)
                self._hidden = False
            rgb = cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)
            img = Image.fromarray(rgb)
            self._photo = ImageTk.PhotoImage(img)
            self._label.configure(image=self._photo)
            self._root.update_idletasks()
            self._root.update()
        elif self.mode == "file":
            out = self.card_out or Path("opt_card.png")
            write_image_unicode(out, bgr)
        elif self.mode == "cmd":
            p = Path(self._tmp_dir.name) / "card.png"
            write_image_unicode(p, bgr)
            argv = _build_display_argv(self.display_cmd, p)
            subprocess.run(argv, shell=False, check=True)

    def hide(self):
        if self.mode == "monitor" and self._root is not None and not self._hidden:
            self._root.withdraw()
            self._root.update_idletasks()
            self._root.update()
            self._hidden = True

    def show_image_file(self, path: Path):
        img = read_bgr_unicode(path, cv2.IMREAD_COLOR)
        if img is None:
            raise FileNotFoundError(f"Cannot read scene image: {path}")
        self.show_bgr(img)

    def pump(self):
        if self._root is not None:
            self._root.update_idletasks()
            self._root.update()

    def close(self):
        if self._root is not None:
            try:
                self._root.destroy()
            except Exception:
                pass
            self._root = None
        if self._tmp_dir is not None:
            self._tmp_dir.cleanup()
            self._tmp_dir = None


# -----------------------------------------------------------------------------
# 4. Closed-Loop Session (Capture + Optical TX + ACK Verification)
# -----------------------------------------------------------------------------
class OpticalBridgeSession:
    def __init__(self, display: CardDisplay, capture_index: int = 0, fourcc: str = "YUY2",
                 viewport: str = "auto", card_scale: float = 0.88, timeout_s: float = 0.8,
                 retries: int = 3, verbose: bool = False):
        self.display = display
        self.card_scale = card_scale
        self.timeout_s = timeout_s
        self.retries = retries
        self.verbose = verbose
        self.vp = hdmi_capture.CaptureViewport(viewport)
        self.cap = hdmi_capture.open_capture_device(
            capture_index, fourcc=fourcc, fps=60, min_fps=25,
            log=((lambda m: print(m, file=sys.stderr)) if verbose else None),
        )
        if self.cap is None:
            raise RuntimeError(f"Failed to open USB HDMI capture device index {capture_index}")
        self._last_seq = None

    def close(self):
        if self.cap is not None:
            self.cap.release()
            self.cap = None
        if self.display is not None:
            self.display.close()

    def grab_frame(self, flush: int = 2):
        raw = None
        for _ in range(max(1, flush)):
            self.display.pump()
            ok, frame = self.cap.read()
            if ok and frame is not None:
                raw = frame
        if raw is None:
            raise RuntimeError("Capture device returned no frame")
        full = extract_full_1024x600(raw, self.vp)
        active = full[hdmi_capture.BAND].copy()
        telem = decode_hdmi_telemetry(full)
        if telem is not None:
            self._last_seq = telem["seq"]
        return full, active, telem

    def poll_telemetry(self, timeout_s: float = 0.5):
        deadline = time.monotonic() + timeout_s
        while time.monotonic() < deadline:
            full, active, telem = self.grab_frame(flush=1)
            if telem is not None:
                return full, active, telem
            time.sleep(0.01)
        return None, None, None

    def ensure_synced_seq(self) -> int:
        if self._last_seq is None:
            _, _, telem = self.poll_telemetry(timeout_s=0.35)
            if telem is not None:
                self._last_seq = telem["seq"]
        if self._last_seq is None:
            self.ping()
        if self._last_seq is None:
            raise TimeoutError("Cannot synchronize baseline seq: HDMI telemetry unavailable")
        return self._last_seq

    def next_seq(self) -> int:
        cur = self.ensure_synced_seq()
        return (cur % 63) + 1

    def ping(self, cookie: int = None, seq: int = None) -> dict:
        if cookie is None:
            cookie = random.getrandbits(32)
        cookie &= 0xFFFFFFFF
        return self.send_command(0x0F, cookie, seq=seq, force=True)

    def send_command(self, op_addr: int, data: int, seq: int = None, force: bool = False, expect_fn=None):
        if not (0 <= op_addr <= 0xFF):
            raise ValueError(f"op_addr must be in [0..0xFF], got {op_addr}")
        if force and (op_addr != 0x0F):
            raise ValueError(
                f"force_exec is restricted to idempotent NOP_PING (0x0F); refused for op=0x{op_addr:02x}"
            )
        if seq is not None and not (1 <= seq <= 63):
            raise ValueError(f"seq must be in [1..63], got {seq}")

        init_telem = None
        if op_addr != 0x0F:
            # Non-PING commands strictly require a verified live baseline seq and a distinct next seq
            # so a stale HDMI frame can never be mistaken for an ACK of the newly displayed card.
            prior_seq = self.ensure_synced_seq()
            if seq is None:
                seq = (prior_seq % 63) + 1
            if seq == prior_seq:
                raise ValueError(
                    f"Explicit seq={seq} equals current FPGA last_seq={prior_seq}; "
                    f"cannot reuse seq for non-PING op=0x{op_addr:02x}"
                )
            same_or_unknown = False
        else:
            cookie = data & 0xFFFFFFFF
            base_expect = expect_fn
            expect_fn = lambda t, c=cookie, fn=base_expect: (
                t["telem_sel"] == 0xFF and t["telem_data"] == c and (fn is None or fn(t))
            )
            if self._last_seq is None:
                _, _, init_telem = self.poll_telemetry(timeout_s=0.15)
            prior_seq = self._last_seq
            if seq is None:
                seq = 1 if prior_seq is None else ((prior_seq % 63) + 1)
            if (seq == prior_seq) and not force:
                raise ValueError(
                    f"Explicit seq={seq} equals current FPGA last_seq={prior_seq}; "
                    "omit --seq or pass --force with a fresh cookie for NOP_PING"
                )
            if init_telem is not None and init_telem["seq"] == seq and expect_fn(init_telem):
                raise ValueError(
                    f"Explicit PING (seq={seq}, cookie=0x{cookie:08x}) already matches current telemetry; "
                    "use a fresh cookie or omit --seq"
                )
            same_or_unknown = (prior_seq is None) or (seq == prior_seq)

        t0 = time.monotonic()
        for attempt in range(1, self.retries + 1):
            if force and (attempt > 1 or same_or_unknown):
                self.display.show_bgr(render_blank_card(self.display.width, self.display.height))
                time.sleep(0.12)
            pkt64 = encode_packet(seq, op_addr, data, force=force)
            card = render_optical_card(pkt64, self.display.width, self.display.height, self.card_scale)
            self.display.show_bgr(card)
            if same_or_unknown:
                # Allow >=2 camera frames + UVC buffer flush before accepting a matching seq
                time.sleep(0.08)
                self.grab_frame(flush=4)

            deadline = time.monotonic() + self.timeout_s
            while time.monotonic() < deadline:
                _, _, telem = self.grab_frame(flush=1)
                if telem is not None and telem["seq"] == seq:
                    if expect_fn is None or expect_fn(telem):
                        rtt_ms = (time.monotonic() - t0) * 1000.0
                        return dict(ok=(telem["status"] == "OK"), rtt_ms=round(rtt_ms, 1),
                                    attempt=attempt, **telem)
                time.sleep(0.012)
            # Before retrying non-force command, re-check if FPGA actually executed it
            _, _, check = self.poll_telemetry(timeout_s=0.12)
            if check is not None and check["seq"] == seq and (expect_fn is None or expect_fn(check)):
                rtt_ms = (time.monotonic() - t0) * 1000.0
                return dict(ok=(check["status"] == "OK"), rtt_ms=round(rtt_ms, 1),
                            attempt=attempt, **check)
        # Clear cached seq on timeout so recovery commands must re-sync against live FPGA state
        self._last_seq = None
        raise TimeoutError(f"Optical command op=0x{op_addr:02x} seq={seq} timed out after {self.retries} attempts")

    def verify_live_calib(self, hl: list, hr: list, ov_s: int, ov_e: int) -> tuple:
        expected = [(0x10 + i, v & 0x0FFFFFFF) for i, v in enumerate(hl)] + \
                   [(0x19 + i, v & 0x0FFFFFFF) for i, v in enumerate(hr)] + \
                   [(0x22, ((ov_e & 0x7FF) << 16) | (ov_s & 0x7FF))]
        mismatches = []
        for sid, exp_val in expected:
            res = self.send_command(0x60, sid, expect_fn=lambda t, s=sid: t["telem_sel"] == s)
            got_val = res["telem_data"] & 0xFFFFFFFF
            if got_val != exp_val:
                mismatches.append(dict(slot=f"0x{sid:02x}", expected=f"0x{exp_val:08x}", got=f"0x{got_val:08x}"))
        return (len(mismatches) == 0), mismatches

    def push_calib_words(self, hl: list, hr: list, ov_s: int, ov_e: int, commit_settle_s: float = 0.04) -> dict:
        write_cmds = [(i, v & 0x0FFFFFFF) for i, v in enumerate(hl)] + \
                     [(16 + i, v & 0x0FFFFFFF) for i, v in enumerate(hr)] + \
                     [(0x20, ov_s), (0x21, ov_e)]
        t0 = time.monotonic()
        # Clear any stale staging_dirty / uart_poisoned left by an earlier interrupted session or KEY7
        pre_abort = self.send_command(0xFE, 0)
        if not pre_abort["ok"]:
            raise RuntimeError(f"FPGA rejected pre-transaction CALIB_ABORT (0xFE): {pre_abort}")
        staged = False
        try:
            for op, val in write_cmds:
                # Mark staged BEFORE transmitting the first word so even an ACK-lost first write triggers ABORT
                staged = True
                res = self.send_command(op, val)
                if not res["ok"]:
                    raise RuntimeError(f"FPGA rejected op=0x{op:02x}: {res}")
            try:
                commit_res = self.send_command(0xFF, 0)
                if not commit_res["ok"]:
                    raise RuntimeError(f"FPGA rejected CALIB_COMMIT (0xFF): {commit_res}")
            except TimeoutError:
                # COMMIT may have executed despite lost ACK: resync seq and check live registers
                self.ping()
                if commit_settle_s > 0:
                    time.sleep(commit_settle_s)
                live_ok, mismatches = self.verify_live_calib(hl, hr, ov_s, ov_e)
                if not live_ok:
                    raise RuntimeError(f"CALIB_COMMIT timed out and live verification failed: {mismatches[:3]}")
                # Even when live matches (e.g. re-pushing identical matrix while COMMIT was lost),
                # always send & verify CALIB_ABORT (0xFE) to clear any residual opt_tx_active / staging_dirty.
                cleanup_res = self.send_command(0xFE, 0)
                if not cleanup_res["ok"]:
                    raise RuntimeError(f"CALIB_COMMIT timeout cleanup 0xFE rejected: {cleanup_res}")
                staged = False
            else:
                if commit_settle_s > 0:
                    time.sleep(commit_settle_s)
                live_ok, mismatches = self.verify_live_calib(hl, hr, ov_s, ov_e)
                if not live_ok:
                    raise RuntimeError(
                        f"CALIB_COMMIT reported OK but live geometry mismatched (e.g. KEY7 poisoned staging): {mismatches[:3]}"
                    )
                staged = False
        except Exception as orig_exc:
            if staged:
                try:
                    # Re-sync live seq with random-cookie PING before ABORT so ABORT cannot reuse a timed-out seq
                    self.ping()
                    abort_res = self.send_command(0xFE, 0)
                    if not abort_res["ok"]:
                        raise RuntimeError(f"Rollback 0xFE rejected: {abort_res}")
                except Exception as rb_exc:
                    raise RuntimeError(f"{orig_exc} (rollback CALIB_ABORT failed: {rb_exc})") from orig_exc
            raise
        elapsed = time.monotonic() - t0
        return dict(pushed_commands=len(write_cmds) + 2, verified_live_slots=19,
                    elapsed_s=round(elapsed, 3), ov_x_start=ov_s, ov_x_end=ov_e, ok=True)


# -----------------------------------------------------------------------------
# 5. Command Helpers & Argument Parsing
# -----------------------------------------------------------------------------
def parse_int(text: str) -> int:
    return int(text, 0)


def build_hmi_override_word(view=0, blend=2, color=1, dp=1, osd=1, ovr_en=1) -> int:
    return ((osd & 1) << 7) | ((dp & 1) << 6) | ((color & 1) << 5) | \
           ((blend & 3) << 3) | ((view & 3) << 1) | (ovr_en & 1)


def parse_sccb_spec(spec: str) -> int:
    parts = spec.split(":")
    if len(parts) != 3:
        raise ValueError("SCCB spec must be <l|r|both>:<0xREG>:<0xVAL>")
    tgt_map = {"l": 1, "left": 1, "r": 2, "right": 2, "both": 3, "lr": 3}
    tgt = tgt_map.get(parts[0].lower())
    if tgt is None:
        raise ValueError(f"Unknown SCCB target '{parts[0]}'")
    reg = parse_int(parts[1])
    val = parse_int(parts[2])
    if not (0 <= reg <= 0xFFFF and 0 <= val <= 0xFF):
        raise ValueError("SCCB reg must be 0..0xFFFF and val 0..0xFF")
    return (tgt << 24) | (reg << 8) | val


def parse_wb_spec(spec: str) -> int:
    parts = spec.split(":")
    if len(parts) != 2:
        raise ValueError("WB spec must be <0xR_GAIN>:<0xB_GAIN>")
    r_g, b_g = parse_int(parts[0]), parse_int(parts[1])
    if not (0x100 <= r_g <= 0xFFF and 0x100 <= b_g <= 0x7FF):
        raise ValueError("WB gains must be R in [0x100..0xFFF], B in [0x100..0x7FF]")
    return (r_g << 12) | b_g


def parse_veg_spec(spec: str) -> int:
    if spec.lower() == "off":
        return 0
    parts = spec.split(":")
    if len(parts) != 3:
        raise ValueError("VEG spec must be off or <exg>:<ymin>:<ymax>")
    exg, ymin, ymax = (parse_int(p) for p in parts)
    if not (0 <= exg <= 255 and 0 <= ymin < ymax <= 255):
        raise ValueError("VEG thresholds invalid (require 0 <= ymin < ymax <= 255)")
    return (ymax << 24) | (ymin << 16) | (exg << 8) | 1


def parse_color_gain_spec(spec: str) -> int:
    if spec.lower() == "off":
        return 0
    parts = spec.split(":")
    if len(parts) != 3:
        raise ValueError("Color gain spec must be off or <l|r>:<r|g|b|all>:<gain|off>")
    eye = {"l": 0, "left": 0, "r": 1, "right": 1}.get(parts[0].lower())
    ch = {"r": 0, "g": 1, "b": 2, "all": 3}.get(parts[1].lower())
    if eye is None or ch is None:
        raise ValueError("Color gain eye must be l|r and channel r|g|b|all")
    if parts[2].lower() == "off":
        # Bit [16]=1 distinguishes single eye/channel clear (incl. l:r -> eye=0, ch=0)
        # from 0x00000000 which clears all 6 channel overrides.
        return (1 << 16) | (ch << 2) | (eye << 1)
    gain = parse_int(parts[2])
    if not (128 <= gain <= 2048):
        raise ValueError("gain_q3_9 must be in [128..2048]")
    return (gain << 4) | (ch << 2) | (eye << 1) | 1


def resolve_cmd_args(args) -> tuple:
    if args.op is not None:
        return parse_int(args.op), parse_int(args.data or "0")
    if args.action:
        return 0x31, ACTION_MAP[args.action]
    if args.sccb:
        return 0x40, parse_sccb_spec(args.sccb)
    if args.wb:
        return 0x41, parse_wb_spec(args.wb)
    if args.veg:
        return 0x50, parse_veg_spec(args.veg)
    if args.color_gain:
        return 0x51, parse_color_gain_spec(args.color_gain)
    if args.release:
        return 0x30, 0
    if any(v is not None for v in (args.view, args.blend, args.color, args.dp, args.osd)):
        word = build_hmi_override_word(
            view=0 if args.view is None else args.view,
            blend=2 if args.blend is None else args.blend,
            color=1 if args.color is None else args.color,
            dp=1 if args.dp is None else args.dp,
            osd=1 if args.osd is None else args.osd,
            ovr_en=1,
        )
        return 0x30, word
    raise ValueError("Specify --op/--data or one of --action/--sccb/--wb/--veg/--color-gain/--view/--release")


def synthesize_hdmi_frame_with_telemetry(seq: int, status: int, sel: int, data: int) -> np.ndarray:
    """Create a synthetic 1024x600 BGR frame matching osd_overlay.v for offline self-tests."""
    frame = np.full((600, 1024, 3), (40, 32, 24), dtype=np.uint8)
    frame[0:48, :] = hdmi_capture.OSD_BGR[0]
    frame[528:600, :] = hdmi_capture.OSD_BGR[1]
    payload56 = (0xA5 << 48) | ((seq & 0x3F) << 42) | ((status & 3) << 40) | ((sel & 0xFF) << 32) | (data & 0xFFFFFFFF)
    word64 = (payload56 << 8) | crc8_07(payload56)
    frame[564:580, 116:128] = (255, 255, 255)
    frame[564:580, 896:908] = (16, 12, 8)
    for i in range(64):
        bit = (word64 >> (63 - i)) & 1
        x0 = 128 + i * 12
        frame[564:580, x0 : x0 + 12] = (255, 255, 255) if bit else (16, 12, 8)
    return frame


def self_test():
    pkt = encode_packet(7, 0x0F, 0xCAFEBABE, force=False)
    assert len(packet_slices(pkt)) == 4
    for sid, sl in enumerate(packet_slices(pkt)):
        runs = encode_strip_runs(sid, sl)
        assert sum(u for _, u in runs) == 66
    card = render_optical_card(pkt, 1920, 1080, 0.88)
    assert card.shape == (1080, 1920, 3)

    # Verify synthetic HDMI telemetry round-trip + hdmi_capture viewport safety
    synth = synthesize_hdmi_frame_with_telemetry(29, 1, 0xFF, 0x1234ABCD)
    vp = hdmi_capture.CaptureViewport("auto")
    active = hdmi_capture.normalize_hdmi_capture_frame(synth, "hdmi_band", vp)
    assert active.shape == (480, 1024, 3) and vp.metadata["geometry_verified"]
    dec = decode_hdmi_telemetry(synth)
    assert dec is not None and dec["seq"] == 29 and dec["status"] == "OK" and dec["telem_data"] == 0x1234ABCD

    # Verify MJPG Q=70 + 1920x1080 pillarbox compression resilience
    canvas = np.zeros((1080, 1920, 3), dtype=np.uint8)
    scaled = cv2.resize(synth, (1843, 1080), interpolation=cv2.INTER_LINEAR)
    x_pad = (1920 - 1843) // 2
    canvas[:, x_pad : x_pad + 1843] = scaled
    ok, buf = cv2.imencode(".jpg", canvas, [int(cv2.IMWRITE_JPEG_QUALITY), 70])
    assert ok
    decoded_jpg = cv2.imdecode(buf, cv2.IMREAD_COLOR)
    vp2 = hdmi_capture.CaptureViewport("auto")
    full_rec = extract_full_1024x600(decoded_jpg, vp2)
    assert vp2.metadata["viewport_mode"] == "pillarbox-osd", vp2.metadata
    dec2 = decode_hdmi_telemetry(full_rec)
    assert dec2 is not None and dec2["seq"] == 29 and dec2["telem_data"] == 0x1234ABCD, dec2
    print("OPT_CTRL_BRIDGE SELF-TEST PASS (codec + 66u BMC + MJPG70/1080p pillarbox telemetry)")


def _make_display(args) -> CardDisplay:
    return CardDisplay(
        mode=args.display,
        monitor_index=args.monitor,
        card_out=getattr(args, "card_out", None),
        display_cmd=args.display_cmd,
        width=args.card_width,
        height=args.card_height,
    )


def _save_snaps(session: OpticalBridgeSession, restore_scene: str, snap: str, snap_full: str, settle_s: float):
    if restore_scene:
        session.display.show_image_file(Path(restore_scene))
        time.sleep(settle_s)
    elif snap or snap_full:
        session.display.hide()
        time.sleep(settle_s)
    if snap or snap_full:
        full, active, telem = session.grab_frame(flush=4)
        if snap:
            write_image_unicode(Path(snap), active)
        if snap_full:
            write_image_unicode(Path(snap_full), full)
        return telem
    return None


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--self-test", action="store_true", help="Run offline codec & telemetry self-test")
    p.add_argument("--display", choices=("monitor", "file", "cmd"), default="monitor")
    p.add_argument("--monitor", type=int, default=1, help="Windows monitor index (see list-monitors)")
    p.add_argument("--card-out", type=Path, default=None, help="Output PNG path when --display file")
    p.add_argument("--display-cmd", default=None, help="External command template with {path}")
    p.add_argument("--card-width", type=int, default=1920)
    p.add_argument("--card-height", type=int, default=1080)
    p.add_argument("--card-scale", type=float, default=0.88)
    p.add_argument("--capture-index", type=int, default=0)
    p.add_argument("--fourcc", choices=("YUY2", "MJPG"), default="YUY2")
    p.add_argument("--viewport", default="auto")
    p.add_argument("--timeout", type=float, default=0.8)
    p.add_argument("--retries", type=int, default=3)
    p.add_argument("--verbose", action="store_true")

    sub = p.add_subparsers(dest="subcmd")

    sub.add_parser("list-monitors", help="List Windows display monitors")

    sp_dec = sub.add_parser("decode-frame", help="Decode 64-bit HDMI telemetry from a saved image")
    sp_dec.add_argument("image", type=Path)

    def add_cmd_flags(sp):
        sp.add_argument("--op", help="8-bit register/command address (e.g. 0x30)")
        sp.add_argument("--data", help="32-bit data word (e.g. 0x000000eb)")
        sp.add_argument("--seq", type=int, default=None)
        sp.add_argument("--force", action="store_true")
        sp.add_argument("--view", type=int, choices=(0, 1, 2, 3))
        sp.add_argument("--blend", type=int, choices=(0, 1, 2, 3))
        sp.add_argument("--color", type=int, choices=(0, 1))
        sp.add_argument("--dp", type=int, choices=(0, 1))
        sp.add_argument("--osd", type=int, choices=(0, 1))
        sp.add_argument("--release", action="store_true", help="Release HMI override to physical keys")
        sp.add_argument("--action", choices=tuple(ACTION_MAP.keys()))
        sp.add_argument("--sccb", help="<l|r|both>:<0xREG>:<0xVAL>")
        sp.add_argument("--wb", help="<0xR_GAIN>:<0xB_GAIN>")
        sp.add_argument("--veg", help="off or <exg>:<ymin>:<ymax>")
        sp.add_argument("--color-gain", help="off or <l|r>:<r|g|b|all>:<gain|off>")

    sp_ren = sub.add_parser("render", help="Render a single B&W optical card PNG offline")
    add_cmd_flags(sp_ren)
    sp_ren.add_argument("--out", type=Path, required=True)

    sp_ping = sub.add_parser("ping", help="Verify round-trip optical link with random 32-bit cookie")
    sp_ping.add_argument("--cookie", default=None)

    sp_cmd = sub.add_parser("cmd", help="Send one optical command and verify HDMI ACK")
    add_cmd_flags(sp_cmd)
    sp_cmd.add_argument("--restore-scene", default=None, help="Scene PNG to show after ACK")
    sp_cmd.add_argument("--settle", type=float, default=0.35)
    sp_cmd.add_argument("--snap", default=None, help="Save 1024x480 active PNG after command")
    sp_cmd.add_argument("--snap-full", default=None, help="Save 1024x600 full PNG after command")

    sp_rd = sub.add_parser("read", help="Read one or more telemetry slots from FPGA")
    sp_rd.add_argument("--slots", default="all", help="Comma-separated slot names or hex IDs")

    sp_cal = sub.add_parser("push-calib", help="Optically push full 20-word stereo homography + COMMIT")
    sp_cal.add_argument("params", type=Path)
    sp_cal.add_argument("--unsafe-skip-gate", action="store_true")
    sp_cal.add_argument("--restore-scene", default=None)
    sp_cal.add_argument("--settle", type=float, default=0.45)
    sp_cal.add_argument("--snap", default=None)
    sp_cal.add_argument("--snap-full", default=None)

    sp_pair = sub.add_parser("capture-pair", help="Switch VIEW 1/2/0 optically to grab synchronized raw eyes + pano")
    sp_pair.add_argument("--out-dir", type=Path, required=True)
    sp_pair.add_argument("--scene", default=None, help="Scene PNG to display during capture")
    sp_pair.add_argument("--settle", type=float, default=0.4)
    sp_pair.add_argument("--keep-override", action="store_true")

    args = p.parse_args()
    if args.self_test:
        self_test()
        return 0
    if not args.subcmd:
        p.print_help()
        return 1

    if args.subcmd == "list-monitors":
        print(json.dumps(list_windows_monitors(), indent=2))
        return 0

    if args.subcmd == "decode-frame":
        img = read_bgr_unicode(args.image, cv2.IMREAD_COLOR)
        if img is None:
            p.error(f"Cannot read image: {args.image}")
        full = extract_full_1024x600(img, args.viewport)
        res = decode_hdmi_telemetry(full)
        print(json.dumps(res, indent=2))
        return 0 if res is not None else 2

    if args.subcmd == "render":
        op, data = resolve_cmd_args(args)
        seq = 1 if args.seq is None else args.seq
        pkt = encode_packet(seq, op, data, force=args.force)
        card = render_optical_card(pkt, args.card_width, args.card_height, args.card_scale)
        write_image_unicode(args.out, card)
        print(json.dumps(dict(out=str(args.out), seq=seq, op=f"0x{op:02x}",
                              data=f"0x{data & 0xFFFFFFFF:08x}", pkt64=f"0x{pkt:016x}"), indent=2))
        return 0

    disp = _make_display(args)
    session = None
    try:
        session = OpticalBridgeSession(
            disp, capture_index=args.capture_index, fourcc=args.fourcc,
            viewport=args.viewport, card_scale=args.card_scale,
            timeout_s=args.timeout, retries=args.retries, verbose=args.verbose,
        )
        if args.subcmd == "ping":
            cookie = (parse_int(args.cookie) if args.cookie else random.getrandbits(32)) & 0xFFFFFFFF
            res = session.ping(cookie=cookie)
            matched = (res["telem_sel"] == 0xFF and res["telem_data"] == cookie)
            res["cookie_matched"] = matched
            print(json.dumps(res, indent=2))
            return 0 if (res["ok"] and matched) else 2

        if args.subcmd == "cmd":
            op, data = resolve_cmd_args(args)
            res = session.send_command(op, data, seq=args.seq, force=args.force)
            _save_snaps(session, args.restore_scene, args.snap, args.snap_full, args.settle)
            print(json.dumps(res, indent=2))
            return 0 if res["ok"] else 2

        if args.subcmd == "read":
            slot_ids = []
            for tok in args.slots.split(","):
                tok = tok.strip().lower()
                if not tok:
                    continue
                if tok in TELEM_NAMED:
                    slot_ids.extend(TELEM_NAMED[tok])
                else:
                    sid = parse_int(tok)
                    if not (0 <= sid <= 0xFF):
                        raise ValueError(f"Telemetry slot out of range [0..0xFF]: {tok}")
                    slot_ids.append(sid)
            out = {}
            for sid in slot_ids:
                res = session.send_command(
                    0x60, sid, expect_fn=lambda t, s=sid: t["telem_sel"] == s,
                )
                if res["telem_sel"] != sid:
                    raise RuntimeError(f"Telemetry slot mismatch: requested 0x{sid:02x}, got 0x{res['telem_sel']:02x}")
                out[f"0x{sid:02x}"] = res["decoded"]
            print(json.dumps(out, indent=2))
            return 0

        if args.subcmd == "push-calib":
            params = json.loads(args.params.read_text(encoding="utf-8"))
            if not args.unsafe_skip_gate:
                metrics = uart_push_params.mapping_safety(params)
                if not metrics["safe_for_uart"]:
                    raise ValueError(f"Calibration blocked by safety gate: {json.dumps(metrics, indent=2)}")
            hl = uart_push_params.matrix_words(params, "h_l", "h_left")
            hr = uart_push_params.matrix_words(params, "h_r", "h_right")
            ov_s, ov_e = uart_push_params.overlap_bounds(params, 1024)
            summary = session.push_calib_words(hl, hr, ov_s, ov_e)
            _save_snaps(session, args.restore_scene, args.snap, args.snap_full, args.settle)
            print(json.dumps(summary, indent=2))
            return 0

        if args.subcmd == "capture-pair":
            args.out_dir.mkdir(parents=True, exist_ok=True)
            saved = {}
            overridden = False
            try:
                for name, view_id, crop_center in (("left", 1, True), ("right", 2, True), ("pano", 0, False)):
                    word = build_hmi_override_word(view=view_id, blend=3, color=1, dp=1, osd=0 if crop_center else 1, ovr_en=1)
                    res = session.send_command(0x30, word)
                    if not res["ok"]:
                        raise RuntimeError(f"Failed switching to VIEW {view_id}: {res}")
                    overridden = True
                    if args.scene:
                        session.display.show_image_file(Path(args.scene))
                    else:
                        session.display.hide()
                    time.sleep(args.settle)
                    full, active, _ = session.grab_frame(flush=5)
                    if crop_center:
                        img = active[:, 192:832].copy()
                    else:
                        img = active
                        write_image_unicode(args.out_dir / "full.png", full)
                        saved["full"] = str(args.out_dir / "full.png")
                    out_p = args.out_dir / f"{name}.png"
                    write_image_unicode(out_p, img)
                    saved[name] = str(out_p)
            finally:
                if overridden and not args.keep_override:
                    try:
                        session.send_command(0x30, 0)
                    except Exception:
                        pass
            print(json.dumps(dict(ok=True, files=saved), indent=2))
            return 0
    finally:
        if session is not None:
            session.close()
        else:
            disp.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
