"""Audit post-route MES50HP package-pin paths from the local PDS RTL experiment."""
import csv
import hashlib
import json
import re
import sys
from collections import Counter
from decimal import Decimal
from itertools import product
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile
from pds_timing_paths import read_pds_text, timing_paths


def require(condition, message):
    if not condition:
        raise ValueError(message)


def contracts(profile, has_rgmii=True):
    limits = (0.0, 0.0) if profile == "reference" else (-5.0, 9.0)
    pins = {}
    for side in ("l", "r"):
        prefix = f"cam_{side}_"
        for name in [f"data[{i}]" for i in range(8)] + ["href", "vsync"]:
            pins[prefix + name] = ("DVP_" + side, prefix + "pclk", *limits)
    for name in [f"rgb[{i}]" for i in range(24)] + ["de", "hsync", "vsync"]:
        pins["hdmi_" + name] = ("HDMI", "hdmi_pclk", -0.220, 0.879)
    if has_rgmii:
        for name in [f"txd[{i}]" for i in range(4)] + ["tx_ctl"]:
            pins["eth_" + name] = ("RGMII", "rgmii_txc", 0.500, 3.500)
    return pins


def write_csv(path, rows):
    with path.open("w", newline="", encoding="utf-8") as dest:
        writer = csv.DictWriter(dest, fieldnames=rows[0])
        writer.writeheader()
        writer.writerows(rows)


def read_paths(path, routed, pins, balls):
    text = read_pds_text(path)
    invocation = re.search(r"^\| Tcl Command\s*:\s*report_timing .+$", text, re.M)
    require("Timing Models: Production" in text and invocation and
            routed.as_posix().lower() in invocation[0].lower(),
            f"Unexpected source DB or timing model in {path}")
    paths = {}
    for kind, corner, block in timing_paths(text):
        start, end = block.splitlines()[:2]
        end = end.split(":", 1)[1].strip()
        is_input = start.endswith(" (port)")
        port = (start if is_input else end).removesuffix(" (port)")
        require(port in pins, f"Unexpected path {start} -> {end}")
        group, clock, minimum, maximum = pins[port]
        require(is_input == group.startswith("DVP"), f"Port direction mismatch on {port}")
        require(path.stem == (port if is_input else "outputs"), f"Incorrect query file for {port}")
        clocks = list(re.finditer(r"(?m)^[ \t]*Clock (\w+) \((rising|falling) edge\)", block))
        require(len(clocks) == 2, f"Missing clock path in {path} for {port}")
        (source, launch), (sink, capture) = (match.groups() for match in clocks)
        internal_clock = {"HDMI": "clk_vout", "RGMII": "clk_eth_tx"}.get(group, clock)
        require((source, sink) == (internal_clock, clock), f"Wrong clocks for {port}: {source}, {sink}")
        if is_input:
            require((launch, capture) == ("falling", "rising"), f"Wrong DVP edge for {port}")
        elif group == "HDMI":
            require((launch, capture) == ("rising", "rising"), f"Wrong SDR edge for {port}")
        declared = maximum if kind == "max" else minimum
        delay_line = "Input" if is_input else "Output"
        applied = float(re.search(rf"{delay_line} external delay\s+([-.\d]+)", block)[1])
        expected_increment = declared if is_input else -declared
        require(abs(applied - expected_increment) < 0.0005,
                f"{port} {launch}/{capture} {kind}: RTR increment {applied}, "
                f"expected {expected_increment} for FDC {declared}")
        if group == "RGMII" and ((kind == "max") == (launch == capture)):
            continue  # The additional setup/hold combination is one half-cycle less restrictive.
        halves = (block[clocks[0].end():clocks[1].start()], block[clocks[1].end():])
        clock_port = "eth_txc" if group == "RGMII" else clock
        for trace, expected_port in zip(halves, (port, clock_port)):
            pad_rows = re.findall(r"(?m)^[ \t]*([A-Z]{1,2}\d+)[ \t]+[^\n]*?[ \t]([rf])[ \t]+"
                                  r"(\S+) \(port\)[ \t]*\r?$", trace)
            require(pad_rows, f"Missing package-pin trace for {expected_port} on {port}")
            ball, transition, observed_port = pad_rows[-1]
            require((ball, observed_port) == (balls[expected_port], expected_port),
                    f"{port}: expected {expected_port} on {balls[expected_port]}, "
                    f"trace reaches {observed_port} on {ball}")
            if expected_port == clock_port:
                require(transition == capture[0], f"Wrong physical edge on {clock_port} for {port}")
        shared_tree = ""
        if group == "RGMII":
            trees = []
            for half in halves:
                after_pll = half.split("ethernet_pll/pll/goppll/CLKOUT0", 1)
                require(len(after_pll) == 2, f"Missing Ethernet PLL output 0 for {port}")
                site = re.search(r"(USCM_\d+_\d+)/CLK_USCM[^\n]*?(\S+/gopclkbufg/CLKOUT)", after_pll[1])
                require(site, f"Missing Ethernet global buffer for {port}")
                trees.append(site[1] + " " + site[2])
            require(trees[0] == trees[1], f"{port}: data and TXC use different global buffers")
            shared_tree = trees[0]
        verdict, value = re.search(r"Slack \((MET|VIOLATED)\)\s+([-.\d]+)", block).groups()
        slack = float(value)
        arrival = float(re.search(r"Data arrival time\s+([-.\d]+)", block)[1])
        required = float(re.search(r"Data required time\s+([-.\d]+)", block)[1])
        expected = required - arrival if kind == "max" else arrival - required
        require(abs(slack - expected) <= 0.00101 and (slack < 0) == (verdict == "VIOLATED"),
                f"Inconsistent native slack on {port} {kind} {corner}")
        key = (port, capture, kind, corner)
        row = dict(port=port, capture_edge=capture, check="setup" if kind == "max" else "hold",
                   corner=corner, launch_clock=source, launch_edge=launch, capture_clock=sink,
                   shared_rgmii_clock_buffer=shared_tree, data_ball=balls[port],
                   clock_port=clock_port, clock_ball=balls[clock_port],
                   external_fdc_ns=f"{declared:.3f}", slack_ns=f"{slack:.3f}",
                   startpoint=start, endpoint=end, report="paths/" + path.name)
        if key not in paths or slack < float(paths[key]["slack_ns"]):
            paths[key] = row
    return paths


def audit(stage, dest, profile):
    require(profile in {"board", "reference"}, "Unknown I/O profile")
    with (Path(__file__).resolve().parents[1] / "reports/board_pin_audit.csv").open(encoding="utf-8-sig") as f:
        board = {row["port"]: row for row in csv.DictReader(f)}
    has_rgmii = "eth_txc" in board
    pins = contracts(profile, has_rgmii=has_rgmii)
    project = stage / "pds_prj"
    routed, = (project / "place_route").glob("*_pnr.adf")
    design = routed.stem.removesuffix("_pnr")
    require(design in {"mes50hp_io_probe", "mes50hp_core_pnr_probe", "mes50hp_board_top"},
            f"Unknown routed I/O top {design}")
    placement = project / "place_route" / (design + "_prr.prt")
    top_report = project / "report_timing" / (design + ".rtr")
    pcf = project / "device_map" / (design + ".pcf")
    ccr = project / "constraint_check/constraint_check.ccr"
    query = stage / "io_paths"
    archive_files = [stage / "shell.log", placement, pcf, top_report,
                     project / "place_route" / (design + ".prr"), project / "impl.tcl",
                     query / "query.log", query / "report_io_paths.tcl"]
    archive_files.extend(sorted((project / "constraints").glob("*.fdc")))
    archive_files.extend(sorted(query.glob("*/report_io_paths.tcl")))
    locked = {}
    for line in read_pds_text(placement).splitlines():
        columns = line.split("|")
        require(len(columns) in (6, 7), f"Invalid native pad entry {line}")
        ball, (port, direction, lock) = columns[0], columns[-3:]
        if lock == "YES":
            locked[port] = ball, direction
    mapped = dict(re.findall(r"^def_port \{([^}]+)\} (.+)$", read_pds_text(pcf), re.M))
    timing = read_pds_text(top_report)
    version = re.search(r"^\| Tool Version\s*:\s*(.+)$", timing, re.M)[1].strip()
    require(f"| Design       : {design}\n" in timing, "Design and database names differ")
    stages = read_pds_text(stage / "shell.log")
    if (stage / "map.log").is_file() and "Action compile: Real time elapsed" not in stages:
        map_log = stage / "map.log"
        mapping = project / "device_map" / (design + "_map.adf")
        first = read_pds_text(map_log)
        require(mapping.is_file() and mapping.as_posix() in stages.replace("\\", "/") and
                (project / "mes50hp_stitch.pds").as_posix() in first.replace("\\", "/") and
                all(f"Action {a}: Real time elapsed" in first for a in ("compile", "synthesize", "dev_map")) and
                all(f"Action {a}: Real time elapsed" in stages for a in ("pnr", "report_timing")),
                "Separate mapping and routing logs do not identify a complete board build")
        archive_files.extend([map_log, project / "route.tcl"])
        stages = first + "\n" + stages
    for action in ("compile", "synthesize", "dev_map", "pnr", "report_timing"):
        require(f"Action {action}: Real time elapsed" in stages, f"Incomplete PDS action {action}")
    queries = read_pds_text(query / "query.log")
    require(queries.count("Report timing is finished successfully.") == 21 and
            not re.search(r"^E:", queries, re.M), "One or more PDS queries did not finish")
    expected_clocks = [("cam_l_pclk", Decimal(20), (0, 10)), ("cam_r_pclk", Decimal(20), (0, 10)),
                       ("hdmi_pclk", Decimal(1000) / Decimal("49.2"), (Decimal("10.162"), Decimal("20.325")))]
    if has_rgmii:
        expected_clocks.append(("rgmii_txc", Decimal(8), (0, 4)))
    for name, period, waveform in expected_clocks:
        row = re.search(rf"^\s*{name}\s+(\d+\.\d{{3,}})\s+\{{([\d.]+)\s+([\d.]+)\}}", timing, re.M)
        # Match the frequency at every printed digit and match each reported edge exactly.
        require(row and Decimal(row[1]) == period.quantize(Decimal(row[1]))
                and (Decimal(row[2]), Decimal(row[3])) == waveform,
                f"Clock waveform missing for {name}")
    ref_ports = {"cam_l_pclk", "cam_r_pclk", "hdmi_pclk"} | ({"eth_txc"} if has_rgmii else set())
    for port in set(pins) | ref_ports:
        expected = board[port]
        require(locked.get(port) == (expected["ball"], "input" if port.startswith("cam_") else "output"),
                f"Physical pin mismatch on {port}")
        options = set(mapped[port].split())
        require({f"LOC={expected['ball']}", f"VCCIO={expected['bank_voltage_V']}",
                 f"IOSTANDARD={expected['io_standard']}"} <= options, f"Electrical mismatch on {port}")
    paths = {}
    balls = {port: pad["ball"] for port, pad in board.items()}
    for path in sorted((query / "paths").glob("*.rtr")):
        paths.update(read_paths(path, routed, pins, balls))
        archive_files.append(path)
    bit_rows = []
    detailed = []
    for port, (group, clock, minimum, maximum) in pins.items():
        edges = ("rising", "falling") if group == "RGMII" else ("rising",)
        checks = []
        for edge, kind, corner in product(edges, ("max", "min"), ("slow", "fast")):
            key = (port, edge, kind, corner)
            require(key in paths, f"Missing {port} {edge} {kind} {corner} path")
            checks.append(paths[key])
        detailed.extend(checks)
        setup, hold = [min((row for row in checks if row["check"] == kind),
                           key=lambda row: float(row["slack_ns"])) for kind in ("setup", "hold")]
        # DVP uses arrival relative to falling PCLK. Outputs use additional PCB data-minus-clock skew.
        lower = (minimum if group.startswith("DVP") else 0.0) - float(hold["slack_ns"])
        upper = (maximum if group.startswith("DVP") else 0.0) + float(setup["slack_ns"])
        bit_rows.append(dict(port=port, ball=locked[port][0], interface=group, clock=clock,
                             fdc_min_ns=f"{minimum:.3f}", fdc_max_ns=f"{maximum:.3f}",
                             active_edge_corner_checks=len(checks), setup_ns=setup["slack_ns"],
                             setup_corner=setup["corner"], setup_edge=setup["capture_edge"],
                             hold_ns=hold["slack_ns"], hold_corner=hold["corner"],
                             hold_edge=hold["capture_edge"], allowed_from_ns=f"{lower:.3f}",
                             allowed_to_ns=f"{upper:.3f}",
                             mac_earliest_ns=f"{float(hold['slack_ns'])-0.5:.3f}" if group == "RGMII" else "",
                             mac_latest_ns=f"{0.5-float(setup['slack_ns']):.3f}" if group == "RGMII" else ""))
    expected_bits = 52 if has_rgmii else 47
    expected_checks = 228 if has_rgmii else 188
    require(len(bit_rows) == expected_bits and len(detailed) == len(paths) == expected_checks,
            f"Incomplete I/O coverage: bits={len(bit_rows)}/{expected_bits} checks={len(detailed)}/{expected_checks}")
    unconstrained = sorted(set(re.findall(r"Timing-408[67]: Port '([^']+)' is not constrained", stages)))
    require(not (set(unconstrained) & (set(pins) | ref_ports)), "Unconstrained high-speed port")
    summary = dict(profile=profile, target=design, tool_version=version,
                   routed_db_sha256=hashlib.sha256(routed.read_bytes()).hexdigest(),
                   post_route_status=re.search(r"Design Summary : (.+)", timing)[1].strip(),
                   physical_io_bits=len(bit_rows), edge_corner_checks=len(detailed),
                   passing_checks=sum(float(row["slack_ns"]) >= 0 for row in detailed),
                   unconstrained_ports=unconstrained, interface={})
    for group in dict.fromkeys(row["interface"] for row in bit_rows):
        rows = [r for r in bit_rows if r["interface"] == group]
        summary["interface"][group] = dict(
            bits=len(rows), setup_ns=min(float(r["setup_ns"]) for r in rows),
            hold_ns=min(float(r["hold_ns"]) for r in rows),
            common_from_ns=max(float(r["allowed_from_ns"]) for r in rows),
            common_to_ns=min(float(r["allowed_to_ns"]) for r in rows),
            setup_failing_bits=sum(float(r["setup_ns"]) < 0 for r in rows),
            hold_failing_bits=sum(float(r["hold_ns"]) < 0 for r in rows))
    sections = re.findall(r"(Setup|Hold) Summary\((Slow|Fast) Corner\):(.*?)={10}", timing, re.S)
    require(len(sections) == 4, "Missing native setup/hold summary for a corner")
    total_key = "whole_probe" if design == "mes50hp_io_probe" else "whole_design"
    summary[total_key] = {}
    for check, corner, section in sections:
        pairs = re.findall(r"^\s*(\w+)\s+(\w+)\s+(-?\d+\.\d+)\s+[-.\d]+\s+\d+\s+\d+\s*$", section, re.M)
        source, sink, worst = min(pairs, key=lambda pair: float(pair[2]))
        summary[total_key][f"{check.lower()}_{corner.lower()}"] = dict(
            launch_clock=source, capture_clock=sink, slack_ns=float(worst))
    if ccr.is_file():
        archive_files.append(ccr)
        diag = read_pds_text(ccr)
        summary["constraint_diagnostic_source"] = ccr.relative_to(stage).as_posix()
    else:
        require("2021.4-SP1.2" in version, "Missing native constraint check report")
        diag = stages
        summary["constraint_diagnostic_source"] = "shell.log"
    summary["constraint_editor_diagnostics"] = dict(Counter(re.findall(r"^[ \t]*([CEW]: ConstraintEditor-\d+)", diag, re.M)))
    dest.mkdir(parents=True, exist_ok=True)
    write_csv(dest / "io_bits.csv", bit_rows)
    write_csv(dest / "io_paths.csv", detailed)
    (dest / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    with ZipFile(dest / "pds_reports.zip", "w", compression=ZIP_DEFLATED) as archive:
        for path in archive_files:
            name = "paths/" + path.name if path.parent.name == "paths" else path.relative_to(stage).as_posix()
            archive.write(path, name)
    print(f"Verified {len(bit_rows)} pins, {len(detailed)} edge/corner checks. {summary['post_route_status']} {dest}")
    require(min(summary["interface"]["HDMI"][key] for key in ("setup_ns", "hold_ns")) >= 5.0,
            "MS7210 per-pin setup or hold below 5 ns")


if __name__ == "__main__":
    audit(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), sys.argv[3])
