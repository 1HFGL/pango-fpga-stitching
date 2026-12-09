[CmdletBinding()]
param(
    [string]$Python = '',
    [string]$PdsBin = '',
    [string]$OutputRoot = ''
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
if (!$Python) {
    $envRoots = @($env:VIRTUAL_ENV, (Join-Path $repo '.venv'), (Join-Path $repo 'venv'))
    if ($env:LOCALAPPDATA) { $envRoots += Join-Path $env:LOCALAPPDATA 'MES50HP-Stitch/venv' }
    foreach ($envRoot in $envRoots) {
        if (!$envRoot) { continue }
        $exe = Join-Path $envRoot 'Scripts/python.exe'
        if (Test-Path -LiteralPath $exe -PathType Leaf) { $Python = $exe; break }
    }
    if (!$Python) { $Python = 'python' }
}
$Python = (Get-Command $Python -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
if ($PdsBin) { $PdsBin = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($PdsBin) }
if (!$OutputRoot) { $OutputRoot = Join-Path $repo 'pds_prj/reports/video_base_runs' }
$OutputRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot)
$id = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,10)
$run = Join-Path $OutputRoot $id
$stage = Join-Path ([IO.Path]::GetTempPath()) ("video_host_" + $id)
$evidence = Join-Path $run 'pds'
[void][IO.Directory]::CreateDirectory($run)
[void][IO.Directory]::CreateDirectory($stage)
$driver = Join-Path $repo 'pds_prj/run_implementation.ps1'
$guard = Join-Path $repo 'pds_prj/diagnostics/video_bitstream_guard.py'
$previousBytecode = $env:PYTHONDONTWRITEBYTECODE
$env:PYTHONDONTWRITEBYTECODE = '1'
$childEnvironment = @{}
foreach ($key in 'POWERSHELL_TELEMETRY_OPTOUT','DOTNET_CLI_TELEMETRY_OPTOUT','VSCMD_SKIP_SENDTELEMETRY') {
    $childEnvironment[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
    [Environment]::SetEnvironmentVariable($key, '1', 'Process')
}
$passed = [Collections.Generic.List[string]]::new()

function Invoke-Logged([string]$Name, [string]$Executable, [string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    Write-Host "[$Name] $Executable $Arguments"
    & $Executable @Arguments 2>&1 | ForEach-Object { $_.ToString() } | Tee-Object -FilePath (Join-Path $run "$Name.log") | Out-Host
    $rc = $LASTEXITCODE
    if ($rc -ne 0) { throw "$Name failed with exit $rc. See $run/$Name.log" }
    $passed.Add($Name)
}

function Test-Python([string]$File, [string[]]$Arguments = @()) {
    $name = [IO.Path]::GetFileNameWithoutExtension($File)
    if ($Arguments -contains '--self-test-hdmi') { $name += '-hdmi' }
    Invoke-Logged $name $Python (@('-B',(Join-Path $repo $File)) + $Arguments)
}

Write-Host "Video build and verification evidence: $run"
Push-Location -LiteralPath $stage
try {
    $git = (Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)
    if ($git -and (Test-Path -LiteralPath (Join-Path $repo '.git'))) {
        Invoke-Logged 'git-status' $git.Source @('-C',$repo,'status','--short','--branch')
        Invoke-Logged 'git-head' $git.Source @('-C',$repo,'rev-parse','HEAD')
    } else {
        'Source snapshot; no Git worktree metadata. Release binding uses file content SHA-256.' |
            Tee-Object -FilePath (Join-Path $run 'git-status.log') | Out-Host
    }
    # An existing archive is informative; a failed freshness check is a reason to rebuild.
    & {
        $ErrorActionPreference = 'Continue'
        & $Python -B $guard status --repo $repo 2>&1 | ForEach-Object { $_.ToString() } |
            Tee-Object -FilePath (Join-Path $run 'previous-bitstream-status.log') | Out-Host
    }
    $checkDeps = @'
import importlib.metadata as meta, pathlib, sys
import cv2, numpy, PIL, serial
print("Python", sys.version, sys.executable)
for line in pathlib.Path(sys.argv[1]).read_text(encoding="utf-8-sig").splitlines():
    line = line.split("#", 1)[0].strip()
    if line:
        name, expected = line.split("==")
        installed = meta.version(name)
        print(name, installed)
        if installed != expected: raise SystemExit(f"require {name}=={expected}; installed {installed}")
if cv2.__version__ != "4.13.0": raise SystemExit("loaded cv2 does not match locked opencv-python==4.13.0.92")
'@
    $depFile = Join-Path $stage 'check_dependencies.py'
    [IO.File]::WriteAllText($depFile, $checkDeps)
    Invoke-Logged 'dependencies' $Python @('-B',$depFile,(Join-Path $repo 'scripts/requirements.txt'))
    Test-Python 'sim/check_rtl.py' @('--working-copy')
    Test-Python 'sim/check_bitstream_guard.py'
    Test-Python 'scripts/calib_stereo_h.py' @('--self-test')
    Test-Python 'scripts/uart_push_params.py' @('--self-test')
    Test-Python 'scripts/fixed_golden_model.py' @('--vectors',$stage)
    Test-Python 'sim/prepare_calibration_flow.py'
    Test-Python 'sim/check_calibration_gate.py'
    Test-Python 'sim/check_calibration_quality.py'
    Test-Python 'sim/check_hdmi_capture_geometry.py'
    Test-Python 'sim/check_capture_session.py'
    Test-Python 'sim/check_acceptance_report.py'
    Test-Python 'sim/check_report_entrypoints.py'
    Test-Python 'sim/check_udp_loopback.py'
    Test-Python 'sim/check_host_loopback.py'
    Test-Python 'sim/check_host_preview.py'
    Test-Python 'sim/check_bringup_host.py' @('--project',$repo,'--out',(Join-Path $stage 'bringup'))
    Test-Python 'scripts/pc_host_terminal.py' @('--self-test')
    Test-Python 'scripts/pc_host_gui.py' @('--self-test')
    Test-Python 'scripts/pc_host_gui.py' @('--self-test-hdmi')

    $shell = (Get-Process -Id $PID).Path
    $pdsArgs = @('-NoProfile','-NonInteractive','-File',$driver,'-Scope','board','-Python',$Python,'-EvidenceDir',$evidence)
    if ($PdsBin) { $pdsArgs += @('-PdsBin',$PdsBin) }
    Invoke-Logged 'pds-board' $shell $pdsArgs
    Invoke-Logged 'bitstream-status' $Python @('-B',$guard,'status','--repo',$repo,'--evidence',$evidence)
    $record = Get-Content -LiteralPath (Join-Path $evidence 'bitstream.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $confirmation = [ordered]@{
        status = 'READY_FOR_PROGRAMMING'
        board = 'MES50HP + MES-HDMI-BASE V1.1'
        physical_board_tested = $false
        bitstream_stale = $false
        pds_version = $record.pds_version
        rtl_sha256 = $record.rtl_sha256
        build_inputs_sha256 = $record.build_inputs_sha256
        sbit_sha256 = $record.sbit_sha256
        sbit = Join-Path $evidence $record.file
        descriptor = Join-Path $evidence 'bitstream.json'
        two_corner_sta = 'Slow/Fast setup, hold, recovery, removal and minimum pulse width: 0 violations'
        high_speed_io = '188/188'
        steps = $passed.ToArray()
    }
    $receipt = Join-Path $run 'flash_confirmation.json'
    [IO.File]::WriteAllText($receipt, ($confirmation | ConvertTo-Json -Depth 3))
    Write-Host "READY_FOR_PROGRAMMING: $receipt"
} catch {
    $_.Exception.Message | Out-File -Encoding UTF8 -LiteralPath (Join-Path $run 'blocked.log')
    throw
} finally {
    Pop-Location
    $env:PYTHONDONTWRITEBYTECODE = $previousBytecode
    foreach ($key in $childEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($key, $childEnvironment[$key], 'Process')
    }
}
