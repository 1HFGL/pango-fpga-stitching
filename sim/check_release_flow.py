"""Test the actual release wrapper with synthetic host/HDL/PDS producers, never a PDS executable."""
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile

from check_flash_flow import HDL_PASS, PS, ROOT, file, gate, make_fixture, run


def exercise(root):
    repo, _, evidence = make_fixture(root)
    for script in ("video_guard.ps1", "verify_and_rebuild_video_base.ps1"):
        file(repo, "scripts/" + script, (ROOT/"scripts"/script).read_bytes())
    shutil.copytree(ROOT/"pds_prj/diagnostics", repo/"pds_prj/diagnostics", ignore=shutil.ignore_patterns("__pycache__"))
    wrapper = repo/"scripts/verify_and_rebuild_video_base.ps1"
    for script in re.findall(r"@\{ File='([^']+)'", wrapper.read_text(encoding="utf-8-sig")):
        file(repo, script, "print('host fixture')\n")
    file(repo, "scripts/requirements.txt", "pyserial==3.5\n")
    file(repo, "sim/run_all_tests.ps1", '''param([switch]$Fast,[switch]$NoCache,[string]$Python)
if (!$Fast -or !$NoCache) {throw 'wrong regression mode'}
if ($env:HDL_CASE -eq 'failed') {exit 3}
if ($env:HDL_CASE -eq 'partial') {Write-Host 'PASS 9 testbench(es)'; exit 0}
if ($env:HDL_CASE -eq 'changed') {Add-Content -LiteralPath (Join-Path $PSScriptRoot '../rtl/test.v') 'changed'}
Write-Host $env:HDL_PASS
''')
    file(repo, "pds_prj/run_implementation.ps1", '''param($Scope,$Python,$EvidenceDir)
$ErrorActionPreference='Stop'
[void][IO.Directory]::CreateDirectory($EvidenceDir)
foreach ($item in (Get-ChildItem -LiteralPath $env:MOCK_EVIDENCE -Force)) {
    Copy-Item -LiteralPath $item.FullName -Destination $EvidenceDir -Recurse
}
''')
    for case in ("failed", "partial", "changed", "passed"):
        file(repo, "rtl/test.v", "fixture\n")
        out = root/case
        env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", TMP=str(root), TEMP=str(root),
                   MOCK_EVIDENCE=str(evidence), HDL_PASS=HDL_PASS, HDL_CASE=case)
        run([*PS, "-File", wrapper, "-Python", sys.executable, "-OutputRoot", out, "-PyJobs", 3], root, env,
            ok=case == "passed", marker="READY_FOR_PROGRAMMING" if case == "passed" else "hdl" if case == "failed" else "cold 10-bench")
        if case == "passed":
            receipt, = out.glob("*/flash_confirmation.json")
            conf = gate.load(receipt)
            assert conf["physical_board_tested"] is False and {"check_camera_profile", "check_blend_reference", "hdl-regression"} <= set(conf["steps"])
            folder = Path(conf["descriptor"]).parent
            gate.verify_receipt(folder, gate.load(folder/"bitstream.json"), receipt)
        else:
            assert not list(out.rglob("flash_confirmation.json")) and not list(out.rglob("pds-board.log"))
    print("PASS release wrapper: failed/partial/input-changing HDL blocked before PDS; cold proof and log hash bound to receipt")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="wave2_release_") as scratch:
        exercise(Path(scratch).resolve())
