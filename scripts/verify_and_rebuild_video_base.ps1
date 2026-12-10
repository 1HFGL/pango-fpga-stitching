[CmdletBinding()]
param(
    [string]$Python = '',
    [string]$PdsBin = '',
    [string]$OutputRoot = '',
    [switch]$ReuseValid,
    [switch]$FullHdl,
    [ValidateRange(0,24)][int]$PyJobs = 0,
    [ValidateRange(0,24)][int]$IoJobs = 0
)
$ErrorActionPreference = 'Stop'
$totalSw = [Diagnostics.Stopwatch]::StartNew()
$repo = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
. (Join-Path $PSScriptRoot 'video_guard.ps1')
$Python = Resolve-RepoPython $Python $repo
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

function Format-CliArg([string]$Arg) {
    if ($Arg -eq '') { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = $Arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Start-BgProcess([string]$Name, [string]$Executable, [string[]]$Arguments, [string]$WorkingDir) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Executable
    $psi.Arguments = (($Arguments | ForEach-Object { Format-CliArg $_ }) -join ' ')
    $psi.WorkingDirectory = $WorkingDir
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = New-Object Diagnostics.Process
    $proc.StartInfo = $psi
    $sw = [Diagnostics.Stopwatch]::StartNew()
    [void]$proc.Start()
    return @{
        Name = $Name
        Executable = $Executable
        Arguments = $Arguments
        Proc = $proc
        OutTask = $proc.StandardOutput.ReadToEndAsync()
        ErrTask = $proc.StandardError.ReadToEndAsync()
        Sw = $sw
        Done = $false
    }
}

function Finish-BgProcess([hashtable]$Handle) {
    if (!$Handle.Done) {
        $Handle.Proc.WaitForExit()
        $Handle.Sw.Stop()
        $Handle.Done = $true
    }
    $rc = $Handle.Proc.ExitCode
    $stdout = $Handle.OutTask.GetAwaiter().GetResult()
    $stderr = $Handle.ErrTask.GetAwaiter().GetResult()
    $Handle.Proc.Dispose()
    $text = if ($stderr) { $stdout + $stderr } else { $stdout }
    [IO.File]::WriteAllText((Join-Path $run "$($Handle.Name).log"), $text)
    return @{ ExitCode = $rc; Output = $text; Seconds = $Handle.Sw.Elapsed.TotalSeconds }
}

function Invoke-Logged([string]$Name, [string]$Executable, [string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    Write-Host "[$Name] $Executable $Arguments"
    & $Executable @Arguments 2>&1 | ForEach-Object { $_.ToString() } | Tee-Object -FilePath (Join-Path $run "$Name.log") | Out-Host
    $rc = $LASTEXITCODE
    if ($rc -ne 0) { throw "$Name failed with exit $rc. See $run/$Name.log" }
    $passed.Add($Name)
}

Write-Host "Video build and verification evidence: $run"
Push-Location -LiteralPath $stage
$activeBg = [Collections.Generic.List[hashtable]]::new()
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

    $shell = (Get-Process -Id $PID).Path
    $hdlInputs = (Get-VideoFingerprint $Python $guard $repo).build_inputs_sha256
    $hdlArgs = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',
        (Join-Path $repo 'sim/run_all_tests.ps1'),'-NoCache','-Python',$Python)
    if (!$FullHdl) { $hdlArgs += '-Fast' }
    Invoke-Logged 'hdl-regression' $shell $hdlArgs
    $hdlLog = Join-Path $run 'hdl-regression.log'
    $hdlModeTag = if ($FullHdl) { 'FULL(lossless)' } else { 'FAST(cold)' }
    $hdlBenchCount = 11
    $hdlPattern = '^PASS ' + $hdlBenchCount + ' testbench\(es\) \[' + [regex]::Escape($hdlModeTag) + ', jobs=\d+\] in [\d.,]+s\. Temporary library and transcript removed\.$'
    $hdlSummary = @(Select-String -LiteralPath $hdlLog -Pattern $hdlPattern)
    if ($hdlSummary.Count -ne 1 -or (Get-VideoFingerprint $Python $guard $repo).build_inputs_sha256 -ne $hdlInputs) {
        throw "Missing cold $hdlBenchCount-bench HDL PASS ($hdlModeTag) or inputs changed during simulation"
    }
    $pdsArgs = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$driver,'-Scope','board','-Python',$Python,'-EvidenceDir',$evidence)
    if ($PdsBin) { $pdsArgs += @('-PdsBin',$PdsBin) }
    if ($ReuseValid) { $pdsArgs += '-ReuseValid' }
    if ($IoJobs -gt 0) { $pdsArgs += @('-IoJobs',"$IoJobs") }
    Write-Host "[pds-board] starting in background (overlapped with parallel Python checks)..."
    $pdsHandle = Start-BgProcess -Name 'pds-board' -Executable $shell -Arguments $pdsArgs -WorkingDir $stage
    $activeBg.Add($pdsHandle)

    $pySpecs = @(
        @{ File='sim/check_rtl.py'; Args=@('--working-copy') }
        @{ File='sim/check_bitstream_guard.py'; Args=@() }
        @{ File='sim/check_cdc_paths.py'; Args=@() }
        @{ File='sim/check_camera_profile.py'; Args=@() }
        @{ File='sim/check_blend_reference.py'; Args=@() }
        @{ File='sim/check_auto_calib_geometry.py'; Args=@() }
        @{ File='scripts/calib_stereo_h.py'; Args=@('--self-test') }
        @{ File='scripts/uart_push_params.py'; Args=@('--self-test') }
        @{ File='scripts/fixed_golden_model.py'; Args=@('--vectors','.') }
        @{ File='sim/prepare_calibration_flow.py'; Args=@() }
        @{ File='sim/check_calibration_gate.py'; Args=@() }
        @{ File='sim/check_calibration_quality.py'; Args=@() }
        @{ File='sim/check_hdmi_capture_geometry.py'; Args=@() }
        @{ File='sim/check_capture_session.py'; Args=@() }
        @{ File='sim/check_acceptance_report.py'; Args=@() }
        @{ File='sim/check_report_entrypoints.py'; Args=@() }
        @{ File='sim/check_flash_flow.py'; Args=@() }
        @{ File='sim/check_release_flow.py'; Args=@() }
        @{ File='sim/check_udp_loopback.py'; Args=@() }
        @{ File='sim/check_host_loopback.py'; Args=@() }
        @{ File='sim/check_host_preview.py'; Args=@() }
        @{ File='sim/check_bringup_host.py'; Args=@('--project',$repo,'--out','bringup') }
        @{ File='scripts/pc_host_terminal.py'; Args=@('--self-test') }
        @{ File='scripts/pc_host_gui.py'; Args=@('--self-test') }
        @{ File='scripts/pc_host_gui.py'; Args=@('--self-test-hdmi') }
    )
    $pyConcurrency = if ($PyJobs -gt 0) { $PyJobs } else { [Math]::Min([Math]::Max([int]([Environment]::ProcessorCount / 2), 4), 12) }
    $pySw = [Diagnostics.Stopwatch]::StartNew()
    $pyOrder = [Collections.Generic.List[string]]::new()
    $pyQueue = New-Object 'Collections.Generic.Queue[hashtable]'
    foreach ($spec in $pySpecs) {
        $name = [IO.Path]::GetFileNameWithoutExtension($spec.File)
        if ($spec.Args -contains '--self-test-hdmi') { $name += '-hdmi' }
        $pyOrder.Add($name)
        $workDir = Join-Path $stage ("py_" + $name)
        [void][IO.Directory]::CreateDirectory($workDir)
        $pyQueue.Enqueue(@{
            Name = $name
            Args = (@('-B', (Join-Path $repo $spec.File)) + $spec.Args)
            Cwd = $workDir
        })
    }
    $pyRunning = [Collections.Generic.List[hashtable]]::new()
    while ($pyQueue.Count -gt 0 -or $pyRunning.Count -gt 0) {
        while ($pyQueue.Count -gt 0 -and $pyRunning.Count -lt $pyConcurrency) {
            $item = $pyQueue.Dequeue()
            $h = Start-BgProcess -Name $item.Name -Executable $Python -Arguments $item.Args -WorkingDir $item.Cwd
            $pyRunning.Add($h)
            $activeBg.Add($h)
        }
        $doneIdx = -1
        for ($i = 0; $i -lt $pyRunning.Count; $i++) {
            if ($pyRunning[$i].Proc.HasExited) { $doneIdx = $i; break }
        }
        if ($doneIdx -lt 0) {
            Start-Sleep -Milliseconds 20
            continue
        }
        $h = $pyRunning[$doneIdx]
        $pyRunning.RemoveAt($doneIdx)
        $res = Finish-BgProcess $h
        if ($res.ExitCode -ne 0) {
            Write-Host $res.Output
            throw "$($h.Name) failed with exit $($res.ExitCode). See $run/$($h.Name).log"
        }
        Write-Host ("[{0}] PASS ({1:F2}s)" -f $h.Name, $res.Seconds)
    }
    $pySw.Stop()
    foreach ($name in $pyOrder) { $passed.Add($name) }
    Write-Host ("All {0} Python verification checks passed in parallel in {1:F2}s (concurrency={2})." -f $pyOrder.Count, $pySw.Elapsed.TotalSeconds, $pyConcurrency)

    # Wait for overlapped PDS board build to finish.
    $pdsRes = Finish-BgProcess $pdsHandle
    Write-Host $pdsRes.Output
    if ($pdsRes.ExitCode -ne 0) { throw "pds-board failed with exit $($pdsRes.ExitCode). See $run/pds-board.log" }
    $passed.Add('pds-board')

    Invoke-Logged 'bitstream-status' $Python @('-B',$guard,'status','--repo',$repo,'--evidence',$evidence)
    $record = Get-Content -LiteralPath (Join-Path $evidence 'bitstream.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($hdlInputs -ne $record.build_inputs_sha256) { throw 'HDL and routed bitstream used different build inputs' }
    $hdlHasher = [Security.Cryptography.SHA256]::Create()
    $hdlStream = [IO.File]::OpenRead($hdlLog)
    try { $hdlLogSha = [BitConverter]::ToString($hdlHasher.ComputeHash($hdlStream)).Replace('-', '').ToLowerInvariant() }
    finally { $hdlStream.Dispose(); $hdlHasher.Dispose() }
    $confirmation = [ordered]@{
        status = 'READY_FOR_PROGRAMMING'
        board = 'MES50HP + MES-HDMI-BASE V1.1'
        physical_board_tested = $false
        bitstream_stale = $false
        pds_version = $record.pds_version
        rtl_sha256 = $record.rtl_sha256
        build_inputs_sha256 = $record.build_inputs_sha256
        hdl_regression = [ordered]@{ passed = $true; no_cache = $true; benches = $hdlBenchCount; mode = $hdlModeTag
            production_dimensions_verified = [bool]$FullHdl; summary = $hdlSummary[0].Line
            build_inputs_sha256 = $hdlInputs; log_sha256 = $hdlLogSha }
        sbit_sha256 = $record.sbit_sha256
        sbit = Join-Path $evidence $record.file
        descriptor = Join-Path $evidence 'bitstream.json'
        two_corner_sta = 'Slow/Fast setup, hold, recovery, removal and minimum pulse width: 0 violations'
        high_speed_io = '188/188'
        steps = $passed.ToArray()
    }
    $receipt = Join-Path $run 'flash_confirmation.json'
    $draft = Join-Path $run 'confirmation.tmp'
    [IO.File]::WriteAllText($draft, ($confirmation | ConvertTo-Json -Depth 3))
    $verified = Invoke-GuardStatus $Python $guard $repo $evidence $draft
    if ($verified.ExitCode -ne 0) { throw "Confirmation check failed: $($verified.Output)" }
    [IO.File]::Move($draft, $receipt)
    $totalSw.Stop()
    Write-Host ("READY_FOR_PROGRAMMING: $receipt (total {0:F1}s)" -f $totalSw.Elapsed.TotalSeconds)
} catch {
    foreach ($h in $activeBg) {
        if (!$h.Done) {
            try {
                if (!$h.Proc.HasExited) {
                    & taskkill.exe /T /F /PID $h.Proc.Id 2>&1 | Out-Null
                    $h.Proc.WaitForExit(5000) | Out-Null
                }
                $h.Proc.Dispose()
            } catch {}
            $h.Done = $true
        }
    }
    $_.Exception.Message | Out-File -Encoding UTF8 -LiteralPath (Join-Path $run 'blocked.log')
    throw
} finally {
    Pop-Location
    $env:PYTHONDONTWRITEBYTECODE = $previousBytecode
    foreach ($key in $childEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($key, $childEnvironment[$key], 'Process')
    }
}
