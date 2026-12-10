"""Extract every DQS and training-reset edge from a routed MES50HP DDC timing report."""
import argparse
import csv
from decimal import Decimal
import hashlib
import json
import re
import subprocess
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile


def ps(value):
    return int(Decimal(value) * 1000)


def read_paths(text, target="ddc"):
    sections = re.split(r"(?m)^ *(Slow|Fast) Corner *$", text.replace("\r", ""))
    if sections[1::2] != ["Slow", "Fast"]:
        raise ValueError("Expected the slow and fast detailed path sections")
    results = {}
    for corner, section in zip(sections[1::2], sections[2::2]):
        for block in section.split("Startpoint  : ")[1:]:
            launch_pin, endpoint = block.splitlines()[:2]
            if target == "ddc":
                bank, index, pin = re.search(
                    r"/i_(ca|dqs)_group\[(\d+)\].*/(RST|RST_TRAINING_N)$", endpoint).groups()
                group = ("CA" if bank == "ca" else "DQ") + index
            else:
                index, bit = re.search(r"/i_dqs_group\[(\d+)\].*/dq_loop\[(\d+)\].*?/RESET$",
                                       endpoint).groups()
                group, pin = "DQ" + index, f"DQ[{int(index)*8+int(bit)}].RESET"
            clocks = re.findall(r"^ Clock (\w+) \((rising|falling) edge\)", block, re.M)
            if len(clocks) != 2 or "Path Class  : async timing path" not in block:
                raise ValueError(f"Missing native async path on {group}/{pin}")
            exception = re.search(r"^Timing Exception *: *(.*)$", block, re.M)
            if exception and exception[1].strip():
                raise ValueError(f"Timing exception on {group}/{pin}: {exception[1]}")
            kind, arc = re.search(r"^ (Recovery|Removal) time +([-\d.]+)", block, re.M).groups()
            arrival = ps(re.search(r"Data arrival time +([-\d.]+)", block)[1])
            required = ps(re.search(r"Data required time +([-\d.]+)", block)[1])
            verdict, margin = re.search(r"Slack \((MET|VIOLATED)\) +([-\d.]+)", block).groups()
            slack = ps(margin)
            expected = required-arrival if kind == "Recovery" else arrival-required
            if abs(expected-slack) > 1 or (slack < 0) != (verdict == "VIOLATED"):
                raise ValueError(f"Inconsistent {kind} on {group}/{pin}")
            data = block.split("Data arrival time", 1)[0]
            tco = re.search(r"(?m)^ (\S+) +tco +", data)
            launch_site = tco[1]
            final_net = re.search(
                r"net \(fanout=(\d+)\) +([-\d.]+) +[-\d.]+ +([^\n]+)\n ((?:DQSL|IOL)_\d+_\d+)/",
                data[tco.end():])
            logic, route = re.search(r"Logic: ([-\d.]+)ns\([^)]*\), Route: ([-\d.]+)ns", block).groups()
            source, capture = clocks
            key = corner, group, pin, kind, *capture
            if key in results:
                raise ValueError(f"Duplicate DDC check {key}")
            results[key] = dict(corner=corner, group=group, reset_pin=pin, check=kind,
                                launch_clock=source[0], launch_edge=source[1],
                                capture_clock=capture[0], capture_edge=capture[1],
                                launch_pin=launch_pin.strip(), launch_site=launch_site, capture_site=final_net[4],
                                final_net=final_net[3].strip(), final_fanout=int(final_net[1]),
                                final_net_ps=ps(final_net[2]), logic_ps=ps(logic), route_ps=ps(route),
                                native_check_arc_ps=ps(arc), arrival_ps=arrival,
                                required_ps=required, slack_ps=slack)
    if target == "iserdes":
        required = {(corner, f"DQ{bit//8}", f"DQ[{bit}].RESET", kind, "clk_ddr_ui", "rising")
                    for bit in range(32) for corner in ("Slow", "Fast") for kind in ("Recovery", "Removal")}
        if results.keys() != required or len({row["capture_site"] for row in results.values()}) != 32:
            raise ValueError("Expected 128 checks on 32 distinct routed ISERDES cells")
        return [row for _, row in sorted(results.items())]
    for group in [f"{bank}{i}" for bank in ("CA", "DQ") for i in range(4)]:
        for pin in ("RST", "RST_TRAINING_N"):
            for corner in ("Slow", "Fast"):
                for kind in ("Recovery", "Removal"):
                    clocks = {(k[4], k[5]) for k in results if k[:4] == (corner, group, pin, kind)}
                    io = {clk for clk, edge in clocks if re.fullmatch(r"ddr_ioclk[0-2]", clk)}
                    if len(io) != 1:
                        raise ValueError(f"Unexpected I/O clock coverage {group} {pin} {clocks}")
                    clock, = io
                    expected = {(clock, "rising"), ("clk_ddr_ui", "rising")}
                    if pin == "RST":
                        expected.add((clock, "falling"))
                    if clocks != expected:
                        raise ValueError(f"Missing DDC edge {group} {pin} {corner} {kind}: {clocks}")
    if len(results) != 160 or len({row["capture_site"] for row in results.values()}) != 8:
        raise ValueError(f"Expected 160 unique DDC checks, got {len(results)}")
    return [row for _, row in sorted(results.items())]


def write_csv(path, rows):
    with path.open("w", newline="", encoding="utf-8") as out:
        writer = csv.DictWriter(out, fieldnames=rows[0])
        writer.writeheader()
        writer.writerows(rows)

def _run_target(stage, db, binary, target, selector):
    work = Path(stage) / target
    work.mkdir()
    script = work / "paths.tcl"
    script.write_text("set_arch -family Logos -device PGL50H -speedgrade -6 -package FBG484\n"
                      f"report_timing -force_to_run -input_db_file {{{db.resolve().as_posix()}}} "
                      f"-to {{{selector}}} -max_path 256 -nworst 4\n", encoding="ascii")
    log = work / "shell.log"
    with log.open("wb") as stream:
        proc = subprocess.run([str(binary / "pds_shell.exe"), "-file", script.name], cwd=work,
                              stdout=stream, stderr=subprocess.STDOUT)
    return work, script, log, proc.returncode


def audit_routed(db, binary, dest):
    temp_root = Path(tempfile.gettempdir()).resolve()
    if not str(temp_root).isascii():
        raise ValueError(f"PDS requires an ASCII working path: {temp_root}")
    dest.mkdir(parents=True, exist_ok=True)
    with db.open("rb") as data:
        result = dict(routed_sha256=hashlib.file_digest(data, "sha256").hexdigest(), groups={})
    selectors = {"ddc": "*u_ddc_ca*/RST *u_ddc_dqs*/RST *u_ddc_ca*/RST_TRAINING_N *u_ddc_dqs*/RST_TRAINING_N",
                 "iserdes": "*DQ0_GTP_ISERDES*/RESET"}
    with (tempfile.TemporaryDirectory(dir=temp_root, prefix="mes50hp_phy_endpoints_") as stage,
          ZipFile(dest / "native.zip", "w", ZIP_DEFLATED) as archive):
        with ThreadPoolExecutor(max_workers=len(selectors)) as pool:
            futures = {target: pool.submit(_run_target, stage, db, binary, target, selector)
                       for target, selector in selectors.items()}
            outputs = {target: futures[target].result() for target in selectors}
        for target in selectors:
            work, script, log, rc = outputs[target]
            for path in (script, log):
                archive.write(path, f"{target}/{path.name}")
            if rc or "Report timing is finished successfully." not in log.read_text(errors="replace"):
                raise ValueError(f"Native endpoint STA failed. See {dest / 'native.zip'} / {target}/shell.log")
            # SP6 also emits an exception summary alongside the detailed paths.
            report, = (p for p in (work / "report_timing").glob("*.rtr")
                       if not p.name.endswith("_exception.rtr"))
            archive.write(report, f"{target}/{report.name}")
            rows = read_paths(report.read_text(errors="replace"), target)
            write_csv(dest / (target + ".csv"), rows)
            result["groups"][target] = dict(checks=len(rows), sites=len({r["capture_site"] for r in rows}),
                corners={c+"_"+k: min(r["slack_ps"] for r in rows if (r["corner"], r["check"]) == (c, k))
                         for c in ("Slow", "Fast") for k in ("Recovery", "Removal")})
    result["passed"] = True
    (dest / "summary.json").write_text(json.dumps(result, indent=2)+"\n", encoding="utf-8")
    print("Checked 160 DDC and 128 ISERDES reset paths on routed DB", result["routed_sha256"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="Native timing report, or PNR database with --pds-bin")
    parser.add_argument("output", type=Path, help="CSV for one report, or evidence directory for a database")
    parser.add_argument("--type", choices=("ddc", "iserdes"), default="ddc")
    parser.add_argument("--pds-bin", type=Path)
    args = parser.parse_args()
    if args.pds_bin:
        audit_routed(args.source, args.pds_bin, args.output)
    else:
        rows = read_paths(args.source.read_text(errors="replace"), args.type)
        write_csv(args.output, rows)
        print(f"{len(rows)} checks across {len({r['capture_site'] for r in rows})} hard DDR cells")
