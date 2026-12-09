"""File-level regression of the video release gate; all PDS evidence here is synthetic."""
import csv
import json
from pathlib import Path
import shutil
import sys
import tempfile
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "pds_prj/diagnostics"))
import video_bitstream_guard as gate


def file(root, name, value):
    path = root / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(value.encode() if isinstance(value, str) else value)
    return path


def rejected(fn, label):
    try:
        fn()
    except (ValueError, KeyError, OSError):
        print("rejected", label)
        return
    raise AssertionError("Unexpected acceptance: " + label)


def exercise(root):
    repo, stage, out = (root / d for d in ("repo", "stage", "reports"))
    for name in ("rtl/test.v", "pds_prj/mes50hp_stitch.pds", "pds_prj/stitch_params.vh",
                 "pds_prj/constraints/test.fdc", "pds_prj/ip/test.v"):
        file(repo, name, "fixture\n")
    shutil.copytree(repo, stage)
    gate.capture(repo, stage)
    db = file(stage, "pds_prj/place_route/" + gate.TOP + "_pnr.adf", "fixture-db")
    binary = b"synthetic test fixture only"
    file(stage, "checked_bitstream/generate_bitstream/" + gate.BIT, binary)
    image = file(out, gate.BIT, binary)
    file(stage, "checked_bitstream/bitstream.tcl", "gen_bit_stream -input_db_file {" + db.as_posix() + "}")
    bitlog = file(out, "bitstream.log", "Action gen_bit_stream: Real time elapsed")
    file(stage, "checked_bitstream/bitstream.log", bitlog.read_bytes())
    timing = ["| Tool Version : Fabric Compiler (version 2021.4-SP1.2 <build 96435>)",
              "| Design       : mes50hp_board_top", "Design Summary : All Constraints Met."]
    corners, pulse = {}, {}
    for corner in ("Slow", "Fast"):
        for check in ("Setup", "Hold", "Recovery", "Removal"):
            timing.extend([f"{check} Summary({corner} Corner):", "clk clk 0.100 0.000 0 3", "=" * 10])
            corners[corner + "_" + check] = dict(slack_ns=0.1, failing_endpoint_pairs=0)
        timing.extend([f"Minimum Pulse Width Summary({corner} Corner):", "clk 0.200 0.000 0 1", "=" * 10])
        pulse[corner] = dict(slack_ns=0.2, failing_endpoints=0, checked_endpoints=1)
    native = file(stage, gate.TIMING_REPORT, "\n".join(timing))
    with ZipFile(out / "pds_reports.zip", "w") as z:
        z.write(native, gate.TIMING_REPORT)
    route = gate.sha(db)
    gate.save(out / "summary.json", dict(routed_sha256=route, top=gate.TOP, design_status="All Constraints Met.",
                                         corners=corners, minimum_pulse_width=pulse))
    high = out / "highspeed_io"
    high.mkdir()
    gate.save(high / "summary.json", dict(routed_db_sha256=route, target=gate.TOP, profile="board",
              post_route_status="All Constraints Met.", physical_io_bits=47, edge_corner_checks=188,
              passing_checks=188, tool_version="2021.4-SP1.2"))
    io_csv = high / "io_paths.csv"
    path_reports = {}
    with io_csv.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream)
        writer.writerow(["port", "capture_edge", "check", "corner", "slack_ns"])
        for port in gate.contracts("board", has_rgmii=False):
            for check in ("setup", "hold"):
                for corner in ("slow", "fast"):
                    writer.writerow([port, "rising", check, corner, "0.125"])
                    is_input = port.startswith("cam_")
                    start, end = (port + " (port)", "core/D") if is_input else ("core/Q", port + " (port)")
                    name = "paths/" + (port if is_input else "outputs") + ".rtr"
                    kind = "max" if check == "setup" else "min"
                    path_reports.setdefault(name, []).extend([f"Startpoint  : {start}", f"Endpoint : {end}",
                        f"Path Type : {kind} ({corner} corner)", "Slack (MET) 0.125"])
    with ZipFile(high / "pds_reports.zip", "w") as z:
        z.write(native, gate.TIMING_REPORT)
        for name, rows in path_reports.items():
            z.writestr(name, "\n".join(rows))
    descriptor = out / "bitstream.json"
    legacy = dict(timing_met=True, routed_sha256=route, file=gate.BIT, bytes=len(binary), sbit_sha256=gate.sha(image))
    gate.save(descriptor, legacy)
    rejected(lambda: gate.verify(out, repo, legacy), "legacy descriptor")
    gate.record(out, repo, stage)
    bound = gate.load(descriptor)
    gate.verify(out, repo, bound)
    print("accepted internally consistent synthetic two-corner fixture")
    wrong_version = dict(bound, pds_version="2022.2-SP6.4")
    rejected(lambda: gate.verify(out, repo, wrong_version), "descriptor PDS version disagrees with routed reports")
    for name in ("rtl/test.v", "pds_prj/constraints/test.fdc"):
        file(repo, name, "changed\n")
        rejected(lambda: gate.verify(out, repo, bound), "stale " + name)
        rejected(lambda: gate.record(out, repo, stage), "source changed during build")
        file(repo, name, "fixture\n")
    image.write_bytes(b"X" + binary[1:])
    rejected(lambda: gate.verify(out, repo, bound), "tampered SBIT")
    image.write_bytes(binary)
    original_summary = (out / "summary.json").read_bytes()
    wrong = gate.load(out / "summary.json")
    wrong["routed_sha256"] = "a" * 64
    gate.save(out / "summary.json", wrong)
    rejected(lambda: gate.record(out, repo, stage), "copied report from another routed DB")
    (out / "summary.json").write_bytes(original_summary)
    lines = io_csv.read_text().splitlines()
    io_csv.write_text("\n".join(lines[:-1] + [lines[-2]]) + "\n")
    rejected(lambda: gate.record(out, repo, stage), "duplicate path with forged 188/188")
    io_csv.write_text("\n".join(lines) + "\n")
    io_csv.write_text(io_csv.read_text().replace("0.125", "9.999", 1))
    rejected(lambda: gate.record(out, repo, stage), "forged positive I/O slack vs native path")
    io_csv.write_text("\n".join(lines) + "\n")
    native.write_text(native.read_text().replace("clk clk 0.100", "clk clk -0.010", 1))
    with ZipFile(out / "pds_reports.zip", "w") as z:
        z.write(native, gate.TIMING_REPORT)
    rejected(lambda: gate.record(out, repo, stage), "passing summary with failing native two-corner STA")
    print("PASS synthetic bitstream provenance and stale guard")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="video-guard-test-") as scratch:
        exercise(Path(scratch).resolve())
