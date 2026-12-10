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
if (!$NoCache) {throw 'wrong regression mode: must be cold (-NoCache)'}
if ($env:HDL_CASE -eq 'full' -and $Fast) {throw 'expected FULL(lossless) without -Fast'}
if ($env:HDL_CASE -ne 'full' -and !$Fast) {throw 'expected FAST(cold) with -Fast'}
if ($env:HDL_CASE -eq 'failed') {exit 3}
if ($env:HDL_CASE -eq 'partial') {Write-Host ($env:HDL_PASS -replace '^PASS 11 ', 'PASS 10 '); exit 0}
if ($env:HDL_CASE -eq 'changed') {Add-Content -LiteralPath (Join-Path $PSScriptRoot '../rtl/test.v') 'changed'}
Write-Host $env:HDL_BENCH_LOG
Write-Host $env:HDL_PASS
''')
    file(repo, "pds_prj/run_implementation.ps1", '''param($Scope,$Python,$EvidenceDir)
$ErrorActionPreference='Stop'
[void][IO.Directory]::CreateDirectory($EvidenceDir)
foreach ($item in (Get-ChildItem -LiteralPath $env:MOCK_EVIDENCE -Force)) {
    Copy-Item -LiteralPath $item.FullName -Destination $EvidenceDir -Recurse
}
''')
    full_pass = HDL_PASS.replace("FAST(cold)", "FULL(lossless)")
    for case in ("failed", "partial", "changed", "passed", "full"):
        file(repo, "rtl/test.v", "fixture\n")
        out = root/case
        extra = ["-FullHdl"] if case == "full" else []
        env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", TMP=str(root), TEMP=str(root),
                   MOCK_EVIDENCE=str(evidence), HDL_PASS=full_pass if case == "full" else HDL_PASS,
                   HDL_BENCH_LOG="\n".join("# " + marker for marker in gate.HDL_PASS_MARKERS), HDL_CASE=case)
        ok_case = case in ("passed", "full")
        run([*PS, "-File", wrapper, "-Python", sys.executable, "-OutputRoot", out, "-PyJobs", 3, *extra], root, env,
            ok=ok_case, marker="READY_FOR_PROGRAMMING" if ok_case else "hdl" if case == "failed" else "cold 11-bench")
        if ok_case:
            receipt, = out.glob("*/flash_confirmation.json")
            conf = gate.load(receipt)
            assert conf["physical_board_tested"] is False and {"check_camera_profile", "check_blend_reference", "hdl-regression"} <= set(conf["steps"])
            assert conf["hdl_regression"]["production_dimensions_verified"] is (case == "full")
            folder = Path(conf["descriptor"]).parent
            gate.verify_receipt(folder, gate.load(folder/"bitstream.json"), receipt)
            # A correct-looking final count and fresh log hash cannot replace any missing bench's PASS.
            regression_log = receipt.parent / "hdl-regression.log"
            complete = regression_log.read_bytes()
            missing = gate.read_pds_text(regression_log).replace("# tb_auto_calib PASS", "# auto_calib omitted")
            regression_log.write_text(missing, encoding="utf-8")
            missing_bench = dict(conf, hdl_regression={**conf["hdl_regression"], "log_sha256": gate.sha(regression_log)})
            partial_receipt = receipt.with_name("missing-auto-calib.json")
            gate.save(partial_receipt, missing_bench)
            try:
                gate.verify_receipt(folder, gate.load(folder/"bitstream.json"), partial_receipt)
            except ValueError:
                pass
            else:
                raise AssertionError("Accepted PASS count with the auto-calibration bench omitted")
            regression_log.write_bytes(complete)
            if case == "passed":
                # Forging production_dimensions_verified=True on a FAST(cold) receipt must fail verification.
                forged = dict(conf, hdl_regression={**conf["hdl_regression"], "production_dimensions_verified": True})
                bad_receipt = receipt.with_name("forged.json")
                gate.save(bad_receipt, forged)
                try:
                    gate.verify_receipt(folder, gate.load(folder/"bitstream.json"), bad_receipt)
                except ValueError:
                    pass
                else:
                    raise AssertionError("Accepted forged production_dimensions_verified on FAST(cold)")
        else:
            assert not list(out.rglob("flash_confirmation.json")) and not list(out.rglob("pds-board.log"))
    print("PASS release wrapper: FAST(cold) & FULL(lossless), forged full-flag rejected, failed/partial/changed HDL blocked")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="wave2_release_") as scratch:
        exercise(Path(scratch).resolve())
