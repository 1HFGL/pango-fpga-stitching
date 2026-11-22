"""Check every first-stage Gray synchronizer against the placed Verilog and SDF."""
import csv
import hashlib
import json
import re
import subprocess
import sys
from collections import defaultdict
from pathlib import Path


def check(netlist, sdf):
    text = netlist.read_text(errors="replace")
    drivers, sinks = {}, {}
    ff = r"(?m)^\s*V_FF\w+ /\* ([^*]+?) \*/ #\([\s\S]*?\)\s*\\([^\s]+)\s+\(([\s\S]*?)\);"
    for name, site, pins in re.findall(ff, text):
        ports = {key: value.strip() for key, value in re.findall(r"\.(Q|D) \(([^)]+)\)", pins)}
        drivers[ports["Q"]] = name, site
        match = re.match(r"^(core/.+/(?:buffer_mem|commands))/(ws1|rs1)\[(\d+)\]/", name)
        if match:
            sinks[match[1], match[2], int(match[3])] = site, ports["D"]
    text = sdf.read_text(errors="replace")
    if "(TIMESCALE    1 ps)" not in text:
        raise ValueError("Unexpected SDF units")
    corner = re.search(r"// (Slow|Fast) Corner", text, re.I)[1].lower()
    cells = {}
    for block in text.split("( CELLTYPE ")[1:]:
        if not block.startswith('"V_FF'):
            continue
        instance = re.search(r"\( INSTANCE (.*?) \)", block)[1].replace(r"\/", "/")
        cells[instance] = block
    rows = []
    cells_seen = defaultdict(list)
    for (fifo, dest, bit), (sink, net) in sorted(sinks.items()):
        source = "wg" if dest == "ws1" else "rg"
        owner, launch = drivers[net]
        if not owner.startswith(f"{fifo}/{source}[{bit}]/"):
            raise ValueError(f"{fifo}/{dest}[{bit}] has unexpected driver {owner}")
        tco = re.search(r"\( IOPATH CK Q \((\d+)\) \((\d+)\)", cells[launch])
        route = re.search(r"\( PORT D \((\d+)\) \((\d+)\)", cells[sink])
        if not tco or not route:
            raise ValueError(f"Missing clock-to-Q or data routing arc at {sink}")
        values = [int(tco[i]) + int(route[i]) for i in (1, 2)]
        cells_seen[fifo, source].extend(values)
        rows.append(dict(corner=corner, fifo=fifo, pointer=source, bit=bit, launch_site=launch,
                         first_sync_site=sink, rise_ps=values[0], fall_ps=values[1]))
    expected = {"core/u_ddr3_frame_hub/" + n + "/buffer_mem": 10
                for n in ("capture_l", "capture_r", "fetch_l", "fetch_r")}
    expected["core/u_calib_param_reg/commands"] = 7
    if len(rows) != 94:
        raise ValueError(f"Expected 94 gray-pointer paths, got {len(rows)}")
    for fifo, width in expected.items():
        maximum, skew = (16000, 8000) if width == 7 else (8000, 4000)
        for pointer in ("wg", "rg"):
            values = cells_seen[fifo, pointer]
            if len(values) != 2 * width or max(values) > maximum or max(values) - min(values) > skew:
                raise ValueError(f"{corner}: {fifo}/{pointer} violates Gray bus limits: {values}")
            print(f"{corner} {fifo}/{pointer}: {width} bits, max {max(values)} ps, spread {max(values)-min(values)} ps")
    return rows


def write_rows(output, checked):
    with output.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=checked[0])
        writer.writeheader()
        writer.writerows(checked)


def audit_database(database, shell, dest):
    dest.mkdir(parents=True, exist_ok=True)
    with database.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    results = dict(routed_sha256=digest, corners={})
    for corner in ("slow", "fast"):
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
        if "Action gen_netlist: Real time elapsed" not in trace or re.search(r"^E:", trace, re.M):
            raise ValueError(f"Native {corner} netlist export failed: {log}")
        netlist, = (work / "generate_netlist").glob("*_sim.v")
        sdf, = (work / "generate_netlist").glob("*_sta.sdf")
        rows = check(netlist, sdf)
        if {row["corner"] for row in rows} != {corner}:
            raise ValueError(f"Expected {corner} timing annotations in {sdf}")
        write_rows(dest / f"gray_{corner}.csv", rows)
        (dest / f"gray_{corner}.log").write_text(trace, encoding="utf-8")
        bundles = defaultdict(list)
        for row in rows:
            bundles[row["fifo"], row["pointer"]].extend((row["rise_ps"], row["fall_ps"]))
        results["corners"][corner] = dict(bits=len(rows), bundles=len(bundles),
            worst_delay_ps=max(max(vals) for vals in bundles.values()),
            worst_spread_ps=max(max(vals)-min(vals) for vals in bundles.values()))
    (dest / "gray_summary.json").write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    if sys.argv[1] == "--database":
        audit_database(*(Path(s).resolve() for s in sys.argv[2:]))
    else:
        netlist, sdf, output = map(Path, sys.argv[1:])
        write_rows(output, check(netlist, sdf))
