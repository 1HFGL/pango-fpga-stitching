"""Bound the reset-to-restart interval of a stopped, interlocked MES50HP DDR clock."""
import argparse
import hashlib
import itertools
import json
import re
import subprocess
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile

from audit_ddr_endpoints import ps, read_paths, write_csv
from pds_timing_paths import timing_paths


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def routed_gate(netlist, board_reset_guard=False):
    ground = {"1'b0": ""}
    guards, leaves, ddcs, buffers, plls, gate_luts = {}, {}, {}, {}, {}, []
    evidence = []
    requests, pipeline = {}, {}
    reset_pad = None
    cell = r"(?ms)^    (V_\w+) /\* ([^*]+?) \*/ #\((.*?)\)\s*\\(\S+)\s+\((.*?)\);"
    for match in re.finditer(cell, netlist):
        kind, name, params, site, body = match.groups()
        pins = {k: v.strip() for k, v in re.findall(r"\.(\w+)\s*\(([^)]*)\)", body)}
        guard = re.search(r"/dqs_gate_hold\[(\d+)\]/", name)
        leaf = re.search(r"/(ca|dq)(\d)_dqs_release/", name)
        ddc = re.search(r"/i_(ca|dqs)_group\[(\d)\].*u_ddc_", name)
        bank = re.search(r"/I_GTP_IOCLKBUF_(\d+)/", name)
        if name.startswith("GND_") and kind.startswith("V_LUT") and "Y" in pins:
            require(re.search(r"\.INIT\(\d+'b0+\)", params), f"Nonzero ground LUT {name}")
            ground[pins["Y"]] = match[0]
            continue
        request = re.search(r"^phy/board_reset_request\[(\d+)\]/", name)
        delay = re.search(r"^phy/board_reset_pipe\[(\d+)\]/", name)
        if kind == "V_IBUF" and pins.get("I") == "sys_rst_n" and board_reset_guard:
            reset_pad = pins["O"]
        elif request or delay:
            require(kind == ("V_FFASYN" if request else "V_FFSYN") and
                    '.SET_RESET("SET")' in params and ".INIT(1'b1)" in params and
                    pins["CK"] == "ref50_global" and pins["CE"] == "1'b1", name)
            (requests if request else pipeline)[int((request or delay)[1])] = pins
        elif kind.startswith("V_LUT") and pins.get("Y") == "phy_ioclk_gate":
            gate_luts.append((params, pins))
        elif kind == "V_FFASYN" and (guard or leaf):
            require('.SET_RESET("SET")' in params and ".INIT(1'b1)" in params and
                    pins["CE"] == "1'b1", f"Unexpected reset/enable on {name}")
            if guard:
                guards[int(guard[1])] = pins
            else:
                leaves[leaf[1].upper() + leaf[2]] = (site.split("/")[0], pins)
        elif kind == "V_DDC_E1" and ddc:
            ddcs[("CA" if ddc[1] == "ca" else "DQ") + ddc[2]] = (site.split("/")[0], pins)
        elif kind == "V_IOCLKBUF" and bank:
            require(pins["DI"] == "1'b1" and '.GATE_EN("TRUE")' in params, name)
            buffers[pins["CLKOUT"]] = (int(bank[1]), pins["CLKIN"])
        elif kind == "V_PLL_E3" and pins.get("CLKOUT0_SYN") == "phy_ioclk_gate":
            require('.CLKOUT0_SYN_EN("TRUE")' in params, name)
            plls[pins["CLKOUT0"]] = site
        else:
            continue
        evidence.append(match[0])

    # Build single-driver buffer/inverter map so local CLM clock/reset inverters resolve to their source net.
    drivers = {}
    for buf in re.finditer(r"(?ms)^    V_(INV|BUF) \\\S+\s+\(\s*\.Z\s*\(([^)]+)\),\s*\.I\s*\(([^)]+)\)\);", netlist):
        sign, output, source = buf.groups()
        drivers[output.strip()] = (source.strip(), sign == "INV", buf[0])
    seen_bufs = set()

    def resolve_net(start_net):
        net, inverted, visited = start_net, False, set()
        while net in drivers:
            require(net not in visited, f"Loop on buffer path from {start_net}")
            visited.add(net)
            net, inv, cell_text = drivers[net]
            inverted ^= inv
            if cell_text not in seen_bufs:
                seen_bufs.add(cell_text)
                evidence.append(cell_text)
        return net, inverted

    require(set(guards) == {0, 1, 2} and guards[0]["D"] in ground, "Incomplete guard shift register")
    guard0_ck = resolve_net(guards[0]["CK"])
    guard0_sr = resolve_net(guards[0]["SR"])
    for i in (1, 2):
        require(guards[i]["D"] == guards[i-1]["Q"] and
                resolve_net(guards[i]["CK"]) == guard0_ck and
                resolve_net(guards[i]["SR"]) == guard0_sr, "Broken guard chain")
    if board_reset_guard:
        require(set(requests) == {0, 1, 2, 3} and set(pipeline) == {0, 1, 2}, "Incomplete board reset stages")
        require(requests[0]["D"] in ground and reset_pad is not None, "Missing board reset pad or shift input")
        for i in (1, 2, 3):
            require(requests[i]["D"] == requests[i-1]["Q"],
                    "Broken asynchronous board reset request")
        for i in (0, 1, 2):
            previous = requests[3] if i == 0 else pipeline[i-1]
            require(pipeline[i]["D"] == previous["Q"] and pipeline[i]["SR"] in ground,
                    "Broken delayed board reset")
        # Follow the actual single-driver buffers from every stage's asynchronous preset to the pad.
        # Stages placed in different CLMs have distinct local ntRSCO nets inverted from the same pad net.
        for sr_net in dict.fromkeys(requests[i]["SR"] for i in range(4)):
            net, inverted = resolve_net(sr_net)
            require(net == reset_pad and inverted, "Board reset request does not assert from the low sys_rst_n pad")
    else:
        require(not requests and not pipeline, "Unexpected additional board reset sequencer")
    (params, pins), = gate_luts
    truth = int(re.search(r"\.INIT\(\d+'b([01]+)\)", params)[1], 2)
    control_nets = [guards[2]["Q"], r"\phy/u_ddrphy_top/controller_gate"]
    if board_reset_guard:
        control_nets.extend((requests[3]["Q"], pipeline[2]["Q"]))
    inputs = {port: net for port, net in pins.items() if re.fullmatch(r"I\d+", port)}
    # An unused LUT input can appear open in a routed netlist. Prove both levels.
    unused = [port for port, net in inputs.items() if not net]
    for levels in itertools.product((0, 1), repeat=len(control_nets) + len(unused)):
        values = dict(zip(control_nets + unused, levels))
        values["1'b1"] = 1
        index = sum((0 if net in ground else values[net or port]) << int(port[1:])
                    for port, net in inputs.items())
        require(((truth >> index) & 1) == int(any(values[net] for net in control_nets)),
                "PLL gate truth table is not OR")
    require(len(plls) == 2 and {v[1] for v in buffers.values()} == plls.keys() and
            {v[0] for v in buffers.values()} == {0, 1, 2}, "Incomplete gated PLL/clock regions")
    sites = {}
    require(ddcs.keys() == leaves.keys() == {g + str(i) for g in ("CA", "DQ") for i in range(4)},
            "Incomplete DDC or local reset drivers")
    for group, (site, pins) in ddcs.items():
        launch, leaf = leaves[group]
        require(leaf["D"] in ground and leaf["SR"] == guards[0]["Q"] and pins["RST"] == leaf["Q"],
                f"Wrong hard reset source at {group}")
        region, pll_net = buffers[pins["CLKA"]]
        sites[group] = (launch, site, region, plls[pll_net])
    observed = [*requests.values(), *pipeline.values(), *guards.values(),
                *(leaf for _, leaf in leaves.values()), gate_luts[0][1]]
    tied_low = {net for ports in observed for net in ports.values() if ground.get(net)}
    evidence.extend(ground[net] for net in sorted(tied_low))
    return sites, "\n\n".join(evidence)


def guard_bounds(guard_report, ddc_report, sites, board_reset_guard=False):
    arrivals = {}
    clock = "clk_50m" if board_reset_guard else "ddr_gate_clk"
    period = 20000 if board_reset_guard else 10000
    first, second = period//2, period + period//2
    for kind, corner, block in timing_paths(guard_report):
        start, end = block.splitlines()[:2]
        if kind != "max" or "/dqs_gate_hold[2]/" not in end:
            continue
        require("/dqs_gate_hold[1]/" in start, "Wrong preceding interlock stage")
        edges = re.findall(r"^ Clock " + clock + r" \(falling edge\)\s+([-\d.]+)", block, re.M)
        require(list(map(ps, edges)) == [first, second], "Missing one physical guard period")
        delay = ps(re.search(r"Capture Clock Delay\s*:\s*([-\d.]+)", block)[1])
        arrivals[corner] = min(arrivals.get(corner, second + delay), second + delay)
    require(arrivals.keys() == {"slow", "fast"}, "Missing early guard clock at a corner")
    inputs = read_paths(ddc_report)
    uncertainties = {}
    for kind, corner, block in timing_paths(ddc_report):
        if kind == "max" and "Recovery time" in block:
            launch = re.search(r"^ Clock " + clock + r" \(falling edge\)\s+([-\d.]+)", block, re.M)
            if launch and re.search(r"^Endpoint\s*: .*/RST$", block, re.M):
                require(ps(launch[1]) == first, "Unexpected local reset launch phase")
                uncertainty = ps(re.search(r"^ clock uncertainty\s+([-\d.]+)", block, re.M)[1])
                uncertainties[corner] = max(uncertainties.get(corner, 0), abs(uncertainty))
    rows = []
    for path in inputs:
        if path["check"] != "Recovery" or path["reset_pin"] != "RST" or path["capture_clock"] == "clk_ddr_ui":
            continue
        group = path["group"]
        corner = path["corner"].lower()
        launch, end, region, pll = sites[group]
        require(path["launch_clock"] == clock and path["launch_edge"] == "falling" and
                path["capture_clock"] == f"ddr_ioclk{region}" and path["capture_site"] == end and
                path["launch_site"].split("/")[0] == launch, f"Native clocks or sites disagree on {group}")
        # Ignore all positive delay following the guard FF clock pin, including PLL restart.
        gap = arrivals[corner] - path["arrival_ps"]
        margin = gap + path["native_check_arc_ps"] - uncertainties[corner]
        require(margin > 0, f"Possible recovery failure on first restart at {group}/{corner}")
        rows.append(dict(corner=corner, group=group, region=region, pll=pll, edge=path["capture_edge"],
                         latest_reset_ps=path["arrival_ps"], earliest_guard_clock_ps=arrivals[corner],
                         minimum_gap_ps=gap, recovery_ps=-path["native_check_arc_ps"],
                         uncertainty_ps=uncertainties[corner], restart_margin_ps=margin,
                         free_running_sta_ps=path["slack_ps"]))
    require(len(rows) == 32, "Missing a first-restart recovery check")
    return rows


def check_reset_polarities(sdf, corner, sites, rows):
    require("(TIMESCALE    1 ps)" in sdf and f"// {corner.title()} Corner" in sdf, "Wrong SDF units or corner")
    arcs, evidence = {}, []
    for block in sdf.split("( CELLTYPE ")[1:]:
        if not block.startswith('"V_DDC_E1"'):
            continue
        site = re.search(r"\( INSTANCE (DQSL_\d+_\d+)\\/V_DDC_E1 \)", block)[1]
        for reset, clock, recovery, removal in re.findall(
                r"\( RECREM \((pos|neg)edge RST\) \((pos|neg)edge CLKA\) \(([-\d]+)\) \(([-\d]+)\) \)", block):
            key = site, reset, clock
            require(key not in arcs, f"Duplicate SDF arc {key}")
            arcs[key] = int(recovery), int(removal)
        evidence.append("( CELLTYPE " + block.split("\n    )", 1)[0] + "\n    )")
    require(len(arcs) == 32, f"Missing DDC reset polarities in {corner} corner")
    for row in rows:
        if row["corner"] != corner:
            continue
        clock = "pos" if row["edge"] == "rising" else "neg"
        for reset in ("pos", "neg"):
            recovery, removal = arcs[sites[row["group"]][1], reset, clock]
            require(recovery == row["recovery_ps"], f"SDF and STA recovery differ at {row['group']}/{clock}")
            row[reset + "_rst_removal_ps"] = removal
    return "\n".join(evidence)


def audit(stage, dest, shell):
    db = stage / "pds_prj/place_route/mes50hp_board_top_pnr.adf"
    work = stage / "guard_timing"
    work.mkdir(exist_ok=True)
    tcl = work / "paths.tcl"
    tcl.write_text("set_arch -family Logos -device PGL50H -speedgrade -6 -package FBG484\n"
                   f"report_timing -force_to_run -input_db_file {{{db.as_posix()}}} "
                   "-to {*dqs_gate_hold*/D} -max_path 12 -nworst 2\n", encoding="ascii")
    log = work / "shell.log"
    with log.open("wb") as out:
        subprocess.run([str(shell), "-file", tcl.name], cwd=work, stdout=out, stderr=subprocess.STDOUT, check=True)
    require("Report timing is finished successfully." in log.read_text(errors="replace"), "Guard STA failed")
    report = work / "report_timing/mes50hp_board_top.rtr"
    guard_report = report.read_text(errors="replace")
    with ZipFile(dest / "native.zip") as native:
        ddc_report = native.read("ddc/mes50hp_board_top.rtr").decode().replace("\r", "")
    with db.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    require(json.loads((dest / "summary.json").read_text())["routed_sha256"] == digest and
            all(db.as_posix() in txt for txt in (guard_report, ddc_report)), "Inconsistent routed databases")
    netlist, = (stage / "gray_slow/generate_netlist").glob("*_sim.v")
    gray_log = (stage / "gray_slow/native.log").read_text(errors="replace").replace("\\", "/")
    require(db.as_posix() in gray_log and "Action gen_netlist: Real time elapsed" in gray_log,
            "Missing routed netlist provenance")
    board_rtl = (stage / "pds_prj/ip/DDR3_50H/DDR3_50H.v").read_text(encoding="utf-8-sig")
    board_reset_guard = "board_reset_request" in board_rtl
    sites, cells = routed_gate(netlist.read_text(errors="replace"), board_reset_guard)
    rows = guard_bounds(guard_report, ddc_report, sites, board_reset_guard)
    sdf_evidence = {}
    for corner in ("slow", "fast"):
        sdf, = (stage / ("gray_" + corner) / "generate_netlist").glob("*_sta.sdf")
        sdf_evidence[corner] = check_reset_polarities(sdf.read_text(errors="replace"), corner, sites, rows)
    with ZipFile(dest / "restart.zip", "w", ZIP_DEFLATED) as archive:
        for path in (tcl, log, report):
            archive.write(path, path.name)
        archive.writestr("routed_gate_cells.v", cells)
        for corner, excerpts in sdf_evidence.items():
            archive.writestr(corner + "_ddc.sdf.txt", excerpts)
    write_csv(dest / "restart.csv", rows)
    print("Verified first-restart bound on 32 DDC edges/corners",
          {c: min(r["restart_margin_ps"] for r in rows if r["corner"] == c) for c in ("slow", "fast")})


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("stage", "phy_evidence", "pds_shell"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    audit(args.stage.resolve(), args.phy_evidence.resolve(), args.pds_shell.resolve())
