"""Check production DVP-to-frame-prefetch data through the MES50HP DDR3 PHY."""
import argparse
import hashlib
import re
import subprocess
import tempfile
import zipfile
from pathlib import Path

from check_frame_hub_dq import audit
from run_vendor_ddr_sim import DEFAULT_MODELS, IP_MEMBER, MODELSIM, PROJECT, remove_private_stage, stage_ddr_sources


SOURCES = ("rtl/common/stitch_primitives.v", "rtl/clk_rst/sys_clk_rst.v",
           "rtl/capture/dvp_rx_channel.v", "rtl/ddr3_hub/ddr3_frame_hub.v",
           "pds_prj/diagnostics/tb_frame_hub_native.v")


def verdict(log, backend, flip_read_bit, mask_row_bit, row_sweep=False, alias_row=False):
    if re.search(r"\*\* (?:Error|Fatal):", log):
        raise ValueError("ModelSim reported an error")
    warnings = [line for line in log.splitlines() if "** Warning:" in line]
    # The unmodified board BIST exhibits these same 17 protected-port messages.
    vendor_width = "ipsxb_mcdq_dcp_back_ctrl_v1_2.vp(23): (vopt-2241) Connection width does not match width of port '<protected>'"
    if (backend == "behavioral" and warnings) or len(warnings) > 17 or any(vendor_width not in w for w in warnings):
        raise ValueError(f"Unexpected ModelSim warning: {warnings}")
    failed = re.findall(r"FH_FAIL [^\r\n]+", log)
    if mask_row_bit:
        expected = "FH_FAIL map slot=0 row=256 word=0 expected=0080000 got=0000000"
        if failed != [expected] or "FH_READY ps=" in log or "FH_PASS " in log:
            raise ValueError(f"Missing first address alias at row 256: {failed}")
        return 1, expected
    full_map = "FH_MAP slots=6 rows_per_slot=480 words64=460800 bursts64=5760 bursts32=2880 last_word=14efcf8"
    if row_sweep:
        if log.count(f"FH_SWEEP rows=480 columns=16 line_clocks=96 alias={int(alias_row)}") != 1:
            raise ValueError("Incorrect row-sweep geometry or fault selection")
    elif log.lower().count(full_map.lower()) != 1:
        raise ValueError("Incomplete VGA address or burst coverage")
    ready = re.search(r"FH_READY ps=(\d+)", log)
    calibration = re.search(r"FH_CALIBRATED ps=(\d+)", log)
    if not ready or not calibration or calibration.start() >= ready.start():
        raise ValueError("Missing application startup")
    if backend == "native":
        messages = r"\.mem_core[^\n]*?\b(?:WARN(?:ING)?|ERROR|FATAL):"
        if ("FH_WAITS cycles_200us=20000 cycles_500us=50000" not in log
                or re.search(r"\.mem_core[^\n]*?\b(?:ERROR|FATAL):", log)
                or re.search(messages, log[calibration.start():])):
            raise ValueError("Native power-up waits or DDR3 timing checker failed")
    if alias_row:
        mismatch = re.search(r"FH_FAIL pixel eye=([01]) tag=1 row=0 col=0 expected=([\da-fA-F]{4}) got=([\da-fA-F]{4}) reported=0,0 done=0", log)
        if (len(failed) != 1 or not mismatch or 'FH_PASS ' in log or
                int(mismatch[2],16) != (0xb6a5 ^ (int(mismatch[1]) << 15)) or
                (int(mismatch[2],16) ^ int(mismatch[3],16)) != 0x1000):
            raise ValueError(f"Native address fault did not return row 256 for row zero: {failed}")
        return 1, failed[0]
    if flip_read_bit:
        mismatch = re.search(r"FH_FAIL pixel eye=0 tag=1 row=0 col=0 expected=([\da-fA-F]+) got=([\da-fA-F]+)"
                             r" reported=0,0 done=0", log)
        if (len(failed) != 1 or log.count("FH_INJECT native_read_bit=0") != 1 or not mismatch
                or (int(mismatch[1], 16) ^ int(mismatch[2], 16)) != 1 or "FH_PASS " in log):
            raise ValueError(f"Single-bit injection missed the expected pixel: {failed}")
        return 1, failed[0]
    ok = re.search(r"FH_PASS [^\r\n]+", log)
    if failed or not ok or (backend == "native" and "FH_PINS " not in log):
        raise ValueError(f"Frame path or coverage failed: {failed}")
    return 0, ok[0]


def run(args):
    if not tempfile.gettempdir().isascii():
        raise ValueError("ModelSim requires an ASCII TEMP path")
    args.out.mkdir(parents=True, exist_ok=True)
    stage = Path(tempfile.mkdtemp(prefix="mes50hp_frame_hub_"))
    ip = stage / IP_MEMBER
    cwd = ip / "sim/modelsim"
    link = cwd / "src"
    backend = args.backend
    if args.row_sweep:
        variant = 'rows480_alias' if args.alias_row_bit else 'rows480'
    else:
        variant = "row_bit8" if args.mask_row_bit else "read_bit" if args.flip_read_bit else "clean"
    case = f"{backend}_{variant}"
    archive_path = args.out / (case + ".zip")
    completed = False
    print(f"{case}: {stage}", flush=True)
    try:
        if backend == "native":
            subprocess.run(["tar", "-xf", str(args.archive.resolve()), "-C", str(stage), IP_MEMBER], check=True)
            stage_ddr_sources(ip, False, DEFAULT_MODELS, "nominal", PROJECT)
        cwd.mkdir(parents=True, exist_ok=True)
        subprocess.run(["cmd.exe", "/d", "/c", "mklink", "/J", "src", str(PROJECT)], cwd=cwd,
                       check=True, stdout=subprocess.DEVNULL)
        if not link.is_junction() or link.resolve() != PROJECT:
            raise ValueError(f"Unexpected project junction: {link}")

        def native(tool, flags, name):
            logfile = stage / (name + ".log")
            with logfile.open("wb") as out:
                proc = subprocess.run([str(MODELSIM / (tool + ".exe")), *flags], cwd=cwd,
                                      stdout=out, stderr=subprocess.STDOUT)
            data = logfile.read_text(encoding="utf-8", errors="replace")
            if proc.returncode or (tool == "vlog" and "Errors: 0, Warnings: 0" not in data):
                raise ValueError(f"{tool} failed; see {archive_path.name}/{logfile.name}")
            return data

        compile_sources = ["src/" + f for f in SOURCES]
        files = [PROJECT / f for f in SOURCES] + [PROJECT / "rtl/include/stitch_params.vh"]
        if args.mask_row_bit:
            hub_file = "rtl/ddr3_hub/ddr3_frame_hub.v"
            original = (PROJECT / hub_file).read_text(encoding="utf-8")
            row_field = "{18'd0,row_num}"
            if original.count(row_field) != 1:
                raise ValueError("Cannot identify the RTL row field for fault injection")
            modified = cwd / "row_bit8_hub.v"
            modified.write_text(original.replace(row_field, "{18'd0,(row_num & 10'h2ff)}"), encoding="utf-8")
            compile_sources[SOURCES.index(hub_file)] = modified.name
            files.append(modified)
        if backend == "native":
            files += [ip / "DDR3_50H.v", ip / "example_design/bench/mem/ddr3.v",
                      ip / "example_design/bench/mem/ddr3_parameters.vh", cwd / "sim_file_list.f"]
        (stage / "inputs.sha256").write_text("".join(f"{hashlib.sha256(f.read_bytes()).hexdigest()}  {f.name}\n"
                                                   for f in files), encoding="ascii")
        native("vlib", ["work"], "library")
        if backend == "native":
            native("vlog", ["-sv", "-work", "work", "-mfcu", "-f", "sim_file_list.f", "-y",
                            DEFAULT_MODELS.as_posix(), "+libext+.v", "+incdir+../../example_design/bench/mem/"], "vendor")
        defines = ["+define+SIM"] if backend == "behavioral" else []
        native("vlog", ["-vlog01compat", "-pedanticerrors", "-lint", *defines,
                        "+incdir+src/rtl/include", *compile_sources], "design")
        (cwd / "frame.do").write_text("onerror {quit -code 2}\nrun -all\nquit -f\n", encoding="ascii")
        inject = ["+FH_FLIP_READ"] if args.flip_read_bit else []
        if args.row_sweep:
            inject.append('-gROW_SWEEP=1')
        if args.alias_row_bit:
            inject.append('+FH_ALIAS_ROW8')
        log = native("vsim", ["-c", "-t", "1ps", "-onfinish", "stop", "work.tb_frame_hub_native", *inject,
                              "-do", "frame.do"], "run")
        code, result = verdict(log, backend, args.flip_read_bit, args.mask_row_bit, args.row_sweep, args.alias_row_bit)
        notes = [line.removeprefix("# ") for line in log.splitlines() if line.startswith("# FH_")]
        if backend == "native" and not args.mask_row_bit:
            notes.append(audit(log))
        summary = "\n".join([*notes, f"strict_exit={code}", ""])
        (stage / "verdict.txt").write_text(summary, encoding="ascii")
        completed = True
        print(result, f"strict_exit={code}", flush=True)
        return code
    finally:
        if link.is_junction() and link.resolve() == PROJECT:
            subprocess.run(["cmd.exe", "/d", "/c", "rmdir", "src"], cwd=cwd, check=True)
        if not completed:
            archive_path = args.out / (case + "_failed.zip")
        with tempfile.NamedTemporaryFile(dir=args.out, suffix=".part", delete=False) as tmp:
            partial = Path(tmp.name)
        try:
            with zipfile.ZipFile(partial, "w", zipfile.ZIP_DEFLATED) as archive:
                for item in sorted(stage.glob("*.log")) + [stage / "inputs.sha256", stage / "verdict.txt", cwd / "frame.do"]:
                    if item.is_file():
                        archive.write(item, item.name)
            partial.replace(archive_path)
        finally:
            partial.unlink(missing_ok=True)
        remove_private_stage(stage, "mes50hp_frame_hub_")
        print(f"Evidence: {archive_path}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--backend", choices=("native", "behavioral"), default="native")
    parser.add_argument('--row-sweep', action='store_true', help='Write and read 16 tagged pixels on all 480 VGA rows in all six slots')
    faults = parser.add_mutually_exclusive_group()
    faults.add_argument("--flip-read-bit", action="store_true", help="Flip bit 0 of the first native left-camera read")
    faults.add_argument("--mask-row-bit", action="store_true", help="Clear row bit 8 in a temporary copy of the RTL address function")
    faults.add_argument('--alias-row-bit', action='store_true', help='Clear physical UI address bit 17 on both reads and writes in --row-sweep')
    parser.add_argument("--archive", type=Path, default=PROJECT / "MES50HP_v2.rar")
    parser.add_argument("--out", type=Path, default=PROJECT / "pds_prj/reports/modelsim/native_frame_hub")
    opts = parser.parse_args()
    if opts.alias_row_bit and not opts.row_sweep or opts.row_sweep and (opts.mask_row_bit or opts.flip_read_bit):
        parser.error('Use --alias-row-bit with --row-sweep. The other injections apply to the 640-pixel profile.')
    try:
        status = run(opts)
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        parser.exit(2, f"Frame-hub diagnostic failed: {exc}\n")
    raise SystemExit(status)
