"""Bound native RGMII source skew using only the two physical output buffers."""

import argparse
import csv
import itertools
import json
import re
from pathlib import Path
from zipfile import ZipFile

from audit_rgmii_electrical import CORNERS, SETTINGS, pin_settings, ps
from pds_timing_paths import timing_paths


PAD = re.compile(r"^ (IOB\w*_\d+_\d+)/PAD +td +([-\d.]+) +[-\d.]+ ([rf])\s+(\S+)", re.M)
POLARITIES = ("r", "f")


def arcs(report, clock, site, output):
    limits = {}
    observed_data = set()
    for kind, corner, block in timing_paths(report):
        group = re.search(r"^Path Group\s+: (\S+)", block, re.M)
        if not group or group[1] != clock:
            continue
        capture = re.search(r"^ Clock " + clock + r" \((rising|falling) edge\)", block, re.M)[1]
        path = PAD.findall(block)
        if len(path) != 2 or (path[1][0], path[1][2], path[1][3]) != (site, capture[0], output):
            raise ValueError(f"Unexpected reference pad or transition in {group[1]}: {path}")
        # In a setup check the reference clock propagates early. In hold it propagates late.
        key = corner, "early" if kind == "max" else "late", capture[0]
        value = ps(path[1][1])
        if limits.setdefault(key, value) != value:
            raise ValueError(f"Inconsistent pad arc {key}")
        if path[0][0] == "IOBS_TB_297_376" and path[0][3] == "eth_txd_obuf[0]/opit_0/O":
            observed_data.add((corner, "late" if kind == "max" else "early", path[0][2], ps(path[0][1])))
    if limits.keys() != set(itertools.product(CORNERS, ("early", "late"), POLARITIES)):
        raise ValueError(f"Missing a native pad transition on {site}")
    if any(limits[c, "early", p] > limits[c, "late", p] for c, p in itertools.product(CORNERS, POLARITIES)):
        raise ValueError(f"Reversed early/late times on {site}")
    return limits, observed_data


def audit(uniform_file, f17_file, dest):
    clock_arcs, data_arcs, checks = {}, {}, {}
    with ZipFile(uniform_file) as src:
        for case, info in json.loads(src.read("runs.json")).items():
            if info["role"] != "uniform":
                continue
            pins = pin_settings(src.read(f"{case}/mapped.pcf").decode())
            drive, = set(pins.values())
            if drive in clock_arcs:
                raise ValueError(f"Duplicate G16 setting {drive}")
            clock_arcs[drive], checks[drive] = arcs(src.read(f"{case}/rgmii.rtr").decode(),
                                                    "rgmii_txc", "IOBD_296_376", "eth_txc_obuf/opit_0/O")
    with ZipFile(f17_file) as src:
        for case in json.loads(src.read("runs.json")):
            pins = pin_settings(src.read(f"{case}/mapped.pcf").decode())
            drive = pins["eth_txd[0]"]
            if drive in data_arcs:
                raise ValueError(f"Duplicate F17 setting {drive}")
            data_arcs[drive], _ = arcs(src.read(f"{case}/rgmii.rtr").decode(),
                                       "f17_cal_clock", "IOBS_TB_297_376", "eth_txd_obuf[0]/opit_0/O")
    if clock_arcs.keys() != SETTINGS or data_arcs.keys() != SETTINGS:
        raise ValueError("Expected ten native electrical settings for both balls")
    observed = 0
    for drive, values in checks.items():
        if {(c, e) for c, e, _, _ in values} != set(itertools.product(CORNERS, ("early", "late"))):
            raise ValueError(f"Missing original F17 payload paths in {drive}")
        for c, e, p, value in values:
            if data_arcs[drive][c, e, p] != value:
                raise ValueError(f"F17 payload and calibration arcs differ: {drive} {c} {e} {p}")
            observed += 1

    dest.mkdir(parents=True, exist_ok=True)
    with (dest / "pad_arcs.csv").open("w", newline="", encoding="utf-8") as stream:
        rows = csv.writer(stream)
        rows.writerow(("ball", "drive_slew", "corner", "pad_edge", "early_ps", "late_ps", "width_ps"))
        for ball, model in (("G16", clock_arcs), ("F17", data_arcs)):
            for drive, corner, p in itertools.product(sorted(SETTINGS), CORNERS, POLARITIES):
                early, late = (model[drive][corner, sense, p] for sense in ("early", "late"))
                rows.writerow((ball, drive, corner, p, early, late, late - early))

    best = {}
    with (dest / "source_skew_bounds.csv").open("w", newline="", encoding="utf-8") as stream:
        rows = csv.writer(stream)
        rows.writerow(("txc_drive_slew", "txd0_drive_slew", "corner", "data_pad_edge",
                       "txc_rise_width_ps", "txc_fall_width_ps", "txd_width_ps", "upper_bound_ps"))
        for clk, data in itertools.product(sorted(SETTINGS), repeat=2):
            bounds = []
            for corner, p in itertools.product(CORNERS, POLARITIES):
                def width(table, drive, edge):
                    return table[drive][corner, "late", edge] - table[drive][corner, "early", edge]
                cr, cf = (width(clock_arcs, clk, e) for e in POLARITIES)
                dp = width(data_arcs, data, p)
                # Average the two setup and two hold requirements for this ONE data polarity.
                # Each fixed clock or data-edge shift appears once with each sign.
                bound = 500 - (cr + cf + 2 * dp) / 4
                bounds.append(bound)
                rows.writerow((clk, data, corner, p, cr, cf, dp, bound))
            best[clk, data] = min(bounds)
    upper = max(best.values())
    result = dict(pad_arc_pairs=80, drive_pairs=len(best), directional_bounds=len(best)*4,
                  original_payload_arcs_checked=observed, best_upper_bound_ps=upper,
                  best_pairs=[dict(txc=c, txd0=d) for (c, d), b in best.items() if b == upper])
    (dest / "summary.json").write_text(json.dumps(result, indent=2)+"\n", encoding="utf-8")
    print(json.dumps(result))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("uniform_native", type=Path)
    parser.add_argument("f17_native", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    audit(args.uniform_native, args.f17_native, args.output)
