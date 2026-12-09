"""Receive UDP 6102 half-lines. H toggles cockpit HUD, Z inspects seam (,/. shift), 1/2/C live-calibrates, T toggles latency stopwatch, S saves 640x480 PNG, U pushes UART."""
import argparse
import binascii
from datetime import datetime
import os
import socket
import struct
import sys
import threading
import time
from pathlib import Path

if __name__ == "__main__" and sys.platform == "win32":
    os.environ.setdefault("OPENCV_OPENCL_RUNTIME", "disabled")
from uart_push_params import push


class FrameReceiver:
    def __init__(self, height=480, half=512, frame_step=2, assemble=True):
        if frame_step not in (1, 2):
            raise ValueError("frame_step must be 1 or 2")
        self.height = height
        self.half = half
        self.frame_step = frame_step
        self.assemble = assemble
        if assemble:
            import numpy
            self._np = numpy
        self.frames = {}
        self.newest = None
        self.oldest = None
        self.first_observed = None
        self.completed = set()
        self.dropped = 0  # Partially received frames, retained for existing callers.
        self.missing_frames = 0
        self.missing_halves = 0
        self.edge_missing_halves = 0
        self.duplicates = 0
        self.late_halves = 0
        self.unique_halves = 0
        self.complete_frames = 0
        self.discontinuities = 0
        self._reset_streak = {}
        self._reset_threshold = max(4, min(16, 2 * self.height))
        self._max_forward_jump = 256

    def _retire_before(self, limit, closing=False):
        while self.oldest < limit:
            index = self.oldest
            if index in self.completed:
                self.completed.remove(index)
            elif index in self.frames:
                _, seen = self.frames.pop(index)
                self.dropped += 1
                missing = 2 * self.height - len(seen)
                self.missing_halves += missing
                if index == self.first_observed or (closing and index == self.newest):
                    self.edge_missing_halves += missing
            else:
                self.missing_frames += 1
                self.missing_halves += 2 * self.height
            self.oldest += self.frame_step

    def finish(self):
        """Close the observed interval without inferring losses after the last ID."""
        self._reset_streak.clear()
        if self.newest is not None:
            self._retire_before(self.newest + 1, closing=True)
            self.newest = self.oldest = self.first_observed = None

    def summary(self):
        return (f"complete_frames={self.complete_frames} missing_frames={self.missing_frames} "
                f"partial_frames={self.dropped} unique_halves={self.unique_halves} "
                f"missing_halves={self.missing_halves} duplicates={self.duplicates} "
                f"late_halves={self.late_halves} discontinuities={self.discontinuities} "
                f"edge_missing_halves={self.edge_missing_halves} "
                f"interior_missing_halves={self.missing_halves-self.edge_missing_halves}")

    def feed(self, packet):
        if len(packet) != 8+2*self.half:
            return None
        magic, frame, tag, count = struct.unpack_from(">4H", packet)
        row, side = tag & 0x7fff, tag >> 15
        if magic != 0xaa55 or count != self.half or row >= self.height:
            return None
        index = frame
        if self.newest is not None:
            delta = ((frame - self.newest + 32768) & 65535) - 32768
            if delta < -2 or (delta < 0 and delta % self.frame_step):
                self.late_halves += 1
                # Detect an FPGA reset (frame_id restarted low) once enough coherent
                # packets arrive consecutively, then replay them cleanly without loss.
                key = (frame, tag)
                if self._reset_streak:
                    prev_frame = next(reversed(self._reset_streak))[0]
                    step = ((frame - prev_frame + 32768) & 65535) - 32768
                    if not 0 <= step <= 4 or key in self._reset_streak:
                        self._reset_streak.clear()
                self._reset_streak[key] = packet
                # One delayed frame can contain hundreds of distinct fragments.
                first_frame = next(iter(self._reset_streak))[0]
                if frame != first_frame and len(self._reset_streak) >= self._reset_threshold:
                    buffered = list(self._reset_streak.values())
                    self.late_halves -= len(buffered)
                    self.finish()
                    self.discontinuities += 1
                    completed = None
                    for p in buffered:
                        res = self.feed(p)
                        if res is not None:
                            completed = res
                    return completed
                return None
            self._reset_streak.clear()
            if delta % self.frame_step or delta > self._max_forward_jump:
                self.finish()
                self.discontinuities += 1
            else:
                index = self.newest + delta
        if self.newest is None:
            self.newest = self.oldest = self.first_observed = index
        elif index > self.newest:
            self.newest = index
            self._retire_before(index - 2)
        elif index < self.oldest:
            self.oldest = index  # An earlier ID arrived inside the initial reorder window.
            self.first_observed = min(self.first_observed, index)
        if index in self.completed:
            self.duplicates += 1
            return None
        if index not in self.frames:
            image = self._np.empty((self.height,self.half*2),self._np.uint16) if self.assemble else None
            self.frames[index] = image, set()
        image, seen = self.frames[index]
        if tag in seen:
            self.duplicates += 1
            return None
        if image is not None:
            image[row,side*self.half:(side+1)*self.half] = self._np.frombuffer(packet, dtype=">u2",offset=8)
        seen.add(tag)
        self.unique_halves += 1
        if len(seen) == self.height*2:
            del self.frames[index]
            self.completed.add(index)
            self.complete_frames += 1
            return frame, image
        return None


def wire_check(path):
    import numpy as np
    # Independent FCS oracle also validates the datagrams through the real receiver.
    rx = FrameReceiver(height=1)
    lines = path.read_text(encoding="ascii").splitlines()
    packet_count = 0
    for line in lines:
        raw = bytes.fromhex(line)
        assert raw[:8]==b"\x55"*7+b"\xd5"
        mac, fcs = raw[8:-4], int.from_bytes(raw[-4:],"little")
        assert binascii.crc32(mac)==fcs and mac[12:14]==b"\x08\x00"
        ip = mac[14:34]
        checksum = sum(struct.unpack(">10H",ip))
        while checksum>>16:
            checksum=(checksum&65535)+(checksum>>16)
        assert checksum==65535 and ip[9]==17 and int.from_bytes(ip[2:4],"big")==1060
        assert struct.unpack_from(">HHH",mac,34)==(6102,6102,1040)
        result = rx.feed(mac[42:])
        packet_count+=1
        if result is not None:
            expected=np.arange(1024,dtype=np.uint16)
            assert np.array_equal(result[1][0],expected)
    assert packet_count==2 and result is not None
    print("host wire oracle: 2 IPv4 checksums, 2 Ethernet FCS, 1024 ordered RGB565 pixels")


def push_from_ui(params, port):
    try:
        push(params, port)
    except (OSError, ValueError, KeyError, ImportError) as exc:
        print(f"UART update on {port} failed ({exc}). UDP preview continues.")
        return False
    print(f"UART parameters sent to {port}")
    return True


def self_test():
    import tempfile
    import cv2
    import numpy as np
    from unittest.mock import patch
    from calib_stereo_h import test_chart, textured_scene
    with patch(__name__ + ".push", side_effect=OSError("simulated unplugged serial adapter")):
        assert not push_from_ui("calibration.json", "offline")
    sample = np.zeros((2, 8, 3), np.uint8)
    sample[:, 4:, 0] = 24
    with patch.object(cv2, 'putText', wraps=cv2.putText) as put_text:
        panel = seam_panel(sample, 4)
        assert panel.shape == (400, 480, 3)
        assert put_text.call_args.args[1].endswith('gray jump=6')

    column = np.zeros((480, 4, 3), np.uint8)
    column[:, 2] = 5
    assert selected_column_metrics(column, 2)["pass"]
    column[-1, 2] = 6
    boundary = selected_column_metrics(column, 2)
    assert not boundary["pass"] and (boundary["column_max"], boundary["peak_y"]) == (6, 479)
    column[3, 1] = 85
    metrics = selected_column_metrics(column, 2)
    assert not metrics["pass"] and metrics["mid_jump"] == metrics["band_max"] == 5
    assert (metrics["column_max"], metrics["peak_y"]) == (80, 3)

    # Verify blind-zone detector, cockpit HUD overlay, and latency stopwatch.
    prev_gray = np.zeros((480, 1024), np.uint8)
    curr_gray = prev_gray.copy()
    curr_gray[180:220, 40:80] = 200      # Left blind zone hit (40x40 = 1600 >= 180)
    curr_gray[180:220, 460:540] = 200    # Center zone only (ignored for blind alert)
    boxes, left_hit, right_hit = detect_blind_motion(curr_gray, prev_gray)
    assert left_hit and not right_hit and len(boxes) == 1
    curr_gray[200:240, 900:960] = 200    # Right blind zone hit
    boxes, left_hit, right_hit = detect_blind_motion(curr_gray, prev_gray)
    assert left_hit and right_hit and len(boxes) == 2
    base_frame = np.full((480, 1024, 3), 64, np.uint8)
    hud = render_cockpit_hud(base_frame, boxes, True, True, 30.0, FrameReceiver(assemble=False),
                             512, status_msg="ORB OK", frozen=True, left_ready=True, right_ready=False)
    assert hud.shape == (480, 1024, 3) and not np.array_equal(hud, base_frame)
    watch0 = latency_stopwatch_panel(frame_seq=0)
    watch1 = latency_stopwatch_panel(frame_seq=1)
    assert watch0.shape == (220, 640, 3) and not np.array_equal(watch0, watch1)

    # Verify one-key live calibration pipeline: ORB fallback -> JSON/.vh -> UART push, plus >32-row safety block.
    with tempfile.TemporaryDirectory(prefix="host_live_calib_") as tmp:
        out_json = Path(tmp) / "live_calib.json"
        scene = textured_scene(1024, 480)
        warp = np.array([[1.004, 0.003, -384.0], [-0.002, 0.998, 1.0], [1.0e-5, -8.0e-6, 1.0]])
        left_crop = scene[:, :640]
        right_crop = cv2.warpPerspective(scene, warp, (640, 480), borderValue=(38, 42, 48))
        with patch(__name__ + ".push", return_value=b"") as mocked_push:
            ok, msg, data = run_live_calibration(left_crop, right_crop, out_json, port="COM9", method="auto")
            assert ok and data is not None and data["method"] == "orb" and "UART OK" in msg, msg
            assert out_json.is_file() and out_json.with_suffix(".vh").is_file()
            mocked_push.assert_called_once()
        # Official Q12-50-3 (12x9 squares -> 11x8 inner corners) auto-detection via live calibration.
        q12_chart = test_chart(1024, 392, 20, cols=12, rows=9)
        q12_json = Path(tmp) / "q12_calib.json"
        with patch(__name__ + ".push", return_value=b"") as mocked_push:
            ok, msg, data = run_live_calibration(q12_chart[:, :640], q12_chart[:, 384:], q12_json, port="COM9", method="auto")
            assert ok and data["chessboard_grid"] == [11, 8] and data["inliers"] == 88 and "UART OK" in msg, msg
            mocked_push.assert_called_once()
        # High vertical shear (>32 rows) must export JSON for inspection but block unsafe UART push.
        tilt_left = test_chart(640, 180, 32)
        tilt_right = cv2.warpAffine(tilt_left, np.float64([[1, 0, 0], [0.09, 1, -320 * 0.09]]), (640, 480),
                                    flags=cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)
        tilt_json = Path(tmp) / "tilt_calib.json"
        with patch(__name__ + ".push", return_value=b"") as mocked_push:
            ok, msg, data = run_live_calibration(tilt_left, tilt_right, tilt_json, port="COM9", method="auto")
            assert ok and data["required_source_rows"] > 32 and "BLOCKED UART" in msg, msg
            mocked_push.assert_not_called()
        # Vertical offset (+35 rows, span=2<=32) must also be blocked by exact strip_cache_4b check (INV-STR-02).
        shift_left = test_chart(640, 180, 32)
        shift_right = np.roll(shift_left, 35, axis=0)
        shift_right[:35] = 110
        shift_json = Path(tmp) / "shift_calib.json"
        with patch(__name__ + ".push", return_value=b"") as mocked_push:
            ok, msg, data = run_live_calibration(shift_left, shift_right, shift_json, port="COM9", method="auto")
            assert ok and data["required_source_rows"] <= 32 and not data["cache_safe"] and "BLOCKED UART" in msg, msg
            mocked_push.assert_not_called()
    print("host cockpit HUD, stopwatch, live calibration and >32-row/cache-miss safety block PASS")

    rx=FrameReceiver(height=3, frame_step=1)
    data=np.arange(3072,dtype=np.uint16).reshape(3,1024)
    def fragment(frame,row,side):
        return struct.pack(">4H",0xaa55,frame,row|(side<<15),512)+data[row,side*512:(side+1)*512].astype(">u2").tobytes()
    rx.feed(fragment(65532,1,0))
    assert rx.feed(b"broken") is None
    for frame in (65535,0,1):
        assert rx.feed(fragment(frame,2,1)) is None
        for row in (2,0,1):
            for side in (1,0):
                result=rx.feed(fragment(frame,row,side))
        assert result[0]==frame and np.array_equal(result[1],data)
        assert rx.feed(fragment(frame,0,0)) is None
    assert rx.dropped==1
    print("host reassembly: reordered halves, duplicates, missing row, wrap 65535->0")
    loss = FrameReceiver()
    def send_frame(frame):
        for row in range(480):
            for side in (0, 1):
                loss.feed(struct.pack(">4H", 0xaa55, frame, row | side << 15, 512) + bytes(1024))
    send_frame(100)
    send_frame(104)
    loss.feed(fragment(106, 0, 0))
    loss.feed(fragment(106, 0, 0))
    send_frame(108)
    loss.feed(fragment(108, 0, 0))
    send_frame(110)
    assert loss.missing_frames == 1, "fully absent frame 102"
    assert loss.dropped == 1 and loss.missing_halves == 960 + 959
    assert loss.duplicates == 2 and loss.complete_frames == 4
    loss.finish()
    loss.finish()
    assert loss.missing_halves == 1919, "closing a run must be idempotent"
    print("host injected loss:", loss.summary())
    rx = FrameReceiver(height=1)
    for frame, side in ((65534, 0), (2, 0), (0, 1), (2, 1), (0, 0)):
        rx.feed(fragment(frame, 0, side))
    rx.feed(fragment(65534, 0, 1))
    rx.finish()
    assert (rx.complete_frames, rx.dropped, rx.missing_halves, rx.missing_frames, rx.late_halves) == (2,1,1,0,1)
    rx = FrameReceiver(height=1)
    for frame in (4, 2, 8, 6):
        for side in (0,1):
            rx.feed(fragment(frame, 0, side))
    rx.finish()
    assert rx.complete_frames == 4 and rx.missing_halves == 0
    rx = FrameReceiver(height=1, assemble=False)
    for frame, side in ((100,1), (102,0), (102,1), (104,0)):
        rx.feed(fragment(frame,0,side))
    rx.finish()
    assert rx.missing_halves == rx.edge_missing_halves == 2
    # Verify automatic recovery from FPGA KEY4 reset (INV-NET-03): both low-delta & high-delta wrap.
    delayed = FrameReceiver(assemble=False)
    delayed.feed(fragment(106, 0, 0))
    for row in range(16):
        delayed.feed(struct.pack(">4H", 0xaa55, 100, row, 512) + bytes(1024))
    assert (delayed.newest, delayed.discontinuities, delayed.late_halves) == (106, 0, 16)
    delayed.feed(fragment(108, 0, 0))
    assert delayed.newest == 108 and not delayed._reset_streak
    rx_rst = FrameReceiver(height=2, frame_step=2, assemble=False)
    for f in (7198, 7200):
        for r in range(2):
            for s in (0, 1):
                rx_rst.feed(struct.pack(">4H", 0xaa55, f, r | (s << 15), 512) + bytes(1024))
    assert rx_rst.complete_frames == 2
    post_complete = 0
    for f in (0, 2, 4):
        for r in range(2):
            for s in (0, 1):
                if rx_rst.feed(struct.pack(">4H", 0xaa55, f, r | (s << 15), 512) + bytes(1024)) is not None:
                    post_complete += 1
    rx_rst.finish()
    assert post_complete == 3 and rx_rst.discontinuities == 1 and rx_rst.late_halves == 0 and rx_rst.missing_halves == 0
    rx_hi = FrameReceiver(height=2, frame_step=2, assemble=False)
    for f in (33000, 0):
        for r in range(2):
            for s in (0, 1):
                rx_hi.feed(struct.pack(">4H", 0xaa55, f, r | (s << 15), 512) + bytes(1024))
    rx_hi.finish()
    assert rx_hi.complete_frames == 2 and rx_hi.discontinuities == 1 and rx_hi.missing_frames == 0
    print("host reset recovery: low-ID reset & high-ID wrap discontinuity PASS")


def selected_column_metrics(frame, pos):
    """Measure the selected vertical boundary on the captured pixels over all rows."""
    import numpy as np
    from fixed_golden_model import luma8
    h, w = frame.shape[:2]
    if h < 1 or w < 2:
        raise ValueError("Column inspection needs at least one row and two columns")
    pos = max(1, min(w - 1, int(pos)))
    pair = luma8(frame[:, pos - 1:pos + 1]).astype(np.int16)
    jumps = np.abs(pair[:, 1] - pair[:, 0])
    peak_y = int(jumps.argmax())
    peak = int(jumps[peak_y])
    band = jumps[max(0, h // 2 - 30):h // 2 + 30]
    return {
        "seam_x": pos, "mid_jump": int(jumps[h // 2]), "peak_y": peak_y,
        "column_max": peak, "pass": peak <= 5,
        "band_mean": round(float(band.mean()), 1), "band_max": int(band.max()),
    }


def seam_panel(frame, pos):
    import cv2
    import numpy as np
    h, w = frame.shape[:2]
    metrics = selected_column_metrics(frame, pos)
    pos = metrics["seam_x"]
    start, end = max(0, pos - 48), min(w, pos + 48)
    y0, y1 = max(0, h // 2 - 30), min(h, h // 2 + 30)
    crop = cv2.resize(frame[y0:y1, start:end], (480, 240), interpolation=cv2.INTER_NEAREST)
    plot = np.zeros((160, 480, 3), np.uint8)
    profile = frame[h // 2, start:end]
    if len(profile) > 1:
        marker_x = int(round((pos - start) / (len(profile) - 1) * 479))
        cv2.line(crop, (marker_x, 0), (marker_x, 239), (240, 220, 40), 1)
        cv2.line(plot, (marker_x, 38), (marker_x, 155), (90, 90, 60), 1)
    colors = ((240, 90, 50), (70, 230, 75), (40, 70, 245))
    for i, color in enumerate(colors):
        points = np.column_stack((np.linspace(0, 479, len(profile)), 152 - profile[:, i].astype(float) * 0.42)).astype(np.int32)
        cv2.polylines(plot, [points], False, color, 1)
    mid_jump = metrics["mid_jump"]
    badge = "COLUMN PASS <=5" if metrics["pass"] else "COLUMN FAIL >5"
    badge_color = (80, 230, 90) if metrics["pass"] else (60, 70, 245)
    cv2.putText(plot, badge, (307, 20), 0, .52, badge_color, 1)
    cv2.putText(plot, f"column max={metrics['column_max']} at y={metrics['peak_y']}  [,/.] shift",
                (10, 38), 0, .42, (165, 185, 200), 1)
    # Keep the standard gray-jump caption as the final putText call for existing callers.
    cv2.putText(plot, f"x={pos}  gray jump={mid_jump}", (10, 20), 0, .55, (230, 230, 230), 1)
    return np.vstack((crop, plot))


def extract_center_camera(frame):
    """Extract the unmarked 640x480 center camera crop from a 1024x480 UDP frame."""
    height, width = frame.shape[:2]
    if height != 480 or width < 640:
        raise ValueError(f"Cannot extract a 640x480 camera view from {width}x{height}")
    first = (width - 640) // 2
    return frame[:, first:first + 640].copy()


def save_capture(frame, frame_id, directory):
    """Save the unmarked center crop of the displayed complete or frozen frame."""
    import cv2
    crop = extract_center_camera(frame)
    ok, encoded = cv2.imencode(".png", crop)
    if not ok:
        raise OSError("PNG encoder failed")
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"frame-{frame_id:05d}-{time.time_ns()}.png"
    with path.open("xb") as output:
        output.write(encoded.tobytes())
    return path


def save_named_crop(crop, path):
    import cv2
    ok, encoded = cv2.imencode(".png", crop)
    if not ok:
        raise OSError("PNG encoder failed")
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(encoded.tobytes())
    return path


def detect_blind_motion(gray, previous, width=None):
    import cv2
    if previous is None:
        return [], False, False
    w_img = gray.shape[1] if width is None else width
    right_edge = w_img - 192
    change = cv2.threshold(cv2.absdiff(gray, previous), 25, 255, cv2.THRESH_BINARY)[1]
    contours = cv2.findContours(change, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)[0]
    boxes = []
    left_hit = right_hit = False
    for contour in contours:
        x, y, w, h = cv2.boundingRect(contour)
        if w * h >= 180 and (x < 192 or x + w > right_edge):
            boxes.append((x, y, w, h))
            if x < 192:
                left_hit = True
            if x + w > right_edge:
                right_hit = True
    return boxes, left_hit, right_hit


def trigger_beep():
    def _worker():
        try:
            import winsound
            winsound.Beep(1200, 80)
        except Exception:
            pass
    threading.Thread(target=_worker, daemon=True).start()


def render_cockpit_hud(frame, boxes, left_alert, right_alert, fps, rx, seam_x,
                       status_msg="", frozen=False, left_ready=False, right_ready=False):
    import cv2
    out = frame.copy()
    h, w = out.shape[:2]
    for x, y, bw, bh in boxes:
        cv2.rectangle(out, (x, y), (x + bw, y + bh), (0, 170, 255), 2)

    # Top cockpit telemetry bar (semi-transparent dark slate).
    top_h = min(34, h)
    overlay = out[:top_h].copy()
    cv2.rectangle(overlay, (0, 0), (w, top_h), (38, 26, 16), -1)
    cv2.addWeighted(overlay, 0.75, out[:top_h], 0.25, 0, out[:top_h])
    drops = rx.dropped + rx.missing_frames
    cv2.putText(out, f"HUD  FPS:{fps:4.1f}  OK:{rx.complete_frames}  DROP:{drops}",
                (10, 23), 0, .52, (235, 245, 250), 1, cv2.LINE_AA)

    def draw_pill(x0, label, bg, fg=(255, 255, 255), width=86):
        cv2.rectangle(out, (x0, 6), (x0 + width, 28), bg, -1)
        cv2.putText(out, label, (x0 + 7, 22), 0, .46, fg, 1, cv2.LINE_AA)

    draw_pill(w - 392, "BLIND L", (38, 42, 235) if left_alert else (45, 135, 55), width=82)
    draw_pill(w - 304, "BLIND R", (38, 42, 235) if right_alert else (45, 135, 55), width=82)
    draw_pill(w - 216, "L:OK" if left_ready else "L:--", (155, 110, 35) if left_ready else (65, 65, 70), width=56)
    draw_pill(w - 154, "R:OK" if right_ready else "R:--", (155, 110, 35) if right_ready else (65, 65, 70), width=56)
    if frozen:
        draw_pill(w - 90, "FROZEN", (30, 155, 235), fg=(15, 20, 25), width=80)
    else:
        draw_pill(w - 90, f"SX:{seam_x:03d}", (72, 54, 36), width=80)

    # Left/right blind-zone edge rails and side banners when active.
    if left_alert:
        cv2.rectangle(out, (0, top_h), (8, h - 24), (40, 45, 245), -1)
        cv2.rectangle(out, (12, top_h + 8), (156, top_h + 34), (35, 35, 215), -1)
        cv2.putText(out, "LEFT BLIND", (20, top_h + 26), 0, .52, (255, 255, 255), 1, cv2.LINE_AA)
    if right_alert:
        cv2.rectangle(out, (w - 9, top_h), (w - 1, h - 24), (40, 45, 245), -1)
        cv2.rectangle(out, (w - 166, top_h + 8), (w - 12, top_h + 34), (35, 35, 215), -1)
        cv2.putText(out, "RIGHT BLIND", (w - 158, top_h + 26), 0, .52, (255, 255, 255), 1, cv2.LINE_AA)

    # Bottom hotkey legend + optional transient toast status.
    bot_h = 24
    if h >= top_h + bot_h:
        bot = out[h - bot_h:].copy()
        cv2.rectangle(bot, (0, 0), (w, bot_h), (32, 22, 14), -1)
        cv2.addWeighted(bot, 0.78, out[h - bot_h:], 0.22, 0, out[h - bot_h:])
        cv2.putText(out, "H:HUD  Z:Seam(,/. shift)  1:CapL  2:CapR  C:Calib+UART  T:Latency  Space:Freeze  S:Save  U:Push  R:Reset  Q:Quit",
                    (10, h - 7), 0, .40, (215, 225, 232), 1, cv2.LINE_AA)
    if status_msg and h >= top_h + bot_h + 30:
        y0, y1 = h - bot_h - 28, h - bot_h - 4
        toast = out[y0:y1].copy()
        cv2.rectangle(toast, (0, 0), (w, y1 - y0), (72, 48, 22), -1)
        cv2.addWeighted(toast, 0.84, out[y0:y1], 0.16, 0, out[y0:y1])
        cv2.putText(out, status_msg[:115], (10, y1 - 7), 0, .46, (185, 248, 125), 1, cv2.LINE_AA)
    return out


def latency_stopwatch_panel(now_wall=None, mono_ms=None, frame_seq=0):
    import cv2
    import numpy as np
    wall = datetime.now() if now_wall is None else now_wall
    if mono_ms is None:
        mono_ms = int(time.monotonic() * 1000) % 1_000_000_000
    canvas = np.full((220, 640, 3), (24, 18, 14), np.uint8)
    clock_text = f"{wall:%H:%M:%S}.{wall.microsecond // 1000:03d}"
    cv2.putText(canvas, clock_text, (24, 96), cv2.FONT_HERSHEY_SIMPLEX, 2.25, (255, 255, 255), 5, cv2.LINE_AA)
    cv2.putText(canvas, f"MONO {mono_ms:09d} ms   SEQ {frame_seq % 10000:04d}",
                (28, 136), cv2.FONT_HERSHEY_SIMPLEX, 0.65, (255, 225, 95), 2, cv2.LINE_AA)
    active = frame_seq & 7
    active_color = (85, 250, 110) if (frame_seq & 1) == 0 else (235, 85, 255)
    for idx in range(8):
        x0 = 24 + idx * 74
        fill = active_color if idx == active else (55, 52, 48)
        cv2.rectangle(canvas, (x0, 152), (x0 + 64, 190), fill, -1)
        cv2.rectangle(canvas, (x0, 152), (x0 + 64, 190), (210, 210, 210), 1)
    cv2.putText(canvas, "Point cameras here & photograph this window + 7-inch HDMI together",
                (24, 211), 0, 0.44, (190, 205, 215), 1, cv2.LINE_AA)
    return canvas


def run_live_calibration(left_crop, right_crop, out_path, port=None, grid=None,
                         pano_width=1024, clamp_dp_window=False, method="auto"):
    if left_crop is None or right_crop is None:
        msg = "Live calibration needs both views: press 1 on VIEW 1 (left) and 2 on VIEW 2 (right)."
        print(msg, flush=True)
        return False, msg, None
    try:
        from calib_stereo_h import calibrate, export
        grid_arg = tuple(grid) if grid is not None else None
        data = calibrate(left_crop, right_crop, grid_arg, pano_width,
                         clamp_dp_window=clamp_dp_window, method=method)
        out_path = Path(out_path)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        export(data, out_path)
    except Exception as exc:
        msg = f"Calibration failed: {exc}"
        print(msg, flush=True)
        return False, msg, None
    req_rows = data["required_source_rows"]
    cache_safe = data.get("cache_safe", True)
    cache_misses = data.get("cache_miss_pixels", 0)
    grid_tag = ""
    if data.get("chessboard_grid"):
        grid_tag = f"({data['chessboard_grid'][0]}x{data['chessboard_grid'][1]})"
    summary = (f"{data['method'].upper()}{grid_tag} inliers={data['inliers']} err={data['row_error_max_px']:.2f}px "
               f"ov={data['ov_x_start']}..{data['ov_x_end']} rows={req_rows} "
               f"calibration_ms={data['calibration_ms']:.1f} model={data['model']}")
    reason = None
    if req_rows > 32:
        reason = ">32-ROW"
    elif not cache_safe:
        reason = f"CACHE-MISS({cache_misses}px)"
    elif not data.get("coverage_safe", True):
        reason = f"VIEW-COVERAGE({data['covered_mid_columns']}/{pano_width})"
    elif not data.get("quality_safe", False):
        reason = data.get("quality_reason") or "Insufficient calibration evidence"
    elif not data["video_window_safe"]:
        reason = data["video_window_reason"]
    if reason:
        msg = f"{summary} | {reason} BLOCKED UART (saved {out_path.name})"
        print(f"WARNING: {msg}", flush=True)
        return True, msg, data
    if port:
        pushed = push_from_ui(out_path, port)
        suffix = f" | UART OK ({port})" if pushed else f" | UART FAIL ({port})"
    else:
        suffix = f" | saved {out_path.name}"
    msg = summary + suffix
    print("Live calibration:", msg, flush=True)
    return True, msg, data


def preview(args, on_listening=None):
    if not args.stats_only:
        import cv2
        import numpy as np
        from fixed_golden_model import expand565
        if hasattr(cv2,'currentUIFramework') and not cv2.currentUIFramework():
            raise SystemExit('OpenCV has no window backend. Install scripts/requirements.txt in a desktop environment, or use --stats-only.')
        # One BGR triplet per RGB565 code, shared across the whole capture.
        palette = expand565(np.arange(65536, dtype=np.uint16)).astype(np.uint8)[:, ::-1].copy()
    rx=FrameReceiver(frame_step=args.frame_step,assemble=not args.stats_only)
    cockpit = bool(getattr(args, "cockpit", False))
    beep = bool(getattr(args, "beep", False))
    seam_x = int(getattr(args, "seam", 512))
    capture_dir = Path(getattr(args, "capture_dir", "."))
    calib_method = getattr(args, "method", "auto")
    clamp_dp = bool(getattr(args, "clamp_dp_window", False))
    raw_grid = getattr(args, "grid", None)
    calib_grid = tuple(raw_grid) if raw_grid is not None else None
    active_params = args.params
    last=current=current_id=previous=None
    last_disc=0
    calib_left=calib_right=None
    last_boxes=[]
    left_hold=right_hold=0
    fps_ema=0.0
    last_frame_ts=None
    last_beep_ts=0.0
    status_msg=""
    status_until=0.0
    frozen=zoom=stopwatch_open=False
    stopwatch_seq=0
    next_ui=0.0
    start=time.monotonic()
    next_report=start+1

    def set_status(text, duration=6.0):
        nonlocal status_msg, status_until
        status_msg = text
        status_until = time.monotonic() + duration

    def show_panorama(now_ts):
        if current is None:
            return
        if cockpit:
            active_msg = status_msg if now_ts < status_until else ""
            view_img = render_cockpit_hud(
                current, last_boxes, left_hold > 0, right_hold > 0, fps_ema, rx, seam_x,
                status_msg=active_msg, frozen=frozen,
                left_ready=calib_left is not None, right_ready=calib_right is not None,
            )
        else:
            view_img = current.copy()
            for x, y, w, h in last_boxes:
                cv2.rectangle(view_img, (x, y), (x + w, y + h), (0, 170, 255), 2)
        cv2.imshow("Panorama | blind-zone motion", view_img)

    try:
        with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as sock:
            if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            sock.setsockopt(socket.SOL_SOCKET,socket.SO_RCVBUF,4<<20)
            sock.bind((args.bind, getattr(args, "udp_port", 6102)))
            bound_port = sock.getsockname()[1]
            sock.settimeout(0.03)
            print(f"Listening on UDP {bound_port}. Ctrl+C/Esc/Q exits. H:HUD, Z:Seam(,/. shift), 1/2/C:live calib, T:stopwatch, S:save 640x480, U:UART, R:reset.",flush=True)
            if on_listening is not None:
                on_listening(bound_port)
            while not args.seconds or time.monotonic()-start < args.seconds:
                result=None
                try:
                    result=rx.feed(sock.recv(2048))
                except socket.timeout:
                    pass
                now=time.monotonic()
                if now>=next_report:
                    print(rx.summary(),flush=True)
                    next_report=now+1
                if args.stats_only:
                    continue
                if result is not None:
                    fid,image=result
                    if rx.discontinuities != last_disc:
                        last = None
                        last_disc = rx.discontinuities
                    if last is not None and not 0<(fid-last)&65535<32768:
                        continue
                    last=fid
                    if last_frame_ts is not None and now > last_frame_ts:
                        inst = 1.0 / (now - last_frame_ts)
                        fps_ema = inst if fps_ema == 0.0 else fps_ema * 0.8 + inst * 0.2
                    last_frame_ts = now
                    bgr=palette[image]
                    gray=cv2.cvtColor(bgr,cv2.COLOR_BGR2GRAY)
                    if not frozen:
                        current, current_id=bgr, fid
                        last_boxes, left_hit, right_hit = detect_blind_motion(gray, previous, current.shape[1])
                        left_hold = 15 if left_hit else max(0, left_hold - 1)
                        right_hold = 15 if right_hit else max(0, right_hold - 1)
                        if beep and (left_hit or right_hit) and now - last_beep_ts >= 1.0:
                            trigger_beep()
                            last_beep_ts = now
                        show_panorama(now)
                        if zoom:
                            cv2.imshow("Seam",seam_panel(current,seam_x))
                    previous=gray
                # Keep socket processing independent of display refresh.
                now=time.monotonic()
                if result is not None or now>=next_ui:
                    next_ui=now+0.03
                    if stopwatch_open:
                        cv2.imshow("Latency Stopwatch", latency_stopwatch_panel(frame_seq=stopwatch_seq))
                        stopwatch_seq += 1
                    key=cv2.waitKey(1)&255
                    if key in (27,ord("q"),ord("Q")): break
                    if key in (ord("r"), ord("R")):
                        rx.finish()
                        print("Previous interval:",rx.summary(),flush=True)
                        rx=FrameReceiver(frame_step=args.frame_step)
                        last=current=current_id=previous=None
                        last_disc=0
                        last_boxes=[]; left_hold=right_hold=0; fps_ema=0.0; last_frame_ts=None
                    if key==32:
                        frozen=not frozen
                        if cockpit and current is not None:
                            show_panorama(now)
                    if key in (ord("h"), ord("H")):
                        cockpit = not cockpit
                        if current is not None:
                            show_panorama(now)
                    if key in (ord("t"), ord("T")):
                        stopwatch_open = not stopwatch_open
                        if stopwatch_open:
                            cv2.imshow("Latency Stopwatch", latency_stopwatch_panel(frame_seq=stopwatch_seq))
                            stopwatch_seq += 1
                        else:
                            cv2.destroyWindow("Latency Stopwatch")
                    if key in (ord("s"), ord("S")) and current is not None:
                        try:
                            path = save_capture(current, current_id, capture_dir)
                            print(f"Saved {path}", flush=True)
                            set_status(f"Saved {path.name}")
                        except (OSError, ValueError, cv2.error) as exc:
                            print(f"Could not save frame {current_id}: {exc}", flush=True)
                            set_status(f"Save failed: {exc}")
                    if key == ord("1") and current is not None:
                        try:
                            calib_left = extract_center_camera(current)
                            saved = save_named_crop(calib_left, capture_dir / "calib_left.png")
                            msg = f"Captured LEFT 640x480 -> {saved.name} (switch to VIEW 2 & press 2)"
                            print(msg, flush=True)
                            set_status(msg)
                            if cockpit:
                                show_panorama(now)
                        except (OSError, ValueError, cv2.error) as exc:
                            set_status(f"Left capture failed: {exc}")
                    if key == ord("2") and current is not None:
                        try:
                            calib_right = extract_center_camera(current)
                            saved = save_named_crop(calib_right, capture_dir / "calib_right.png")
                            msg = f"Captured RIGHT 640x480 -> {saved.name} (press C to calibrate & push)"
                            print(msg, flush=True)
                            set_status(msg)
                            if cockpit:
                                show_panorama(now)
                        except (OSError, ValueError, cv2.error) as exc:
                            set_status(f"Right capture failed: {exc}")
                    if key in (ord("c"), ord("C")):
                        out_path = Path(active_params) if active_params else (capture_dir / "calibration.json")
                        pano_w = current.shape[1] if current is not None else 1024
                        ok, msg, _ = run_live_calibration(
                            calib_left, calib_right, out_path, port=args.port,
                            grid=calib_grid, pano_width=pano_w,
                            clamp_dp_window=clamp_dp, method=calib_method,
                        )
                        if ok:
                            active_params = str(out_path)
                        set_status(msg, duration=8.0)
                        if cockpit and current is not None:
                            show_panorama(now)
                    if key in (ord("z"), ord("Z")) and current is not None:
                        zoom=not zoom
                        if zoom: cv2.imshow("Seam",seam_panel(current,seam_x))
                        else: cv2.destroyWindow("Seam")
                    if key in (ord(","), ord("[")):
                        seam_x = max(0, seam_x - 8)
                        if zoom and current is not None:
                            cv2.imshow("Seam", seam_panel(current, seam_x))
                        if cockpit and current is not None:
                            show_panorama(now)
                    if key in (ord("."), ord("]")):
                        seam_x = min(1023, seam_x + 8)
                        if zoom and current is not None:
                            cv2.imshow("Seam", seam_panel(current, seam_x))
                        if cockpit and current is not None:
                            show_panorama(now)
                    if key in (ord("u"), ord("U")) and active_params and args.port:
                        ok = push_from_ui(active_params, args.port)
                        set_status(f"UART push {'OK' if ok else 'FAIL'} ({args.port})")
                        if cockpit and current is not None:
                            show_panorama(now)
    except KeyboardInterrupt:
        pass
    finally:
        rx.finish()
        print("Final",rx.summary(),flush=True)
        if not args.stats_only:
            cv2.destroyAllWindows()
    if args.stats_only and args.seconds and not rx.unique_halves:
        raise SystemExit(f"No valid UDP {bound_port} datagrams in the measurement interval")


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--bind",default="0.0.0.0")
    p.add_argument("--udp-port", type=int, default=6102, help="UDP listener port (0 assigns a free port)")
    p.add_argument("--port",help="Serial port for calibration update")
    p.add_argument("--params")
    p.add_argument("--seam",type=int,default=512)
    p.add_argument("--capture-dir", type=Path, default=Path("."), help="Directory for S/1/2 lossless camera crops")
    p.add_argument("--cockpit", action="store_true", help="Start preview in automotive cockpit HUD mode (toggle with H)")
    p.add_argument("--beep", action="store_true", help="Play a short alert tone on blind-zone motion (Windows)")
    p.add_argument("--method", choices=("auto", "chessboard", "orb"), default="auto",
                   help="Calibration feature method for C-key live recalibration")
    p.add_argument("--grid", type=int, nargs=2, default=None, metavar=("COLS", "ROWS"),
                   help="Chessboard inner corners; omit to auto-detect Q12-50-3 11x8, 9x6, 8x6, 7x5")
    p.add_argument("--clamp-dp-window", action="store_true",
                   help="Clamp wide overlap to a centered 256-pixel DP window during C-key live calibration")
    p.add_argument("--stats-only", action="store_true", help="Count received half-lines without opening a window")
    p.add_argument("--seconds", type=float, default=0, help="Measurement duration; 0 runs until stopped")
    p.add_argument("--frame-step", type=int, choices=(1,2), default=2, help="FPGA frame divider (production: 2)")
    p.add_argument("--self-test",action="store_true")
    p.add_argument("--check-wire",type=Path)
    from acceptance_io import add_report_arguments, run_report_command
    add_report_arguments(p)
    a=p.parse_args()
    if a.export_acceptance: run_report_command(a)
    elif a.self_test: self_test()
    elif a.check_wire: wire_check(a.check_wire)
    elif a.seconds < 0: p.error("--seconds must be nonnegative")
    elif 0<=a.seam<1024: preview(a)
    else: p.error("--seam must be 0..1023")


if __name__=="__main__":
    main()
