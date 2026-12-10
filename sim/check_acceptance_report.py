"""Run the quantitative report regressions without a board or camera.

python sim/check_acceptance_report.py [--out DIRECTORY] [--rtl-debug /path/to/view3.png]
"""
import argparse
import json
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

import cv2
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from acceptance_report import analyze_frame, export_report
from hdmi_capture import CaptureViewport, normalize_hdmi_capture_frame


def check(out):
    h, w = 48, 96
    camera_w = 64
    shift = w-camera_w
    q = 1 << 16
    identity = [q, 0, 0, 0, q, 0, 0, 0, q]
    right_h = identity.copy()
    right_h[2] = -shift*q
    cal = dict(camera=[camera_w, h], panorama=[w, h], h_l=identity, h_r=right_h,
               ov_x_start=34, ov_x_end=61, method="orb", model="homography")
    # Three disjoint sets: train fits the model; development selects it; holdout stays blind.
    cal["observations"] = {group: [[x, y, x-shift, y] for y in ys for x in (39, 49)]
                           for group, ys in (("train", (2, 10, 18, 26, 34, 43)),
                                             ("development", (3, 12, 24, 40)),
                                             ("holdout", (4, 15, 30, 42)))}
    rows = np.arange(h)
    trace = 42 + 2*np.abs((rows//2)%8-4)
    base = np.full((h, w, 3), 80, dtype=np.uint8)
    right_side = np.arange(w)[None, :] >= trace[:, None]
    debug = base.copy()
    # These exact FPGA palette colors and an arbitrary red box coexist with the seam.
    debug[:, 35] = (56, 56, 255)
    debug[:, 36] = (56, 206, 255)
    debug[:, 37] = (136, 237, 56)
    debug[rows, trace] = (48, 48, 255)
    kwargs = dict(calibration=cal, fps=29.97, dp_active=True, osd_enabled=False,
                  source="synthetic acceptance regression")
    flat = base.copy()
    flat[right_side] += 5
    left, right = base[:, :camera_w].copy(), base[:, shift:].copy()
    common = dict(left_bgr=left, right_bgr=right, matched_eyes=True)
    good = analyze_frame(flat, debug_bgr=debug, **kwargs, **common)
    assert good["seam"]["status"] == "pass" and good["seam"]["band"]["max"] == 5
    assert good["seam"]["x_by_row"] == [*trace[:-1], -1] and good["seam"]["trace_rows"] == h-1
    assert abs(good["overlap"]["percent"] - (camera_w-shift-1)*(h-1)*100/(w*h)) < 1e-10
    assert good["row_alignment"]["status"] == "pass" and good["row_alignment"]["samples"] == 8
    print("PASS moving trace, all five transitions, exact 5 Y8 and Q12 overlap")

    bad = flat.copy()
    bad[3, trace[3]:] += 1
    fail = analyze_frame(bad, debug_bgr=debug, **kwargs, **common)
    assert fail["seam"]["status"] == "fail"
    assert fail["seam"]["band"] == dict(max=6, p95=5.0, worst_row=3, worst_x=int(trace[3]), rows=h-1)
    assert fail["seam"]["crossing"]["max"] == 6
    print("PASS 6 Y8 off-centre defect localized at (%d, 3), P95=5" % trace[3])

    mask = debug.copy()
    mask[2, 40] = (48, 48, 255)  # also contains seam candidate
    mask[3, trace[3]] = (52, 52, 250)  # compressed marker, fails strict palette test
    shown = flat.copy()
    shown[6, trace[6]-1] = (56, 56, 255)
    # The compressed rail below carries no exact OSD color.
    guide_y = 232*h//480
    shown[guide_y, trace[guide_y]-1] = (67, 74, 228)
    partial = analyze_frame(shown, debug_bgr=mask, **dict(kwargs, osd_enabled=True), **common)
    assert partial["seam"]["status"] == "partial"
    assert partial["seam"]["ambiguous_marker_rows"] == 1
    assert partial["seam"]["x_by_row"][2:4] == [-1, -1]
    assert partial["seam"]["incomplete_rows"] >= 4 and partial["seam"]["masked_transitions"] > 2
    assert partial["seam"]["band"]["max"] == 5
    print("PASS OSD geometry under chroma loss, ambiguous markers and missing compressed rows stay partial")

    marked = analyze_frame(debug, view_mode="debug", calibration=cal)
    assert marked["seam"]["status"] == "estimated" and marked["seam"]["path_mode"] == "dp_unverified"
    empty = analyze_frame(flat, calibration=cal, fps=float("nan"))
    assert empty["seam"]["status"] == "unavailable" and empty["capture_fps"]["status"] == "unavailable"
    assert analyze_frame(flat, view_mode="left", seam_x_by_row=trace)["seam"]["trace_rows"] == 0
    print("PASS debug-only fallback, no trace, wrong view, nonfinite FPS")

    native = np.zeros((480, 1024, 3), dtype=np.uint8)
    lock = CaptureViewport()
    resized = cv2.resize(np.zeros((600, 1024, 3), np.uint8), (1024, 480))
    frame = normalize_hdmi_capture_frame(resized, viewport=lock)
    ambiguous = analyze_frame(frame, source=lock.metadata)["resolution"]
    assert ambiguous["raster_status"] == "unavailable" and ambiguous["sampled_height"] == 384, ambiguous
    incomplete = {"viewport_mode": "unconfirmed", "geometry_verified": False}
    assert analyze_frame(frame, source=incomplete)["resolution"]["raster_status"] == "unavailable"
    active = CaptureViewport("active")
    frame = normalize_hdmi_capture_frame(native, viewport=active)
    assert analyze_frame(frame, source=active.metadata)["resolution"]["raster_status"] == "pass"
    low = analyze_frame(native, seam_x_by_row=[512]*480, osd_enabled=False,
                        source={"viewport_xywh": [0, 0, 640, 480], "geometry_verified": True})
    assert low["resolution"]["sampled_width"] == 640 and low["resolution"]["sampled_height"] == 384
    assert low["resolution"]["status"] == "fail" and low["seam"]["status"] == "sample_limited"
    wide = analyze_frame(native, source={"viewport_xywh": [0, 0, 1920, 1080], "geometry_verified": True})
    assert wide["resolution"]["raster_status"] == "pass" and wide["resolution"]["status"] == "geometry_unverified"
    assert wide["source"]["viewport_xywh"][-1] == 1080
    print("PASS normalized 1024x480 canvas cannot certify a 640x384 source")

    narrow_r = identity.copy()
    narrow_r[2] = -50*q
    narrow_cal = dict(camera=[640,480], panorama=[1024,480], h_l=identity, h_r=narrow_r)
    narrow = analyze_frame(native, calibration=narrow_cal)["resolution"]
    support = narrow["projection_support"]
    assert narrow["raster_status"] == "pass" and narrow["status"] == "partial_geometry"
    assert support["covered_mid_columns"] == 689 and support["valid_pixels"] == 689*479
    assert not support["fully_supported_1024x480_rectangle"]
    large_camera = dict(narrow_cal, camera=[1025,481])
    full = analyze_frame(native, calibration=large_camera)["resolution"]
    assert full["status"] == "pass" and full["projection_support"]["percent"] == 100
    print("PASS Q12 source union: canvas 1024x480, middle row 689/1024; full coverage positive control")

    scene = np.full_like(base, 60)
    scene[:, 46:] += 80
    edge = analyze_frame(scene, seam_x_by_row=trace, left_bgr=scene[:, :camera_w],
                         right_bgr=scene[:, shift:], matched_eyes=True, **kwargs)
    assert edge["seam"]["status"] == "scene_supported" and edge["seam"]["band"]["max"] == 80
    assert edge["seam"]["excess_over_stereo_gradients"]["max"] == 0
    assert analyze_frame(scene, seam_x_by_row=trace, **kwargs)["seam"]["status"] == "unattributed"
    excessive = scene.copy()
    excessive[10, 46:] += 10
    both = analyze_frame(excessive, seam_x_by_row=trace, left_bgr=scene[:, :camera_w],
                         right_bgr=scene[:, shift:], matched_eyes=True, **kwargs)
    assert both["seam"]["status"] == "fail" and both["seam"]["excess_over_stereo_gradients"]["max"] == 10
    print("PASS registered 80 Y8 scene edge vs the same edge with an extra 10 Y8 seam")

    left0, right0 = scene[:, :camera_w].copy(), scene[:, shift:].copy()
    right0 += np.array([2, 6, 10], dtype=np.uint8)
    color = analyze_frame(scene, debug_bgr=debug, left_bgr=left0, right_bgr=right0, matched_eyes=True,
                          after_left_bgr=left0, after_right_bgr=scene[:, shift:].copy(),
                          matched_after=True, **kwargs)
    gap = {"R": 10., "G": 6., "B": 2., "Y": 6.}
    assert color["color_balance"]["before"]["absolute_mean_gap"] == gap
    assert not any(color["color_balance"]["after"]["absolute_mean_gap"].values())
    assert color["color_balance"]["improvement"] == gap
    unpaired = analyze_frame(scene, left_bgr=left0, right_bgr=right0, after_left_bgr=left0,
                             after_right_bgr=right0, **kwargs)
    assert unpaired["color_balance"]["status"] == "before_only" and unpaired["color_balance"]["after"] is None
    unknown = analyze_frame(scene, left_bgr=left0, right_bgr=right0, pair_stage="unknown", **kwargs)
    assert unknown["color_balance"]["unknown_stage"]["absolute_mean_gap"] == gap
    assert unknown["color_balance"]["before"] is None and unknown["color_balance"]["status"] == "stage_unknown"
    print("PASS before/after registered on the same pixels, RGB/Y 10/6/2/6 -> 0/0/0/0; unknown stage separate")

    legacy = dict(cal, observations=None, inliers=20, row_error_max_px=.1, row_error_rms_px=.05)
    assert analyze_frame(flat, calibration=legacy)["row_alignment"]["status"] == "fit_only"
    forged = dict(cal, observations={"train": [], "holdout": []}, quality_safe=True,
                  holdout_row_max_px=0, holdout_row_rms_px=0, holdout_count=8)
    assert analyze_frame(flat, calibration=forged)["row_alignment"]["status"] == "unavailable"
    for missing in ("holdout", "development"):
        omit = {k: v for k, v in cal["observations"].items() if k != missing}
        incomplete = analyze_frame(flat, calibration=dict(cal, observations=omit))["row_alignment"]
        assert incomplete["status"] == "unavailable" and incomplete[missing+"_count"] == 0
    wrong = dict(cal, panorama=[w+1, h])
    assert analyze_frame(flat, calibration=wrong)["overlap"]["status"] == "unavailable"
    broken = dict(cal)
    broken["observations"] = dict(cal["observations"], holdout=[
        [x, y, u, v+2.1] for x, y, u, v in cal["observations"]["holdout"]])
    assert analyze_frame(flat, calibration=broken)["row_alignment"]["status"] == "fail"
    print("PASS held-out quantized alignment replay, 2.1 px defect, stale and forged summaries")

    json_path, md_path = export_report(color, out / "synthetic_acceptance")
    saved = json.loads(json_path.read_text(encoding="utf-8"))
    md = md_path.read_text(encoding="utf-8")
    assert saved == color and [r["points_available"] for r in saved["rubric"]] == [8, 5, 5, 3]
    assert all(word in md for word in ("逐行坐标", "RMS", "均衡前", "均衡后", "P95", "合")) and len(md) > 800
    print("PASS UTF-8 JSON/Markdown and 8/5/5/3 rubric")


def check_rtl(path, out):
    from PIL import Image
    with Image.open(path) as im:
        frame = np.asarray(im.convert("RGB"))[:, :, ::-1]
    original = list(frame.shape[1::-1])
    if frame.shape[:2] == (120, 416):
        # tb_full_system scales the panorama to 416×40 at display lines 48..87.
        frame = frame[48:88]
    elif frame.shape[:2] == (600, 1024):
        frame = frame[48:528]
    elif frame.shape[:2] != (480, 1024):
        raise ValueError("Unsupported DEBUG raster; expected 416×120 testbench or native 1024×600/480")
    source = {"kind": "RTL simulation", "file": str(path), "raster": original,
              "active": list(frame.shape[1::-1])}
    report = analyze_frame(frame, view_mode="debug", source=source)
    seam = report["seam"]
    assert seam["trace_rows"] > 0 and seam["status"] == "estimated"
    export_report(report, out / "rtl_debug_acceptance")
    print(f"PASS RTL DEBUG {frame.shape[1]}x{frame.shape[0]} rows={seam['trace_rows']}, "
          f"ambiguous={seam['ambiguous_marker_rows']}, masked={seam['masked_transitions']}, "
          f"crossing={seam['crossing']}, band={seam['band']} ({seam['status']})")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--rtl-debug", type=Path)
    args = parser.parse_args()
    with TemporaryDirectory() as tmp:
        out = args.out or Path(tmp)
        check(out)
        if args.rtl_debug:
            check_rtl(args.rtl_debug, out)
