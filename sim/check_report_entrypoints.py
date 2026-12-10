"""Exercise the public CLI and the same snapshot writer used by the Tk button."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

import cv2
import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from pc_host_gui import HostSession
from hdmi_capture import CaptureViewport, normalize_hdmi_capture_frame
from acceptance_report import analyze_frame
from check_hdmi_capture_geometry import native_frame


def main():
    with TemporaryDirectory() as temp:
        out = Path(temp)
        active = np.zeros((480, 1024, 3), np.uint8)
        active[:, 510:] = 16
        image = out / "capture.png"
        cv2.imencode(".png", active)[1].tofile(image)
        params = out / "geometry.json"
        identity = [65536, 0, 0, 0, 65536, 0, 0, 0, 65536]
        right = identity.copy()
        right[2] = -384*65536
        params.write_text(json.dumps(dict(camera=[640, 480], panorama=[1024, 480],
                                          h_l=identity, h_r=right, ov_x_start=384, ov_x_end=639)))
        evidence = out / "evidence.json"
        payload = dict(active_bgr_sha256=hashlib.sha256(active.tobytes()).hexdigest(),
                       seam_x_by_row=[510]*480, dp_active=True, osd_enabled=False)
        evidence.write_text(json.dumps(payload))
        cmd = [sys.executable, "-B", str(ROOT / "scripts/pc_host_terminal.py"),
               "--frame", str(image), "--params", str(params), "--evidence", str(evidence),
               "--capture-viewport", "active", "--export-acceptance", str(out / "cli")]
        subprocess.run(cmd, check=True, timeout=45)
        cli = json.loads((out / "cli.json").read_text("utf8"))
        assert cli["seam"]["band"]["max"] == 16 and cli["capture_fps"]["value"] is None
        assert np.array_equal(cv2.imdecode(np.fromfile(out/"cli.png", np.uint8), 1), active)
        session = HostSession(capture_dir=temp, params_path=str(params))
        session._process_frame(active, 19, 1.0, {"input": "injected", "geometry_verified": True})
        j, md = session.export_acceptance("panorama", evidence)
        captured = json.loads(j.read_text("utf8"))
        assert captured["active_bgr_sha256"] == cli["active_bgr_sha256"]
        assert captured["seam"] == cli["seam"] and md.stat().st_size > 500
        payload["active_bgr_sha256"] = "0"*64
        evidence.write_text(json.dumps(payload))
        bad = subprocess.run(cmd, capture_output=True, timeout=45)
        assert bad.returncode and b"another frame" in bad.stderr
        print("PASS CLI + GUI session: same frame hash, native PNG, JSON/Markdown, band max=16; mismatched frame evidence rejected")
        compressed = cv2.resize(native_frame(), (1024, 480))
        lock = CaptureViewport()
        band = normalize_hdmi_capture_frame(compressed, viewport=lock)
        cv2.imencode(".png", compressed)[1].tofile(image)
        ok, _, eye = session.capture_calib_eye("left", from_file=image)
        assert ok and np.array_equal(eye, band[:, 192:832])
        sampled = analyze_frame(band, source=lock.metadata)["resolution"]
        assert sampled["sampled_height"] == 384 and sampled["raster_status"] == "fail"
        original = image.read_bytes()
        retry = [item for item in cmd if item not in ("--evidence", str(evidence))]
        retry[retry.index("--capture-viewport") + 1] = "auto"
        retry[-1] = str(image.with_suffix(""))
        subprocess.run(retry, check=True, timeout=45)
        assert image.read_bytes() == original
        retried = json.loads((out/"capture-2.json").read_text("utf8"))
        assert retried["frame_png"] == "capture-2.png" and (out/"capture-2.md").exists()
        print("PASS export sharing a stem with a raw input preserves its original PNG")
        active_lock = CaptureViewport("active")
        assert np.array_equal(normalize_hdmi_capture_frame(band, viewport=active_lock), band)
        assert analyze_frame(band, source=active_lock.metadata)["resolution"]["sampled_height"] == 480
        print("PASS 1024x480 saved/live eye crops identical: 384 sampled active rows with OSD, 480 in an explicit active band")


if __name__ == "__main__":
    main()
