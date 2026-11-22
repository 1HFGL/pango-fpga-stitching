"""Replay a case from the adjacent source_pins evidence archives on Windows PDS."""
import argparse
from hashlib import sha256
from io import BytesIO
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from zipfile import ZipFile

def command(exe, args, cwd, log):
    with log.open("wb") as stream:
        result = subprocess.run([str(exe), *args], cwd=cwd, stdout=stream, stderr=subprocess.STDOUT)
    output = log.read_text(errors="replace")
    errors = re.findall(r"(?m)^(?:E:|F:|.*Program Error Out).*", output)
    if result.returncode or errors:
        raise RuntimeError(f"{log}: exit {result.returncode}, {errors[:3]}")
    return output

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("case")
    parser.add_argument("pds_bin", type=Path)
    parser.add_argument("--board-inputs", type=Path, help="Production mes50hp_pds_project.zip for full-board cases")
    args = parser.parse_args()
    exe = (args.pds_bin / "pds_shell.exe").resolve(strict=True)
    stage = Path(tempfile.mkdtemp(prefix="mes50hp_rgmii_replay_"))
    if not str(stage).isascii():
        raise ValueError("Select an ASCII TEMP")
    print(f"STAGE {stage}", flush=True)
    with ZipFile(args.archive) as archive:
        prefix = args.case + "/"
        if prefix + "board_source_sha256.txt" in archive.namelist():
            if args.board_inputs is None:
                parser.error("Provide --board-inputs for this case")
            expected = archive.read(prefix + "board_source_sha256.txt").decode().strip()
            if sha256(args.board_inputs.read_bytes()).hexdigest() != expected:
                raise ValueError("Unexpected production board source archive")
            with ZipFile(args.board_inputs) as source:
                source.extractall(stage)
        with ZipFile(BytesIO(archive.read(prefix + "inputs.zip"))) as source:
            source.extractall(stage)
        tcl = archive.read(prefix + "query.tcl")
    project = stage / "pds_prj"
    log = command(exe, ["-project", "mes50hp_stitch.pds", "-run", "report_timing"], project, stage/"build.log")
    for action in ("compile", "synthesize", "dev_map", "pnr", "report_timing"):
        if f"Action {action}: Real time elapsed" not in log:
            raise ValueError(f"Missing {action}")
    query = stage / "query"
    query.mkdir()
    (query / "query.tcl").write_bytes(tcl)
    command(exe, ["-file", "query.tcl"], query, query/"native.log")
    top_report, = (project/"report_timing").glob("*.rtr")
    status = re.search(r"Design Summary : (.+)", top_report.read_text(errors="replace"))[1].strip()
    print(f"{status} Query report: {query/'report_timing'}")
    return 0 if status == "All Constraints Met." else 2

if __name__ == "__main__":
    sys.exit(main())
