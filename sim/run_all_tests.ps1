[CmdletBinding()]
param(
    [string]$ModelSimBin = 'C:/Library/modelsim/win64',
    [string]$Python = '',
    [ValidateSet('all','tb_top_skeleton','tb_dvp_sync_mon','tb_warp_bilinear','tb_dp_color_blend','tb_eth_udp_tx','tb_full_system','tb_production_stress','tb_uart_calibration','tb_board_bringup')]
    [string]$Test = 'all',
    [ValidateRange(-1,14)][int]$BringupCase = -1,
    [ValidateSet('none','warp','blend','uart','redisplay')][string]$Fault = 'none',
    [ValidateRange(0,100000)][int]$StallCycles = 0,
    [ValidateRange(0,1000000)][int]$StallPeriod = 0,
    [switch]$FullRateWindow
)
$ErrorActionPreference = 'Stop'
$faultBench = @{warp='tb_warp_bilinear'; blend='tb_dp_color_blend'; uart='tb_uart_calibration'; redisplay='tb_production_stress'}
if ($Fault -eq 'redisplay' -and ($Test -ne 'tb_production_stress' -or $StallCycles -ne 10811)) {
    throw 'Repeat-frame injection requires tb_production_stress at the 10811-cycle rejection boundary'
}
if ($FullRateWindow -and ($Test -ne 'tb_production_stress' -or $StallCycles -ne 0)) {
    throw 'FullRateWindow measures the unstalled production testbench'
}
if ($Fault -ne 'none' -and $Test -ne 'all' -and $Test -ne $faultBench[$Fault]) {
    throw "Fault $Fault requires testbench $($faultBench[$Fault]); selected $Test"
}
$project = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$base = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\')
$tempName = 'pango_' + [Guid]::NewGuid().ToString('N')
$runDir = Join-Path $base $tempName
if ($runDir -match '[^\x00-\x7F]') { throw 'ModelSim requires an ASCII TEMP path' }
if (Test-Path -LiteralPath $runDir) { throw 'Temporary path collision' }
New-Item -ItemType Directory -Path $runDir | Out-Null

function Invoke-Checked([string]$Program, [string[]]$Arguments) {
    $log = @(& $Program @Arguments 2>&1 | ForEach-Object { "$_" })
    $rc = $LASTEXITCODE
    $log | ForEach-Object { Write-Host $_ }
    if ($rc -ne 0) { throw "Command returned exit code ${rc}: $Program $Arguments" }
    $diagnostics = @($log -match '(?i)(?:\*\*\s+|^#\s*)(Warning|Error|Fatal)\s*:|\bFAIL\b|Errors:\s*[1-9]|Warnings:\s*[1-9]')
    if ($diagnostics.Count) {
        throw "Strict check failed in $Program. $($diagnostics[0])"
    }
    return $log
}
$benches = @('tb_top_skeleton','tb_dvp_sync_mon','tb_warp_bilinear','tb_dp_color_blend','tb_eth_udp_tx','tb_full_system','tb_production_stress','tb_uart_calibration','tb_board_bringup')
if ($Test -ne 'all') { $benches = @($Test) }
Push-Location -LiteralPath $runDir
try {
    if (!$Python) {
        $desktop = Join-Path $env:LOCALAPPDATA 'MES50HP-Stitch/venv/Scripts/python.exe'
        $installed = Join-Path $env:LOCALAPPDATA 'Python/pythoncore-3.14-64/python.exe'
        $Python = if (Test-Path -LiteralPath $desktop) { $desktop } elseif (Test-Path -LiteralPath $installed) { $installed } else { 'python' }
    }
    $null = Invoke-Checked $Python @('-B',(Join-Path $PSScriptRoot 'check_rtl.py'))
    & cmd.exe /d /c mklink /J rtl ('"' + (Join-Path $project 'rtl') + '"') | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Failed to link rtl' }
    & cmd.exe /d /c mklink /J sim ('"' + $PSScriptRoot + '"') | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Failed to link sim' }
    & cmd.exe /d /c mklink /J ddrip ('"' + (Join-Path $project 'pds_prj/ip/DDR3_50H') + '"') | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Failed to link ddrip' }
    $rtl = @(Get-Content -LiteralPath 'sim/filelist.f' | Where-Object { $_ -match '^\.\./rtl/.*\.v$' } | ForEach-Object { $_.Substring(3) })
    $sims = @($benches | ForEach-Object { "sim/$_.v" })
    if ($Test -in @('tb_production_stress','tb_board_bringup')) { $sims += 'sim/tb_full_system.v' }
    elseif ($StallCycles -ne 0 -or $StallPeriod -ne 0) { throw 'Stall parameters apply to tb_production_stress' }
    if ($StallPeriod -gt 0 -and $StallPeriod -le $StallCycles) { throw 'StallPeriod must exceed StallCycles' }
    if ($Fault -in @('warp','blend','redisplay')) {
        if ($Fault -eq 'warp') {
            $original = 'rtl/stitch/bilinear_interp.v'
            $before = 'rounded[15:8]'; $after = "(rounded[15:8] ^ 8'h08)"
        } elseif ($Fault -eq 'blend') {
            $original = 'rtl/blend/alpha_blender.v'
            $before = 'dp ? narrow : wide'; $after = 'dp ? wide : wide'
        } else {
            $original = 'rtl/ddr3_hub/ddr3_frame_hub.v'
            $before = 'if(read_boundary && (unseen_generation || published))'
            $after = 'if(read_boundary)'
        }
        $contents = [IO.File]::ReadAllText((Resolve-Path $original))
        if (!$contents.Contains($before)) { throw 'Missing mutation site' }
        [IO.File]::WriteAllText((Join-Path $runDir 'mutant.v'), $contents.Replace($before,$after))
        $rtl = @($rtl | ForEach-Object { if ($_ -eq $original) { 'mutant.v' } else { $_ } })
        Write-Host "INJECTION $Fault in temporary copy of $original"
    }
    foreach ($library in @('hardware','work')) {
        $null = Invoke-Checked "$ModelSimBin/vlib.exe" @($library)
        $flags = @('-work',$library,'-vlog01compat','-pedanticerrors','-lint','+incdir+rtl/include')
        if ($library -eq 'work') { $flags += '+define+SIM' }
        $sources = @($rtl)
        if ($library -eq 'work') { $sources += $sims }
        else { $sources += @('ddrip/rtl/pll/ipsxb_ddrphy_pll_v1_0.v','ddrip/DDR3_50H.v') }
        $log = Invoke-Checked "$ModelSimBin/vlog.exe" ($flags + $sources)
        if ($library -eq 'hardware' -and (($log -join "`n") -notmatch '(?m)^Top level modules:\s+mes50hp_board_top\s+End time:')) {
            throw 'Expected exactly one hardware root, mes50hp_board_top'
        }
        if (!($log -match 'Errors:\s*0,\s*Warnings:\s*0')) { throw "Missing strict compile summary for $library" }
    }
    if ($Test -in @('all','tb_warp_bilinear','tb_full_system','tb_eth_udp_tx')) {
        $scripts = Join-Path $project 'scripts'
        if ($Test -eq 'all') {
            $allPy = @(Get-ChildItem -LiteralPath $scripts -Filter '*.py' | ForEach-Object { $_.FullName })
            $null = Invoke-Checked $Python (@('-X','pycache_prefix=cache','-m','py_compile') + $allPy)
            foreach ($name in @('calib_stereo_h','uart_push_params','pc_host_terminal')) {
                $null = Invoke-Checked $Python @('-B',"$scripts/$name.py",'--self-test')
            }
            $null = Invoke-Checked $Python @('-B',(Join-Path $PSScriptRoot 'check_calibration_gate.py'))
        }
        if ($Test -eq 'all') {
            $null = Invoke-Checked $Python @('-B',"$scripts/fixed_golden_model.py",'--params','calibration.json',
                '--left','checker_left.png','--right','checker_right.png','--out','checker_panorama.png')
        }
        if ($benches -contains 'tb_warp_bilinear') {
            $null = Invoke-Checked $Python @('-B',"$scripts/fixed_golden_model.py",'--vectors','.')
        }
    }
    if ($benches -contains 'tb_uart_calibration') {
        $null = Invoke-Checked $Python @('-B',(Join-Path $PSScriptRoot 'prepare_calibration_flow.py'))
    }
    [IO.File]::WriteAllLines((Join-Path $runDir 'run.do'), @('onerror {quit -code 1 -f}', 'run -all', 'quit -f'))
    foreach ($bench in $benches) {
        if ($bench -eq 'tb_board_bringup') {
            $cases = if ($BringupCase -lt 0) { 0..14 } else { @($BringupCase) }
            foreach ($case in $cases) {
                $top = if ($case -eq 11) { 'tb_vga_polarity' } else { $bench }
                $result = Invoke-Checked "$ModelSimBin/vsim.exe" @('-c','-t','1ps','-onfinish','stop',"work.$top",'-do','run.do',"+AUDIT=$case")
                if (!($result -match "$top PASS")) { throw "Missing $top PASS for case $case" }
                if (($case -ge 5 -and $case -le 10) -or $case -eq 14) {
                    $null = Invoke-Checked $Python @('-B',(Join-Path $PSScriptRoot 'check_bringup_pixels.py'),"$case")
                }
            }
            if ($Test -eq 'all' -or $BringupCase -lt 0) {
                $null = Invoke-Checked $Python @('-B',(Join-Path $PSScriptRoot 'check_bringup_host.py'),'--project',$project,'--out',(Join-Path $runDir 'host'))
            }
            continue
        }
        $simArgs = @('-c','-t','1ps','-onfinish','stop',"work.$bench",'-do','run.do')
        if ($FullRateWindow) { $simArgs += '-gFULL_RATE_WINDOW=1' }
        if ($bench -eq 'tb_production_stress') { $simArgs += @("+STALL=$StallCycles","+PERIOD=$StallPeriod") }
        if ($bench -eq 'tb_uart_calibration' -and $Fault -eq 'uart') { $simArgs += '+BAD_UART_VALUE' }
        $log = Invoke-Checked "$ModelSimBin/vsim.exe" $simArgs
        $marker = if ($bench -eq 'tb_top_skeleton') { 'SKELETON_COMPILE_AND_ELAB_PASS' } else { "$bench PASS" }
        if (!($log -match [regex]::Escape($marker))) { throw "Missing $marker" }
        if ($Fault -ne 'none' -and $bench -eq $faultBench[$Fault]) {
            throw "Injected fault $Fault escaped detection in $bench"
        }
    }
    if ($benches -contains 'tb_eth_udp_tx') {
        $null = Invoke-Checked $Python @('-B',"$scripts/pc_host_terminal.py",'--check-wire','wire.hex')
    }
    if ($benches -contains 'tb_full_system') {
        $null = Invoke-Checked $Python @('-B',"$scripts/fixed_golden_model.py",'--frames','.', '--out',(Join-Path $PSScriptRoot 'out'))
    }
} finally {
    try {
        if ((Get-Location).Path -ne $runDir) { throw 'Unexpected cleanup working directory' }
        if (Test-Path -LiteralPath ddrip) {
            if (!((Get-Item -LiteralPath ddrip -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'ddrip is not a junction' }
            & cmd.exe /d /c 'rmdir ddrip'
            if ($LASTEXITCODE -ne 0) { throw 'Failed to detach ddrip' }
        }
        if (Test-Path -LiteralPath rtl) {
            if (!((Get-Item -LiteralPath rtl -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'rtl is not a junction' }
            & cmd.exe /d /c 'rmdir rtl'
            if ($LASTEXITCODE -ne 0) { throw 'Failed to detach rtl' }
        }
        if (Test-Path -LiteralPath sim) {
            if (!((Get-Item -LiteralPath sim -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'sim is not a junction' }
            & cmd.exe /d /c 'rmdir sim'
            if ($LASTEXITCODE -ne 0) { throw 'Failed to detach sim' }
        }
    } finally { Pop-Location }
    $resolved = (Resolve-Path -LiteralPath $runDir).Path
    if ((Split-Path $resolved -Parent) -ne $base -or (Split-Path $resolved -Leaf) -ne $tempName -or
        (Get-ChildItem -LiteralPath $resolved -Force -Recurse -Attributes ReparsePoint) -or
        ((Get-Item -LiteralPath $resolved -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unsafe temporary path' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
$null = Invoke-Checked $Python @('-B',(Join-Path $PSScriptRoot 'check_rtl.py'))
Write-Host "PASS $($benches.Count) testbench(es). Temporary library and transcript removed."
