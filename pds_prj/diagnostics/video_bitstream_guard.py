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
from archive_pnr import video_ram_inference
from audit_gray_paths import summarize as summarize_cdc
from audit_ddr_routes import read_branches
from pds_timing_paths import read_pds_text, timing_paths

TOP = "mes50hp_board_top"
DEVICE = "PGL50H"
BIT = TOP + ".sbit"
TOOL = "2022.2-SP6.7.1"
HDL_PASS_MARKERS = ("SKELETON_COMPILE_AND_ELAB_PASS", "tb_dvp_sync_mon PASS", "tb_warp_bilinear PASS",
                    "tb_dp_color_blend PASS", "tb_eth_udp_tx PASS", "tb_full_system PASS",
                    "tb_production_stress PASS", "tb_uart_calibration PASS", "tb_board_bringup PASS",
                    "tb_flat_preset PASS", "tb_auto_calib PASS", "tb_veg_monitor PASS")
HDL_BENCH_COUNT = len(HDL_PASS_MARKERS)
PRODUCTION = Path("pds_prj/reports/board/ddr_routed/production")
REPORTS = ("summary.json", "pds_reports.zip", "highspeed_io/summary.json",
           "highspeed_io/io_paths.csv", "highspeed_io/pds_reports.zip", "bitstream.log",
           "gray_summary.json", "gray_slow.csv", "gray_fast.csv", "phy_resets/summary.json", "ddr_routes.zip")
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


def check_physical(folder, routed):
    gray = load(folder / "gray_summary.json")
    resets = load(folder / "phy_resets/summary.json")
    with ZipFile(folder / "ddr_routes.zip") as archive:
        routes = json.loads(archive.read("branches.json"))
        native = decode_native(archive.read("native.log"))
        require(not re.search(r"^E:", native, re.M) and
                routes["branches"] == {str(lane): path for lane, path in read_branches(native).items()},
                "DDR reset branch map differs from native routing")
    for report in (gray, resets, routes):
        require(report["routed_sha256"].lower() == routed.lower() and report.get("passed") is True,
                "Failed physical audit or different routed database")
    topology = {}
    for corner in ("slow", "fast"):
        with (folder / f"gray_{corner}.csv").open(encoding="utf-8", newline="") as stream:
            rows = list(csv.DictReader(stream))
        require(all(row["routed_sha256"].lower() == routed.lower() for row in rows) and
                gray["corners"][corner] == summarize_cdc(rows, corner), f"Unbound or incomplete {corner} CDC audit")
        topology[corner] = {tuple(row[key] for key in ("source", "target", "launch_site", "via", "first_sync_site", "pin"))
                            for row in rows}
    require(topology["slow"] == topology["fast"], "Slow/Fast CDC paths differ on the same routed database")
    for name, checks, sites in (("ddc", 160, 8), ("iserdes", 128, 32)):
        group = resets["groups"][name]
        require(group["checks"] == checks and group["sites"] == sites and all(
            type(value) is int and value >= 0 for value in (group["corners"][f"{corner}_{check}"]
            for corner in ("Slow", "Fast") for check in ("Recovery", "Removal"))), f"Failed {name} reset coverage")


def check_reports(folder, routed):
    pn = load(folder / "summary.json")
    io = load(folder / "highspeed_io/summary.json")
    require(re.fullmatch("[a-fA-F0-9]{64}", routed), "Missing routed database SHA-256")
    check_physical(folder, routed)
    require(pn["routed_sha256"].lower() == io["routed_db_sha256"].lower() == routed.lower(),
            "Post-route summaries identify different databases")
    require(io["target"] == pn["top"] == TOP and io["profile"] == "board", "Wrong board or profile")
    version = r"\b2022\.2-SP6\.7\.1(?![\w.])"
    require(re.search(version, io["tool_version"]), "Wrong PDS version")
    require(io["post_route_status"].rstrip(".") == pn["design_status"].rstrip(".") == "All Constraints Met",
            "Post-route STA did not meet all constraints")

    with ZipFile(folder / "pds_reports.zip") as z:
        raw = z.read(TIMING_REPORT)
        memory_report = z.read("pds_prj/synthesize/apm_drm_lutram_utilization.log")
        require(video_ram_inference(decode_native(memory_report)) == pn["video_ram_inference"],
                "Archived inferred memories disagree with the native PDS report")
    timing = decode_native(raw)
    require(re.search(r"^\| Tool Version\s*:\s*.*" + version, timing, re.M) and
            re.search(r"^\| Design\s*:\s*mes50hp_board_top\s*$", timing, re.M) and
            re.search(r"^\| Device\s*:\s*PGL50H\s*$", timing, re.M) and
            re.search(r"^\| Package\s*:\s*FBG484\s*$", timing, re.M) and
            re.search(r"^\| Speed Grade\s*:\s*-6\s*$", timing, re.M) and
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
            minimum = 5.0 if row["port"].startswith("hdmi_") else 0.0
            require(key not in actual and row["capture_edge"] == "rising" and math.isfinite(slack) and
                    native.get(key) == slack >= minimum,
                    f"Repeated, invalid or failing I/O path {key}")
            actual.add(key)
    require(actual == expected == set(native) and io["physical_io_bits"] == 47 and
            io["passing_checks"] == io["edge_corner_checks"] == len(expected) == 188,
            "Incomplete DVP/HDMI two-corner path coverage")
    require("Action gen_bit_stream: Real time elapsed" in read_pds_text(folder / "bitstream.log"),
            "Missing PDS bitstream completion")


def verify_image(folder, rec, current):
    require(rec.get("top") == TOP and rec.get("device") == DEVICE and rec.get("file") == BIT,
            "Wrong bitstream board target")
    require(all(rec.get(k) == v for k, v in current.items()), "STALE: current RTL or build inputs changed")
    image = folder / BIT
    require(image.is_file() and image.resolve().parent == folder.resolve(), "STALE: missing or external SBIT")
    require(sha(image) == rec["sbit_sha256"].lower() and image.stat().st_size == rec["bytes"] > 0,
            "HASH_MISMATCH: SBIT bytes or size differ")


def verify_devfast(folder, rec, current, repo=None, expected_lab_opt_ctrl=None, require_timing_met=False):
    require(rec.get("dev_fast") is True and rec.get("official_signoff") is False and
            Path(rec["sbit"]).resolve() == (folder / BIT).resolve(), "Invalid DevFast descriptor/path")
    require(isinstance(rec.get("lab_opt_ctrl"), bool), "Invalid DevFast lab_opt_ctrl flag")
    require(isinstance(rec.get("timing_met"), bool), "Invalid DevFast timing_met flag")
    if expected_lab_opt_ctrl is not None:
        require(rec["lab_opt_ctrl"] is bool(expected_lab_opt_ctrl),
                f"DevFast lab_opt_ctrl mismatch (expected {bool(expected_lab_opt_ctrl)})")
    if require_timing_met:
        require(rec["timing_met"] is True, "DevFast routed timing not met")
    verify_image(folder, rec, current)
    repo_path = Path(repo) if repo is not None else Path(__file__).resolve().parents[2]
    if rec["lab_opt_ctrl"]:
        lab_cdc = repo_path / "pds_prj/diagnostics/mes50hp_lab_opt_cdc.fdc"
        require(lab_cdc.is_file() and str(rec.get("lab_cdc_sha256", "")).lower() == sha(lab_cdc),
                "STALE: lab optical CDC FDC changed or missing")
        lab_hdmi = repo_path / "pds_prj/diagnostics/mes50hp_lab_hdmi_in.fdc"
        require(lab_hdmi.is_file() and str(rec.get("lab_hdmi_fdc_sha256", "")).lower() == sha(lab_hdmi),
                "STALE: lab HDMI_IN1 FDC changed or missing")
    else:
        require(not rec.get("lab_cdc_sha256"), "Non-lab DevFast descriptor must not carry lab_cdc_sha256")
        require(not rec.get("lab_hdmi_fdc_sha256"), "Non-lab DevFast descriptor must not carry lab_hdmi_fdc_sha256")
    rtr = folder / (TOP + ".rtr")
    if rtr.is_file():
        rtr_text = read_pds_text(rtr)
        rtr_met = "Design Summary : All Constraints Met." in rtr_text
        require(rec["timing_met"] is rtr_met, "DevFast descriptor timing_met disagrees with routed RTR")
        if "gen_opt_ctrl." in rtr_text:
            require(rec["lab_opt_ctrl"] is True,
                    "DevFast descriptor lab_opt_ctrl=False disagrees with lab endpoints in routed RTR")


def verify(folder, repo, rec):
    require(rec.get("bitstream_stale") is False, "Unbound or explicitly stale bitstream descriptor")
    require(rec.get("pds_version") == TOOL, f"Bitstream descriptor must identify PDS {TOOL}")
    verify_image(folder, rec, fingerprint(repo))
    require(rec["timing_met"] is True, "Invalid bitstream timing status")
    require(rec.get("report_sha256") == {name: sha(folder / name) for name in REPORTS},
            "Native evidence changed or omitted")
    check_reports(folder, rec["routed_sha256"])


def verify_receipt(folder, rec, receipt):
    conf = load(receipt)
    require(conf.get("status") == "READY_FOR_PROGRAMMING" and conf.get("bitstream_stale") is False and
            Path(conf["descriptor"]).resolve(strict=True) == (folder / "bitstream.json").resolve() and
            Path(conf["sbit"]).resolve(strict=True) == (folder / rec["file"]).resolve() and
            conf["sbit_sha256"].lower() == rec["sbit_sha256"].lower() and
            conf["build_inputs_sha256"] == rec["build_inputs_sha256"], "Receipt disagrees with guarded descriptor")
    hdl = conf["hdl_regression"]
    log = receipt.parent / "hdl-regression.log"
    transcript = read_pds_text(log)
    m = re.fullmatch(
        rf"PASS {HDL_BENCH_COUNT} testbench\(es\) \[(FAST\(cold\)|FULL\(lossless\)), jobs=\d+\] in [\d.,]+s\. Temporary library and transcript removed\.",
        hdl["summary"],
    )
    require(hdl["passed"] is True and hdl["no_cache"] is True and hdl["benches"] == HDL_BENCH_COUNT and
            hdl["build_inputs_sha256"] == rec["build_inputs_sha256"] and hdl["log_sha256"] == sha(log) and
            m is not None and hdl["summary"] in transcript.splitlines() and
            all(re.search(r"(?m)^(?:#\s*)?" + re.escape(marker) + r"\b", transcript) for marker in HDL_PASS_MARKERS),
            "Missing or stale HDL regression in receipt")
    if "mode" in hdl:
        require(hdl["mode"] == m.group(1), "HDL mode disagrees with regression summary")
    if hdl.get("production_dimensions_verified") is True:
        require(m.group(1) == "FULL(lossless)", "Production dimensions require FULL(lossless) HDL regression")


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
    rec.update(inputs, bitstream_stale=False, pds_version=TOOL, top=TOP, device=DEVICE,
               report_sha256={name: sha(folder / name) for name in REPORTS})
    verify(folder, repo, rec)
    save(folder / "bitstream.json", rec)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("action", choices=("capture", "record", "status", "fingerprint", "devfast-status"))
    p.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    p.add_argument("--stage", type=Path)
    p.add_argument("--evidence", type=Path)
    p.add_argument("--confirmation", type=Path)
    p.add_argument("--expect-lab", action="store_true")
    p.add_argument("--expect-no-lab", action="store_true")
    p.add_argument("--require-timing-met", action="store_true")
    p.add_argument("--json", action="store_true")
    args = p.parse_args()
    repo = args.repo.resolve()
    folder = args.evidence.resolve() if args.evidence else repo / PRODUCTION
    try:
        if args.action == "fingerprint":
            print(json.dumps(fingerprint(repo)))
            return 0
        if args.action == "capture":
            require(args.stage, "capture requires --stage")
            capture(repo, args.stage.resolve())
            return 0
        if args.action == "record":
            require(args.stage and args.evidence, "record requires --stage and --evidence")
            record(folder, repo, args.stage.resolve())
        if args.action == "devfast-status":
            rec = load(folder / "devfast_bitstream.json")
            exp_lab = True if args.expect_lab else (False if args.expect_no_lab else None)
            verify_devfast(folder, rec, fingerprint(repo), repo,
                           expected_lab_opt_ctrl=exp_lab,
                           require_timing_met=args.require_timing_met)
        else:
            rec = load(folder / "bitstream.json")
            verify(folder, repo, rec)
            if args.confirmation:
                verify_receipt(folder, rec, args.confirmation)
    except (ValueError, OSError, KeyError, TypeError, BadZipFile) as exc:
        print(f"bitstream_stale=true (needs PDS {TOOL} rebuild): {exc}", file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps(rec))
    else:
        kind = "DEVFAST (not signoff)" if args.action == "devfast-status" else "bitstream_stale=false; STA PASS"
        print(f"{kind}; image={folder / BIT}; sha256={rec['sbit_sha256']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
