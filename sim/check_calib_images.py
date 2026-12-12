"""Run Icarus or ModelSim image regressions, or check native simulator logs."""
import argparse
import math
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CASES = {
    "bottom432": (204, 0), "bottom456": (204, 0),
    "grid204": (204, 0), "grid360": (360, 0),
    "skip2": (202, 0), "skip4": (358, 0),
    "skip2y": (202, 10), "skip4y": (358, 10),
    "mark202": (202, 0), "mark358": (358, 0), "limit384": (384, 8),
    "small_y": (204, 1), "yaw360a10": (360, 0),
    "pitch360a10clean": (360, 0), "pitch360a10f1100": (360, 0),
    "periodic": None, "conflict": None,
}
for value in (201, 203, 357, 359):
    CASES[f"odd{value}"] = (value, 10)
    CASES[f"plain{value}"] = (value, 0)
for angle in (0, 12, 15):
    CASES[f"pitch204a{angle}"] = (204, 0)
for angle in (-15, -12, -10, 0, 5, 8, 10, 12, 15):
    CASES[f"pitch360a{angle}"] = (360, 0)


def check(name, path, fast=False):
    text = path.read_text(errors="replace")
    lines = [line.removeprefix("# ").strip() for line in text.splitlines()]
    def record(key):
        matches = [s for s in lines if s.startswith(key + " ")]
        if len(matches) != 1:
            raise ValueError(f"{name}: expected one {key} record, got {len(matches)}")
        return dict(part.split("=", 1) for part in matches[0].split()[1:])

    def require(ok, message):
        if not ok:
            raise ValueError(f"{name}: {message}")

    mode, bands, live, result = map(record, ("MODE", "BANDS", "LIVE", "RESULT"))
    require(mode["scene"] == result["scene"] == name, "mismatched input file")
    require(int(mode["fast"]) == int(fast), "wrong raster mode")
    require("Fatal:" not in text and "FATAL:" not in text, "testbench assertion")
    if "Errors:" in text:
        require("Errors: 0, Warnings: 0" in lines, "simulator diagnostic")
    expected = CASES[name]
    if expected is None:
        require((result["status"], result["commits"], live["wb"]) == ("3", "0", "0"),
                "ambiguous input changed calibration or triggered white balance")
        require((result["live_dx4"], result["live_dy4"]) == ("528", "40"), "lost preset")
        if name == "conflict":
            require(bands["conflict"] == "1", "independent centre veto did not fire")
        return

    require((result["status"], result["commits"], live["wb"]) == ("2", "1", "1"),
            "expected one verified atomic commit")
    dx, dy = expected
    ex = int(result["live_dx4"]) / 4 - dx
    ey = int(result["live_dy4"]) / 4 - dy
    require(abs(ex) <= 1 and abs(ey) <= 1, f"centre error {ex}, {ey} px")
    require(int(live["taps"]) == (49152 if fast else 245760), "missing final taps")
    scores = [s for s in lines if s.startswith("SCORE ")]
    require(len(scores) == 39 and all("anchors=1536 " in s for s in scores),
            "incomplete scoring frames")
    for state in (15, 16):
        require(any(s.startswith(f"SCORE state={state} ") and "valid=1 " in s and "corr=1 " in s
                    for s in scores), "final geometry was not verified twice")
    if name in ("bottom432", "bottom456", "skip2", "skip4"):
        require(live["scale"] == "65280", "flat view should reach the last sensor row")
    if name.startswith("pitch"):
        angle = int(re.search(r"a(-?\d+)", name)[1])
        focal = 1100 if name.endswith("f1100") else 800
        measured = 2 * int(live["shear"]) / 65536
        expected_slope = -dx * math.tan(math.radians(angle)) * int(live["scale"]) / (65536 * focal)
        require(abs(ex) + 240 * abs(measured - expected_slope) <= 4,
                "pitch model misses a row endpoint by more than four pixels")


def run(folder, names, fast, modelsim_bin):
    folder.mkdir(parents=True, exist_ok=True)
    rtl = ROOT / "rtl"
    sources = [rtl / "common/stitch_primitives.v"]
    sources += [rtl / f"stitch/{f}.v" for f in (
        "calib_param_reg", "auto_calib_engine", "auto_calib_geometry",
        "warp_coord_gen", "bilinear_interp")]
    with tempfile.TemporaryDirectory() as tmp:
        # Stage HDL on a simple path for Windows installations with narrow CRT file APIs.
        for src in sources + [ROOT / "sim/tb_calib_images.sv"]:
            shutil.copyfile(src, Path(tmp) / src.name)
        shutil.copytree(rtl / "include", Path(tmp) / "include")
        subprocess.run([sys.executable, "-B", ROOT / "sim/make_calib_images.py",
                        ROOT / "docs/calibration_chart/calib_board_12x8_anti_alias_4K.png"],
                       cwd=tmp, check=True)
        files = [p.name for p in sources] + ["tb_calib_images.sv"]
        if modelsim_bin:
            bin_dir = modelsim_bin.resolve(strict=True)
            subprocess.run([bin_dir / "vlib.exe", "work"], cwd=tmp, check=True)
            subprocess.run([bin_dir / "vlog.exe", "-quiet", "+incdir+include", *files],
                           cwd=tmp, check=True)
            simulate = [bin_dir / "vsimk.exe", "-batch", "-onfinish", "stop",
                        "-do", "run -all; quit -f", "work.tb_calib_images"]
        else:
            subprocess.run(["iverilog", "-g2012", "-Iinclude", "-s", "tb_calib_images",
                            "-o", "images.vvp", *files], cwd=tmp, check=True)
            simulate = ["vvp", "images.vvp"]
        for name in names:
            args = [*simulate, f"+scene={name}"]
            if fast:
                args.append("+fast")
            with (folder / f"{name}.log").open("xb") as out:
                subprocess.run(args, cwd=tmp, stdout=out, stderr=subprocess.STDOUT, check=True)
            check(name, folder / f"{name}.log", fast)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path, help="directory for <scene>.log files")
    parser.add_argument("--modelsim-bin", type=Path, help="Windows ModelSim directory containing vsimk.exe")
    parser.add_argument("--case", choices=sorted(CASES), action="append")
    parser.add_argument("--fast", action="store_true", help="scan only rows needed by the metric")
    parser.add_argument("--check-only", action="store_true", help="validate existing logs")
    args = parser.parse_args()
    names = args.case or sorted(CASES)
    if args.check_only:
        for name in names:
            check(name, args.folder / f"{name}.log", args.fast)
    else:
        run(args.folder, names, args.fast, args.modelsim_bin)
    print(f"PASS {len(names)} image regressions, fast={args.fast}")


if __name__ == "__main__":
    main()
