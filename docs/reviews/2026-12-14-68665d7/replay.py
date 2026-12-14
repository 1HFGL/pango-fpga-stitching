"""Reproduce the 68665d7 vegetation review without editing a Git checkout.

Examples with Python 3.11 or newer:
  python replay.py D:/review/repo --mode check
  python replay.py D:/review/repo --mode iverilog
  python replay.py D:/review/repo --mode modelsim --full
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

BASE = Path(__file__).resolve().parent
FILES = "rtl/common/stitch_primitives.v rtl/display/board_hmi_ctrl.v rtl/stitch/calib_param_reg.v rtl/stitch/warp_coord_gen.v rtl/stitch/bilinear_interp.v rtl/blend/alpha_blender.v rtl/stitch/veg_monitor.v".split()
DIGEST = "1f85681edd70888d27ce0101b72542f83e04cd1ad3d3fe6a9f92c12cde577d9e"


def readback(repo, staging):
    prod = Path("pds_prj/reports/board/ddr_routed/production")
    guard = repo/"pds_prj/diagnostics/video_bitstream_guard.py"
    rec = json.loads((repo/prod/"bitstream.json").read_text(encoding="utf-8-sig"))
    digest = hashlib.sha256((repo/prod/rec["file"]).read_bytes()).hexdigest()
    print("sbit", digest, "matches reviewed image", digest == DIGEST, flush=True)
    if digest != rec["sbit_sha256"].lower():
        raise ValueError("SBIT file does not match its own descriptor")

    def probe(folder):
        args = [sys.executable, "-B", str(guard)]
        hashes = json.loads(subprocess.check_output(args+["fingerprint","--repo",str(folder)]))
        print("fingerprint", hashes, flush=True)
        return subprocess.run(args+["status","--repo",str(folder)]).returncode

    print("Original checkout", flush=True)
    first = probe(repo)
    for rel in ("rtl", "pds_prj/ip", "pds_prj/constraints", prod):
        shutil.copytree(repo/rel, staging/rel)
    for rel in ("pds_prj/mes50hp_stitch.pds","pds_prj/stitch_params.vh"):
        shutil.copyfile(repo/rel, staging/rel)
    monitor = staging/"rtl/stitch/veg_monitor.v"
    data = monitor.read_bytes()
    print("CRLF line count in veg_monitor.v", data.count(b"\r\n"), flush=True)
    monitor.write_bytes(data.replace(b"\r\n", b"\n"))
    print("Isolated copy with LF for veg_monitor.v", flush=True)
    second = probe(staging)
    print("guard exit codes (original, LF copy)", first, second, flush=True)
    if second:
        raise RuntimeError("LF copy did not pass. Check the revision, files and checkout attributes.")


def benches(repo, staging, engine, full):
    def run(*args):
        p = subprocess.run(args, cwd=staging, capture_output=True, text=True, errors="replace")
        if p.returncode:
            raise RuntimeError(p.stdout+p.stderr)
        return p.stdout+p.stderr

    # Stage sources together so legacy simulators receive ASCII relative paths.
    shutil.copytree(repo/"rtl/include",staging/"include")
    for rel in FILES:
        shutil.copyfile(repo/rel,staging/Path(rel).name)
    sources = [Path(s).name for s in FILES]
    if engine == "modelsim":
        run("vlib", "work")
    for top,stop in (("tb_review_veg","REVIEW_COMPLETE"),("tb_review_time","TIME_COMPLETE")):
        tb = top+".sv"
        shutil.copyfile(BASE/tb,staging/tb)
        args = ["+full"] if full and top=="tb_review_veg" else []
        if engine=="modelsim":
            run("vlog","-quiet","+define+SIM","+incdir+include",*sources,tb)
            exe,mode = ("vsimk","-batch") if shutil.which("vsimk") else ("vsim","-c")
            log = run(exe,mode,"-onfinish","stop","-do","run -all; quit -f","work."+top,*args)
        else:
            run("iverilog","-g2012","-DSIM","-Iinclude","-s",top,"-o",top+".vvp",*sources,tb)
            log = run("vvp",top+".vvp",*args)
        for s in log.splitlines():
            s = s.removeprefix("# ").strip()
            if s.startswith(("MODE ","HOLD ","RELEASE ","MAP ","VIEW ","SAMPLE ","STEADY ","Errors:",stop)):
                print(s, flush=True)
        if stop not in log or "Fatal:" in log or "FATAL:" in log:
            raise RuntimeError(log[-2000:])


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("repo",type=Path)
    p.add_argument("--mode",choices=("check","iverilog","modelsim"),default="check")
    p.add_argument("--full",action="store_true")
    args=p.parse_args()
    repo=args.repo.resolve(strict=True)
    if not (repo/"rtl/stitch/veg_monitor.v").is_file():
        p.error("provide the repository root at 68665d7")
    with tempfile.TemporaryDirectory(prefix="veg_review_") as wd:
        if args.mode=="check":
            readback(repo,Path(wd))
        else:
            benches(repo,Path(wd),args.mode,args.full)


if __name__=="__main__":
    main()

