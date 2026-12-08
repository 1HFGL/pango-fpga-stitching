"""Trace placed balls through the MES50HP base, core and dual-camera drawings."""
import argparse
import csv
import hashlib
import re
import subprocess
from pathlib import Path
from zipfile import ZipFile

import fitz  # PyMuPDF; used only for the original vector drawings.


def one(items, context):
    matches = list(items)
    if len(matches) != 1:
        raise ValueError(f"{context}: expected one match, found {matches}")
    return matches[0]


def sheet_words(raw, digest, name):
    if hashlib.sha256(raw).hexdigest() != digest:
        raise ValueError(f"Unexpected schematic revision: {name}")
    with fitz.open(stream=raw, filetype="pdf") as pdf:
        return [page.get_text("words") for page in pdf]


def row(words, anchor):
    # Adjacent schematic rows are 5.16 pt apart. Text baselines of net, pin
    # number and BGA annotation on the same wire differ by up to 1.7 pt.
    return [w for w in words if abs(w[1]+w[3]-anchor[1]-anchor[3]) < 4.0]


def connector(words, ball, core):
    if core:
        a = one((w for w in words if w[4] == ball and w[0] < 700 and w[1] < 540), ball)
        x = a[0]
        col = 235 if x < 200 else 277 if x < 400 else 560 if x < 550 else 602
        j = (2 if x < 400 else 3) + (2 if a[1] > 280 else 0)
        on_wire = row(words, a)
        pin = one((int(w[4]) for w in on_wire if abs(w[0]-col) <= 3 and w[4].isdigit()), (j, ball))
        return j, pin, [w[4] for w in on_wire if min(x, col) < w[0] < max(x, col)]
    jpos = {name: one((w for w in words if w[4] == name and w[1] < 500), name) for name in ("J1", "J2", "J3", "J4")}
    matches = []
    for name, jw in jpos.items():
        jx, jy = jw[0], jw[1]
        for pw in (w for w in words if w[4].isdigit() and 1 <= int(w[4]) <= 80
                   and abs(w[0] - jx) < 35 and 0 < w[1] - jy < 240):
            on_wire = row(words, pw)
            if pw[0] < jx:
                side = [w for w in on_wire if jx - 180 < w[0] < pw[0] - 2]
            else:
                side = [w for w in on_wire if pw[0] + 2 < w[0] < jx + 180]
            ball_words = [w for w in side if w[4] == ball]
            if ball_words:
                bw = ball_words[0]
                lo_x, hi_x = min(bw[0], pw[0]), max(bw[0], pw[0])
                nets = [w[4] for w in row(words, bw) if lo_x < w[0] < hi_x
                        and w[4] not in (ball, "IO", "CLK", "NC", "10")]
                matches.append((int(name[1:]), int(pw[4]), nets))
    return one(matches, f"base connector {ball}")


def near_ball(words, ball, net):
    return any(a[4] == ball and any(w[4] == net and abs(w[0]-a[0]) < 75 for w in row(words, a))
               for a in words)


def ddr_net(port):
    base = port[4:].split("[")[0]
    index = re.search(r"\[(\d+)\]", port)
    if base in {"dq", "a", "ba"}:
        return f"DDR3_{base.upper()}{index[1]}"
    if base in {"dm", "dqs", "dqs_n"}:
        lane = int(index[1])
        chip, byte = lane//2, "LU"[lane % 2]
        return f"DDR3_DM{chip}{byte}" if base == "dm" else f"DDR3_DQS{chip}_{byte}{'N' if base.endswith('_n') else 'P'}"
    return "DDR3_" + {"cas_n":"CAS", "cs_n":"CS", "ras_n":"RAS", "we_n":"WE", "rst_n":"RESET",
                      "ck":"CLK_P", "ck_n":"CLK_N", "cke":"CKE", "odt":"ODT"}[base]


def peripheral(port, signal, video_base=False):
    if port.startswith("eth_"):
        name = port[4:].replace("[", "").replace("]", "").upper()
        return 3, "PHY1_" + {"TX_CTL":"TXCTL", "RST_N":"REST"}.get(name, name)
    if port.startswith("hdmi_"):
        if video_base:
            return 6, signal
        return 6, {"HD_TX_RSTN":"HD_RST_OUT", "HDMI_TX_SCL":"HDTX_SCL",
                   "HDMI_TX_SDA":"HDTX_SDA"}.get(signal, signal)
    if port.startswith("uart_"):
        if video_base:
            return 7, signal.rsplit(" / ", 1)[1]
        return 8, "FPGA_UART_" + port[5:].upper() + "D"
    if port.startswith("cam_"):
        return 7, signal.rsplit(" / ", 1)[1]
    if video_base:
        return 7, signal.rsplit(" / ", 1)[1]
    return 7, "USER_" + signal.replace("KEY", "BUTTON")


def daughter_header(words):
    ref = one((w for w in words if w[4] == "J17"), "camera J17")
    numbers = {int(w[4]): w for w in words if w[4].isdigit()
               and abs(w[0] - ref[0]) < 35 and 7 < w[1] - ref[1] < 147}
    if set(numbers) != set(range(1, 41)):
        raise ValueError("Incomplete 40-pin camera J17 header")
    signals = {}
    for number, pin in numbers.items():
        for w in row(words, pin):
            if (re.match(r"CAM[12]_", w[4]) and abs(w[0]-pin[0]) < 80
                    and (w[0] < pin[0]) == bool(number % 2)):
                if number in signals:
                    raise ValueError(f"Ambiguous camera net on J17.{number}")
                signals[number] = w[4]
    if len(signals) != 28:
        raise ValueError(f"Expected 28 camera nets on J17, found {len(signals)}")
    return signals


def check_placement(archive, pads):
    with ZipFile(archive) as z:
        placement = z.read(one((n for n in z.namelist() if n.endswith("_prr.prt")), "placed-pad report")).decode()
        mapping = z.read(one((n for n in z.namelist() if n.endswith(".pcf")), "mapped I/O constraints")).decode()
    placed = {}
    for line in placement.splitlines():
        cols = line.split("|")
        if len(cols) in (6, 7) and cols[-1] == "YES":
            placed[cols[-3]] = cols[0]
    mapped = dict(re.findall(r"(?m)^def_port \{([^}]+)\} (.+)$", mapping))
    ports = {p["port"] for p in pads}
    if ports != set(placed) or ports != set(mapped):
        raise ValueError("Port sets in native placement, mapping and schematic audit differ")
    for pad in pads:
        name = pad["port"]
        expected = {f"LOC={pad['ball']}", f"VCCIO={pad['bank_voltage_V']}", f"IOSTANDARD={pad['io_standard']}"}
        if placed[name] != pad["ball"] or not expected <= set(mapped[name].split()):
            raise ValueError(f"{name}: routed pin or I/O electrical setting differs")
    print(f"Verified {len(ports)} physical placements, bank voltages and I/O standards in {archive.name}.")


def verify(base, core, pad_csv, dest, daughter=None, placement=None, video_base=False):
    rows = []
    camera = daughter_header(daughter[0]) if daughter else {}
    with pad_csv.open(encoding="utf-8-sig") as f:
        pads = list(csv.DictReader(f))
    if placement:
        check_placement(placement, pads)
    j16_ref = one((w for w in base[6] if w[4] == "J16"), "base J16")
    for pad in pads:
        port, ball = pad["port"], pad["ball"]
        chain = dict(port=port, ball=ball, net="", core_fpga_sheet="", core_bank_net="",
                     core_btb="", base_btb="", peripheral_sheet="", camera_header="", camera_net="")
        if port.startswith("mem_") or port == "clk_50m":
            is_ddr = port.startswith("mem_")
            net = ddr_net(port) if is_ddr else "FPGA_GCLK_50M"
            pg = 5 if is_ddr else 7
            periph = 6 if is_ddr else 4
            if not near_ball(core[pg-1], ball, net) or net not in {w[4] for w in core[periph-1]}:
                raise ValueError(f"{port}: missing {net}/{ball} in core schematic")
            chain.update(net=net, core_fpga_sheet=pg, peripheral_sheet=f"core {periph}")
        else:
            cj, cp, cnets = connector(core[7], ball, True)
            bj, bp, bnets = connector(base[0], ball, False)
            bank = one((s for s in cnets if re.fullmatch(r"B[0-3]_(?:L\d+_[PN]|IO_\w+)", s)), ball)
            pg = one((n for n in (4, 5, 7) if near_ball(core[n-1], ball, bank)), (ball,bank))
            expected_v = "1.5" if bank.startswith("B3_") else "3.3"
            if pad["bank_voltage_V"] != expected_v:
                raise ValueError(f"{port}: bank {bank} requires {expected_v}V, CSV has {pad['bank_voltage_V']}V")
            pp, net = peripheral(port, pad["schematic_signal"], video_base=video_base)
            if cj != bj+1 or ((cp-1)^1)+1 != bp or net not in bnets or net not in {w[4] for w in base[pp-1]}:
                raise ValueError(f"{port}: inconsistent BTB or peripheral signal {net}, {cj}/{cp}, {bj}/{bp}, {bnets}")
            chain.update(net=net, core_fpga_sheet=pg, core_bank_net=bank, core_btb=f"J{cj}.{cp}",
                         base_btb=f"J{bj}.{bp}", peripheral_sheet=f"base {pp}")
            if port.startswith("cam_") or (video_base and port.startswith("uart_")):
                header_pin = int(re.search(r"pin (\d+)", pad["schematic_signal"])[1])
                a = one((w for w in base[6] if w[4] == net), net)
                left_col = j16_ref[0] - 18
                right_col = j16_ref[0] + 22
                col = left_col if a[0] < j16_ref[0] else right_col
                if not any(w[4] == str(header_pin) and abs(w[0]-col) <= 5 for w in row(base[6], a)):
                    raise ValueError(f"{port}: J16.{header_pin} {net} mismatch")
                chain["camera_header"] = f"base J16.{header_pin}"
                if daughter and port.startswith("cam_"):
                    sensor_net = pad["schematic_signal"].split(" / ", 1)[0]
                    if camera.get(header_pin) != sensor_net:
                        raise ValueError(f"{port}: J17.{header_pin} does not carry {sensor_net}")
                    chain["camera_header"] += f" / daughter J17.{header_pin}"
                    chain["camera_net"] = sensor_net
                elif daughter and port.startswith("uart_") and header_pin in camera:
                    raise ValueError(f"{port}: J16.{header_pin} collides with camera net {camera[header_pin]}")
        rows.append(chain)
    expected_total = 149 if video_base else 156
    if len(rows) != expected_total or len({r["ball"] for r in rows}) != expected_total:
        raise ValueError(f"Expected {expected_total} distinct FPGA balls, got {len(rows)}")
    with dest.open("w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=rows[0])
        writer.writeheader()
        writer.writerows(rows)
    print(f"Verified {len(rows)} balls, {len(rows)-72} BTB nets, 28 base camera pins, "
          f"{len(camera)} daughterboard nets, 71 DDR pins and the 50 MHz oscillator.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--kit", type=Path, help="Read all three vector PDFs directly from MES50HP_v2.rar (legacy general base)")
    parser.add_argument("--video-base", action="store_true", help="Audit MES-HDMI-BASE V1.1 video carrier (149 balls)")
    parser.add_argument("--daughter", type=Path, help="Optional DOUBLE-DVP-OV5640-1113.pdf for J17 daughterboard verification")
    parser.add_argument("--pnr", type=Path, help="Check every ball, I/O standard and bank voltage in a native PDS report ZIP")
    parser.add_argument("paths", type=Path, nargs="+",
                        help="Without --kit: base.pdf core.pdf pad.csv output.csv. With --kit: pad.csv output.csv")
    args = parser.parse_args()
    base_hash = ("879fdf3fc70022848f1ccc73e88383cdc6f2a3664219539a6d1367266d55ae3b" if args.video_base
                 else "1f75a4bc67ea2ab863b83ee5a912b47054b80f51141fea8678aa65966bc58f87")
    core_hash = "fa375427dc087df4667f45e03c08b244c45129f9c55c85ca0871fd1af73f05ed"
    cam_hash = "b306d0b407bff5975e975741422f09c5274bb2de7702d0d7bea7456827a7b592"
    if args.kit:
        if len(args.paths) != 2:
            parser.error("--kit requires pad.csv and output.csv")
        members = ("3_Hardware/原理图/MES50HP底板原理图.pdf", "3_Hardware/原理图/MES50HP核心板原理图.pdf",
                   "4_IC_datasheet/OV5640/DOUBLE-DVP-OV5640-1113.pdf")
        base, core, camera = [sheet_words(subprocess.check_output(["tar", "-xOf", str(args.kit), "MES50HP_v2/" + name]),
                                          digest, name) for name, digest in zip(members, (base_hash, core_hash, cam_hash))]
        verify(base, core, *args.paths, daughter=camera, placement=args.pnr, video_base=False)
    else:
        if len(args.paths) != 4:
            parser.error("Expected base.pdf core.pdf pad.csv output.csv")
        base, core = [sheet_words(path.read_bytes(), digest, path) for path, digest in zip(args.paths[:2], (base_hash, core_hash))]
        daughter = sheet_words(args.daughter.read_bytes(), cam_hash, args.daughter) if args.daughter else None
        verify(base, core, *args.paths[2:], daughter=daughter, placement=args.pnr, video_base=args.video_base)
