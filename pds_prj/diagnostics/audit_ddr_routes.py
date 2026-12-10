"""Compare all eight constrained DDC reset branches with the routed PDS database."""
import csv
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile


def read_branches(text):
    branches = {}
    lane = None
    path = []
    for line in text.splitlines():
        marker = re.fullmatch(r"WIRE ([0-7])", line)
        if marker:
            lane = int(marker[1])
            path = []
            continue
        node = re.fullmatch(r"( +)(\S+) of (\S+) *", line)
        if not node:
            continue
        spaces = len(node[1])
        depth = spaces // 2 - 1
        if lane is None or spaces % 2 or not 0 <= depth <= len(path):
            raise ValueError(f"Invalid PDS route tree at {line}")
        path = path[:depth] + [node[2] + ":" + node[3]]
        if node[2] == "RST_DQS":
            if lane in branches or not node[3].startswith("DQSL_"):
                raise ValueError(f"Ambiguous DDC endpoint on local_dqs[{lane}]")
            branches[lane] = path
    if set(branches) != set(range(8)):
        raise ValueError("Missing one or more routed DDC reset branches")
    return branches


def audit(stage, evidence, shell):
    project = stage / "pds_prj"
    db = project / "place_route/mes50hp_board_top_pnr.adf"
    with db.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    rcf = project / "constraints/mes50hp_ddc.rcf"
    nets = {}
    expected = {}
    for line in rcf.read_text(encoding="ascii").splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        directive = re.fullmatch(r"def_route \{(phy/u_ddrphy_top/ddrphy_slice_top/local_dqs \[([0-7])\])\} \{([^}]+);}", line)
        if not directive or int(directive[2]) in nets:
            raise ValueError(f"Unexpected or duplicate RCF branch {line}")
        lane = int(directive[2])
        nets[lane] = directive[1]
        expected[lane] = directive[3].split(";")
    if set(nets) != set(range(8)):
        raise ValueError("Expected eight DDC reset constraints")
    job = stage / "reset_routes"
    job.mkdir(exist_ok=True)
    commands = ["set_arch -family Logos -device PGL50H -speedgrade -6 -package FBG484",
                f"mpnr -input {{{db.as_posix()}}}"]
    for lane, net in sorted(nets.items()):
        commands.extend((f"puts {{WIRE {lane}}}", f"show -design_net {{{net}}}"))
    script, log = job / "show.tcl", job / "native.log"
    # "show" operates on a loaded route database in the PDS command shell.
    # Project-file mode also tries to elaborate these lines as project actions.
    script.write_text("\n".join(commands + ["exit"]) + "\n", encoding="ascii")
    with log.open("wb") as output:
        subprocess.run([str(shell)], input=script.read_bytes(), cwd=job, stdout=output,
                       stderr=subprocess.STDOUT, check=True)
    native = log.read_text(errors="replace")
    if re.search(r"^E:", native, re.M) or read_branches(native) != expected:
        raise ValueError("Routed switch sequence differs from the DDC RCF")
    reset_dir = evidence / "phy_resets"
    reset_summary = json.loads((reset_dir / "summary.json").read_text(encoding="utf-8"))
    if reset_summary["routed_sha256"] != digest:
        raise ValueError("RCF and timing evidence refer to different routed databases")
    with (reset_dir / "ddc.csv").open(newline="") as source:
        rows = list(csv.DictReader(source))
    for lane, path in expected.items():
        group = ("DQ" if lane < 4 else "CA") + str(lane % 4)
        subset = [r for r in rows if r["group"] == group and r["reset_pin"] == "RST"]
        driver, clock_site = path[0].split(":")
        if (len(subset) != 12 or any(r["launch_site"] != clock_site + "/" + driver
                                    or path[-1] != "RST_DQS:" + r["capture_site"] for r in subset)):
            raise ValueError(f"RCF physical endpoints differ from STA for {group}")
    with ZipFile(evidence / "ddr_routes.zip", "w", ZIP_DEFLATED) as archive:
        for file in (rcf, script, log):
            archive.write(file, file.name)
        archive.writestr("branches.json", json.dumps(dict(routed_sha256=digest, passed=True, branches=expected), indent=2) + "\n")
    print("Verified eight DDC reset branches against every RCF switch and the physical STA endpoints.")


if __name__ == "__main__":
    audit(*(Path(arg).resolve() for arg in sys.argv[1:]))
