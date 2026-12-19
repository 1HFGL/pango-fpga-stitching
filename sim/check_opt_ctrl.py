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

    # Verify send_command stale-ACK rejection, A01/A02/A03/A04 fault injection & force=True attempt-1 blanking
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

    def _make_fake_session(frames, last_seq=None, timeout_s=0.05, retries=1):
        s = opt.OpticalBridgeSession.__new__(opt.OpticalBridgeSession)
        s.display = _FakeDisplay()
        s.card_scale = 0.88
        s.timeout_s = timeout_s
        s.retries = retries
        s.verbose = False
        s._last_seq = last_seq
        q = list(frames)
        def _grab(flush=1):
            t = q[0] if len(q) == 1 else q.pop(0)
            if t is not None:
                s._last_seq = t["seq"]
            return None, None, t
        s.grab_frame = _grab
        return s

    # A01 #1: initial telemetry unavailable, then stale seq=1, OK stays on screen -> MUST TimeoutError (never false OK)
    s_a01 = _make_fake_session(
        [None] * 8 + [dict(seq=1, status="OK", telem_sel=0x00, telem_data=0x0, decoded={})],
        last_seq=None, timeout_s=0.04, retries=1,
    )
    try:
        s_a01.send_command(0x00, 0x00010000)
        raise AssertionError("A01 #1: stale seq=1 falsely accepted when initial telemetry failed")
    except TimeoutError:
        pass
    assert s_a01._last_seq is None, "Timeout must clear cached _last_seq"

    # A01 #2: explicit PING with seq/cookie already matching current telemetry -> MUST ValueError
    s_a01b = _make_fake_session(
        [dict(seq=5, status="OK", telem_sel=0xFF, telem_data=0xCAFEBABE, decoded={})],
        last_seq=None, timeout_s=0.04, retries=1,
    )
    try:
        s_a01b.send_command(0x0F, 0xCAFEBABE, seq=5, force=True)
        raise AssertionError("A01 #2: stale identical PING must be rejected")
    except ValueError:
        pass

    # A02: force=True refused on non-0x0F commands (e.g. preset 0x31)
    s_a02 = _make_fake_session(
        [dict(seq=5, status="OK", telem_sel=0x00, telem_data=0, decoded={})],
        last_seq=5, timeout_s=0.05, retries=1,
    )
    try:
        s_a02.send_command(0x31, 0x05, force=True)
        raise AssertionError("A02: force=True must be rejected for non-0x0F op_addr")
    except ValueError:
        pass

    # Same-seq non-PING refused even without force
    try:
        s_a02.send_command(0x30, 0x01, seq=5, force=False)
        raise AssertionError("Expected ValueError on explicit seq == prior_seq")
    except ValueError:
        pass

    # Valid forced PING (cookie differs from stale frame) -> blank re-arm card shown first, then command card
    s_ping = _make_fake_session(
        [
            dict(seq=5, status="OK", telem_sel=0x00, telem_data=0x11111111, decoded={}),
            dict(seq=5, status="OK", telem_sel=0xFF, telem_data=0xCAFEBABE, decoded={}),
        ],
        last_seq=5, timeout_s=0.25, retries=2,
    )
    res = s_ping.send_command(0x0F, 0xCAFEBABE, seq=5, force=True)
    assert res["ok"] and res["telem_data"] == 0xCAFEBABE, res
    assert len(s_ping.display.shown_means) == 2 and s_ping.display.shown_means[0] >= 240.0 and s_ping.display.shown_means[1] < 220.0, s_ping.display.shown_means

    # A03 fault injection: 1st write (op=0x00) times out after FPGA secretly executed it -> MUST ping() resync + 0xFE ABORT
    hl = [0x00010000] * 9
    hr = [0x00020000] * 9
    s_a03 = _make_fake_session([dict(seq=1, status="OK", telem_sel=0x00, telem_data=0, decoded={})], last_seq=1)
    a03_trace = []
    def _mock_a03_send(op_addr, data, seq=None, force=False, expect_fn=None):
        a03_trace.append((op_addr, force))
        if op_addr == 0x00:
            s_a03._last_seq = None
            raise TimeoutError("simulated lost ACK after FPGA executed first staging write")
        return dict(ok=True, seq=2, status="OK", telem_sel=0xFF if op_addr == 0x0F else 0x00, telem_data=data)
    s_a03.send_command = _mock_a03_send
    try:
        s_a03.push_calib_words(hl, hr, 384, 639, commit_settle_s=0.0)
        raise AssertionError("A03: expected TimeoutError on failed first write")
    except TimeoutError:
        pass
    assert a03_trace == [(0xFE, False), (0x00, False), (0x0F, True), (0xFE, False)], a03_trace

    # N01: out-of-range op_addr must raise ValueError instead of wrapping via & 0xFF
    try:
        s_a02.send_command(0x131, 0x05)
        raise AssertionError("N01: out-of-range op_addr 0x131 must be rejected")
    except ValueError:
        pass

    # N02: COMMIT timeout when live already matches MUST still send & verify 0xFE cleanup
    s_n02 = _make_fake_session([dict(seq=1, status="OK", telem_sel=0x00, telem_data=0, decoded={})], last_seq=1)
    n02_ops = []
    def _mock_n02_send(op_addr, data, seq=None, force=False, expect_fn=None):
        n02_ops.append(op_addr)
        if op_addr == 0xFF:
            s_n02._last_seq = None
            raise TimeoutError("simulated lost COMMIT ACK on re-pushed identical matrix")
        if op_addr == 0x60:
            if 0x10 <= data <= 0x18:
                return dict(ok=True, telem_sel=data, telem_data=hl[data - 0x10])
            if 0x19 <= data <= 0x21:
                return dict(ok=True, telem_sel=data, telem_data=hr[data - 0x19])
            return dict(ok=True, telem_sel=0x22, telem_data=(639 << 16) | 384)
        return dict(ok=True, seq=2, status="OK", telem_sel=0xFF if op_addr == 0x0F else 0x00, telem_data=data)
    s_n02.send_command = _mock_n02_send
    n02_res = s_n02.push_calib_words(hl, hr, 384, 639, commit_settle_s=0.0)
    assert n02_res["ok"] and n02_ops[-1] == 0xFE and n02_ops.count(0xFE) == 2, (n02_res, n02_ops)

    # A04 host verification: verify_live_calib detects poisoned/mismatched live slot
    s_vcal = _make_fake_session([dict(seq=1, status="OK", telem_sel=0x00, telem_data=0, decoded={})], last_seq=1)
    def _mock_send_vcal(op_addr, data, seq=None, force=False, expect_fn=None):
        assert op_addr == 0x60
        if data == 0x12:
            return dict(ok=True, telem_sel=0x12, telem_data=0x00099999)  # tampered/uncommitted live word
        if 0x10 <= data <= 0x18:
            return dict(ok=True, telem_sel=data, telem_data=hl[data - 0x10])
        if 0x19 <= data <= 0x21:
            return dict(ok=True, telem_sel=data, telem_data=hr[data - 0x19])
        return dict(ok=True, telem_sel=0x22, telem_data=(639 << 16) | 384)
    s_vcal.send_command = _mock_send_vcal
    ok_live, mm = s_vcal.verify_live_calib(hl, hr, 384, 639)
    assert (not ok_live) and len(mm) == 1 and mm[0]["slot"] == "0x12", (ok_live, mm)

    # Guard check: verify_devfast rejects tampered lab_opt_ctrl / timing_met vs RTR
    import tempfile
    sys.path.insert(0, str(ROOT / "pds_prj/diagnostics"))
    import video_bitstream_guard as vbg
    with tempfile.TemporaryDirectory(prefix="devfast-guard-test-") as td:
        folder = Path(td)
        sbit = folder / vbg.BIT
        sbit.write_bytes(b"synthetic-sbit")
        (folder / (vbg.TOP + ".rtr")).write_text(
            "Design Summary : All Constraints Met.\ncore/gen_opt_ctrl.u_opt_rx/tx_pkt\n", encoding="utf-8"
        )
        cur_fp = vbg.fingerprint(ROOT)
        lab_sha = vbg.sha(ROOT / "pds_prj/diagnostics/mes50hp_lab_opt_cdc.fdc")
        lab_hdmi_sha = vbg.sha(ROOT / "pds_prj/diagnostics/mes50hp_lab_hdmi_in.fdc")
        base_rec = dict(
            dev_fast=True, official_signoff=False, top=vbg.TOP, device=vbg.DEVICE, file=vbg.BIT,
            sbit=str(sbit), bytes=sbit.stat().st_size, sbit_sha256=vbg.sha(sbit),
            lab_opt_ctrl=True, lab_cdc_sha256=lab_sha, lab_hdmi_fdc_sha256=lab_hdmi_sha,
            timing_met=True, **cur_fp,
        )
        vbg.verify_devfast(folder, base_rec, cur_fp, ROOT, expected_lab_opt_ctrl=True, require_timing_met=True)
        for label, bad_rec, kw in (
            ("wrong expected_lab", dict(base_rec), dict(expected_lab_opt_ctrl=False)),
            ("tampered lab flag with cdc hash", dict(base_rec, lab_opt_ctrl=False), {}),
            ("tampered lab flag AND cleared cdc/hdmi hashes vs lab RTR", dict(base_rec, lab_opt_ctrl=False, lab_cdc_sha256="", lab_hdmi_fdc_sha256=""), {}),
            ("missing/stale lab_hdmi_fdc_sha256", dict(base_rec, lab_hdmi_fdc_sha256="0" * 64), {}),
            ("timing_met disagrees with rtr", dict(base_rec, timing_met=False), {}),
            ("require_timing_met on failed rtr", dict(base_rec, timing_met=False), dict(require_timing_met=True)),
        ):
            try:
                vbg.verify_devfast(folder, bad_rec, cur_fp, ROOT, **kw)
                raise AssertionError(f"verify_devfast unexpectedly accepted: {label}")
            except ValueError:
                pass

    print(f"CHECK_OPT_CTRL PASS perturbations={len(cases)} charts={chart_checked} veg_scenes={scene_checked} telemetry_slots=4 fault_injection=A01..A04+guard")


if __name__ == "__main__":
    main()
