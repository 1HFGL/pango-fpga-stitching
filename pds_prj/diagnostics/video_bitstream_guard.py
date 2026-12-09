"""Bind a video-base PDS rebuild to its exact RTL, constraints, IP and native timing evidence."""
import argparse
import csv
import hashlib
import itertools
import json
import math
import os
from pathlib import Path
import re
import sys
import tempfile
from zipfile import ZipFile, BadZipFile

from audit_io_timing import contracts
from pds_timing_paths import read_pds_text, timing_paths

TOP = "mes50hp_board_top"
BIT = TOP + ".sbit"
TOOL = "2021.4-SP1.2"
PRODUCTION = Path("pds_prj/reports/board/ddr_routed/production")
REPORTS = ("summary.json", "pds_reports.zip", "highspeed_io/summary.json",
           "highspeed_io/io_paths.csv", "highspeed_io/pds_reports.zip", "bitstream.log")
TIMING_REPORT = "pds_prj/report_timing/" + TOP + ".rtr"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def load(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def save(path, data):
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                     delete=False, suffix=".tmp") as out:
        tmp = Path(out.name)
        json.dump(data, out, indent=2, ensure_ascii=False, allow_nan=False)
        out.write("\n")
    try:
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


def fingerprint(root):
    files = [root / "pds_prj/mes50hp_stitch.pds", root / "pds_prj/stitch_params.vh"]
    for prefix in ("rtl", "pds_prj/ip", "pds_prj/constraints"):
        contents = [p for p in (root / prefix).rglob("*") if p.is_file()]
        require(contents, f"Missing {prefix} in {root}")
        files.extend(contents)
    all_inputs, rtl = hashlib.sha256(), hashlib.sha256()
    for name, file in sorted((p.relative_to(root).as_posix(), p) for p in files):
        row = (name + "\0" + sha(file) + "\n").encode()
        all_inputs.update(row)
        if name.startswith("rtl/"):
            rtl.update(row)
    return dict(rtl_sha256=rtl.hexdigest(), build_inputs_sha256=all_inputs.hexdigest())


def capture(repo, stage):
    inputs = fingerprint(stage)
    require(inputs == fingerprint(repo), "Staged files differ from the current implementation inputs")
    save(stage / "video_build_inputs.json", inputs)


def decode_native(raw):
    codec = "utf-16" if raw.startswith((b"\xff\xfe", b"\xfe\xff")) else "utf-8-sig"
    return raw.decode(codec).replace("\r\n", "\n")


def native_io_slacks(archive, native_report):
    slacks = {}
    with ZipFile(archive) as reports:
        require(reports.read(TIMING_REPORT) == native_report, "I/O archive refers to another routed design")
        for name in reports.namelist():
            if not (name.startswith("paths/") and name.endswith(".rtr")):
                continue
            for kind, corner, block in timing_paths(decode_native(reports.read(name))):
                start, end = block.splitlines()[:2]
                endpoint = end.split(":", 1)[1].strip()
                port = (start if start.endswith(" (port)") else endpoint).removesuffix(" (port)")
                value = re.search(r"Slack \(MET\)\s+(-?\d+\.\d+)", block)
                require(value and "Slack (VIOLATED)" not in block, f"Missing or violated native I/O slack for {port}")
                key = (port, "setup" if kind == "max" else "hold", corner)
                slack = float(value[1]); slacks[key] = min(slacks.get(key, slack), slack)
    return slacks


def check_reports(folder, routed):
    pn = load(folder / "summary.json")
    io = load(folder / "highspeed_io/summary.json")
    require(re.fullmatch("[a-fA-F0-9]{64}", routed), "Missing routed database SHA-256")
    require(pn["routed_sha256"].lower() == io["routed_db_sha256"].lower() == routed.lower(),
            "Post-route summaries identify different databases")
    require(io["target"] == pn["top"] == TOP and io["profile"] == "board", "Wrong board or profile")
    version = r"\b2021\.4-SP1\.2(?![\w.])"
    require(re.search(version, io["tool_version"]), "Wrong PDS version")
    require(io["post_route_status"].rstrip(".") == pn["design_status"].rstrip(".") == "All Constraints Met",
            "Post-route STA did not meet all constraints")

    with ZipFile(folder / "pds_reports.zip") as z:
        raw = z.read(TIMING_REPORT)
    timing = decode_native(raw)
    require(re.search(r"^\| Tool Version\s*:\s*.*" + version, timing, re.M) and
            re.search(r"^\| Design\s*:\s*mes50hp_board_top\s*$", timing, re.M) and
            re.search(r"Design Summary : All Constraints Met\b", timing), "Wrong native timing report")
    for corner, check in itertools.product(("Slow", "Fast"), ("Setup", "Hold", "Recovery", "Removal")):
        rx = rf"{check} Summary\({corner} Corner\):(.*?)={{10}}"
        block, = re.findall(rx, timing, re.S)
        rows = re.findall(r"^\s*\w+\s+\w+\s+(-?\d+\.\d+)\s+[-.\d]+\s+(\d+)\s+(\d+)\s*$", block, re.M)
        require(rows and sum(int(n) for _, _, n in rows) > 0, f"No checked endpoints for {corner} {check}")
        summary = pn["corners"][corner + "_" + check]
        worst = min(float(v) for v, _, _ in rows)
        require(worst >= 0 and worst == summary["slack_ns"] and
                sum(int(n) for _, n, _ in rows) == summary["failing_endpoint_pairs"] == 0,
                f"Failing or inconsistent {corner} {check} STA")
    for corner in ("Slow", "Fast"):
        pulse = pn["minimum_pulse_width"][corner]
        rx = rf"Minimum Pulse Width Summary\({corner} Corner\):(.*?)={{10}}"
        block, = re.findall(rx, timing, re.S)
        rows = re.findall(r"^\s*\w+\s+(-?\d+\.\d+)\s+[-.\d]+\s+(\d+)\s+(\d+)\s*$", block, re.M)
        require(rows and min(float(v) for v, _, _ in rows) == pulse["slack_ns"] >= 0
                and sum(int(n) for _, n, _ in rows) == pulse["failing_endpoints"] == 0
                and sum(int(n) for _, _, n in rows) == pulse["checked_endpoints"] > 0,
                f"Missing or failing {corner} minimum pulse width")

    expected = set(itertools.product(contracts("board", has_rgmii=False), ("setup", "hold"), ("fast", "slow")))
    native = native_io_slacks(folder / "highspeed_io/pds_reports.zip", raw)
    actual = set()
    with (folder / "highspeed_io/io_paths.csv").open(encoding="utf-8-sig", newline="") as stream:
        for row in csv.DictReader(stream):
            key = (row["port"], row["check"], row["corner"])
            slack = float(row["slack_ns"])
            require(key not in actual and row["capture_edge"] == "rising" and math.isfinite(slack) and
                    native.get(key) == slack >= 0,
                    f"Repeated, invalid or failing I/O path {key}")
            actual.add(key)
    require(actual == expected == set(native) and io["physical_io_bits"] == 47 and
            io["passing_checks"] == io["edge_corner_checks"] == len(expected) == 188,
            "Incomplete DVP/HDMI two-corner path coverage")
    require("Action gen_bit_stream: Real time elapsed" in read_pds_text(folder / "bitstream.log"),
            "Missing PDS bitstream completion")


def verify(folder, repo, rec):
    require(rec.get("bitstream_stale") is False, "Unbound or explicitly stale bitstream descriptor")
    require(rec.get("pds_version") == TOOL, f"Bitstream descriptor must identify PDS {TOOL}")
    current = fingerprint(repo)
    require(all(rec.get(k) == v for k, v in current.items()), "Current RTL or other implementation inputs changed")
    require(rec["timing_met"] is True and rec["file"] == BIT and rec["bytes"] > 0, "Invalid bitstream descriptor")
    image = folder / BIT
    require(image.stat().st_size == rec["bytes"] and sha(image) == rec["sbit_sha256"].lower(),
            "Bitstream size/hash differs")
    require(rec.get("report_sha256") == {name: sha(folder / name) for name in REPORTS},
            "Native evidence changed or omitted")
    check_reports(folder, rec["routed_sha256"])


def record(folder, repo, stage):
    rec = load(folder / "bitstream.json")
    inputs = load(stage / "video_build_inputs.json")
    require(inputs == fingerprint(repo), "Implementation inputs changed during the PDS run")
    db = stage / "pds_prj/place_route" / (TOP + "_pnr.adf")
    require(sha(db) == rec["routed_sha256"].lower(), "Routed PDS database differs from bitstream descriptor")
    bitwork = stage / "checked_bitstream"
    actual_bit, = (bitwork / "generate_bitstream").glob("*.sbit")
    require(sha(actual_bit) == sha(folder / BIT), "Published bitstream differs from native build")
    require(sha(bitwork / "bitstream.log") == sha(folder / "bitstream.log") and
            ("-input_db_file {" + db.resolve().as_posix() + "}") in read_pds_text(bitwork / "bitstream.tcl"),
            "Bitstream generation did not use this routed database")
    with ZipFile(folder / "pds_reports.zip") as z:
        require(hashlib.sha256(z.read(TIMING_REPORT)).hexdigest() == sha(stage / TIMING_REPORT),
                "Routed native report differs from archived evidence")
    rec.update(inputs, bitstream_stale=False, pds_version=TOOL,
               report_sha256={name: sha(folder / name) for name in REPORTS})
    verify(folder, repo, rec)
    save(folder / "bitstream.json", rec)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("action", choices=("capture", "record", "status"))
    p.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    p.add_argument("--stage", type=Path)
    p.add_argument("--evidence", type=Path)
    args = p.parse_args()
    repo = args.repo.resolve()
    folder = args.evidence.resolve() if args.evidence else repo / PRODUCTION
    try:
        if args.action == "capture":
            require(args.stage, "capture requires --stage")
            capture(repo, args.stage.resolve())
            return 0
        if args.action == "record":
            require(args.stage and args.evidence, "record requires --stage and --evidence")
            record(folder, repo, args.stage.resolve())
        rec = load(folder / "bitstream.json")
        verify(folder, repo, rec)
    except (ValueError, OSError, KeyError, TypeError, BadZipFile) as exc:
        print(f"bitstream_stale=true (needs PDS {TOOL} rebuild): {exc}", file=sys.stderr)
        return 1
    print(f"bitstream_stale=false; STA PASS; image={folder / BIT}; sha256={rec['sbit_sha256']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
