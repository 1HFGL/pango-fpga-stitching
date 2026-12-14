"""Offline source, clock-tree and workspace checks for the MES50HP build."""
import argparse
import csv
import os
import re
import stat
from fractions import Fraction
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
IP = ROOT / "pds_prj/ip/DDR3_50H"
LEXICAL = re.compile(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"', re.S)


def code(path):
    source = path.read_text(encoding="utf-8-sig")
    return LEXICAL.sub(lambda m: " " + "\n" * m[0].count("\n"), source)


def require(condition, message):
    if not condition:
        raise SystemExit("Static check failed: " + message)


def check_clean(working_copy=False):
    for directory, subdirs, names in os.walk(ROOT, followlinks=False):
        parent = Path(directory)
        subdirs[:] = [d for d in subdirs if d != ".git" and
                      not getattr((parent/d).lstat(), "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT]
        if working_copy:
            subdirs[:] = [d for d in subdirs if d != "__pycache__" and
                          not (parent/d/"pyvenv.cfg").is_file()]
        for entry in subdirs + names:
            require(entry.lower() not in {"work", "hardware", "transcript", "__pycache__", "modelsim.ini"} and
                    Path(entry).suffix.lower() not in {".hex", ".ppm", ".wlf", ".pyc"},
                    str((parent/entry).relative_to(ROOT)))


def check_board_pins(sources):
    project = ROOT / "pds_prj"
    board = sources[ROOT / "rtl/board/mes50hp_board_top.v"].split(");", 1)[0]
    ports = set()
    declarations = r"\b(?:input|output|inout)\s+(?:wire|reg)\s*(?:\[(\d+):0\])?\s*([\w\s,]+?)(?=,\s*(?:input|output|inout)\b|\s*$)"
    for width, names in re.findall(declarations, board):
        for name in re.findall(r"\w+", names):
            ports.update([f"{name}[{i}]" for i in range(int(width)+1)] if width else [name])
    with (project / "reports/board_pin_audit.csv").open(encoding="utf-8", newline="") as stream:
        audit = {row["port"]: row for row in csv.DictReader(stream)}
    require(ports == set(audit) and len(ports) == 149, "physical ports vs MES-HDMI-BASE V1.1 schematic")
    fdc = (project / "constraints/mes50hp_pins.fdc").read_text(encoding="utf-8")
    for attr, field in (("LOC","ball"), ("VCCIO","bank_voltage_V"), ("STANDARD","io_standard")):
        pairs = re.findall(r"define_attribute \{p:([^}]+)\} \{PAP_IO_"+attr+r"\} \{([^}]+)\}", fdc)
        require(len(pairs) == len(ports) and dict(pairs) == {k:v[field] for k,v in audit.items()},
                "physical pad attributes " + attr)
    require(len({v["ball"] for v in audit.values()}) == len(ports), "duplicate MES-HDMI-BASE V1.1 ball")
    print(f"MES-HDMI-BASE V1.1 pin audit: {len(ports)} physical bits, balls, I/O standards and bank voltages match")


def check_clocks(sources, ip_files):
    board = re.sub(r"\s+", "", sources[ROOT/"rtl/board/mes50hp_board_top.v"])
    wrapper = code(IP/"DDR3_50H.v")
    compact_phy = re.sub(r"\s+", "", wrapper)
    require("DDR3_50Hphy(.ref_clk(clk_50m)," in board and ".ddrphy_clkin(clk_ddr_ui_in)" in board,
            "DDR3 reference must be the board pin and the core must use the native UI clock")
    require("GTP_CLKBUFG" in compact_phy and ".CLKIN(ref_clk)" in compact_phy and
            "assignref50_global=pll_clkin;" in compact_phy and ".clk_50m(ref50_global)" in board,
            "the two PHY PLLs must share the buffered oscillator")
    header = wrapper[:wrapper.index(");")]
    pads = set(re.findall(r"\bmem_\w+\b", header))
    ports = board.split(");", 1)[0]
    require(len(pads) == 15 and all(name in ports and f".{name}({name})" in board for name in pads),
            "missing physical DDR3 port")
    for src, dst in (("shared_ioclk", "ddrphy_ioclk_source[1]"), ("shared_locked", "pll_ioclk_lock[1]"),
                     ("ddrphy_ioclk_gate", "phy_ioclk_gate"), ("ddrphy_pll_rst", "phy_pll_reset")):
        pin = src if src.startswith("shared") else dst
        require(f"assign{dst}={src};" in compact_phy and f".{pin}({pin})" in board,
                "native DDR3 gate, reset or regional clock disconnected")
    sysclk = sources[ROOT/"rtl/clk_rst/sys_clk_rst.v"]
    require(re.search(r"assign\s+clk_ddr_ui\s*=\s*clk_ddr_ui_in\s*;", sysclk), "duplicate UI clock")
    design = "\n".join(sources.values())
    bindings = re.findall(r"(?m)^\s*stitch_pll\s*#\(([^)]*)\)\s*(\w+)\s*\(([^)]*)\)", design)
    pll_owners = [p for p in ip_files if p.suffix == ".v" and re.search(r"(?m)^\s*GTP_PLL(?:_E\d+)?\s*#", code(p))]
    require(pll_owners == [IP/"rtl/pll/ipsxb_ddrphy_pll_v1_0.v"], "unaccounted open IP PLL primitive")
    native_count = len(re.findall(r"(?m)^\s*ipsxb_ddrphy_pll_v1_0\s*#", wrapper))
    require(native_count == 1 and len(bindings) == 3 and
            len(re.findall(r"(?m)^\s*GTP_PLL(?:_E\d+)?\s*#", design)) == 1, "whole-design PLL census")
    roots = {"clk_50m": (Fraction(50), 0)}
    configs = {}
    for args, name, nets in bindings:
        # The lexical pass blanks the gate's string literal; the first six fields are numeric.
        fields = args.split(",")
        ref, idiv, fb, out0, out1, out2 = (int(n) for n in fields[:6])
        net = [s.strip() for s in nets.split(",")]
        source = roots.get(net[0])
        require(source and source[0] == ref, f"{name} reference does not match its source")
        pfd = Fraction(ref, idiv)
        vco = pfd * fb
        outputs = [vco/n for n in (out0, out1, out2)]
        require(pfd >= 10 and 600 <= vco <= 1250 and source[1] <= 1, f"{name} outside clock limits")
        for pin, rate in zip(net[3:6], outputs):
            if pin:
                roots[pin] = (rate, source[1]+1)
        if name == "master_pll":
            shared_io_phase = int(fields[8])
            require(re.search(r"GTP_CLKBUFG\s+xclk_global\s*\(\s*\.CLKIN\(raw24\),\s*\.CLKOUT\(xclk\)", sysclk),
                    "missing global buffer between camera and video PLLs")
            roots["xclk"] = roots["raw24"]
        configs[name] = (pfd, vco)
    for pin, rate in {"clk_ctrl": 50, "xclk": 24, "clk_vout": Fraction(246,5), "clk_eth_tx": 125,
                      "clk_eth_tx90": 125, "shared_ioclk": 400}.items():
        require(roots.get(pin, (None,))[0] == rate, f"{pin} output frequency")
    # Accelerated benches override both frequencies. Check the hardware
    # defaults and the actual signal connections against the decoded PLL.
    core = re.sub(r"\s+", "", sources[ROOT/"rtl/top_dual_stitch.v"])
    for signal, clock in (("ONE_SEC_CYC", "clk_ctrl"), ("VOUT_SEC_CYC", "clk_vout")):
        param = re.search(r"parameterinteger" + signal + r"=([\d_]+)", board)
        require(param and int(param[1]) == roots[clock][0] * 1_000_000 and
                f".{signal}({signal})" in board, f"{signal} must track {clock}")
    require(".SEC_CYC(VOUT_SEC_CYC)" in core and ".VOUT_FREQ(VOUT_SEC_CYC)" in core,
            "monitor and video button deadlines must use the pixel clock")
    native = {k:int(v) for k,v in re.findall(r"\blocalparam\s+PLL_(IDIV|FDIV|ODIV0|ODIV1)\s*=\s*(\d+)\s*;", wrapper)}
    pfd = Fraction(50,native["IDIV"])
    vco = pfd*native["FDIV"]
    require((pfd,vco) == configs["master_pll"] and vco/native["ODIV0"] == 400 and vco/native["ODIV1"] == 100,
            "native PHY PLL alignment")
    phase_codes = dict(re.findall(r"localparam integer STATIC_PHASE([01])\s*=\s*(\d+);", code(pll_owners[0])))
    require(phase_codes == {"0": str(shared_io_phase), "1": str(shared_io_phase)},
            "shared and native PHY PLL phase codes differ")
    phase_ns = Fraction(1000, 8) * (shared_io_phase - 16) / vco
    timing = (ROOT/"pds_prj/constraints/mes50hp_timing_template.fdc").read_text(encoding="utf-8-sig")
    for clock, period in (("clk_ddr_ui", 10), ("ddr_gate_clk", 10), ("ddr_ioclk0", Fraction(5, 2)),
                          ("ddr_ioclk1", Fraction(5, 2)), ("ddr_ioclk2", Fraction(5, 2))):
        edges = re.findall(r"^create_generated_clock -name \{" + clock +
                           r"\} [^\n]*-edges \{1 2 3\} -edge_shift \{([^}]+)\}", timing, re.M)
        require(len(edges) == 1, f"{clock} rising/falling edges missing from FDC")
        shifts = [Fraction(value) for value in edges[0].split()]
        expected = [phase_ns + edge * (Fraction(period, 2) - 10) for edge in range(3)]
        require(len(shifts) == 3 and all(abs(a-b) <= Fraction(1, 2000) for a,b in zip(shifts, expected)),
                f"{clock} FDC does not match physical PLL phase and divided clock")
    require(re.search(r'\.DIV_FACTOR\s*\(\s*"4"\s*\)', (IP/"DDR3_50H.v").read_text(encoding="utf-8-sig")), "PHY UI divider")
    print(f"Clock tree: PLL={native_count+len(bindings)} cascade_hops={max(d for _,d in roots.values())-1} "
          f"PFD_MHz=" + ",".join(str(int(x[0])) for x in [(pfd,vco), *configs.values()]) +
          " VCO_MHz=" + ",".join(str(int(x[1])) for x in [(pfd,vco), *configs.values()]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--working-copy", action="store_true",
                        help="Allow local Python environments and interpreter caches during on-site rebuilds")
    check_clean(parser.parse_args().working_copy)
    sources = {p:code(p) for p in sorted((ROOT/"rtl").rglob("*.v"))}
    for path, source in sources.items():
        # localparam expressions (including those in generate loops) are required
        # by Verilog elaboration to be constant. Check all other generate bodies.
        clean = re.sub(r"(?m)^\s*\x60timescale[^\n]*", "", source)
        clean = re.sub(r"\blocalparam\b[^;]*;", lambda m: "\n"*m[0].count("\n"), clean)
        operator = re.search(r"[/%]", clean)
        require(not operator, f"runtime division or remainder in {path.relative_to(ROOT)}" +
                (f" near line {clean.count(chr(10),0,operator.start())+1}" if operator else ""))
    manifest = (ROOT/"sim/filelist.f").read_text(encoding="utf-8-sig")
    listed = [(ROOT/"sim"/s).resolve() for s in manifest.splitlines() if s.startswith("../rtl/") and s.endswith(".v")]
    project = (ROOT/"pds_prj/mes50hp_stitch.pds").read_text(encoding="utf-8-sig")
    pds_files = [(ROOT/"pds_prj"/s).resolve() for s in re.findall(r'\(_file "(\.\./rtl/[^"]+\.v)"',project)]
    require(len(sources) == len(listed) == len(pds_files) and set(sources) == set(listed) == set(pds_files),
            "all RTL must appear exactly once in ModelSim and PDS")
    sim_sources = re.findall(r'\(_file "(\.\./sim/[^"]+\.v)"', project)
    require("../sim/tb_auto_calib.v" in sim_sources and
            all((ROOT / "pds_prj" / entry).is_file() for entry in sim_sources) and
            "tb_auto_calib.v" in manifest.splitlines(), "online calibration simulation sources")
    top = re.findall(r'\(_file "[^"]+" \+ "([^"]+)"', project)
    require(top == ["mes50hp_board_top"], "PDS board root")
    ip_files = [ROOT/"pds_prj"/s for s in re.findall(r'\(_ip_source_item "([^"]+)"',project)]
    require(ip_files and all(p.is_file() for p in ip_files), "incomplete vendor IP manifest")
    check_board_pins(sources)
    check_clocks(sources, ip_files)
    print(f"STATIC PASS rtl={len(sources)} runtime_divmod=0 ddr_ref=clk_50m ddr_pads=15 "
          "root=mes50hp_board_top artifacts=0")


if __name__ == "__main__":
    main()
