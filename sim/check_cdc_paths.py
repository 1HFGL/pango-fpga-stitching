"""Exercise placed PDS FF, LUT and buffer paths without running PDS."""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import re

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "pds_prj/diagnostics"))
import audit_gray_paths as audit


def fixture(root, corner, row_bits=9):
    verilog, cells = [], []

    def cell(kind, owner, pins, arcs):
        site = f"CLMA_10_80/site{len(cells)}"
        ports = ", ".join(f".{pin} ({net})" for pin, net in pins.items())
        verilog.append(f"    V_{kind} /* {owner}/opit_0 */ #( .INIT(0)) \\{site}  ({ports});")
        instance = site.replace("/", r"\/")
        cells.append(f'( CELL ( CELLTYPE "V_{kind}" ) ( INSTANCE {instance} ) ( DELAY ( ABSOLUTE {arcs} ) ) )')

    def flop(name, data="1'b0"):
        cell("FFASYN", name, dict(Q=name, D=data), "( IOPATH CK Q (100) (110) ) ( PORT D (19) (20) )")

    hub = "core/u_ddr3_frame_hub/"
    fifos = [(hub + eye + "/buffer_mem/", 10) for eye in ("capture_l", "capture_r", "fetch_l", "fetch_r")]
    fifos.append(("core/u_calib_param_reg/commands/", 7))
    for base, width in fifos:
        for launch, sink in (("wg", "ws1"), ("rg", "rs1")):
            for bit in range(width):
                source = f"{base}{launch}[{bit}]"
                flop(source)
                flop(f"{base}{sink}[{bit}]", source)
    hmi, osd = "core/u_board_hmi_ctrl/", "core/u_osd_overlay/"
    for bit in range(8):
        name = f"view_sel[{bit}]" if bit < 2 else f"blend_sel[{bit-2}]" if bit < 4 else f"sw2[{bit-4}]"
        flop(hmi + name)
        flop(f"{hmi}controls1[{bit}]", hmi + name)
    fields = ["healthy"] + [f"{field}[{bit}]" for field in ("lines", "cap_fps", "pair_fps", "fps") for bit in range(8)]
    for bit, field in enumerate(fields):
        source = f"{osd}mailbox[{bit}]"
        flop(source)
        flop(osd + field, source)
    flop(osd + "ack")
    flop(osd + "ack_video[0]", osd + "ack")
    for side in ("fetch_l/", "fetch_r/"):
        flop(hub + side + "toggle")
        flop(hub + side + "synced[0]", hub + side + "toggle")
    for bit in range(row_bits):
        sources = [f"{hub}fetch_{side}/active_row[{bit}]" for side in "lr"]
        for source in sources:
            flop(source)
        cell("LUT5", "mux", dict(I0=sources[0], I1=sources[1], Y=f"mux{bit}"),
             "( PORT I0 (10) (20) ) ( PORT I1 (10) (20) ) ( IOPATH I0 Y (30) (40) ) ( IOPATH I1 Y (30) (40) )")
        cell("BUF", "buf", dict(I=f"mux{bit}", Z=f"row{bit}"), "( PORT I (5) (6) ) ( IOPATH I Z (7) (8) )")
        flop(f"{hub}read_row[{bit}]", f"row{bit}")
        flop(f"{hub}araddr[{11+bit}]", f"row{bit}")
    eq, sccb = "core/u_color_equalizer/", "core/u_sccb_dual/"
    for bit in range(12):
        flop(f"{eq}wb_r_gain[{bit}]")
        flop(f"{sccb}wb_r_lat[{bit}]", f"{eq}wb_r_gain[{bit}]")
    for bit in range(11):
        flop(f"{eq}wb_b_gain[{bit}]")
        flop(f"{sccb}wb_b_lat[{bit}]", f"{eq}wb_b_gain[{bit}]")
    flop(f"{eq}wb_req_toggle")
    flop(f"{sccb}wb_sync[0]", f"{eq}wb_req_toggle")
    netlist, sdf = root / "sim.v", root / f"{corner}.sdf"
    netlist.write_text("\n".join(verilog))
    sdf.write_text(f"// {corner.title()} Corner\n( DELAYFILE (TIMESCALE    1 ps)\n" + "\n".join(cells) + ")")
    return netlist, sdf


def physical_fixture(folder, route):
    corners = {}
    with tempfile.TemporaryDirectory() as tmp:
        for corner in ("slow", "fast"):
            rows = audit.check(*fixture(Path(tmp), corner))
            audit.write_rows(folder / f"gray_{corner}.csv", rows, route)
            corners[corner] = audit.summarize(rows, corner)
    (folder / "gray_summary.json").write_text(json.dumps(dict(routed_sha256=route, passed=True, corners=corners)))


def test():
    with tempfile.TemporaryDirectory() as tmp:
        for corner in ("slow", "fast"):
            net, sdf = fixture(Path(tmp), corner)
            rows = audit.check(net, sdf)
            stats = audit.summarize(rows, corner)
            assert stats["bits"] == 94 and stats["bundles"] == 10
            assert stats["cdc_paths"]["wb_gains"]["paths"] == 23
            assert stats["cdc_paths"]["wb_toggle"]["paths"] == 1
            group = stats["cdc_paths"]["ddr_rows"]
            assert group["paths"] == 36 and group["worst_delay_ps"] == 204, group
            original = sdf.read_text()
            for change in ("( IOPATH I0 Y (9000) (40) )", "( IOPATH I0 Y (5000) (40) )", ""):
                sdf.write_text(original.replace("( IOPATH I0 Y (30) (40) )", change, 1))
                try:
                    audit.check(net, sdf)
                except ValueError:
                    continue
                raise AssertionError(f"Accepted missing/violating {corner} LUT arc: {change}")
            net, sdf = fixture(Path(tmp), corner, row_bits=10)
            assert audit.summarize(audit.check(net, sdf), corner)["cdc_paths"]["ddr_rows"]["paths"] == 40
            net.write_text(net.read_text().replace(".D (row9)", ".D (1'b0)"))
            try:
                audit.check(net, sdf)
            except ValueError:
                continue
            raise AssertionError(f"Ignored a placed but disconnected active_row[9] at {corner}")
    print("PASS Slow/Fast Gray and bundled CDC: coverage, LUT+buffer timing, delay, skew and missing arc")


def replay(folder):
    archived = json.loads((folder/"gray_summary.json").read_text())
    for corner in ("slow", "fast"):
        log = (folder/f"gray_{corner}.log").read_text()
        database = Path(re.search(r"-input_db_file \{?(.+?_pnr\.adf)\}? -process_corner " + corner, log)[1])
        with database.open("rb") as stream:
            assert hashlib.file_digest(stream, "sha256").hexdigest() == archived["routed_sha256"]
        exports = database.parents[2]/f"gray_{corner}/generate_netlist"
        net, = exports.glob("*_sim.v")
        sdf, = exports.glob("*_sta.sdf")
        rows = audit.check(net, sdf)
        legacy = ("fifo", "pointer", "bit", "launch_site", "first_sync_site", "rise_ps", "fall_ps")
        def original(records):
            return sorted(tuple(str(row[key]) for key in legacy) for row in records if row["fifo"])
        with (folder/f"gray_{corner}.csv").open(newline="") as stream:
            assert original(rows) == original(csv.DictReader(stream))
        print(f"PASS archived {corner}: {len(rows)} physical paths, all 94 original Gray edges identical")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, help="also replay existing exports referenced by these archived PDS logs")
    args = parser.parse_args()
    test()
    if args.archive:
        replay(args.archive)
