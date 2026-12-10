"""Windows PowerShell 5.1 / cmd regression. All programmer calls are DryRun; tools are inert files."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tkinter

from check_bitstream_guard import file, gate, make_fixture

ROOT = Path(__file__).resolve().parents[1]
PS = ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass"]
HDL_PASS = f"PASS {gate.HDL_BENCH_COUNT} testbench(es) [FAST(cold), jobs=4] in 1.00s. Temporary library and transcript removed."


def run(args, cwd, env, *, ok=True, marker=None):
    result = subprocess.run(list(map(str, args)), cwd=cwd, env=env, input=b"\r\n", capture_output=True, timeout=120)
    text = (result.stdout + result.stderr).decode(errors="replace")
    assert (result.returncode == 0) == ok and (not marker or marker in text), (args, result.returncode, text[-3200:])
    return text


def tcl_plan(plan, fpga, flash, expected, *, cable_ok=True):
    mock = '''
        set writes 0
        if {[llength [info commands exit]]} {rename exit native_exit}
        proc exit {{rc 0}} {error "HALT:$rc"}
        rename puts native_puts
        proc puts {args} {}
        foreach cmd {cfg_connect cfg_set_options cfg_set_tcl_break cfg_disconnect cfg_assign_file cfg_jtag_flash_assign_file cfg_gen_sfc cfg_verify cfg_jtag_flash_verify} {
            proc $cmd {args} {return "Executing : [lindex [info level 0] 0] successfully."}
        }
        proc cfg_scan_chain {} {return "Executing : cfg_scan_chain successfully."}
        proc cfg_set_cable_property {args} {if {$::selected} {return "Executing : cfg_set_cable_property $args successfully."}}
        proc cfg_read_device_property {args} {return "$::identity\nExecuting : cfg_read_device_property successfully."}
        proc cfg_jtag_flash_scan_device {args} {return "$::part\nExecuting : cfg_jtag_flash_scan_device successfully."}
        proc cfg_program {args} {incr ::writes}
        proc cfg_jtag_flash_program {args} {incr ::writes}
    '''
    script = plan[plan.index("proc observe_scan"):plan.rindex("\nDRY_RUN PASS")].strip()
    test = mock + "\ncatch {\n" + script + "\n} result\nset verdict [list $result $writes]\n"
    try:
        interp = tkinter.Tcl()
    except tkinter.TclError:
        shell = shutil.which("tclsh") or Path(os.environ["ProgramFiles"]) / "Git/mingw64/bin/tclsh86.exe"
        test = "set identity $env(MOCK_ID)\nset part $env(MOCK_PART)\nset selected $env(MOCK_CABLE)\n" + test
        result = subprocess.run([shell], input=test + "native_puts $verdict\nnative_exit 0\n", text=True,
                                capture_output=True, check=True, timeout=10,
                                env=dict(os.environ, MOCK_ID=fpga, MOCK_PART=flash, MOCK_CABLE=str(int(cable_ok))))
        verdict = result.stdout.strip()
    else:
        interp.setvar("identity", fpga)
        interp.setvar("part", flash)
        interp.setvar("selected", int(cable_ok))
        verdict = interp.eval(test)
    assert verdict == f"HALT:{int(not expected)} {int(expected)}", verdict


def exercise(root):
    repo, _, evidence = make_fixture(root)
    for name in ("scripts/video_guard.ps1", "scripts/flash_board.ps1", "scripts/flash_preflight.tcl",
                 "scripts/verify_and_rebuild_video_base.ps1", "pds_prj/run_implementation.ps1", "dev_fast_flow.ps1", "dev_fast_flow.bat"):
        file(repo, name, (ROOT / name).read_bytes())
    shutil.copytree(ROOT / "pds_prj/diagnostics", repo / "pds_prj/diagnostics", ignore=shutil.ignore_patterns("__pycache__"))
    tools = root / "PDS_2022.2-SP6.7.1-ads"
    for name in ("cdt_cfg_shell.exe", "pds_shell.exe"):
        file(tools, "bin/" + name, "not executable: offline regression only")
    file(tools, "arch/vendor/pango/arch/cdt/flash_list_cd.cfl", '["GD25Q128C", "0x00C84018"], ["W25Q256", "0x00EF4019"]')
    env = dict(os.environ, TEMP=str(root), TMP=str(root), PYTHONDONTWRITEBYTECODE="1", PYTHONUTF8="1")
    flash_script = repo / "scripts/flash_board.ps1"

    def flash(*args, **kwargs):
        return run([*PS, "-File", flash_script, "-DryRun", "-Python", sys.executable, "-PdsBin", tools/"bin", *args], root, env, **kwargs)

    record = gate.load(evidence / "bitstream.json")
    receipt_dir = repo / "pds_prj/reports/video_base_runs/fixture"
    log = file(receipt_dir, "hdl-regression.log", "\n".join((*gate.HDL_PASS_MARKERS, HDL_PASS)) + "\n")
    receipt = receipt_dir / "flash_confirmation.json"
    proof = dict(passed=True, no_cache=True, benches=gate.HDL_BENCH_COUNT, summary=HDL_PASS, log_sha256=gate.sha(log),
                 build_inputs_sha256=record["build_inputs_sha256"])
    valid = dict(status="READY_FOR_PROGRAMMING", bitstream_stale=False, descriptor=str(evidence/"bitstream.json"),
                 sbit=str(evidence/gate.BIT), sbit_sha256=record["sbit_sha256"], hdl_regression=proof,
                 build_inputs_sha256=record["build_inputs_sha256"])
    gate.save(receipt, valid)
    flash("-Confirmation", receipt, marker="DRY_RUN PASS")
    flash(marker="DRY_RUN PASS")
    other = file(evidence, "other.sbit", (evidence/gate.BIT).read_bytes())
    alternate = file(evidence, "other.json", (evidence/"bitstream.json").read_bytes())
    for changed in (dict(sbit=str(other)), dict(sbit_sha256="0"*64), dict(descriptor=str(alternate)),
                    dict(hdl_regression={**proof, "build_inputs_sha256": "1"*64})):
        gate.save(receipt, {**valid, **changed})
        flash("-Confirmation", receipt, ok=False)
        flash(ok=False, marker="No fresh verified")
    gate.save(receipt, valid)
    flash("-Sbit", other, ok=False)
    print("PASS explicit and discovered receipts: canonical descriptor, SBIT, SHA and simulation binding")

    mask = (evidence / gate.BIT).with_suffix(".smsk")
    missing = flash("-Mode", "sram", "-Confirmation", receipt, "-Verify", ok=False, marker="SRAM readback requires")
    assert ".smsk" in missing and "cfg_connect" not in missing
    assert "cfg_verify -device_index" not in flash("-Mode", "sram", "-Confirmation", receipt)
    mask.write_bytes(b"synthetic SRAM readback mask")
    plan0 = flash("-Confirmation", receipt, "-CableIndex", 0, "-DeviceIndex", 3, "-Verify")
    plan1 = flash("-Confirmation", receipt, "-CableIndex", 1, "-DeviceIndex", 3, "-Verify")
    assert "image.smsk" in plan1 and "cfg_verify -device_index 3" in plan1
    mask.unlink()  # SPI flash verification below must work independently of SRAM readback.
    assert "cfg_set_cable_property -index 0 -freq 1MHz" in plan0 and "cfg_set_cable_property -index 1 -freq 1MHz" in plan1
    assert "cfg_read_device_property -mode 0 -device_index 3" in plan1 and "cfg_program -device_index 3" in plan1
    fpga = "The ID value is: 0x10521899"
    tcl_plan(plan1, fpga, "", True)
    tcl_plan(plan1, "The ID value is: 0x521899", "", True)
    for wrong in ("", "0x00511899", fpga + " 0x00511899"):
        tcl_plan(plan1, wrong, "", False)
    tcl_plan(plan1, fpga, "", False, cable_ok=False)
    flash("-Mode", "flash", "-Confirmation", receipt, ok=False, marker="fitted")
    for part, alias, jedec in (("GD25Q128E", "GD25Q128C", "0xC84018"), ("W25Q256JV", "W25Q256", "0xEF4019")):
        plan = flash("-Confirmation", receipt, "-Mode", "flash", "-FlashDevice", part, "-Verify")
        assert "cfg_jtag_flash_verify -device_index" in plan and "image.smsk" not in plan
        assert f"-device_name {alias} " in plan
        tcl_plan(plan, fpga, f"{alias} {jedec}", True)
        for wrong in ("N25Q256", "", "0xffffff", alias + " 0xffffff", f"Flash id is {jedec}, not supported"):
            tcl_plan(plan, fpga, wrong, False)
    print("PASS SRAM missing mask rejected before connection; SRAM verify with mask and flash verify without mask (DryRun)")
    log_test = '''$ErrorActionPreference='Stop'
$ast=[System.Management.Automation.Language.Parser]::ParseFile($env:FLASH_SCRIPT,[ref]$null,[ref]$null)
$fn=$ast.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-ProgrammingLog'},$true)
. ([scriptblock]::Create($fn.Extent.Text))
foreach($mode in 'sram','flash') {
 $prefix=if($mode -eq 'sram'){'cfg_'}else{'cfg_jtag_flash_'}
 $program="Executing : ${prefix}program -device_index 0 successfully."
 $good=$program+"`nExecuting : ${prefix}verify successfully."
 if (!(Test-ProgrammingLog $good $mode $true 0) -or !(Test-ProgrammingLog $program $mode $false 0)) {throw 'positive'}
 foreach($bad in ($program,($program+"`nverify failed"),($good+"`nmismatch"),($good+"`nE: error"),($good+"`nFAIL"),($good+"`nnot verified"))) {
    if(Test-ProgrammingLog $bad $mode $true 0){throw "false positive: $bad"}
 }
 if(Test-ProgrammingLog $good $mode $true 1){throw 'ignored exit code'}
}; $PSVersionTable.PSVersion.ToString()'''
    run([*PS, "-Command", log_test], root, dict(env, FLASH_SCRIPT=str(flash_script)), marker="5.1.")
    print("PASS cable index without frequency, selected FPGA/flash matches, program-ok/verify-fail rejection (PS 5.1)")

    dev = root / "mes50hp_devfast/out"
    image = file(dev, gate.BIT, b"development-only fixture")
    devdesc = dict(file=gate.BIT, top=gate.TOP, device=gate.DEVICE, dev_fast=True, official_signoff=False,
                   sbit=str(image), bytes=image.stat().st_size, sbit_sha256=gate.sha(image), **gate.fingerprint(repo))
    desc = dev / "devfast_bitstream.json"
    flash("-AllowDevFast", "-Sbit", image, ok=False)
    flash("-AllowRawSbit", "-Sbit", image, marker="RAW RECOVERY")
    flash("-AllowRawSbit", "-AllowDevFast", "-Sbit", image, ok=False)
    flash("-AllowRawSbit", "-Sbit", image, "-Mode", "flash", ok=False)
    flash("-AllowDevFast", "-Sbit", evidence/gate.BIT, ok=False)
    gate.save(desc, devdesc)
    flash("-AllowDevFast", "-Sbit", image, marker="DRY_RUN PASS")
    status = [*PS, "-File", repo / "dev_fast_flow.ps1", "-Action", "status"]
    file(root, "broken/Scripts/python.exe", "broken venv")
    probe_env = dict(env, VIRTUAL_ENV=str(root/"broken"), PATH=str(Path(sys.executable).parent) + os.pathsep + env["PATH"])
    run(status, root, probe_env, marker="FRESH")
    for bad in (dict(build_inputs_sha256="1"*64), dict(sbit_sha256="2"*64), dict(device="PGL25G")):
        gate.save(desc, {**devdesc, **bad})
        flash("-AllowDevFast", ok=False)
        run([*status, "-Python", sys.executable], root, env, ok=False, marker="STALE")
    gate.save(desc, devdesc)
    image.write_bytes(b"X" + image.read_bytes()[1:])
    flash("-AllowDevFast", ok=False, marker="HASH_MISMATCH")
    run([*status, "-Python", sys.executable], root, env, ok=False, marker="HASH_MISMATCH")
    image.unlink()
    run([*status, "-Python", sys.executable], root, env, ok=False, marker="STALE")
    print("PASS DevFast freshness, disk bytes, target, recovery isolation and broken Python fallback")

    runs = repo / "pds_prj/reports/board/ddr_routed/runs"
    good = runs / "mes50hp_board_valid"
    shutil.copytree(evidence, good)
    file(good, "[literal]/child.txt", "copy me")
    stale = file(runs, "mes50hp_board_stale/bitstream.json", "{}")
    os.utime(stale.parent, (good.stat().st_mtime + 60,)*2)
    receipt.unlink()
    # P1 regression: valid PDS evidence WITHOUT flash_confirmation.json must be rejected on ALL official entrypoints.
    flash(ok=False, marker="No fresh verified")
    flash("-EvidenceDir", good, ok=False, marker="flash_confirmation.json")
    flash("-Sbit", good / gate.BIT, ok=False, marker="flash_confirmation.json")
    flash("-Mode", "flash", "-FlashDevice", "GD25Q128E", "-EvidenceDir", good, ok=False, marker="flash_confirmation.json")
    # P2 regression: Chinese venv path under PowerShell 5.1 CP936 + PYTHONUTF8=1 resolves cleanly via ASCII probe.
    cjk_root = root / "紫光测试"
    subprocess.run([sys.executable, "-m", "venv", "--without-pip", str(cjk_root)],
                   check=True, capture_output=True, timeout=60)
    cjk_probe = '''$ErrorActionPreference='Stop'
. $env:GUARD_PS1
$p = Resolve-RepoPython '' $env:CJK_REPO
if ($p -notlike '*Scripts*python.exe') { throw "bad resolved python: $p" }
Write-Host 'CJK_PYTHON_OK'
'''
    run([*PS, "-Command", cjk_probe], root,
        dict(env, GUARD_PS1=str(repo / "scripts/video_guard.ps1"), CJK_REPO=str(root / "empty_repo"),
             VIRTUAL_ENV=str(cjk_root), PYTHONUTF8="1"),
        marker="CJK_PYTHON_OK")
    dest = root / "copy [verified]"
    driver = repo / "pds_prj/run_implementation.ps1"
    run([*PS, "-File", driver, "-Scope", "board", "-ReuseValid", "-EvidenceDir", dest,
         "-PdsBin", tools/"bin", "-Python", sys.executable], root, env, marker="REUSED_VALID_BUILD")
    assert (dest/"[literal]/child.txt").is_file()
    gate.verify(dest, repo, gate.load(dest/"bitstream.json"))
    bat = (repo/"dev_fast_flow.bat").read_bytes()
    assert bat.isascii() and b"\r\n" in bat and b"\n" not in bat.replace(b"\r\n", b"")
    sub = root/"menu"
    file(sub, "dev_fast_flow.bat", bat)
    file(sub, "dev_fast_flow.ps1", "param($Action)\nexit 37\n")
    for tail in ([], ["-Action", "status"]):
        result = subprocess.run(["cmd.exe", "/d", "/c", "dev_fast_flow.bat", *tail], cwd=sub, input=b"\r\n", capture_output=True)
        assert result.returncode == 37, result
    print("PASS missing-receipt rejection, CJK venv PS5.1 probe, literal copy/recheck, cmd menu exit 37, ASCII CRLF")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="wave2_flash_") as scratch:
        exercise(Path(scratch).resolve())
