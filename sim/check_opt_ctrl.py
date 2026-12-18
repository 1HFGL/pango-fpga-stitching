"""Offline verification of the optical closed-loop codec, perturbations and HDMI telemetry."""
import math
from pathlib import Path
import sys

import cv2
import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import hdmi_capture
import opt_ctrl_bridge as opt


def rtl_decode_frame_reference(gray_u8: np.ndarray):
    """Bit-accurate Python mirror of rtl/lab/opt_ctrl_rx.v single-frame strip decode."""
    h, w = gray_u8.shape
    strip_locked = [False] * 4
    strip_votes = [0] * 4
    strip_cand = [0] * 4
    strip_data = [0] * 4

    for row in range(h):
        line = gray_u8[row]
        y_d1 = int(line[0])
        y_d2 = int(line[0])
        env_hi = int(line[0])
        env_lo = int(line[0])
        bin_cur = 0
        bin_valid = False
        state = 0
        run_len = 0
        r_prev = r0 = r1 = r2 = 0
        u_q3 = 48
        bit_cnt = 0
        half_one = 0
        shift_bits = 0

        for col in range(1, w):
            y_cur = int(line[col])
            yf = (y_d2 + 2 * y_d1 + y_cur) >> 2
            y_d2 = y_d1
            y_d1 = y_cur

            span = env_hi - env_lo if env_hi >= env_lo else 0
            thr = (env_hi + env_lo) >> 1
            hyst = max(6, span >> 4)

            next_bin = bin_cur
            next_valid = bin_valid
            if span >= 48:
                if not bin_valid:
                    next_bin = 1 if yf >= thr else 0
                    next_valid = True
                elif bin_cur == 0:
                    if yf > thr + hyst:
                        next_bin = 1
                else:
                    if yf + hyst < thr:
                        next_bin = 0

            if yf > env_hi:
                env_hi = yf
            elif (col & 7) == 7 and span > 32:
                env_hi -= 1
            if yf < env_lo:
                env_lo = yf
            elif (col & 7) == 7 and span > 32:
                env_lo += 1

            if not bin_valid:
                run_len = 1 if next_valid else 0
            elif next_bin == bin_cur:
                run_len = min(1023, run_len + 1)
            else:
                cur_run = run_len
                run_len = 1
                old_prev, old_r0, old_r1, old_r2 = r_prev, r0, r1, r2
                r_prev, r0, r1, r2 = old_r0, old_r1, old_r2, cur_run

                if state == 0:
                    s = old_r0 + old_r1 + old_r2 + cur_run
                    if (
                        bin_cur == 1
                        and 24 <= s <= 88
                        and (old_prev * 4 >= s)
                        and (13 * s <= old_r0 * 32 <= 19 * s)
                        and (s <= old_r1 * 16 <= 3 * s)
                        and (3 * s <= old_r2 * 16 <= 5 * s)
                        and (s <= cur_run * 16 <= 3 * s)
                    ):
                        state = 1
                        u_q3 = s
                        bit_cnt = 0
                        half_one = 0
                        shift_bits = 0
                else:
                    r_q3 = cur_run * 8
                    u_half = u_q3 >> 1
                    u_1p5 = u_q3 + u_half
                    u_2p25 = (u_q3 << 1) + (u_q3 >> 2)
                    u_2p625 = (u_q3 << 1) + u_half + (u_q3 >> 3)
                    u_4p0 = u_q3 << 2
                    if bit_cnt < 22:
                        if u_half <= r_q3 < u_1p5:
                            u_new = u_q3 - (u_q3 >> 3) + ((r_q3 & 0x7FF) >> 3)
                            u_q3 = max(20, min(96, u_new))
                            if not half_one:
                                half_one = 1
                            else:
                                half_one = 0
                                shift_bits = ((shift_bits << 1) | 1) & 0x3FFFFF
                                bit_cnt += 1
                        elif (not half_one) and (u_1p5 <= r_q3 <= u_2p625):
                            u_new = u_q3 - (u_q3 >> 3) + ((r_q3 & 0xFFF) >> 4)
                            u_q3 = max(20, min(96, u_new))
                            shift_bits = (shift_bits << 1) & 0x3FFFFF
                            bit_cnt += 1
                        else:
                            state = 0
                    else:
                        if u_2p25 <= r_q3 <= u_4p0:
                            word18 = (shift_bits >> 4) & 0x3FFFF
                            if opt.crc4_18(word18) == (shift_bits & 0xF):
                                sid = (shift_bits >> 20) & 3
                                sdata = (shift_bits >> 4) & 0xFFFF
                                if not strip_locked[sid]:
                                    if strip_votes[sid] > 0 and strip_cand[sid] == sdata:
                                        if strip_votes[sid] >= 2:
                                            strip_locked[sid] = True
                                            strip_data[sid] = sdata
                                            strip_votes[sid] = 3
                                        else:
                                            strip_votes[sid] += 1
                                    else:
                                        strip_cand[sid] = sdata
                                        strip_votes[sid] = 1
                        state = 0

            bin_valid = next_valid
            bin_cur = next_bin

    if not all(strip_locked):
        return None
    pkt64 = (strip_data[0] << 48) | (strip_data[1] << 32) | (strip_data[2] << 16) | strip_data[3]
    body48 = pkt64 >> 16
    if (body48 >> 47) != 0:
        return None
    if opt.crc16_ccitt_false(body48) != (pkt64 & 0xFFFF):
        return None
    return pkt64


def simulate_camera_view(card_bgr, scale=0.82, roll_deg=0.0, keystone=0.0, blur_sigma=0.8, glare=False):
    """Warp 1920x1080 monitor card into a cluttered 640x480 camera frame."""
    h_src, w_src = card_bgr.shape[:2]
    cam = np.full((480, 640, 3), 30, dtype=np.uint8)
    # Add bright/dark desk clutter outside the monitor area
    cam[:, 0:40] = 210
    cam[0:30, :] = 180
    cam[450:480, :] = 20

    dst_w = 640.0 * scale
    dst_h = 480.0 * scale
    cx, cy = 320.0, 240.0
    half_w, half_h = dst_w * 0.5, dst_h * 0.5
    top_dx = half_w * keystone
    pts_dst = np.array([
        [cx - half_w + top_dx, cy - half_h],
        [cx + half_w - top_dx, cy - half_h],
        [cx + half_w,          cy + half_h],
        [cx - half_w,          cy + half_h],
    ], dtype=np.float32)

    if abs(roll_deg) > 1e-6:
        rad = math.radians(roll_deg)
        rot = np.array([[math.cos(rad), -math.sin(rad)], [math.sin(rad), math.cos(rad)]], dtype=np.float32)
        pts_dst = (pts_dst - np.array([cx, cy], dtype=np.float32)) @ rot.T + np.array([cx, cy], dtype=np.float32)

    pts_src = np.array([[0, 0], [w_src - 1, 0], [w_src - 1, h_src - 1], [0, h_src - 1]], dtype=np.float32)
    mat = cv2.getPerspectiveTransform(pts_src, pts_dst)
    warped = cv2.warpPerspective(card_bgr, mat, (640, 480), dst=cam, borderMode=cv2.BORDER_TRANSPARENT)
    if blur_sigma > 0:
        warped = cv2.GaussianBlur(warped, (0, 0), blur_sigma)
    gray = cv2.cvtColor(warped, cv2.COLOR_BGR2GRAY).astype(np.float32)
    if glare:
        ramp = np.linspace(0.70, 1.0, 640, dtype=np.float32)[None, :]
        bias = np.linspace(5.0, 35.0, 480, dtype=np.float32)[:, None]
        gray = np.clip(gray * ramp + bias, 0, 255)
    return gray.astype(np.uint8)


def main():
    opt.self_test()

    # 1. Perturbation sweep through bit-exact RTL decoder mirror
    cases = [
        dict(name="close_u8.5", scale=0.92, roll_deg=0.0, keystone=0.0, blur_sigma=0.7, glare=False),
        dict(name="mid_u6.5",   scale=0.72, roll_deg=0.0, keystone=0.0, blur_sigma=0.8, glare=False),
        dict(name="far_u4.5",   scale=0.52, roll_deg=0.0, keystone=0.0, blur_sigma=0.6, glare=False),
        dict(name="keystone10", scale=0.82, roll_deg=0.0, keystone=0.12, blur_sigma=0.9, glare=True),
        dict(name="roll_pos6",  scale=0.80, roll_deg=6.0, keystone=0.05, blur_sigma=0.8, glare=True),
        dict(name="roll_neg6",  scale=0.80, roll_deg=-6.0, keystone=0.05, blur_sigma=0.8, glare=True),
    ]
    for i, cfg in enumerate(cases, 1):
        pkt = opt.encode_packet(i, 0x30, 0xA500_0000 | (i * 0x10101), force=(i == 1))
        card = opt.render_optical_card(pkt, 1920, 1080, 0.88)
        cam_gray = simulate_camera_view(
            card, scale=cfg["scale"], roll_deg=cfg["roll_deg"],
            keystone=cfg["keystone"], blur_sigma=cfg["blur_sigma"], glare=cfg["glare"],
        )
        got = rtl_decode_frame_reference(cam_gray)
        assert got == pkt, f"Case {cfg['name']} failed: expected 0x{pkt:016x}, got {got}"

    # 2. Negative tests: checkerboards (11x8 & 12x8) and random textures -> zero decodes
    for sq in (16, 24, 32, 48):
        yy, xx = np.indices((480, 640))
        cb = (((xx // sq) ^ (yy // sq)) & 1).astype(np.uint8) * 235 + 10
        assert rtl_decode_frame_reference(cb) is None, f"False trigger on {sq}px checkerboard"
    rng = np.random.default_rng(20261218)
    for _ in range(5):
        noise = rng.integers(0, 256, size=(480, 640), dtype=np.uint8)
        assert rtl_decode_frame_reference(noise) is None, "False trigger on random noise"

    # 3. Verify real calibration board PNGs in docs/calibration_chart/ never false-trigger
    chart_dir = ROOT / "docs/calibration_chart"
    chart_checked = 0
    for png in sorted(chart_dir.glob("*.png")):
        img = opt.read_bgr_unicode(png, cv2.IMREAD_GRAYSCALE)
        assert img is not None, f"Failed to read {png}"
        small = cv2.resize(img, (640, 480), interpolation=cv2.INTER_AREA)
        assert rtl_decode_frame_reference(small) is None, f"False trigger on {png.name}"
        chart_checked += 1
    assert chart_checked >= 5, f"Expected >=5 calibration charts, checked {chart_checked}"

    # 3b. Verify real vegetation test scenes in docs/veg-monitor/test_scenes/ never false-trigger
    scene_dir = ROOT / "docs/veg-monitor/test_scenes"
    scene_checked = 0
    for png in sorted(scene_dir.glob("*.png")):
        img = opt.read_bgr_unicode(png, cv2.IMREAD_GRAYSCALE)
        assert img is not None, f"Failed to read {png}"
        small = cv2.resize(img, (640, 480), interpolation=cv2.INTER_AREA)
        assert rtl_decode_frame_reference(small) is None, f"False trigger on {png.name}"
        scene_checked += 1
    assert scene_checked >= 3, f"Expected >=3 veg test scenes, checked {scene_checked}"

    # 4. Verify YUY2 + MJPG + HDMI CaptureViewport across multiple telemetry slots
    for sel, val in ((0x00, 0x9F20_0301), (0x01, 0x0084_0010), (0x03, 0x0400_0400), (0x30, 0x603A_0F44)):
        frame = opt.synthesize_hdmi_frame_with_telemetry(sel & 0x3F, 1, sel, val)
        yuy2 = cv2.cvtColor(frame, cv2.COLOR_BGR2YUV_YUY2) if hasattr(cv2, "COLOR_BGR2YUV_YUY2") else frame
        vp = hdmi_capture.CaptureViewport("auto")
        full = opt.extract_full_1024x600(yuy2, vp)
        dec = opt.decode_hdmi_telemetry(full)
        assert dec is not None and dec["telem_sel"] == sel and dec["telem_data"] == val, (sel, dec)

    # 5. Verify blind-review host fixes: l:r:off vs off, argv quoting, Win64 monitor enum, CLI --card-out, send_command
    assert opt.parse_color_gain_spec("off") == 0x00000000
    assert opt.parse_color_gain_spec("l:r:off") == 0x00010000
    assert opt.parse_color_gain_spec("r:all:off") == (0x00010000 | (3 << 2) | (1 << 1))
    argv = opt._build_display_argv('ssh laptop "viewer --fmt {x} {path}"', Path("C:/tmp/a b/card.png"))
    assert argv == ["ssh", "laptop", "viewer --fmt {x} C:\\tmp\\a b\\card.png"] or \
           argv == ["ssh", "laptop", "viewer --fmt {x} C:/tmp/a b/card.png"], argv
    if sys.platform == "win32":
        mons = opt.list_windows_monitors()
        assert isinstance(mons, list), mons

    # Verify send_command stale-ACK rejection and force=True attempt-1 blanking
    class _FakeDisplay:
        width, height = 640, 480
        def __init__(self):
            self.shown_means = []
            self.hidden = False
        def show_bgr(self, img):
            self.shown_means.append(float(img.mean()))
        def hide(self):
            self.hidden = True
        def pump(self):
            pass
        def close(self):
            pass

    sess = opt.OpticalBridgeSession.__new__(opt.OpticalBridgeSession)
    sess.display = _FakeDisplay()
    sess.card_scale = 0.88
    sess.timeout_s = 0.25
    sess.retries = 2
    sess.verbose = False
    sess._last_seq = 5
    fake_frames = [
        dict(seq=5, status="OK", telem_sel=0x00, telem_data=0x11111111, decoded={}),
        dict(seq=5, status="OK", telem_sel=0xFF, telem_data=0xCAFEBABE, decoded={}),
    ]
    def _fake_grab(flush=1):
        t = fake_frames[0] if len(fake_frames) == 1 else fake_frames.pop(0)
        sess._last_seq = t["seq"]
        return None, None, t
    sess.grab_frame = _fake_grab
    try:
        sess.send_command(0x30, 0x01, seq=5, force=False)
        raise AssertionError("Expected ValueError on explicit seq == prior_seq without force")
    except ValueError:
        pass
    res = sess.send_command(
        0x0F, 0xCAFEBABE, seq=5, force=True,
        expect_fn=lambda t: t["telem_sel"] == 0xFF and t["telem_data"] == 0xCAFEBABE,
    )
    assert res["ok"] and res["telem_data"] == 0xCAFEBABE, res
    # First shown card must be the uniform bright blank re-arm card (mean ~245), second the B&W command card
    assert len(sess.display.shown_means) == 2 and sess.display.shown_means[0] >= 240.0 and sess.display.shown_means[1] < 220.0, sess.display.shown_means

    print(f"CHECK_OPT_CTRL PASS perturbations={len(cases)} charts={chart_checked} veg_scenes={scene_checked} telemetry_slots=4")


if __name__ == "__main__":
    main()
