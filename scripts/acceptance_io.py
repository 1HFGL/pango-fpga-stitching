"""Collect a single unannotated HDMI frame and export a reproducible measurement."""
import hashlib
from itertools import count
import json
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
from time import monotonic


def _read_image(path):
    import cv2
    import numpy as np
    img = cv2.imdecode(np.fromfile(path, dtype=np.uint8), cv2.IMREAD_COLOR)
    if img is None:
        raise ValueError(f"Cannot decode image: {path}")
    return img


def write_frame_report(frame, base, *, params=None, evidence=None, view_mode="panorama",
                       source=None, left_bgr=None, right_bgr=None, fps=None):
    import cv2
    from acceptance_report import analyze_frame, export_report
    base = Path(base)
    cal_bytes = Path(params).read_bytes() if params else None
    calibration = json.loads(cal_bytes.decode("utf-8-sig")) if cal_bytes is not None else None
    origin = dict(source or {})
    digest = hashlib.sha256(frame.tobytes("C")).hexdigest()
    origin.update(active_bgr_sha256=digest, view_mode=view_mode)
    opts = {"left_bgr": left_bgr, "right_bgr": right_bgr, "pair_stage": "unknown"}
    if evidence:
        evidence = Path(evidence)
        record = json.loads(evidence.read_text("utf-8-sig"))
        # Evidence for a different panorama must never certify the current frame.
        if record.get("active_bgr_sha256") != digest:
            raise ValueError(f"Evidence belongs to another frame. Expected active_bgr_sha256={digest}")
        for field in ("debug_bgr", "left_bgr", "right_bgr", "after_left_bgr", "after_right_bgr"):
            if field in record:
                opts[field] = _read_image(evidence.parent / record[field])
        if ("left_bgr" in record) != ("right_bgr" in record):
            raise ValueError("Evidence must supply both eye images")
        if ("after_left_bgr" in record) != ("after_right_bgr" in record):
            raise ValueError("Compensated evidence must supply both eye images")
        if "left_bgr" in record:
            stage = record.get("pair_stage", "unknown")
            if stage not in ("before", "unknown"):
                raise ValueError("pair_stage must be before or unknown")
            opts["pair_stage"] = stage
        for field in ("matched_eyes", "matched_after", "dp_active", "osd_enabled"):
            if field in record:
                if not isinstance(record[field], bool):
                    raise ValueError(f"{field} must be a JSON boolean")
                opts[field] = record[field]
        if "seam_x_by_row" in record:
            opts["seam_x_by_row"] = record["seam_x_by_row"]
        origin["evidence_file"] = evidence.name
    report = analyze_frame(frame, fps=fps, calibration=calibration, view_mode=view_mode,
                           source=origin, **opts)
    base.parent.mkdir(parents=True, exist_ok=True)
    if base.suffix.lower() in (".md", ".json"):
        base = base.with_suffix("")
    ok, encoded = cv2.imencode(".png", frame)
    if not ok:
        raise ValueError("Unable to encode captured HDMI frame")
    report["active_bgr_sha256"] = digest
    if cal_bytes is not None:
        report["calibration_file_sha256"] = hashlib.sha256(cal_bytes).hexdigest()
    # Keep earlier measurements and source images when the operator reuses a
    # stem. Publish the JSON last so its references are present on success.
    with TemporaryDirectory(dir=base.parent) as staging:
        stage = Path(staging)
        png = stage / "frame.png"
        encoded.tofile(png)
        for number in count(1):
            stem = base.name if number == 1 else f"{base.name}-{number}"
            targets = [base.parent / (stem + suffix) for suffix in (".png", ".md", ".json")]
            if any(path.exists() for path in targets):
                continue
            report["frame_png"] = targets[0].name
            js, md = export_report(report, stage / "report")
            written = []
            try:
                for src, dst in zip((png, md, js), targets):
                    with dst.open("xb") as dest:
                        written.append(dst)
                        with src.open("rb") as data:
                            shutil.copyfileobj(data, dest)
                return targets[2], targets[1]
            except OSError as exc:
                for path in written:
                    path.unlink(missing_ok=True)
                if not isinstance(exc, FileExistsError):
                    raise


def add_report_arguments(parser):
    parser.add_argument("--export-acceptance", type=Path, metavar="OUTPUT_BASE",
                        help="Save JSON, Markdown and the lossless active frame")
    inputs = parser.add_mutually_exclusive_group()
    inputs.add_argument("--frame", type=Path, help="Active panorama or complete UVC still")
    inputs.add_argument("--capture-index", type=int, help="Capture from this UVC device")
    parser.add_argument("--capture-fourcc", default="YUY2", choices=("YUY2", "MJPG"))
    parser.add_argument("--capture-min-fps", type=float, help="Try MJPG if negotiated YUY2 FPS is below this value")
    parser.add_argument("--capture-viewport", default="auto", help="auto, full raster, active band, or raw x,y,w,h")
    parser.add_argument("--report-view", choices=("panorama", "debug", "left", "right"), default="panorama")
    parser.add_argument("--evidence", type=Path, help="Frame-bound evidence JSON")


def run_report_command(args):
    from hdmi_capture import CaptureViewport, capture_device_info, normalize_hdmi_capture_frame, open_capture_device
    lock = CaptureViewport(args.capture_viewport)
    fps = None
    if args.frame:
        raw = _read_image(args.frame)
        origin = {"input": "file", "filename": args.frame.name}
        frame = normalize_hdmi_capture_frame(raw, viewport=lock)
    elif args.capture_index is not None:
        cap = open_capture_device(args.capture_index, fourcc=args.capture_fourcc, min_fps=args.capture_min_fps)
        if cap is None:
            raise ValueError("Cannot open UVC device")
        try:
            origin = {"input": "uvc", "device": capture_device_info(cap)}
            ts = []
            deadline = monotonic() + 8
            while len(ts) < 20 and monotonic() < deadline:
                ok, raw = cap.read()
                if ok and raw is not None:
                    ts.append(monotonic())
                    frame = normalize_hdmi_capture_frame(raw, viewport=lock)
            if len(ts) < 2:
                raise ValueError("Insufficient UVC frames to measure the capture rate")
            fps = (len(ts)-1) / (ts[-1]-ts[0])
        finally:
            cap.release()
    else:
        raise ValueError("Specify --frame or --capture-index with --export-acceptance")
    if not lock.metadata.get("geometry_verified"):
        raise ValueError("Viewport not verified; inspect the input and set --capture-viewport x,y,w,h")
    origin.update(lock.metadata)
    paths = write_frame_report(frame, args.export_acceptance, params=args.params,
                               evidence=args.evidence, view_mode=args.report_view,
                               source=origin, fps=fps)
    print("Acceptance:", *(str(p) for p in paths))
