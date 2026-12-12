"""Preserve native post-route evidence, also when a timing check fails."""
import csv
import hashlib
import json
import re
import sys
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile
from pds_timing_paths import read_pds_text


def region2_route(placement, clocks, pll):
    def rows(report):
        return [[part.strip() for part in line.strip().strip("|").split("|")]
                for line in report.splitlines() if line.lstrip().startswith("|")]

    def region2(cell, site):
        return (cell.split("/")[-2:] == ["I_GTP_IOCLKBUF_2", "gopclkgate"]
                and bool(re.fullmatch(r"IOCKGATE_\d+_\d+", site)))

    for row in rows(placement):
        if (len(row) < 7 or not (row[0] == pll or row[0].endswith("/" + pll))
                or row[1:3] != ["PLL_158_179", "CLKOUT0_WL"] or not row[3]):
            continue
        if ((len(row) == 7 and region2(row[5], row[6]))
                or (len(row) >= 9 and row[7] == "CLK" and region2(row[6], row[8]))):
            return True
        # Multi-load PRR rows abbreviate the sinks. Join by driver, source port and net.
        for path in rows(clocks):
            if (len(path) >= 8 and path[:4] == [row[0], row[2], row[3], "CLK"]
                    and path[5] == "OUT" and region2(path[4], path[7])):
                return True
    return False


def video_ram_inference(report):
    memories = {}
    current = None
    for line in report.splitlines():
        if not line.startswith("| "):
            current = None
            continue
        cols = [field.strip() for field in line.strip("|").split("|")]
        if cols[0].startswith("core/"):
            current = None
            if re.fullmatch(r"core/u_strip_cache_[lr]/bank\[\d+\]\.page\[\d+\]\.ram|core/u_dp_seam_finder/\w+|"
                            r"core/u_auto_calib/(left[123]?|right)_thumbnail/thumb_page\[[012]\]\.ram", cols[0]):
                memory = cols[0]
                if "/u_strip_cache_" in memory and cols[1].replace(" ", "") != "1Kx16":
                    raise ValueError(f"Unexpected logical strip RAM dimensions at {memory}")
                if "/u_auto_calib/" in memory and cols[1].replace(" ", "") not in ("2Kx8", "2048x8"):
                    raise ValueError(f"Unexpected thumbnail RAM dimensions at {memory}")
                current = memories.setdefault(cols[0], {})
        elif current is not None:
            if len(cols) == 6 and cols[5].startswith("GTP_DRM"):
                if memory.endswith("/predecessor") and cols[1].replace(" ", "") != "16Kx1":
                    raise ValueError("Unexpected physical DP predecessor RAM dimensions")
                current[cols[5]] = current.get(cols[5], 0) + 1
            elif len(cols) == 4 and cols[2].startswith("GTP_RAM"):
                current[cols[2]] = current.get(cols[2], 0) + int(cols[3])
    strip_counts = {}
    for eye in ("l", "r"):
        for bank in range(4):
            for page in range(5):
                name = f"core/u_strip_cache_{eye}/bank[{bank}].page[{page}].ram"
                if memories.get(name) != {"GTP_DRM18K": 1}:
                    raise ValueError(f"Missing inferred 1024 x 16 DRM page at {name}")
        strip_counts[eye] = 20
    dp = {name.rsplit("/", 1)[1]: counts for name, counts in memories.items() if "/u_dp_seam_finder/" in name}
    if dp.get("predecessor") != {"GTP_DRM18K": 4} or not all(dp.get(k) for k in ("cell_energy", "cost", "cost_1", "seam", "upper")):
        raise ValueError("Incomplete DP RAM inference in synthesis report")
    thumbs = {}
    for eye in ("left", "left1", "left2", "left3", "right"):
        for page in range(3):
            name = f"core/u_auto_calib/{eye}_thumbnail/thumb_page[{page}].ram"
            if memories.get(name) not in ({"GTP_DRM18K": 1}, {"GTP_DRM9K": 2}):
                raise ValueError(f"Missing 2048 x 8 embedded DRM thumbnail page at {name}")
            thumbs[name] = memories[name]
    return {"strip_drm18k_per_eye": strip_counts, "dp_primitives_per_memory": dp,
            "thumbnail_primitives_per_page": thumbs}


def clock_performance(timing):
    """Keep PDS's edge-aware period estimate and identify its matching corner."""
    performance = re.search(r"Performance Summary:(.*?)={10}", timing, re.S)
    if not performance:
        raise ValueError("Missing PDS clock performance summary")
    same_clock = {}
    for corner, block in re.findall(r"Setup Summary\((Slow|Fast) Corner\):(.*?)={10}", timing, re.S):
        for clock, slack in re.findall(r"^\s*(\w+)\s+\1\s+(-?[\d.]+)\s+", block, re.M):
            same_clock[clock, corner] = float(slack)
    result = {}
    for clk, requested, estimated, period, estimated_period, slack in re.findall(
            r"^\s*(\w+)\s+([\d.]+) MHz\s+([\d.]+) MHz\s+([\d.]+)\s+([\d.]+)\s+(-?[\d.]+)\s*$",
            performance[1], re.M):
        result[clk] = dict(requested_mhz=float(requested), estimated_mhz=float(estimated),
                           period_ns=float(period), estimated_period_ns=float(estimated_period),
                           slack_ns=float(slack), matching_setup_corners=[
                               c for c in ("Slow", "Fast") if same_clock.get((clk, c)) == float(slack)])
    if not result:
        raise ValueError("Empty PDS clock performance table")
    return result


def archive(stage, dest):
    project = stage / "pds_prj"
    db, = (project / "place_route").glob("*_pnr.adf")
    name = db.stem.removesuffix("_pnr")
    rtr = project / "report_timing" / (name + ".rtr")
    prr = project / "place_route" / (name + ".prr")
    ccr = project / "constraint_check/constraint_check.ccr"
    timing = rtr.read_text(errors="replace")
    placement = prr.read_text(errors="replace")
    native = read_pds_text(stage / "shell.log")
    if not all("Action " + step + ": Real time elapsed" in native for step in
               ("compile", "synthesize", "dev_map", "pnr", "report_timing")):
        raise ValueError("Incomplete native run")
    with db.open("rb") as stream:
        routed_hash = hashlib.file_digest(stream, "sha256").hexdigest()
    post_route_log = (rtr.parent / "run.log").read_text(errors="replace")
    missing_delays = {}
    for code, port in re.findall(r"(Timing-408[67]): Port '([^']+)' is not constrained", post_route_log):
        missing_delays.setdefault(port, set()).add(code)
    data = dict(top=name, design_status=re.search(r"Design Summary : (.+)", timing)[1].strip(),
                routed_sha256=routed_hash,
                corners={}, same_clock={}, excluding_rgmii_output={}, utilization={}, unconstrained_ports=sorted(missing_delays),
                missing_external_delay_counts={
                    "input": sum("Timing-4086" in codes for codes in missing_delays.values()),
                    "output": sum("Timing-4087" in codes for codes in missing_delays.values()),
                    "both": sum(len(codes) == 2 for codes in missing_delays.values())},
                clocks_without_endpoints=sorted(set(re.findall(
                    r"STA-3009: The clock (\S+) is not connected to any clock endpoints", post_route_log))))
    for kind, corner, block in re.findall(
            r"(Setup|Hold|Recovery|Removal) Summary\((Slow|Fast) Corner\):(.*?)={10}", timing, re.S):
        rows = re.findall(r"^\s*(\w+)\s+(\w+)\s+(-?\d+\.\d+)\s+[-.\d]+\s+(\d+)\s+(\d+)\s*$",
                          block, re.M)
        if rows:
            src, dst, worst, _, _ = min(rows, key=lambda row: float(row[2]))
            data["corners"][corner + "_" + kind] = dict(
                launch=src, capture=dst, slack_ns=float(worst),
                failing_endpoint_pairs=sum(int(row[3]) for row in rows))
            remaining = [row for row in rows if row[1] != "rgmii_txc"]
            if remaining:
                launch, capture, slack, _, _ = min(remaining, key=lambda row: float(row[2]))
                data["excluding_rgmii_output"][corner + "_" + kind] = dict(
                    launch=launch, capture=capture, slack_ns=float(slack),
                    failing_endpoint_pairs=sum(int(row[3]) for row in remaining))
            local = [row for row in rows if row[0] == row[1]]
            if local:
                clk, _, slack, _, _ = min(local, key=lambda row: float(row[2]))
                data["same_clock"][corner + "_" + kind] = dict(clock=clk, slack_ns=float(slack),
                    failing_endpoints=sum(int(row[3]) for row in local))
    if any(corner + "_" + kind not in data["corners"] for corner in ("Slow", "Fast")
           for kind in ("Setup", "Hold")):
        raise ValueError("Missing native timing corner")
    data["minimum_pulse_width"] = {}
    for corner, block in re.findall(r"Minimum Pulse Width Summary\((Slow|Fast) Corner\):(.*?)={10}",
                                    timing, re.S):
        clocks = re.findall(r"^\s*(\w+)\s+(-?\d+\.\d+)\s+[-.\d]+\s+(\d+)\s+(\d+)\s*$",
                            block, re.M)
        if clocks:
            clock, margin, _, _ = min(clocks, key=lambda row: float(row[1]))
            data["minimum_pulse_width"][corner] = dict(clock=clock, slack_ns=float(margin),
                failing_endpoints=sum(int(row[2]) for row in clocks),
                checked_endpoints=sum(int(row[3]) for row in clocks))
    if set(data["minimum_pulse_width"]) != {"Slow", "Fast"}:
        raise ValueError("Missing minimum pulse width check at a native corner")
    for key in ("APM", "DRM", "IO", "PLL"):
        data["utilization"][key] = float(re.search(r"\| Use of " + key + r"\s*\|\s*([\d.]+)", placement)[1])
    for key in ("FF", "LUT"):
        counts = re.findall(r"\|\s+" + key + r"\s*\|\s*(\d+)", placement)
        if len(counts) != 2:
            raise ValueError("Missing CLMA/CLMS counts for " + key)
        data["utilization"][key] = sum(map(int, counts))
    clock_report = prr.with_name("clock_utilization.txt")
    clock_text = read_pds_text(clock_report) if clock_report.is_file() else ""
    data["shared_ddr_dedicated_route"] = region2_route(placement, clock_text, "master_pll/pll/goppll")
    data["timing_groups"] = [line.split()[1:] for line in timing.splitlines()
                             if re.match(r"^\s*clock_group_\d+_\d+\s+", line)]
    files = [stage / "shell.log", project / "impl.tcl", rtr, rtr.parent / "run.log", prr,
             prr.with_name(name + "_prr.prt"), project / "device_map" / (name + ".pcf"),
             project / "synthesize" / (name + ".snr")]
    exceptions = rtr.with_name(name + "_exception.rtr")
    if exceptions.is_file():
        files.append(exceptions)
    if clock_report.is_file():
        files.append(clock_report)
    memory_report, = (project / "synthesize").glob("*utilization.log")
    data["video_ram_inference"] = video_ram_inference(memory_report.read_text(errors="replace"))
    files.append(memory_report)
    files.extend(sorted((project / "constraints").glob("*.fdc")))
    manifest = (project / "mes50hp_stitch.pds").read_text(encoding="utf-8-sig")
    for name_rcf in re.findall(r'"(constraints/[^"\r\n]+\.rcf)"', manifest):
        route_constraint = project / name_rcf
        if route_constraint not in files:
            files.append(route_constraint)
    files.extend(sorted((project / "synthesize").glob("*.ccr")))
    if ccr.exists():
        files.append(ccr)
    dest.mkdir(parents=True, exist_ok=True)
    if name == "mes50hp_board_top":
        data["clock_performance"] = clock_performance(timing)
        pad_csv = Path(__file__).resolve().parents[1] / "reports/board_pin_audit.csv"
        with pad_csv.open(encoding="utf-8-sig") as stream:
            pads = {row["port"]: row for row in csv.DictReader(stream)}
        with (dest / "unconstrained_ports.csv").open("w", newline="", encoding="utf-8") as stream:
            writer = csv.writer(stream)
            writer.writerow(["port", "ball", "schematic_signal", "native_diagnostic"])
            for port in data["unconstrained_ports"]:
                writer.writerow([port, pads[port]["ball"], pads[port]["schematic_signal"],
                                 " | ".join(sorted(missing_delays[port]))])
    with ZipFile(dest / "pds_reports.zip", "w", ZIP_DEFLATED) as output:
        for file in files:
            output.write(file, file.relative_to(stage).as_posix())
    (dest / "summary.json").write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    return data


if __name__ == "__main__":
    if sys.argv[1] == "--check-region2":
        prr = Path(sys.argv[2])
        clock_report = prr.with_name("clock_utilization.txt")
        sys.exit(0 if region2_route(read_pds_text(prr), read_pds_text(clock_report)
                                    if clock_report.is_file() else "", sys.argv[3]) else 1)
    else:
        result = archive(Path(sys.argv[1]), Path(sys.argv[2]))
        print(result["top"], result["design_status"], result["utilization"])
