"""Run the one-component KEY4 tRFC reproducer against the original board archive."""
import argparse
import hashlib
import re
import subprocess
import tempfile
from pathlib import Path

from run_vendor_ddr_sim import IP_MEMBER, MODELSIM, PROJECT, remove_private_stage
from trfc_wave import ERROR, save_first_window


def run(case, archive, output):
    output.mkdir(parents=True, exist_ok=True)
    log_path = output / f"minimal_{case}.log"
    stage = Path(tempfile.mkdtemp(prefix="key4_trfc_"))
    models = "example_design/bench/mem"
    cwd = stage / IP_MEMBER / "sim/modelsim"
    link = cwd / "diag_src"
    diag = Path(__file__).resolve().parent
    try:
        if not str(stage).isascii():
            raise ValueError("ModelSim needs an ASCII TEMP path")
        cwd.mkdir(parents=True)
        subprocess.run(["tar", "-xf", str(archive.resolve()), "-C", str(stage),
                        *(f"{IP_MEMBER}/{models}/{name}" for name in ("ddr3.v", "ddr3_parameters.vh"))],
                       check=True)
        subprocess.run(["cmd.exe", "/d", "/c", "mklink", "/J", "diag_src", str(diag)],
                       cwd=cwd, check=True, stdout=subprocess.DEVNULL)
        if not link.is_junction() or link.resolve() != diag:
            raise ValueError(f"Incorrect source junction: {link}")
        with log_path.open("w", encoding="utf-8", newline="\n") as record:
            def native(program, *args):
                print(program, *args, file=record)
                proc = subprocess.run([str(MODELSIM / f"{program}.exe"), *args], cwd=cwd,
                                      stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                log = proc.stdout.decode("utf-8", errors="replace").replace("\r", "")
                print(log, file=record, flush=True)
                if proc.returncode:
                    raise RuntimeError(f"{program} exited {proc.returncode}; see {log_path}")
                return log

            print(f"case={case}  resolution=1ps  clock_period=2500ps", file=record)
            for src in (stage / IP_MEMBER / models / "ddr3.v",
                        stage / IP_MEMBER / models / "ddr3_parameters.vh", diag / "tb_key4_trfc.v"):
                print(src.name, hashlib.sha256(src.read_bytes()).hexdigest(), file=record)
            native("vlib", "work")
            model = native("vlog", "-sv", "+define+SIMULATION", "+define+den4096Mb",
                           "+define+sg25E", "+define+x16", f"../../{models}/ddr3.v")
            tb = native("vlog", "-vlog01compat", "-pedanticerrors", "-lint", "diag_src/tb_key4_trfc.v")
            if any("Errors: 0, Warnings: 0" not in output for output in (model, tb)):
                raise ValueError(f"Diagnostic compilation failed; see {log_path}")
            switch = {"warm": "+WAVE", "cold": "+COLD", "no-prior-ref": "+NO_PRIOR_REF"}[case]
            (cwd / "run.do").write_text("onerror {quit -code 2}\nrun -all\nquit -f\n", encoding="ascii")
            log = native("vsim", "-c", "-t", "1ps", "-onfinish", "stop", "-voptargs=+acc",
                         "work.tb_key4_trfc", switch, "-do", "run.do")

        pre = re.search(r"PRE_RESET ps=(\d+) init=1 refs=(\d+) last_ref_ps=(\w+) latch=([01x])", log)
        release = re.search(r"PACKAGE_RELEASE ps=(\d+) cke=0 last_ref_ps=(\w+) latch=([01x])", log)
        end = re.search(r"REPRO_END ps=(\d+) refs=(\d+) last_ref_ps=(\w+) latch=([01x])", log)
        other = [s for s in log.splitlines() if re.search(r"\b(?:ERROR|WARN(?:ING)?|FATAL):|REPRO_FAIL", s, re.I)
                 and not ERROR.search(s)]
        if not pre or not end or other:
            raise ValueError(f"Incomplete stimulus or unexpected model diagnostic: {other[:2]}; see {log_path}")
        if case == "cold":
            if release or end[4] != "0" or int(end[2]) < 25 or ERROR.search(log):
                raise ValueError(f"Cold control failed; see {log_path}")
        else:
            if (not release or int(release[1]) - int(pre[1]) != 200_000_000
                    or (pre[3], pre[4]) != (release[2], release[3])):
                raise ValueError(f"Reset width or refresh history mismatch; see {log_path}")
            if case == "no-prior-ref":
                if pre[2] != "0" or end[2] != "0" or ERROR.search(log) or "x" not in pre[3].lower() or end[4] == "1":
                    raise ValueError(f"Unprimed control failed; see {log_path}")
            else:
                if pre[2] != "1" or end[2] != "1" or pre[4] != "0" or end[4] != "1":
                    raise ValueError(f"Missing priming REF or error latch; see {log_path}")
                events = save_first_window(cwd / "trfc_raw.vcd", output / "minimal_warm.vcd", log, 1)
                if events[0][1] != int(release[1]) + 1250:
                    raise ValueError("Error did not occur on the first rising clock after RESET# release")
                print(f"REPRODUCED: strict DDR model FAIL at {events[0][1]} ps; {log_path}")
                return 1
        print(f"PASS control {case}; {log_path}")
        return 0
    finally:
        if link.is_junction() and link.resolve() == diag:
            subprocess.run(["cmd.exe", "/d", "/c", "rmdir", "diag_src"], cwd=cwd, check=True)
        remove_private_stage(stage, "key4_trfc_")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", choices=("warm", "cold", "no-prior-ref"), default="warm")
    parser.add_argument("--archive", type=Path, default=PROJECT / "MES50HP_v2.rar")
    parser.add_argument("--out", type=Path, default=PROJECT / "pds_prj/reports/modelsim/key4_trfc")
    opts = parser.parse_args()
    try:
        result = run(opts.case, opts.archive, opts.out)
    except (ValueError, OSError, RuntimeError, subprocess.CalledProcessError) as exc:
        parser.exit(2, f"Diagnostic failed: {exc}\n")
    raise SystemExit(result)
