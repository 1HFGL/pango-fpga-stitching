"""Time the constrained CDC bundles in each existing placed Verilog/SDF export."""
import csv
import hashlib
import json
import re
import subprocess
import sys
from collections import defaultdict
from functools import lru_cache
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


HUB = "core/u_ddr3_frame_hub/"
HMI = "core/u_board_hmi_ctrl/"
OSD = "core/u_osd_overlay/"
EQ = "core/u_color_equalizer/"
SCCB = "core/u_sccb_dual/"
LIMITS = {"hmi_controls": (16000, 8000), "osd_mailbox": (16000, 8000), "osd_ack": (16000, None),
          "ddr_rows": (8000, 4000), "ddr_toggle": (8000, None),
          "wb_gains": (16000, 8000), "wb_toggle": (16000, None)}


def contracts():
    fifos = [(HUB + side + "/buffer_mem", 10) for side in ("capture_l", "capture_r", "fetch_l", "fetch_r")]
    for fifo, width in fifos + [("core/u_calib_param_reg/commands", 7)]:
        for source, sink in (("wg", "ws1"), ("rg", "rs1")):
            for bit in range(width):
                yield f"{fifo}/{source}", f"{fifo}/{source}[{bit}]", f"{fifo}/{sink}[{bit}]"
    for name, base, width in (("view_sel", 0, 2), ("blend_sel", 2, 2), ("sw2", 4, 4)):
        for bit in range(width):
            yield "hmi_controls", f"{HMI}{name}[{bit}]", f"{HMI}controls1[{base+bit}]"
    fields = ["healthy"] + [f"{name}[{bit}]" for name in ("lines", "cap_fps", "pair_fps", "fps") for bit in range(8)]
    for bit, name in enumerate(fields):
        yield "osd_mailbox", f"{OSD}mailbox[{bit}]", OSD + name
    yield "osd_ack", OSD + "ack", OSD + "ack_video[0]"
    for side in ("fetch_l", "fetch_r"):
        yield "ddr_toggle", f"{HUB}{side}/toggle", f"{HUB}{side}/synced[0]"
        for bit in range(9):
            for target in (f"read_row[{bit}]", f"araddr[{11+bit}]"):
                yield "ddr_rows", f"{HUB}{side}/active_row[{bit}]", HUB + target
    for bit in range(12):
        yield "wb_gains", f"{EQ}wb_r_gain[{bit}]", f"{SCCB}wb_r_lat[{bit}]"
    for bit in range(11):
        yield "wb_gains", f"{EQ}wb_b_gain[{bit}]", f"{SCCB}wb_b_lat[{bit}]"
    yield "wb_toggle", f"{EQ}wb_req_toggle", f"{SCCB}wb_sync[0]"


def endpoints(required):
    launches = {source: group for group, source, _ in required}
    sinks = {target: group for group, _, target in required}
    for side in ("fetch_l", "fetch_r"):
        launches[f"{HUB}{side}/active_row[9]"] = "ddr_rows"
        sinks[f"{HUB}{side}/synced[1]"] = "ddr_toggle"
    sinks.update({HUB + f"araddr[{bit}]": "ddr_rows" for bit in range(28)})
    sinks.update({HUB + "read_row[9]": "ddr_rows", OSD + "ack_video[1]": "osd_ack",
                  SCCB + "wb_sync[1]": "wb_toggle"})
    return launches, sinks


def upper_row_links(sources):
    return {("ddr_rows", source, HUB + target) for source in sources if source.endswith("/active_row[9]")
            for target in ("read_row[9]", "araddr[20]")}


def summarize(rows, corner):
    required = set(contracts()) | upper_row_links(row["source"] for row in rows)
    launches, sinks = endpoints(required)
    seen, physical = set(), set()
    values = defaultdict(list)
    for row in rows:
        group, source, target = (row[key] for key in ("bundle", "source", "target"))
        link = group, source, target
        path = row["launch_site"], row["via"], row["first_sync_site"], row["pin"]
        low, rise, fall = (int(row[key]) for key in ("min_ps", "rise_ps", "fall_ps"))
        if (row["corner"] != corner or launches.get(source) != group or sinks.get(target) != group or
                path in physical or not all((path[0], path[2])) or path[3] not in ("D", "CE", "SR") or
                not 0 <= low <= min(rise, fall) or (group not in LIMITS and link not in required)):
            raise ValueError(f"Invalid {corner} CDC path: {row}")
        physical.add(path)
        if row["pin"] == "D":
            seen.add(link)
        values[group].extend((low, rise, fall))
    if required - seen:
        raise ValueError(f"Missing {corner} physical CDC paths: {sorted(required-seen)[:4]}")
    gray, cdc = {}, {}
    for group, delays in values.items():
        limit, skew = LIMITS.get(group, (16000, 8000) if "/commands/" in group else (8000, 4000))
        worst, spread = max(delays), max(delays) - min(delays)
        if worst > limit or (skew is not None and spread > skew):
            raise ValueError(f"{corner} {group}: delay {worst}/{limit} ps, skew {spread}/{skew} ps")
        stats = dict(paths=len(delays)//3, worst_delay_ps=worst, worst_spread_ps=spread, passed=True)
        if group in LIMITS:
            cdc[group] = dict(stats, delay_limit_ps=limit, skew_limit_ps=skew)
        else:
            gray[group] = stats
    bits = sum(item["paths"] for item in gray.values())
    if bits != 94 or len(gray) != 10 or set(cdc) != set(LIMITS):
        raise ValueError(f"Incomplete {corner} Gray or CDC coverage")
    return dict(bits=bits, bundles=len(gray), worst_delay_ps=max(item["worst_delay_ps"] for item in gray.values()),
                worst_spread_ps=max(item["worst_spread_ps"] for item in gray.values()), cdc_paths=cdc, passed=True)


def check(netlist, sdf):
    launches, sinks = endpoints(list(contracts()))
    outputs = {"V_BUF": ("Z",), "V_INV": ("Z",), "V_MUX2": ("Z",), "V_LUT5M": ("Z",),
               "V_LUT5CARRY": ("S", "COUT", "Y")}
    drivers, targets, live_sources = {}, [], set()
    primitive = r"(?m)^\s*(V_\w+)\s+(?:/\*\s*([^*]+?)\s*\*/\s*)?(?:#\([^;]*?\)\s*)?\\?([^\s(]+)\s*\(([^;]*)\);"
    for kind, owner, site, pins in re.findall(primitive, netlist.read_text(errors="strict")):
        ports = {key: net.strip() for key, net in re.findall(r"\.(\w+)\s*\(([^()]*)\)", pins) if net.strip()}
        if kind.startswith("V_FF"):
            parts = owner.split("/")
            for depth in range(2, len(parts)+1):
                name = "/".join(parts[:depth])
                if name in launches:
                    drivers[ports["Q"]] = (name, site)
                    live_sources.add(name)
                if name in sinks:
                    targets.append((name, site, ports))
        else:
            outpins = outputs.get(kind, ("Y",) if kind.startswith("V_LUT") else ())
            inputs = [(pin, net) for pin, net in ports.items() if pin not in outpins]
            for pin in outpins:
                if pin in ports:
                    drivers[ports[pin]] = kind, site, pin, inputs

    text = sdf.read_text(errors="strict")
    marker = re.search(r"//\s*(slow|fast) Corner", text, re.I)
    if not marker or not re.search(r"\(\s*TIMESCALE\s+1\s+ps\s*\)", text):
        raise ValueError("Unexpected SDF corner or units")
    corner = marker[1].lower()
    cells = {}
    for cell in re.split(r"\(\s*CELLTYPE\s+", text)[1:]:
        instance = re.search(r"\(\s*INSTANCE\s+(\S+)\s*\)", cell)
        if instance:
            cells[instance[1].replace(r"\/", "/")] = cell

    @lru_cache(None)
    def arc(site, label):
        matches = re.findall(r"\(\s*" + label + r"\s+\(([\d:]+)\)\s+\(([\d:]+)\)\s*\)", cells.get(site, ""))
        if not matches:
            raise ValueError(f"Missing {corner} {label} at {site}")
        values = [[int(number) for field in fields for number in field.split(":") if number] for fields in zip(*matches)]
        return tuple((min(edge), max(edge)) for edge in values)

    @lru_cache(None)
    def upstream(net):
        driver = drivers.get(net)
        if not driver:
            return ()
        if len(driver) == 2:
            return [(driver[0], driver[1], ())]
        kind, site, output, inputs = driver
        return [(source, launch, path + ((kind, site, pin, output),)) for pin, signal in inputs
                for source, launch, path in upstream(signal)]

    def add(left, right):
        return tuple((lo + dlo, hi + dhi) for (lo, hi), (dlo, dhi) in zip(left, right))

    rows = []
    for target, sink, pins in sorted(targets, key=lambda item: item[:2]):
        group = sinks[target]
        for pin in ("D", "CE", "SR"):
            for source, launch, path in upstream(pins.get(pin)):
                if launches[source] != group:
                    continue
                delay = arc(launch, "IOPATH CK Q")
                for kind, site, entry, output in path:
                    delay = add(delay, arc(site, "PORT " + entry))
                    if kind == "V_INV":
                        delay = delay[::-1]
                    elif kind != "V_BUF":
                        delay = ((min(edge[0] for edge in delay), max(edge[1] for edge in delay)),) * 2
                    delay = add(delay, arc(site, f"IOPATH {entry} {output}"))
                delay = add(delay, arc(sink, "PORT " + pin))
                fifo, pointer = group.rsplit("/", 1) if group not in LIMITS else ("", "")
                bit = re.search(r"\[(\d+)\]$", source)
                rows.append(dict(corner=corner, fifo=fifo, pointer=pointer, bit=int(bit[1]) if bit else 0,
                                 launch_site=launch, first_sync_site=sink, rise_ps=delay[0][1], fall_ps=delay[1][1],
                                 min_ps=min(edge[0] for edge in delay), bundle=group, source=source, target=target,
                                 pin=pin, via=";".join(f"{site}:{entry}>{output}" for _, site, entry, output in path)))
    upstream.cache_clear()
    arc.cache_clear()
    found = {(row["bundle"], row["source"], row["target"]) for row in rows if row["pin"] == "D"}
    if upper_row_links(live_sources) - found:
        raise ValueError(f"{corner}: missing physical path from implemented active_row[9]")
    summarize(rows, corner)
    return rows


def write_rows(output, checked, routed=""):
    with output.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=[*checked[0], "routed_sha256"])
        writer.writeheader()
        writer.writerows(dict(row, routed_sha256=routed) for row in checked)


def _run_corner(database, shell, dest, corner, digest):
    work = database.parents[2] / ("gray_" + corner)
    work.mkdir(exist_ok=True)
    command = ("set_arch -family Logos -device PGL50H -speedgrade -6 -package FBG484\n"
               f"gen_netlist -force_to_run -input_db_file {{{database.as_posix()}}} -process_corner {corner}\n")
    (work / "query.tcl").write_text(command, encoding="ascii")
    log = work / "native.log"
    with log.open("wb") as output:
        subprocess.run([str(shell), "-file", "query.tcl"], cwd=work, stdout=output,
                       stderr=subprocess.STDOUT, check=True)
    trace = log.read_text(errors="replace")
    if ("Action gen_netlist: Real time elapsed" not in trace or database.as_posix() not in trace.replace("\\", "/") or
            f"-process_corner {corner}" not in trace or re.search(r"^E:", trace, re.M)):
        raise ValueError(f"Native {corner} netlist export failed: {log}")
    netlist, = (work / "generate_netlist").glob("*_sim.v")
    sdf, = (work / "generate_netlist").glob("*_sta.sdf")
    rows = check(netlist, sdf)
    if {row["corner"] for row in rows} != {corner}:
        raise ValueError(f"Expected {corner} timing annotations in {sdf}")
    write_rows(dest / f"gray_{corner}.csv", rows, digest)
    (dest / f"gray_{corner}.log").write_text(trace, encoding="utf-8")
    return summarize(rows, corner)


def audit_database(database, shell, dest):
    dest.mkdir(parents=True, exist_ok=True)
    with database.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    results = dict(routed_sha256=digest, passed=True, corners={})
    with ThreadPoolExecutor(max_workers=2) as pool:
        futures = {corner: pool.submit(_run_corner, database, shell, dest, corner, digest)
                   for corner in ("slow", "fast")}
        for corner in ("slow", "fast"):
            results["corners"][corner] = futures[corner].result()
    (dest / "gray_summary.json").write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    if sys.argv[1] == "--database":
        audit_database(*(Path(s).resolve() for s in sys.argv[2:]))
    else:
        netlist, sdf, output = map(Path, sys.argv[1:])
        write_rows(output, check(netlist, sdf))
