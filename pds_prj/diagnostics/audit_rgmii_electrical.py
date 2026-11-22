"""Compare six-pin RGMII output settings using post-route PDS timing and mapped pins."""

import argparse
import csv
from decimal import Decimal
import itertools
import json
from pathlib import Path
import re
from zipfile import ZipFile
from pds_timing_paths import timing_paths


PORTS = [f"eth_txd[{i}]" for i in range(4)] + ["eth_tx_ctl"]
BALLS = dict(zip(["eth_txc", *PORTS], ["G16", "F17", "D17", "C18", "A18", "B18"]))
KINDS = ("max", "min")
CORNERS = ("slow", "fast")
EDGES = ("rising", "falling")
KEYS = set(itertools.product(PORTS, KINDS, CORNERS, EDGES))
SETTINGS = {f"{drive}_{slew}" for drive in (4, 8, 12, 16, 24) for slew in ("FAST", "SLOW")}


def ps(value):
    return int(Decimal(value) * 1000)


def read_paths(text, *, common_clock_element="USCM_84_113/CLK_USCM", hard_arcs=None):
    paths = {}
    for kind, corner, block in timing_paths(text):
        port = re.search(r"Endpoint\s+: (\S+) \(port\)", block)[1]
        launch = re.search(r"Clock clk_eth_tx \((\w+) edge", block)[1]
        capture = re.search(r"Clock rgmii_txc \((\w+) edge", block)[1]
        if (launch != capture) != (kind == "max"):
            continue
        if block.count(common_clock_element) != 2:
            raise ValueError(f"{port} does not use the common physical clock buffer on both branches")
        external = ps(re.search(r"Output external delay\s+([-\d.]+)", block)[1])
        if external != (-3500 if kind == "max" else -500):
            raise ValueError(f"Unexpected external delay {external} on {port} {kind}")
        arrival = ps(re.search(r"Data arrival time\s+([-\d.]+)", block)[1])
        required = ps(re.search(r"Data required time\s+([-\d.]+)", block)[1])
        slack = ps(re.search(r"Slack \(\w+\)\s+([-\d.]+)", block)[1])
        sign = 1 if kind == "max" else -1
        key = port, kind, corner, launch
        if key in paths or abs(sign * (required - arrival) - slack) > 1:
            raise ValueError(f"Non-unique or inconsistent path {key}")
        paths[key] = arrival, required, slack
        if hard_arcs is not None:
            tco = re.findall(r"(?m)^ IOL_\d+_\d+/DO +tco +([-\d.]+)", block)
            pad = re.findall(r"(?m)^ IOB\w*_\d+_\d+/PAD +td +([-\d.]+)", block)
            if len(tco) != 2 or len(pad) != 2:
                raise ValueError(f"Missing launch/forwarded IOL or pad arc: {key}")
            hard_arcs[key] = tuple(ps(x)+ps(y) for x, y in zip(tco, pad))
    if paths.keys() != KEYS:
        raise ValueError(f"Missing or extra paths: {paths.keys() ^ KEYS}")
    return paths


def pin_settings(text):
    settings = {}
    for port, fields in re.findall(r"(?m)^def_port \{([^}]+)\} (.+)$", text):
        if port in BALLS:
            attrs = dict(token.split("=") for token in fields.split())
            if (attrs["LOC"], attrs["VCCIO"], attrs["IOSTANDARD"]) != (BALLS[port], "3.3", "LVCMOS33"):
                raise ValueError(f"Unexpected electrical standard or ball: {port}: {fields}")
            settings[port] = attrs["DRIVE"] + "_" + attrs["SLEW"]
    if settings.keys() != BALLS.keys() or not set(settings.values()) <= SETTINGS:
        raise ValueError(f"Incomplete or invalid pad settings {settings}")
    return settings


def write_csv(path, rows):
    with path.open("w", encoding="utf-8", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=rows[0].keys())
        writer.writeheader()
        writer.writerows(rows)


def audit(source, out):
    native, pins, uniform = {}, {}, {}
    uniform_arcs = {}
    with ZipFile(source) as archive:
        cases = json.loads(archive.read("runs.json"))
        for case, info in cases.items():
            arcs = {} if info["role"] == "uniform" else None
            native[case] = read_paths(archive.read(f"{case}/rgmii.rtr").decode(), hard_arcs=arcs)
            pins[case] = pin_settings(archive.read(f"{case}/mapped.pcf").decode())
            if info["role"] == "uniform":
                setting, = set(pins[case].values())
                if setting in uniform:
                    raise ValueError(f"Duplicate calibration profile {setting}")
                uniform[setting] = native[case]
                uniform_arcs[setting] = arcs
    if set(uniform) != SETTINGS:
        raise ValueError(f"Incomplete electrical sweep {uniform.keys()}")

    def predict(data, clock, key):
        arrival = uniform[data][key][0]
        required = uniform[clock][key][1]
        return required - arrival if key[1] == "max" else arrival - required

    comparisons = []
    native_minima = {}
    for case, paths in native.items():
        native_minima[case] = {
            f"{corner}_{kind}_ps": min(v[2] for k, v in paths.items() if k[1:3] == (kind, corner))
            for corner, kind in itertools.product(CORNERS, KINDS)
        }
        if cases[case]["role"] in ("mixed", "winner"):
            for key, (_, _, observed) in sorted(paths.items()):
                port, kind, corner, launch = key
                expected = predict(pins[case][port], pins[case]["eth_txc"], key)
                comparisons.append(dict(case=case, port=port, check=kind, corner=corner, launch=launch,
                                        predicted_ps=expected, native_ps=observed, error_ps=expected-observed))
    if not comparisons or max(abs(row["error_ps"]) for row in comparisons) > 2:
        raise ValueError(f"Independent PNR disagrees with separate branch prediction: "
                         f"{sorted(comparisons, key=lambda x: -abs(x['error_ps']))[:2]}")

    # Each physical output can select its drive/slew independently. TXC is one shared pin.
    matrix = []
    best_by_clock = {}
    ideal_by_clock = {}
    ideal_clock_and_data = {}
    hard_only = {}
    for clock in sorted(SETTINGS):
        lane_best, ideal, joint_bounds, hard_bounds = {}, {}, {}, {}
        for port in PORTS:
            options = []
            for data in sorted(SETTINGS):
                by_edge = {}
                for edge in EDGES:
                    by_edge[edge] = [min(predict(data, clock, (port, kind, c, edge)) for c in CORNERS)
                                     for kind in KINDS]
                setup = min(pair[0] for pair in by_edge.values())
                hold = min(pair[1] for pair in by_edge.values())
                # Even independent ideal shifts on the two data launch edges must preserve
                # setup + hold on each edge. This bound gives them unlimited tap resolution.
                edge_bound = min(sum(pair)/2 for pair in by_edge.values())
                # Setup uses the opposite TXC edge and hold uses the matching edge.
                # Summing both checks on both edges cancels all four independent
                # constant data/clock shifts. The minimum cannot exceed this mean.
                joint_bound = sum(sum(pair) for pair in by_edge.values()) / 4
                # An optimistic model aligns all six IOL clock inputs, removes
                # uncertainty and all net delays, and keeps only IOL and pad arcs.
                # Fixed shifts of either data/TXC edge cancel in the four checks.
                corner_bounds = []
                for corner in CORNERS:
                    margins = []
                    for kind, edge in itertools.product(KINDS, EDGES):
                        key = port, kind, corner, edge
                        data_arc = uniform_arcs[data][key][0]
                        clock_arc = uniform_arcs[clock][key][1]
                        margins.append(500 + (clock_arc-data_arc if kind == "max" else data_arc-clock_arc))
                    corner_bounds.append(sum(margins)/4)
                hard_bound = min(corner_bounds)
                hard_bounds[port] = max(hard_bound, hard_bounds.get(port, float("-inf")))
                options.append((min(setup, hold), setup + hold, data))
                ideal[port] = max(edge_bound, ideal.get(port, float("-inf")))
                joint_bounds[port] = max(joint_bound, joint_bounds.get(port, float("-inf")))
                matrix.append(dict(txc=clock, port=port, data=data, setup_ps=setup, hold_ps=hold,
                                   best_ideal_data_edge_shift_ps=edge_bound,
                                   ideal_data_and_clock_shift_upper_bound_ps=joint_bound,
                                   ideal_clock_and_nets_hard_arc_upper_bound_ps=hard_bound))
            lane_best[port] = max(options)
        best_by_clock[clock] = dict(worst_ps=min(o[0] for o in lane_best.values()),
                                    data={port: lane_best[port][2] for port in PORTS})
        ideal_by_clock[clock] = min(ideal.values())
        ideal_clock_and_data[clock] = min(joint_bounds.values())
        hard_only[clock] = min(hard_bounds.values())
    winner = max(best_by_clock, key=lambda c: best_by_clock[c]["worst_ps"])
    result = dict(measured=native_minima, compared_native_paths=len(comparisons),
                  max_mixed_prediction_error_ps=max(abs(x["error_ps"]) for x in comparisons),
                  lane_combinations=len(matrix), best_by_txc=best_by_clock, best_txc=winner,
                  best=best_by_clock[winner], ideal_data_edge_shift_upper_bound_ps=max(ideal_by_clock.values()),
                  ideal_data_and_clock_shift_upper_bound_ps=max(ideal_clock_and_data.values()),
                  hard_arc_only_by_txc_ps=hard_only, hard_arc_only_upper_bound_ps=max(hard_only.values()))
    if {"delay_all0", "delay_all8", "delay_all15"} <= native.keys():
        result["all_pin_taps_0_8_15_same_arrival_required_and_slack"] = (
            native["delay_all0"] == native["delay_all8"] == native["delay_all15"])
    for case, info in cases.items():
        if info["role"] == "winner":
            if pins[case] != dict(eth_txc=winner, **result["best"]["data"]):
                raise ValueError(f"Native winner {case} has different settings")
            result["winner_native_ps"] = min(native_minima[case].values())
    out.mkdir(parents=True, exist_ok=True)
    write_csv(out / "electrical_matrix.csv", matrix)
    write_csv(out / "independent_paths.csv", comparisons)
    (out / "electrical_summary.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(json.dumps({k: v for k, v in result.items() if k not in ("measured", "best_by_txc")}, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("native_zip", type=Path)
    parser.add_argument("out_dir", type=Path)
    args = parser.parse_args()
    audit(args.native_zip, args.out_dir)
