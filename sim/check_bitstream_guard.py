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
from check_cdc_paths import physical_fixture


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


def make_fixture(root):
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
    timing = ["| Tool Version : Fabric Compiler (version 2022.2-SP6.7.1 <build 188940>)",
              "| Design       : mes50hp_board_top", "| Device : PGL50H", "| Package : FBG484", "| Speed Grade : -6",
              "Design Summary : All Constraints Met."]
    corners, pulse = {}, {}
    for corner in ("Slow", "Fast"):
        for check in ("Setup", "Hold", "Recovery", "Removal"):
            timing.extend([f"{check} Summary({corner} Corner):", "clk clk 0.100 0.000 0 3", "=" * 10])
            corners[corner + "_" + check] = dict(slack_ns=0.1, failing_endpoint_pairs=0)
        timing.extend([f"Minimum Pulse Width Summary({corner} Corner):", "clk 0.200 0.000 0 1", "=" * 10])
        pulse[corner] = dict(slack_ns=0.2, failing_endpoints=0, checked_endpoints=1)
    native = file(stage, gate.TIMING_REPORT, "\n".join(timing))
    memory_name = "pds_prj/synthesize/apm_drm_lutram_utilization.log"
    memory_rows = []
    def memory(name, dimensions, primitive, count):
        memory_rows.append(f"| core/{name} | {dimensions} | | | | |")
        memory_rows.extend([f"| cell | {dimensions} | write | read | dual | {primitive} |"] * count)
    for eye in ("l", "r"):
        for bank in range(4):
            for page in range(5):
                memory(f"u_strip_cache_{eye}/bank[{bank}].page[{page}].ram", "1 K x 16", "GTP_DRM18K", 1)
    for name in ("predecessor", "cell_energy", "cost", "cost_1", "seam", "upper"):
        memory("u_dp_seam_finder/" + name, "16 K x 1", "GTP_DRM18K", 4 if name == "predecessor" else 1)
    for eye in ("left", "left1", "left2", "left3", "right"):
        for page in range(3):
            memory(f"u_auto_calib/{eye}_thumbnail/thumb_page[{page}].ram", "2 K x 8", "GTP_DRM18K", 1)
    memory_text = "\n".join(memory_rows)
    with ZipFile(out / "pds_reports.zip", "w") as z:
        z.write(native, gate.TIMING_REPORT)
        z.writestr(memory_name, memory_text)
    route = gate.sha(db)
    physical_fixture(out, route)
    resets = {key: dict(checks=checks, sites=sites, corners={f"{corner}_{check}": 12 for corner in ("Slow", "Fast")
              for check in ("Recovery", "Removal")}) for key, checks, sites in (("iserdes", 128, 32), ("ddc", 160, 8))}
    (out / "phy_resets").mkdir()
    gate.save(out / "phy_resets/summary.json", dict(routed_sha256=route, passed=True, groups=resets))
    lanes = {str(lane): [f"D:CLM_{lane}", f"RST_DQS:DQSL_{lane}"] for lane in range(8)}
    with ZipFile(out / "ddr_routes.zip", "w") as archive:
        archive.writestr("branches.json", json.dumps(dict(routed_sha256=route, passed=True, branches=lanes)))
        archive.writestr("native.log", "\n".join(f"WIRE {lane}\n  D of CLM_{lane}\n    RST_DQS of DQSL_{lane}" for lane in range(8)))
    gate.save(out / "summary.json", dict(routed_sha256=route, top=gate.TOP, design_status="All Constraints Met.",
                                         corners=corners, minimum_pulse_width=pulse,
                                         video_ram_inference=gate.video_ram_inference(memory_text)))
    high = out / "highspeed_io"
    high.mkdir()
    gate.save(high / "summary.json", dict(routed_db_sha256=route, target=gate.TOP, profile="board",
              post_route_status="All Constraints Met.", physical_io_bits=47, edge_corner_checks=188,
              passing_checks=188, tool_version="2022.2-SP6.7.1"))
    io_csv = high / "io_paths.csv"
    path_reports = {}
    with io_csv.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream)
        writer.writerow(["port", "capture_edge", "check", "corner", "slack_ns"])
        for port in gate.contracts("board", has_rgmii=False):
            for check in ("setup", "hold"):
                for corner in ("slow", "fast"):
                    slack = "5.000" if port.startswith("hdmi_") else "0.125"
                    writer.writerow([port, "rising", check, corner, slack])
                    is_input = port.startswith("cam_")
                    start, end = (port + " (port)", "core/D") if is_input else ("core/Q", port + " (port)")
                    name = "paths/" + (port if is_input else "outputs") + ".rtr"
                    kind = "max" if check == "setup" else "min"
                    path_reports.setdefault(name, []).extend([f"Startpoint  : {start}", f"Endpoint : {end}",
                        f"Path Type : {kind} ({corner} corner)", f"Slack (MET) {slack}"])
    with ZipFile(high / "pds_reports.zip", "w") as z:
        z.write(native, gate.TIMING_REPORT)
        for name, rows in path_reports.items():
            z.writestr(name, "\n".join(rows))
    descriptor = out / "bitstream.json"
    legacy = dict(timing_met=True, routed_sha256=route, file=gate.BIT, bytes=len(binary), sbit_sha256=gate.sha(image))
    gate.save(descriptor, legacy)
    rejected(lambda: gate.verify(out, repo, legacy), "legacy descriptor")
    gate.record(out, repo, stage)
    return repo, stage, out


def exercise(root):
    repo, stage, out = make_fixture(root)
    descriptor, image = out / "bitstream.json", out / gate.BIT
    binary = image.read_bytes()
    io_csv, native = out / "highspeed_io/io_paths.csv", stage / gate.TIMING_REPORT
    bound = gate.load(descriptor)
    gate.verify(out, repo, bound)
    print("accepted internally consistent synthetic two-corner fixture")
    with ZipFile(out / "pds_reports.zip") as z:
        memory_name = "pds_prj/synthesize/apm_drm_lutram_utilization.log"
        memory = z.read(memory_name).decode()
    assert len(gate.video_ram_inference(memory)["thumbnail_primitives_per_page"]) == 15
    rejected(lambda: gate.video_ram_inference(memory.replace("left3_thumbnail", "missing")),
             "missing offset-phase thumbnail")
    bad_memory = memory.rsplit("GTP_DRM18K", 1)[0] + "GTP_RAM16X1 |"
    rejected(lambda: gate.video_ram_inference(bad_memory), "one thumbnail page implemented in LUTs")
    for name in ("gray_summary.json", "gray_slow.csv", "gray_fast.csv", "phy_resets/summary.json", "ddr_routes.zip"):
        path = out / name
        original = path.read_bytes()
        path.unlink()
        rejected(lambda: gate.verify(out, repo, bound), "missing " + name)
        path.write_bytes(original + b" ")
        rejected(lambda: gate.verify(out, repo, bound), "modified " + name)
        path.write_bytes(original)
        if name.endswith(".zip"):
            with ZipFile(path) as archive:
                branches = json.loads(archive.read("branches.json"))
                log = archive.read("native.log")
            for bad in (dict(routed_sha256="0"*64), dict(passed=False), dict(branches={})):
                with ZipFile(path, "w") as archive:
                    archive.writestr("branches.json", json.dumps({**branches, **bad}))
                    archive.writestr("native.log", log)
                rejected(lambda: gate.record(out, repo, stage), f"invalid DDR branches {next(iter(bad))}")
        elif name.endswith(".csv"):
            path.write_bytes(original.replace(bound["routed_sha256"].encode(), b"a"*64, 1))
            rejected(lambda: gate.record(out, repo, stage), "wrong routed database " + name)
            path.write_bytes(original.splitlines(keepends=True)[0] + b"".join(original.splitlines(keepends=True)[2:]))
            rejected(lambda: gate.record(out, repo, stage), "missing physical path " + name)
            path.write_bytes(original.replace(b"CLMA_10_80/site", b"CLMA_99_99/site", 1))
            rejected(lambda: gate.record(out, repo, stage), "different physical path across corners " + name)
        else:
            summary = json.loads(original)
            for bad in (dict(routed_sha256="0"*64), dict(passed=False)):
                gate.save(path, {**summary, **bad})
                rejected(lambda: gate.record(out, repo, stage), f"invalid {name}: {next(iter(bad))}")
            if name.startswith("gray"):
                del summary["corners"]["fast"]["cdc_paths"]["osd_ack"]
            else:
                summary["groups"]["ddc"]["corners"]["Slow_Recovery"] = -1
            gate.save(path, summary)
            rejected(lambda: gate.record(out, repo, stage), "incomplete or failing " + name)
        path.write_bytes(original)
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
    archive = out / "highspeed_io/pds_reports.zip"
    original_io = archive.read_bytes()
    with ZipFile(archive) as z:
        contents = {name: z.read(name) for name in z.namelist()}
    with ZipFile(archive, "w") as z:
        for name, data in contents.items():
            z.writestr(name, data.replace(b"Slack (MET) 5.000", b"Slack (MET) 4.999") if name.startswith("paths/") else data)
    io_csv.write_text(io_csv.read_text().replace("5.000", "4.999"))
    rejected(lambda: gate.record(out, repo, stage), "HDMI native and CSV agree but 4.999 ns falls below 5 ns")
    archive.write_bytes(original_io)
    io_csv.write_text("\n".join(lines) + "\n")
    native.write_text(native.read_text().replace("clk clk 0.100", "clk clk -0.010", 1))
    with ZipFile(out / "pds_reports.zip", "w") as z:
        z.write(native, gate.TIMING_REPORT)
        z.writestr(memory_name, memory)
    rejected(lambda: gate.record(out, repo, stage), "passing summary with failing native two-corner STA")
    print("PASS synthetic bitstream provenance and stale guard")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="video-guard-test-") as scratch:
        exercise(Path(scratch).resolve())
