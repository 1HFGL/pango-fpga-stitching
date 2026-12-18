<#
.SYNOPSIS
    MES50HP DevFast workflow entrypoint (fast sim -> -DevFast incremental PnR -> fast SRAM flash).
    For daily iteration and board bring-up. Official acceptance still uses scripts/verify_and_rebuild_video_base.ps1.

.EXAMPLE
    .\dev_fast_flow.ps1                        # Default: fast sim + -DevFast incremental build
    .\dev_fast_flow.ps1 -Action build          # -DevFast build only (instant cache hit if inputs unchanged)
    .\dev_fast_flow.ps1 -Action flash          # Fast SRAM flash only (interactive YES prompt)
    .\dev_fast_flow.ps1 -Action build-flash    # -DevFast build + SRAM flash
    .\dev_fast_flow.ps1 -Action all            # Fast sim + -DevFast build + SRAM flash
    .\dev_fast_flow.ps1 -Action sim            # Fast sim + camera/blend reference checks only
    .\dev_fast_flow.ps1 -Action status         # Show DevFast bitstream freshness & corner timing summary
    .\dev_fast_flow.ps1 -Action menu           # Interactive menu (used when double-clicking dev_fast_flow.bat)
#>
[CmdletBinding()]
param(
    [ValidateSet('sim','build','flash','sim-build','build-flash','all','status','menu')]
    [string]$Action = 'sim-build',
    [switch]$LabOptCtrl,
    [ValidateRange(0,9999)][int]$PnRSeed = 0,
    [switch]$Compress,
    [switch]$Force,
    [switch]$Verify,
    [switch]$DryRun,
    [switch]$Yes,
    [string]$Python = '',
    [string]$PdsBin = ''
)

$ErrorActionPreference = 'Stop'
$flowSw = [Diagnostics.Stopwatch]::StartNew()
$repo = $PSScriptRoot

. (Join-Path $repo 'scripts/video_guard.ps1')

function Invoke-Step([string]$Title, [string]$Exe, [string[]]$ArgsList) {
    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "[$Title]" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
    $stepSw = [Diagnostics.Stopwatch]::StartNew()
    & $Exe @ArgsList
    $rc = $LASTEXITCODE
    $stepSw.Stop()
    if ($rc -ne 0) {
        throw "Step '$Title' failed with exit code $rc (elapsed $($stepSw.Elapsed.TotalSeconds.ToString('F1'))s)."
    }
    Write-Host ("[{0}] PASS ({1:F1}s)" -f $Title, $stepSw.Elapsed.TotalSeconds) -ForegroundColor Green
}

function Show-DevFastSummary([string]$PyExe) {
    $stageLeaf = if ($LabOptCtrl) { 'mes50hp_devfast_lab' } else { 'mes50hp_devfast' }
    $devOut = Join-Path ([IO.Path]::GetTempPath()) "$stageLeaf\out"
    $descPath = Join-Path $devOut 'devfast_bitstream.json'
    $rtrPath = Join-Path $devOut 'mes50hp_board_top.rtr'
    $diagDir = Join-Path $repo 'pds_prj\diagnostics'

    $pyCode = @'
import re, sys
from pathlib import Path

diag_dir, repo_root, desc_path, rtr_path, expect_lab_str = sys.argv[1:6]
sys.path.insert(0, diag_dir)
import video_bitstream_guard as g

cur = g.fingerprint(Path(repo_root))
print("Current RTL SHA-256   :", cur["rtl_sha256"])
print("Current Input SHA-256 :", cur["build_inputs_sha256"])

dp = Path(desc_path)
if not dp.is_file():
    sys.exit("DevFast Status        : STALE (descriptor missing; run -Action build)")

try:
    desc = g.load(dp)
    g.verify_devfast(dp.parent, desc, cur, Path(repo_root),
                     expected_lab_opt_ctrl=(expect_lab_str == "1"))
except (ValueError, KeyError, TypeError, OSError) as exc:
    sys.exit(f"DevFast Status        : STALE ({exc})")
print("DevFast Status        : FRESH (board, inputs and SBIT bytes match; not signoff)")
print("Bitstream Path        :", desc.get("sbit", ""))
print("Bitstream SHA-256     :", desc.get("sbit_sha256", ""))
print("LabOptCtrl Enabled    :", bool(desc.get("lab_opt_ctrl", False)))
print("Timing Met (all)      :", desc.get("timing_met"))

rp = Path(rtr_path)
if rp.is_file():
    lines = rp.read_text(encoding="utf-8", errors="ignore").splitlines()
    section = None
    summary = {}
    for line in lines:
        m = re.match(r"^\s*(Setup|Hold)\s+Summary\((Slow|Fast)\s+Corner\):", line)
        if m:
            section = f"{m.group(2)} {m.group(1)}"
            summary[section] = []
            continue
        if section and line.startswith("==="):
            section = None
            continue
        if section:
            m2 = re.match(r"^\s*(\S+)\s+(\S+)\s+(-?\d+\.\d+)\s+(-?\d+\.\d+)\s+(\d+)\s+(\d+)\s*$", line)
            if m2:
                summary[section].append((m2.group(1), m2.group(2), float(m2.group(3)), float(m2.group(4)), int(m2.group(5))))
    print("--- Timing Corner Summary ---")
    for sec in ("Slow Setup", "Slow Hold", "Fast Setup", "Fast Hold"):
        rows = summary.get(sec, [])
        if not rows:
            continue
        failing = [r for r in rows if r[4] > 0]
        worst = min(rows, key=lambda r: r[2])
        if failing:
            fail_desc = ", ".join(f"{r[0]}->{r[1]} WNS={r[2]:.3f}ns ({r[4]} ep)" for r in failing)
            print(f"  {sec:10s}: FAIL  | {fail_desc}")
        else:
            print(f"  {sec:10s}: PASS  | worst={worst[0]}->{worst[1]} slack={worst[2]:+.3f}ns")
'@

    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Yellow
    Write-Host "[DevFast Status & Timing Summary]" -ForegroundColor Yellow
    Write-Host "============================================================" -ForegroundColor Yellow
    $labFlag = if ($LabOptCtrl) { '1' } else { '0' }
    $pyCode | & $PyExe -B - $diagDir $repo $descPath $rtrPath $labFlag
    if ($LASTEXITCODE -ne 0) {
        throw "DevFast status check failed (exit=$LASTEXITCODE)."
    }
}

if ($Action -eq 'menu') {
    while ($true) {
        Write-Host ""
        Write-Host "============================================================" -ForegroundColor Cyan
        Write-Host "  MES50HP DevFast Flow" -ForegroundColor Cyan
        Write-Host "============================================================" -ForegroundColor Cyan
        Write-Host "  [1] Fast Sim + DevFast Build        (-Action sim-build)"
        Write-Host "  [2] DevFast Build Only              (-Action build)"
        Write-Host "  [3] Fast SRAM Flash Only            (-Action flash)"
        Write-Host "  [4] DevFast Build + SRAM Flash      (-Action build-flash)"
        Write-Host "  [5] Full Fast: Sim + Build + Flash  (-Action all)"
        Write-Host "  [6] Fast Sim Only                   (-Action sim)"
        Write-Host "  [7] Status & Timing Summary         (-Action status)"
        Write-Host "  [0] Exit"
        Write-Host "============================================================" -ForegroundColor Cyan
        $choice = (Read-Host "Select [1-7, 0 to exit]").Trim()
        switch ($choice) {
            '1' { $Action = 'sim-build';   break }
            '2' { $Action = 'build';       break }
            '3' { $Action = 'flash';       break }
            '4' { $Action = 'build-flash'; break }
            '5' { $Action = 'all';         break }
            '6' { $Action = 'sim';         break }
            '7' { $Action = 'status';      break }
            '0' { exit 0 }
            default { Write-Host "Invalid selection." -ForegroundColor Red; continue }
        }
        break
    }
}

$pyExe = Resolve-RepoPython $Python $repo
$psExe = (Get-Process -Id $PID).Path
Write-Host "MES50HP DevFast Flow | Action=$Action | Repo=$repo"
Write-Host "Python: $pyExe"

if ($Action -eq 'status') {
    Show-DevFastSummary $pyExe
    exit 0
}

$runSim   = $Action -in @('sim', 'sim-build', 'all')
$runBuild = $Action -in @('build', 'sim-build', 'build-flash', 'all')
$runFlash = $Action -in @('flash', 'build-flash', 'all')

if ($runSim) {
    $simScript = Join-Path $repo 'sim\run_all_tests.ps1'
    Invoke-Step '1/3 Fast ModelSim & RTL Checks' $psExe @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $simScript, '-Fast', '-Python', $pyExe
    )
    $camCheck = Join-Path $repo 'sim\check_camera_profile.py'
    if (Test-Path -LiteralPath $camCheck -PathType Leaf) {
        Invoke-Step '1b OV5640 Register Audit' $pyExe @('-B', $camCheck)
    }
    $blendCheck = Join-Path $repo 'sim\check_blend_reference.py'
    if (Test-Path -LiteralPath $blendCheck -PathType Leaf) {
        Invoke-Step '1c Blend Golden-Model Check' $pyExe @('-B', $blendCheck)
    }
    if ($LabOptCtrl) {
        Invoke-Step '1d Optical Lab Closed-Loop ModelSim' $psExe @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $simScript, '-Test', 'tb_opt_ctrl', '-NoCache', '-Python', $pyExe
        )
        $optCheck = Join-Path $repo 'sim\check_opt_ctrl.py'
        if (Test-Path -LiteralPath $optCheck -PathType Leaf) {
            Invoke-Step '1e Optical Lab Codec & Telemetry Check' $pyExe @('-B', $optCheck)
        }
    }
}

if ($runBuild) {
    $implScript = Join-Path $repo 'pds_prj\run_implementation.ps1'
    $buildArgs = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $implScript, '-Scope', 'board', '-DevFast', '-Python', $pyExe
    )
    if ($LabOptCtrl)   { $buildArgs += '-LabOptCtrl' }
    if ($PnRSeed -gt 0) { $buildArgs += @('-PnRSeed', "$PnRSeed") }
    if ($Compress)     { $buildArgs += '-Compress' }
    if ($Force)    { $buildArgs += '-Force' }
    if ($PdsBin)   { $buildArgs += @('-PdsBin', $PdsBin) }
    Invoke-Step '2/3 PDS -DevFast Incremental Build' $psExe $buildArgs
    Show-DevFastSummary $pyExe
}

if ($runFlash) {
    $flashScript = Join-Path $repo 'scripts\flash_board.ps1'
    $flashArgs = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $flashScript, '-Mode', 'sram', '-AllowDevFast', '-Python', $pyExe
    )
    if ($LabOptCtrl) {
        $labOut = Join-Path ([IO.Path]::GetTempPath()) 'mes50hp_devfast_lab\out'
        $labSbit = Join-Path $labOut 'mes50hp_board_top.sbit'
        $guardPy = Join-Path $repo 'pds_prj\diagnostics\video_bitstream_guard.py'
        & $pyExe -B $guardPy devfast-status --repo $repo --evidence $labOut --expect-lab --require-timing-met
        if ($LASTEXITCODE -ne 0) {
            throw 'Refusing to flash -LabOptCtrl bitstream: guard check (--expect-lab --require-timing-met) failed.'
        }
        $flashArgs += @('-Sbit', $labSbit)
    }
    if ($Verify) { $flashArgs += '-Verify' }
    if ($DryRun) { $flashArgs += '-DryRun' }
    if ($Yes)    { $flashArgs += '-Yes' }
    if ($PdsBin) { $flashArgs += @('-PdsBin', $PdsBin) }
    Invoke-Step '3/3 Fast SRAM Flash (-AllowDevFast)' $psExe $flashArgs
}

$flowSw.Stop()
Write-Host ""
Write-Host ("DEV_FAST_FLOW DONE (Action=$Action, total={0:F1}s)" -f $flowSw.Elapsed.TotalSeconds) -ForegroundColor Green
