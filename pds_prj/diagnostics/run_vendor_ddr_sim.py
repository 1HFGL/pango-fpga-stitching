"""Run the MES50HP supplier DDR3 AXI BIST with two x16 timing models."""
import argparse
import os
import re
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path


PROJECT = Path(__file__).resolve().parents[2]
IP_MEMBER = "MES50HP_v2/2_Demo/10_HDMI_DDR3_OV5640_test/source/rtl/DDR3_50H"
DEFAULT_MODELS = Path("C:/Library/PDS_2022.2-SP1-Lite/arch/vendor/pango/verilog/simulation")
MODELSIM = Path("C:/Library/modelsim/win64")
RESET_MONITOR = Path(__file__).with_name("mes50hp_phy_reset_monitor.vh")


def remove_private_stage(root, prefix):
    if (root.is_symlink() or root.is_junction() or not root.name.startswith(prefix)
            or root.resolve().parent != Path(tempfile.gettempdir()).resolve()):
        raise ValueError(f"Unexpected simulation stage: {root}")
    for path, dirs, files in os.walk(root, followlinks=False):
        for name in dirs + files:
            item = Path(path, name)
            if item.is_symlink() or item.is_junction():
                raise ValueError(f"Reparse point still present: {item}")
    shutil.rmtree(root)


def has_local_ddc_release(project):
    phy = project / "pds_prj/ip/DDR3_50H/DDR3_50H_ddrphy_top.v"
    return "`define MES50HP_LOCAL_DDC_RELEASE" in phy.read_text(encoding="utf-8")


SHARED_CLOCK = """wire ref50_global,shared_ioclk,shared_locked,phy_reset,phy_gate;
sys_clk_rst u_clock_source(.clk_50m(ref50_global),.sys_rst_n(resetn),.cam_l_pclk(ref50_global),.cam_r_pclk(ref50_global),
 .clk_ddr_ui_in(core_clk),.ddr_init_done(ddr_init_done),.phy_pll_reset(phy_reset),.phy_ioclk_gate(phy_gate),
 .shared_ioclk(shared_ioclk),.shared_locked(shared_locked),.clk_eth_tx(),.clk_eth_tx90(),.clk_ctrl(),.clk_vout(),.clk_ddr_ui(),
 .cam_l_xclk(),.cam_r_xclk(),.pll_locked(),.rst_ctrl_n(),.rst_vout_n(),.rst_ddr_n(),.rst_caml_n(),.rst_camr_n(),.cam_rst_n_sync(),.cam_pwdn_sync());
"""
MONITORS = """integer accepted_writes=0, returned_reads=0, known_reads=0, bist_failed=0;
always @(posedge u_ddr.core_clk) if (dfi_init_complete === 1'b1) begin
 if (u_ddr.axi_awvalid && u_ddr.axi_awready) accepted_writes=accepted_writes+1;
 if (u_ddr.axi_rvalid) begin
    returned_reads=returned_reads+1;
    if ((^u_ddr.axi_rdata)!==1'bx) known_reads=known_reads+1;
 end
 if (u_ddr.err_flag_led!==1'b0) bist_failed=1;
end
always @(negedge u_ddr.I_ipsxb_ddr_top.ddrphy_dqs_rst)
 $display("DQS_RELEASE ps=%0t gate=%b ioclk=%b",$time,u_ddr.I_ipsxb_ddr_top.ddrphy_ioclk_gate,u_ddr.I_ipsxb_ddr_top.ioclk);
always @(posedge u_ddr.I_ipsxb_ddr_top.u_ddrphy_top.ddrphy_dqs_training_rstn)
 $display("TRAIN_RELEASE ps=%0t gate=%b ioclk=%b",$time,u_ddr.I_ipsxb_ddr_top.ddrphy_ioclk_gate,u_ddr.I_ipsxb_ddr_top.ioclk);
initial
 $display("DDR_WAIT_COUNTS T200US=%0d T500US=%0d",u_ddr.I_ipsxb_ddr_top.T200US,u_ddr.I_ipsxb_ddr_top.T500US);
always begin
 #250000000;
 $display("DDR_STATUS ps=%0t reset_n=%b pll_locks=%b gate=%b dll_lock=%b init=%b",
     $time,u_ddr.resetn,u_ddr.I_ipsxb_ddr_top.pll_ioclk_lock,u_ddr.I_ipsxb_ddr_top.ddrphy_ioclk_gate,
     u_ddr.I_ipsxb_ddr_top.dll_lock,dfi_init_complete);
end
initial begin
 #(64'd5000000000);
 $display("DDR_VENDOR_TIMEOUT init=%b writes=%0d reads=%0d known=%0d err=%b",dfi_init_complete,accepted_writes,returned_reads,known_reads,bist_failed); $finish;
end
"""
CHECK_BIST = """wait(accepted_writes>=4 && returned_reads>=32);
repeat (8) @(posedge u_ddr.core_clk);
if (bist_failed || known_reads!=returned_reads) $display("DDR_VENDOR_FAIL writes=%0d reads=%0d known=%0d err=%0d",accepted_writes,returned_reads,known_reads,bist_failed);
else $display("DDR_VENDOR_PASS writes=%0d reads=%0d known=%0d",accepted_writes,returned_reads,known_reads);
$finish;"""

DLL_FREEZE_SIGNALS = """wire dll_reset = u_ddr.I_ipsxb_ddr_top.u_ddrphy_top.ddrphy_dll_rst;
wire freeze_input = u_ddr.I_ipsxb_ddr_top.u_ddrphy_top.dll_freeze;
wire freeze_output = u_ddr.I_ipsxb_ddr_top.u_ddrphy_top.dll_freeze_syn;
wire freeze_reset_n = u_ddr.I_ipsxb_ddr_top.u_ddrphy_top.u_dll_freeze_sync.rst_n;
"""
DLL_FREEZE_CHECK = """reg [1:0] expected_freeze;
integer dll_reset_assertions=0, freeze_samples=0, freeze_rises=0;
always @(posedge dll_reset or negedge dll_reset) begin
 #1;
 if (dll_reset === 1'b0 || dll_reset === 1'b1) begin
   if (freeze_reset_n !== !dll_reset) begin
     $display("DDR_VENDOR_FAIL DLL freeze reset connection at %t DLL_RST=%b sync.rst_n=%b",
              $time,dll_reset,freeze_reset_n);
     $finish;
   end
   if (dll_reset) dll_reset_assertions=dll_reset_assertions+1;
 end
end
always @(posedge u_ddr.core_clk or posedge dll_reset)
 if (dll_reset) expected_freeze<=2'b00; else expected_freeze<={expected_freeze[0],freeze_input};
always @(negedge u_ddr.core_clk) begin
 #1;
 if (expected_freeze[1] !== freeze_output) begin
   $display("DDR_VENDOR_FAIL DLL freeze data at %t expected=%b got=%b",$time,expected_freeze[1],freeze_output);
   $finish;
 end
 freeze_samples=freeze_samples+1;
end
always @(posedge freeze_output) freeze_rises=freeze_rises+1;
always @(posedge dfi_init_complete) begin
 if (freeze_samples<100 || dll_reset_assertions<1 ||
     ^{freeze_output,u_ddr.I_ipsxb_ddr_top.dll_lock}===1'bx) begin
   $display("DDR_VENDOR_FAIL incomplete freeze reset coverage"); $finish;
 end
 $display("DLL_RESET_CHECK samples=%0d assertions=%0d pwd_rises=%0d",
          freeze_samples,dll_reset_assertions,freeze_rises);
end
"""

DLL_FREEZE_EXERCISE = """// Apply the diagnostic stimulus after the normal supplier BIST.
@(negedge u_ddr.core_clk); #2;
if (dll_reset !== 1'b0 || freeze_input !== 1'b0 || freeze_output !== 1'b0) begin
 $display("DDR_VENDOR_FAIL unexpected starting DLL state"); $finish;
end
force u_ddr.I_ipsxb_ddr_top.u_ddrphy_top.dll_freeze = 1'b1;
@(posedge u_ddr.core_clk); #1;
if (freeze_output !== 1'b0) begin $display("DDR_VENDOR_FAIL premature DLL freeze"); $finish; end
@(posedge u_ddr.core_clk); #1;
if (freeze_output !== 1'b1) begin $display("DDR_VENDOR_FAIL missing DLL freeze"); $finish; end
force u_ddr.I_ipsxb_ddr_top.u_ddrphy_top.ddrphy_dll_rst = 1'b1;
#2;
if (freeze_reset_n !== 1'b0 || freeze_output !== 1'b0) begin
 $display("DDR_VENDOR_FAIL DLL reset failed to clear freeze asynchronously"); $finish;
end
release u_ddr.I_ipsxb_ddr_top.u_ddrphy_top.ddrphy_dll_rst;
release u_ddr.I_ipsxb_ddr_top.u_ddrphy_top.dll_freeze;
$display("DLL_FREEZE_EXERCISE complete latency=2 async_clear=1");
"""


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError(f"Expected one occurrence of {old[:70]!r} in supplier fixture")
    return text.replace(old, new)


def stage_ddr_sources(ip, vendor_plls, model_dir, timing, project):
    if not vendor_plls:
        for name in ("DDR3_50H.v", "DDR3_50H_ddrphy_top.v", "rtl/ddrphy/ipsxb_ddrphy_slice_top_v1_4.v",
                     "rtl/ipsxb_rst_sync_v1_1.v", "rtl/pll/ipsxb_ddrphy_pll_v1_0.v"):
            shutil.copy2(project / "pds_prj/ip/DDR3_50H" / name, ip / name)
    # The simulation primitives remain enabled; restore the hardware wait counts.
    if timing == "nominal":
        wrapper = ip / "DDR3_50H.v"
        text = wrapper.read_text(encoding="utf-8")
        for wait_us in (200, 500):
            count = f"({wait_us}*1000*1000 / DFI_CLK_PERIOD)"
            text = replace_once(text, count + " / 100;", count + ";")
        wrapper.write_text(text, encoding="utf-8")

    filelist = ip / "sim/modelsim/sim_file_list.f"
    lines = [] if vendor_plls else ["+incdir+../.."]
    for line in filelist.read_text(encoding="ascii").splitlines():
        if timing == "without-model-define" and line.strip() == "+define+SIMULATION":
            continue
        if re.match(r"^[A-Za-z]:/", line.strip()):
            primitive = model_dir / Path(line.strip()).name
            if not primitive.is_file():
                raise FileNotFoundError(primitive)
            line = primitive.as_posix()
        lines.append(line)
    filelist.write_text("\n".join(lines) + "\n", encoding="utf-8")


def stage_fixture(ip, vendor_plls, model_dir, timing, project, extra_monitors, exercise_dll_freeze=False,
                  warm_reset=None):
    stage_ddr_sources(ip, vendor_plls, model_dir, timing, project)
    if not vendor_plls:
        if has_local_ddc_release(project) and "DDC_PIN_CHECK" not in extra_monitors:
            monitor = RESET_MONITOR.read_text(encoding="utf-8")
            if warm_reset:
                # The native monitor accumulates observations. Apply its same
                # exact per-boot requirements at both calibration completions.
                first_counter = "always @(posedge raw_training_n)"
                monitor = replace_once(monitor, first_counter, "integer completed_trainings=0;\n"
                                       "always @(posedge dfi_init_complete) completed_trainings<=completed_trainings+1;\n"
                                       + first_counter)
                for count, per_boot in (("raw_dqs_releases",3),("local_dqs_releases",3),
                                        ("raw_training_releases",38),("local_training_releases",38),("measured",3)):
                    requirement = f"{count}!={per_boot}"
                    monitor = replace_once(monitor, requirement, requirement + "*(completed_trainings+1)")
            extra_monitors = monitor + "\n" + extra_monitors
        extra_monitors = DLL_FREEZE_CHECK + extra_monitors
        dut = ip / "example_design/rtl/test_ddr.v"
        text = dut.read_text(encoding="ascii")
        text = replace_once(text, "DDR3_50H  #", SHARED_CLOCK + "DDR3_50H  #")
        ports = (".ref50_global(ref50_global),.shared_ioclk(shared_ioclk),"
                 ".shared_locked(shared_locked),.phy_pll_reset(phy_reset),.phy_ioclk_gate(phy_gate),")
        text = replace_once(text, "I_ipsxb_ddr_top(", "I_ipsxb_ddr_top(" + ports)
        dut.write_text(text, encoding="utf-8")

    if warm_reset:
        extra_monitors += Path(__file__).with_name("mes50hp_warm_monitor.vh").read_text(encoding="utf-8")
        dut = ip / "example_design/rtl/test_ddr.v"
        text = dut.read_text(encoding="utf-8")
        start = text.index("I_ipsxb_ddr_top(")
        end = text.index(");", start)
        ports = text[start:end]
        for name, signal in (("axi_wdata", "axi_wdata ^ ddr_test_top_tb.epoch_mask"),
                             ("axi_rdata", "warm_read_data")):
            ports, count = re.subn(r"(\."+name+r"\s*\()\s*"+name+r"\s*\)", r"\g<1>"+signal+")", ports)
            if count != 1:
                raise ValueError(f"Missing unique native {name} connection")
        text = text[:start] + ports + text[end:]
        text = replace_once(text, "DDR3_50H  #", "wire [255:0] warm_read_data;\n"
                            "assign axi_rdata = warm_read_data ^ ddr_test_top_tb.epoch_mask;\nDDR3_50H  #")
        dut.write_text(text, encoding="utf-8")

    bench = ip / "example_design/bench/ddr3_tb/ddr_test_top_tb.v"
    text = bench.read_text(encoding="ascii")
    dumper = re.search(r"initial\s+begin\s+\$fsdbDumpfile.*?\bend\b", text, re.S)
    if not dumper:
        raise ValueError("Supplier FSDB dumper is missing")
    counters, body = (MONITORS + extra_monitors).split("\n", 1)
    text = text[:dumper.start()] + body + text[dumper.end():]
    if not vendor_plls:
        counters += "\n" + DLL_FREEZE_SIGNALS
    text = replace_once(text, "module ddr_test_top_tb;", "module ddr_test_top_tb;\n" + counters)
    bist = "run_warm_reset;" if warm_reset else CHECK_BIST
    if exercise_dll_freeze:
        bist = replace_once(bist, "\n$finish;", "\n" + DLL_FREEZE_EXERCISE + "$finish;")
    text = replace_once(text, "#100000000;\n$finish;", bist)
    bench.write_text(text, encoding="utf-8")


def run(args, *, project=None, extra_monitors=""):
    project = PROJECT if project is None else project
    exercise = getattr(args, "exercise_dll_freeze", False)
    if exercise and args.oem:
        raise ValueError("DLL freeze stimulus requires the project PHY wrapper")
    fault = getattr(args, "fault", None)
    if fault and (args.oem or not has_local_ddc_release(project)):
        raise ValueError("The local DDC fault controls require the MES50HP production PHY")
    if fault == "early-ioclk":
        extra_monitors += """
initial begin
    @(negedge ddc_reset[0]);
    #1000;
    force u_ddr.I_ipsxb_ddr_top.ioclk[1]=1'b1;
    #100;
    release u_ddr.I_ipsxb_ddr_top.ioclk[1];
end
"""
    warm_reset = getattr(args, "warm_reset", None)
    trfc_wave = getattr(args, "trfc_wave", None)
    if trfc_wave:
        if trfc_wave.suffix.lower() != ".vcd":
            raise ValueError("Use a .vcd file for the first-error trace")
        if not warm_reset or args.preserve_signals is False:
            raise ValueError("tRFC capture requires a warm reset and ModelSim signal visibility")
        extra_monitors += Path(__file__).with_name("mes50hp_trfc_wave.vh").read_text(encoding="ascii")
    if warm_reset and (fault or exercise or args.timing != "nominal"):
        raise ValueError("Warm reset uses the unmodified timing checks and nominal power-up waits")
    if not tempfile.gettempdir().isascii():
        raise ValueError(f"ModelSim requires an ASCII TEMP directory: {tempfile.gettempdir()}")
    root = Path(tempfile.mkdtemp(prefix="mes50hp_vendor_training_"))
    print(f"Native logs: {root}", flush=True)
    subprocess.run(["tar", "-xf", str(args.archive.resolve()), "-C", str(root), IP_MEMBER], check=True)
    ip = root / IP_MEMBER
    cwd = ip / "sim/modelsim"
    stage_fixture(ip, args.oem, args.model_dir.resolve(), args.timing, project, extra_monitors, exercise, warm_reset)
    if fault == "early-ca1":
        source = ip / "rtl/ddrphy/ipsxb_ddrphy_slice_top_v1_4.v"
        instance = "GTP_DFF_C ca1_training_release(.D(1'b1),.CLK(~release_gate),.C("
        text = replace_once(source.read_text(encoding="utf-8"), instance + "!release_meta)",
                            instance + "!ddrphy_dqs_training_rstn)")
        source.write_text(text, encoding="utf-8")
    junction = cwd / "design_rtl"
    subprocess.run(["cmd.exe", "/d", "/c", "mklink", "/J", "design_rtl", str(project / "rtl")],
                   cwd=cwd, check=True, stdout=subprocess.DEVNULL)

    def native(tool, arguments, log_name):
        log = root / log_name
        with log.open("wb") as out:
            proc = subprocess.run([str(MODELSIM / (tool + ".exe")), *arguments], cwd=cwd,
                                  stdout=out, stderr=subprocess.STDOUT)
        if proc.returncode:
            raise RuntimeError(f"{tool} exited {proc.returncode}; see {log}")
        return log.read_text(encoding="utf-8", errors="replace")

    saved_evidence = None
    try:
        if not junction.is_junction() or junction.resolve() != (project / "rtl").resolve():
            raise ValueError(f"Unexpected RTL junction: {junction}")
        native("vlib", ["work"], "library.log")
        compiled = native("vlog", ["-work", "work", "-vlog01compat", "-pedanticerrors", "-lint",
                          "+incdir+design_rtl/include", "design_rtl/common/stitch_primitives.v",
                          "design_rtl/clk_rst/sys_clk_rst.v"], "design.log")
        if "Errors: 0, Warnings: 0" not in compiled:
            raise ValueError("Strict project compilation failed")
        native("vlog", ["-sv", "-work", "work", "-mfcu", "-f", "sim_file_list.f", "-y",
                         args.model_dir.resolve().as_posix(), "+libext+.v",
                         "+incdir+../../example_design/bench/mem/"], "vendor_compile.log")
        (cwd / "bist.do").write_text("onerror {quit -code 1}\nrun -all\nquit -f\n", encoding="ascii")
        keep_signals = (args.oem or bool(trfc_wave)) if args.preserve_signals is None else args.preserve_signals
        visibility = ["-voptargs=+acc"] if keep_signals else []
        if warm_reset == "read":
            visibility.append("+WARM_READ")
        log = native("vsim", ["-c", "-t", "1ps", "-onfinish", "stop", *visibility,
                              "work.ddr_test_top_tb", "-do", "bist.do"], "vendor_run.log")
        if trfc_wave:
            from trfc_wave import save_first_window
            trfc_wave.parent.mkdir(parents=True, exist_ok=True)
            errors = save_first_window(cwd / "trfc_raw.vcd", trfc_wave, log, 2)
            with zipfile.ZipFile(trfc_wave.with_suffix(".zip"), "w", zipfile.ZIP_DEFLATED) as evidence:
                for name in ("library.log", "design.log", "vendor_compile.log", "vendor_run.log"):
                    evidence.write(root / name, name)
                evidence.write(cwd / "bist.do", "bist.do")
            saved_evidence = trfc_wave.with_suffix(".zip")
            (cwd / "trfc_raw.vcd").unlink()
            print(f"First tRFC waveform: {trfc_wave}; vendor events: {errors}", flush=True)
        marker = "dfi_init_complete is high now!"
        verdict = re.search(r"DDR_VENDOR_PASS writes=\d+ reads=\d+ known=\d+", log)
        expected = (200, 500) if args.timing == "accelerated" else (20000, 50000)
        counts = re.search(r"DDR_WAIT_COUNTS T200US=(\d+) T500US=(\d+)", log)
        if not counts or tuple(map(int, counts.groups())) != expected:
            raise ValueError("The simulated controller does not use the selected DDR power-up wait counts")
        if not verdict or marker not in log or re.search(r"DDR_VENDOR_(FAIL|TIMEOUT)|\*\* (?:Error|Fatal)\b", log):
            raise ValueError(f"DDR calibration or AXI BIST failed; see {root / 'vendor_run.log'}")
        if not args.oem and "DLL_RESET_CHECK samples=" not in log:
            raise ValueError("Missing DLL freeze reset coverage")
        if not args.oem and has_local_ddc_release(project):
            if "DDC_PIN_CHECK groups=8 gated_banks=3 dqs=3 training=38" not in log or {
                int(i) for i in re.findall(r"REF_UI_RESET_CHECK index=(\d+)", log)
            } != {0, 1, 2}:
                raise ValueError("Missing routed DDC pin or controller reset coverage")
            if set(re.findall(r"DDC_QUIET_CHECK bank=([0-2]) restarts=3\b", log)) != {"0", "1", "2"}:
                raise ValueError("Missing gated I/O clock restart measurements")
        if exercise and "DLL_FREEZE_EXERCISE complete latency=2 async_clear=1" not in log:
            raise ValueError("Missing post-BIST DLL freeze stimulus coverage")
        if warm_reset:
            from check_warm_reset import audit
            print("WARM_AUDIT", audit(log, warm_reset), flush=True)
        before, after = log.split(marker, maxsplit=1)
        mem = r"\.mem_core[^\n]*\b(?:WARNING|ERROR|FATAL)\b"
        if re.search(mem, after) or re.search(r"\.mem_core[^\n]*\b(?:ERROR|FATAL)\b", before):
            raise ValueError(f"DDR3 memory model error; see {saved_evidence or root / 'vendor_run.log'}")
        print(verdict[0], f"pre-calibration memory warnings={len(re.findall(mem, before))}", flush=True)
    finally:
        if junction.is_junction():
            subprocess.run(["cmd.exe", "/d", "/c", "rmdir", "design_rtl"], cwd=cwd, check=True)
        work = cwd / "work"
        if work.is_dir():
            if work.is_junction() or work.is_symlink() or work.resolve() != cwd.resolve() / "work":
                raise ValueError(f"Unexpected ModelSim library: {work}")
            # A fatal vsim exit can leave its optimization lock in this private
            # library. The synchronous native call has returned before cleanup.
            (work / "_opt__lock").unlink(missing_ok=True)
            native("vdel", ["-lib", "work", "-all"], "cleanup.log")
            if work.exists():
                raise RuntimeError(f"ModelSim did not remove its temporary library: {work}")
        for name in ("transcript", "vsim.wlf"):
            (cwd / name).unlink(missing_ok=True)
        if saved_evidence:
            remove_private_stage(root, "mes50hp_vendor_training_")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, default=PROJECT / "MES50HP_v2.rar")
    parser.add_argument("--model-dir", type=Path, default=DEFAULT_MODELS)
    parser.add_argument("--oem", action="store_true", help="Use both original DDR PHY PLLs")
    parser.add_argument("--warm-reset", choices=("read", "write"),
                        help="Interrupt native traffic, retrain, and check fresh data and physical DDR commands")
    parser.add_argument("--trfc-wave", type=Path, metavar="FILE.vcd",
                        help="Save a checked 1 ps VCD around the first warm tRFC error and the native logs; retain strict exit status")
    parser.add_argument("--exercise-dll-freeze", action="store_true",
                        help="Drive freeze and asynchronously reset it after checking the supplier BIST")
    parser.add_argument("--fault", choices=("early-ca1", "early-ioclk"),
                        help="Inject a one-cycle-early CA1 release or a premature I/O clock edge in the temporary model")
    parser.add_argument("--timing", choices=("nominal", "accelerated", "without-model-define"), default="nominal",
                        help="Use real 200/500 us waits, original demo waits, or remove the supplier model macro")
    parser.add_argument("--preserve-signals", action=argparse.BooleanOptionalAction, default=None,
                        help="Enable ModelSim signal visibility during optimization (default for the two original DDR PLLs)")
    run(parser.parse_args())
