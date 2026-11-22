"""Replay MES50HP PHY reset-release experiments in private copies of the board project."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
from zipfile import ZipFile

import run_vendor_ddr_sim as vendor


ROOT = Path(__file__).resolve().parents[2]
FULL_PDS = Path("C:/Library/PDS_2021.4-SP1.2-win64/PDS_2021.4-SP1.2-win64/PDS_2021.4-SP1.2/bin")
PHY_WRAPPER = Path("ip/DDR3_50H/DDR3_50H_ddrphy_top.v")
ROUTED_TRIALS = ("local_training", "interlocked_dqs", "conditioned_training", "conditioned_dqs")


def restore_previous_inputs(project):
    archive_path = ROOT / "pds_prj/reports/board/ddr_reset/local_release/previous_production.zip"
    paths = (PHY_WRAPPER, Path("ip/DDR3_50H/DDR3_50H.v"), Path("ip/DDR3_50H/rtl/ipsxb_rst_sync_v1_1.v"),
             Path("ip/DDR3_50H/rtl/ddrphy/ipsxb_ddrphy_slice_top_v1_4.v"),
             Path("constraints/mes50hp_timing_template.fdc"))
    with ZipFile(archive_path) as archive:
        hashes = json.loads(archive.read("input_sha256.json"))
        for path in paths:
            data = archive.read("inputs/" + path.as_posix())
            if hashlib.sha256(data).hexdigest() != hashes[path.as_posix()]:
                raise ValueError(f"Historical input checksum mismatch: {path}")
            (project / path).write_bytes(data)


def load_routed_trial(project, variant):
    """Replay the physical input files and ModelSim scoreboard used for an archived trial."""
    evidence = ROOT / "pds_prj/reports/board/ddr_reset/local_release/native.zip"
    files = (PHY_WRAPPER, Path("ip/DDR3_50H/rtl/ddrphy/ipsxb_ddrphy_slice_top_v1_4.v"),
             Path("constraints/mes50hp_timing_template.fdc"))
    with ZipFile(evidence) as archive:
        metadata = json.loads(archive.read("runs.json"))[variant]
        for path in files:
            content = archive.read(f"{variant}/inputs/{path.as_posix()}")
            if hashlib.sha256(content).hexdigest() != metadata["input_sha256"][path.as_posix()]:
                raise ValueError(f"Archived PDS input checksum mismatch: {path}")
            (project / path).write_bytes(content)
        bench = archive.read(variant + "/monitor.vh")
        if hashlib.sha256(bench).hexdigest() != metadata["monitor_sha256"]:
            raise ValueError(f"Archived ModelSim monitor checksum mismatch: {variant}")
        return bench.decode("utf-8")


def modify_slice(text, mode):
    dqs, training = "ddrphy_dqs_rst", "ddrphy_dqs_training_rstn"
    if mode == "baseline":
        return text, "ddrphy_slice_top." + dqs, "ddrphy_slice_top." + training
    anchor = "ipsxb_ddrphy_training_ctrl_v1_0 ddrphy_training_ctrl"
    if "GTP_CLKBUFG slice_dqs_buffer" in text:
        start = text.index("wire slice_dqs_reset;")
        text = text[:start] + text[text.index(anchor, start):]
        for signal, source in ((dqs, "slice_dqs_reset"), (training, "slice_train_pipe[1]")):
            text, count = re.subn(r"(\." + signal + r"\s*\()\s*" + re.escape(source) + r"\s*\)",
                                  lambda m: m[1] + signal + ")", text)
            if count != 1:
                raise ValueError(f"Missing production slice input {signal}")
    edge = "posedge" if mode == "gate_pos" else "negedge"
    clock = "ddrphy_ioclk[0]" if mode == "io_neg" else "ioclk_gate_clk"
    training_clock = "ddrphy_clkin" if mode == "split_ui" else clock
    registers = f"""// Experimental two-flop reset release at the data-slice boundary.
reg [1:0] slice_dqs_pipe, slice_train_pipe;
always @({edge} {clock} or posedge ddrphy_dqs_rst)
    if (ddrphy_dqs_rst) slice_dqs_pipe <= 2'b11;
    else slice_dqs_pipe <= {{slice_dqs_pipe[0],1'b0}};
always @({edge} {training_clock} or negedge ddrphy_dqs_training_rstn)
    if (!ddrphy_dqs_training_rstn) slice_train_pipe <= 2'b00;
    else slice_train_pipe <= {{slice_train_pipe[0],1'b1}};
"""
    text = vendor.replace_once(text, anchor, registers + "\n" + anchor)
    front, body = text.split(") ddrphy_slice_top(", maxsplit=1)
    for signal, value in ((dqs, "slice_dqs_pipe[1]"), (training, "slice_train_pipe[1]")):
        pattern = r"(\." + signal + r"\s*\()\s*" + signal + r"\s*(\))"
        body, count = re.subn(pattern, lambda m: m[1] + value + m[2], body, count=1)
        if count != 1:
            raise ValueError(f"Missing data-slice connection {signal}")
    return front + ") ddrphy_slice_top(" + body, "slice_dqs_pipe[1]", "slice_train_pipe[1]"


def reset_monitor(dqs, training):
    top = "u_ddr.I_ipsxb_ddr_top"
    phy = top + ".u_ddrphy_top"
    monitor = """wire [3:0] trace_clocks={u_ddr.core_clk,u_ddr.I_ipsxb_ddr_top.ioclk};
genvar trace_lane;
generate for (trace_lane=0;trace_lane<4;trace_lane=trace_lane+1) begin: reset_trace
 time before_pos=0,before_neg=0;
 always @(posedge trace_clocks[trace_lane]) before_pos=$time;
 always @(negedge trace_clocks[trace_lane]) before_neg=$time;
"""
    for name, release, signal in (("dqs", "negedge", dqs), ("training", "posedge", training)):
        for edge, prior in (("posedge", "before_pos"), ("negedge", "before_neg")):
            monitor += f"""time t_{name}_{edge};
 always @({release} {phy}.{signal}) begin
  t_{name}_{edge}=$time;
  $display("RESET_PRE {name} {edge} %0d %0d %0d gate=%b reads=%h writes=%h",trace_lane,$time,{prior},{top}.ddrphy_ioclk_gate,{phy}.read_cmd,{phy}.phy_wrdata_en);
  @({edge} trace_clocks[trace_lane]);
  $display("RESET_POST {name} {edge} %0d %0d %0d",trace_lane,t_{name}_{edge},$time);
 end
"""
    return monitor + "end endgenerate\n"


def check_production_release():
    phy = "u_ddr.I_ipsxb_ddr_top.u_ddrphy_top"
    return f"""wire slice_rst={phy}.ddrphy_slice_top.ddrphy_dqs_rst;
wire slice_train_n={phy}.ddrphy_slice_top.ddrphy_dqs_training_rstn;
wire raw_train_n={phy}.ddrphy_dqs_training_rstn;
reg [1:0] train_expected;
integer dqs_releases=0, raw_releases=0, slice_releases=0, checked_gate_cycles=0;
always @(negedge {phy}.ioclk_gate_clk or negedge raw_train_n)
 if (!raw_train_n) train_expected<=2'b00; else train_expected<={{train_expected[0],1'b1}};
always @(posedge {phy}.ioclk_gate_clk or negedge raw_train_n) begin
 #1;
 if (slice_train_n !== train_expected[1]) begin $display("DDR_VENDOR_FAIL training reset phase"); $finish; end
 checked_gate_cycles=checked_gate_cycles+1;
end
always @({phy}.ddrphy_dqs_rst) begin
 #1;
 if (slice_rst !== {phy}.ddrphy_dqs_rst) begin $display("DDR_VENDOR_FAIL DQS buffer level"); $finish; end
end
always @(negedge slice_rst) begin
 dqs_releases=dqs_releases+1;
 if (u_ddr.I_ipsxb_ddr_top.ddrphy_ioclk_gate !== 1'b1 ||
     u_ddr.I_ipsxb_ddr_top.ioclk !== 3'b000) begin $display("DDR_VENDOR_FAIL DQS gate overlap"); $finish; end
end
always @(posedge raw_train_n) raw_releases=raw_releases+1;
always @(posedge slice_train_n) slice_releases=slice_releases+1;
always @(posedge dfi_init_complete) begin
 if (dqs_releases!=3 || raw_releases!=38 || slice_releases!=raw_releases || checked_gate_cycles<100) begin
  $display("DDR_VENDOR_FAIL reset release counts dqs=%d raw=%d slice=%d",dqs_releases,raw_releases,slice_releases);
  $finish;
 end
 $display("SLICE_RESET_CHECK dqs=%0d training=%0d gate_cycles=%0d",dqs_releases,slice_releases,checked_gate_cycles);
end
"""


def main(args):
    routed_trial = args.variant in ROUTED_TRIALS
    if routed_trial and getattr(args, "supplier_phy", False):
        raise ValueError("This trial requires the archived local-release PHY wrapper")
    stage = Path(tempfile.mkdtemp(prefix="mes50hp_release_" + args.variant + "_"))
    if not str(stage).isascii():
        raise ValueError(f"Select an ASCII TEMP directory for PDS and ModelSim: {stage}")
    print(f"Project copy: {stage}", flush=True)
    project = stage / "pds_prj"
    project.mkdir()
    shutil.copytree(ROOT / "rtl", stage / "rtl")
    for directory in ("ip", "constraints"):
        shutil.copytree(ROOT / "pds_prj" / directory, project / directory)
    for filename in ("mes50hp_stitch.pds", "stitch_params.vh"):
        shutil.copy2(ROOT / "pds_prj" / filename, project / filename)
    if args.variant != "baseline" or getattr(args, "supplier_phy", False):
        restore_previous_inputs(project)
    if routed_trial:
        monitor = load_routed_trial(project, args.variant)
    if args.pins:
        shutil.copy2(args.pins, project / "constraints/mes50hp_pins.fdc")
    if getattr(args, "timing_fdc", None):
        shutil.copy2(args.timing_fdc, project / "constraints/mes50hp_timing_template.fdc")
    phy = project / PHY_WRAPPER
    if getattr(args, "supplier_phy", False):
        raw = subprocess.check_output(["tar", "-xOf", str(args.kit.resolve()),
                                       vendor.IP_MEMBER + "/" + PHY_WRAPPER.name])
        if hashlib.sha256(raw).hexdigest() != "d1f0d0a75419fa4c6386aad3f8cf063c9f39bbf863b35e91b298a4ebda3bbd1f":
            raise ValueError("Unexpected supplier PHY revision")
        phy.write_bytes(raw)
    if not routed_trial:
        original = phy.read_text(encoding="utf-8")
        modified, dqs, training = modify_slice(original, args.variant)
        if modified != original:
            phy.write_text(modified, encoding="utf-8")
        if args.variant == "baseline" and vendor.has_local_ddc_release(stage):
            dqs, training = "ddrphy_slice_top.local_dqs[0]", "ddrphy_slice_top.local_training[0]"
        monitor = reset_monitor(dqs, training)
        if args.variant == "baseline" and "GTP_CLKBUFG slice_dqs_buffer" in modified:
            monitor += check_production_release()
    if args.action == "sim":
        opts = argparse.Namespace(archive=args.kit, oem=False, model_dir=vendor.DEFAULT_MODELS,
                                  timing=args.timing, preserve_signals=False)
        vendor.run(opts, project=stage, extra_monitors=monitor)
        return 0
    with (stage / "shell.log").open("wb") as log:
        result = subprocess.run([str(args.pds_bin / "pds_shell.exe"), "-project", "mes50hp_stitch.pds",
                                 "-run", "report_timing"], cwd=project, stdout=log, stderr=subprocess.STDOUT)
    report = project / "report_timing/mes50hp_board_top.rtr"
    if result.returncode or not report.exists():
        errors = [s for s in (stage / "shell.log").read_text(errors="replace").splitlines() if s.startswith("E:")]
        print("\n".join(errors[-5:]))
        return 1
    status = re.search(r"Design Summary : (.+)", report.read_text(errors="replace"))[1].strip()
    print(status, report)
    return 0 if status == "All Constraints Met." else 2


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("variant", choices=("baseline", "gate_pos", "gate_neg", "io_neg", "split_ui", *ROUTED_TRIALS))
    parser.add_argument("action", choices=("sim", "pnr"))
    parser.add_argument("--pins", type=Path, help="Optional archived pin FDC for exact reproduction")
    parser.add_argument("--timing-fdc", type=Path, help="Optional archived clock and placement FDC")
    parser.add_argument("--supplier-phy", action="store_true", help="Start from the original MES50HP data-slice wrapper")
    parser.add_argument("--pds-bin", type=Path, default=FULL_PDS)
    parser.add_argument("--kit", type=Path, default=ROOT / "MES50HP_v2.rar")
    parser.add_argument("--timing", choices=("accelerated", "nominal"), default="nominal")
    raise SystemExit(main(parser.parse_args()))
