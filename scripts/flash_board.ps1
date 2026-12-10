[CmdletBinding()]
param(
    [ValidateSet('sram','flash')][string]$Mode = 'sram',
    [string]$Confirmation = '',
    [string]$EvidenceDir = '',
    [string]$Sbit = '',
    [switch]$AllowDevFast,
    [switch]$AllowRawSbit,
    [string]$PdsBin = '',
    [string]$Python = '',
    [ipaddress]$HostIp = '127.0.0.1',
    [ValidateRange(1,65535)][int]$Port = 65420,
    [ValidateRange(0,15)][int]$CableIndex = 0,
    [ValidateSet('15MHz','10MHz','7.5MHz','6MHz','5MHz','2MHz','1MHz','500KHz','300KHz','100KHz')][string]$CableFreq = '1MHz',
    [ValidateRange(0,15)][int]$DeviceIndex = 0,
    [ValidateSet('GD25Q128E','W25Q256JV')][string]$FlashDevice,
    [ValidateSet(11,12,59,60,107,108)][int]$FlashOpcode = 11,
    [switch]$Verify,
    [switch]$DryRun,
    [switch]$Yes
)
$ErrorActionPreference = 'Stop'
$sw = [Diagnostics.Stopwatch]::StartNew()
$repo = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$guard = Join-Path $repo 'pds_prj/diagnostics/video_bitstream_guard.py'

function Get-FileSha256([string]$Path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $s = [IO.File]::OpenRead($Path)
        try { return ([BitConverter]::ToString($sha.ComputeHash($s)).Replace('-','')).ToLowerInvariant() }
        finally { $s.Dispose() }
    } finally { $sha.Dispose() }
}

function Test-ProgrammingLog([string]$Text, [string]$Mode, [bool]$Verify, [int]$ExitCode) {
    $failure = '(?im)^\s*(?:E|Error):|\[error\]|\b(?:fail(?:ed|ures?|s|ing)?|mismatch(?:ed|es)?|unsuccessfully)\b|can''t be exec|no devices detected|\b(?:verify|verification)\b[^\r\n]*\berrors?\b|\bnot\b[^\r\n]*\b(?:successfully|verified|match)\b'
    if ($ExitCode -ne 0 -or $Text -match $failure) { return $false }
    $prefix = if ($Mode -eq 'flash') { 'cfg_jtag_flash_' } else { 'cfg_' }
    $success = '(?im)^(?:\s*Executing\s*:\s*)?{0}\b[^\r\n]*\bsuccessfully\b'
    return ($Text -match ($success -f ($prefix + 'program')) -and
            (!$Verify -or $Text -match ($success -f ($prefix + 'verify'))))
}

function Find-PdsBin([string]$Requested) {
    if ($Requested) {
        if (Test-Path -LiteralPath $Requested -PathType Leaf) { $Requested = Split-Path $Requested -Parent }
        $candidates = @(Join-Path $Requested 'cdt_cfg_shell.exe')
    } else {
        $candidates = @(
            'C:\Library\PDS_2022.2-SP6.7.1-ads\bin\cdt_cfg_shell.exe',
            'D:\PDS\PDS_2022.2-SP6.7.1-ads\bin\cdt_cfg_shell.exe',
            'D:\PDS\bin\cdt_cfg_shell.exe'
        )
        $candidates += @(Get-Command cdt_cfg_shell.exe -CommandType Application -All -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty Source)
    }
    foreach ($c in ($candidates | Select-Object -Unique)) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return (Split-Path $c -Parent) }
    }
    throw "cdt_cfg_shell.exe not found. Checked: $($candidates -join ', '). Specify -PdsBin."
}

. (Join-Path $PSScriptRoot 'video_guard.ps1')
$Python = Resolve-RepoPython $Python $repo
$PdsBin = Find-PdsBin $PdsBin
$cfgShell = Join-Path $PdsBin 'cdt_cfg_shell.exe'
$jtagServer = Join-Path $PdsBin 'cdt_js.exe'
if (!(Test-Path -LiteralPath $cfgShell -PathType Leaf)) { throw "Missing $cfgShell" }

function Get-GuardedTarget([string]$Directory, [string]$Receipt = '', [switch]$DevFast) {
    if ($Receipt) {
        $Receipt = (Resolve-Path -LiteralPath $Receipt).Path
        if (!$Directory) {
            $conf = Get-Content -LiteralPath $Receipt -Encoding UTF8 -Raw | ConvertFrom-Json
            $Directory = Split-Path -Parent $conf.descriptor
        }
    }
    $resolvedEvidence = (Resolve-Path -LiteralPath $Directory).Path
    if (!$DevFast -and !$Receipt) {
        foreach ($candidate in @(
            (Join-Path (Split-Path -Parent $resolvedEvidence) 'flash_confirmation.json'),
            (Join-Path $resolvedEvidence 'flash_confirmation.json')
        )) {
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $Receipt = (Resolve-Path -LiteralPath $candidate).Path
                break
            }
        }
        if (!$Receipt) {
            throw "Official programming requires a verified flash_confirmation.json receipt (HDL + PDS). Run scripts/verify_and_rebuild_video_base.ps1 or pass -Confirmation."
        }
    }
    $status = Invoke-GuardStatus $Python $guard $repo $resolvedEvidence $Receipt -DevFast:$DevFast -Json
    if ($status.ExitCode -ne 0) { throw "Bitstream guard rejected evidence: $($status.Output)" }
    $desc = $status.Output | ConvertFrom-Json
    [pscustomobject]@{ Path = (Join-Path $resolvedEvidence $desc.file); Sha = $desc.sbit_sha256; Evidence = $resolvedEvidence; Receipt = $Receipt }
}

if (($AllowDevFast -and $AllowRawSbit) -or (($AllowDevFast -or $AllowRawSbit) -and ($Confirmation -or $EvidenceDir -or $Mode -ne 'sram'))) {
    throw 'DevFast and raw recovery are separate SRAM-only modes; do not combine them with official evidence.'
}
if ($Mode -eq 'flash') {
    if (!$FlashDevice) { throw 'Specify the fitted MES50HP part with -FlashDevice GD25Q128E or W25Q256JV.' }
    $catalogPart, $jedec = if ($FlashDevice -eq 'GD25Q128E') { 'GD25Q128C','0x00C84018' } else { 'W25Q256','0x00EF4019' }
    if ($FlashDevice -eq 'GD25Q128E' -and $FlashOpcode -notin 11,59,107) { throw 'GD25Q128E requires a 24-bit address opcode' }
    $catalog = Join-Path $PdsBin '../arch/vendor/pango/arch/cdt/flash_list_cd.cfl'
    if (!(Select-String -LiteralPath $catalog -Quiet -Pattern ('\[\s*"' + $catalogPart + '"\s*,\s*"' + $jedec + '"'))) {
        throw "Installed PDS catalog does not identify $catalogPart with JEDEC $jedec"
    }
}
if ($Sbit) { $Sbit = (Get-Item -LiteralPath $Sbit).FullName }
if ($AllowRawSbit) {
    if (!$Sbit -or [IO.Path]::GetExtension($Sbit) -ne '.sbit') { throw 'Raw recovery requires an explicit -Sbit file.' }
    $targetSbit = $Sbit
    $expectedSha = Get-FileSha256 $Sbit
    $provenance = 'RAW RECOVERY (no provenance or freshness guarantee; SRAM only)'
} else {
    $target = $null
    if ($AllowDevFast) {
        $dir = if ($Sbit) { Split-Path -Parent $Sbit } else { Join-Path ([IO.Path]::GetTempPath()) 'mes50hp_devfast/out' }
        $target = Get-GuardedTarget $dir -DevFast
        $provenance = 'DEVFAST (non-signoff)'
    } elseif ($Confirmation -or $EvidenceDir -or $Sbit) {
        if (!$EvidenceDir -and !$Confirmation) { $EvidenceDir = Split-Path -Parent $Sbit }
        $target = Get-GuardedTarget $EvidenceDir $Confirmation
        $provenance = "OFFICIAL(evidence=$($target.Evidence))"
    } else {
        $vbRoot = Join-Path $repo 'pds_prj/reports/video_base_runs'
        if (Test-Path -LiteralPath $vbRoot -PathType Container) {
            foreach ($receipt in (Get-ChildItem -LiteralPath $vbRoot -File -Recurse -Filter 'flash_confirmation.json' | Sort-Object LastWriteTime -Descending)) {
                try { $target = Get-GuardedTarget '' $receipt.FullName; break }
                catch { Write-Verbose "Skipping $($receipt.FullName): $_" }
            }
        }
        if (!$target) { throw 'No fresh verified official bitstream with flash_confirmation.json. Run scripts/verify_and_rebuild_video_base.ps1.' }
        $provenance = "OFFICIAL(auto=$($target.Evidence))"
    }
    $targetSbit = (Get-Item -LiteralPath $target.Path).FullName
    if ($Sbit -and $Sbit -ne $targetSbit) { throw 'Requested SBIT path differs from guarded descriptor' }
    $expectedSha = $target.Sha.ToLowerInvariant()
    if ((Get-FileSha256 $targetSbit) -ne $expectedSha) { throw 'Guarded SBIT changed before staging' }
}

$sbitInfo = Get-Item -LiteralPath $targetSbit
$sramMask = $null
if ($Mode -eq 'sram' -and $Verify) {
    $sramMask = [IO.Path]::ChangeExtension($targetSbit, '.smsk')
    if (!(Test-Path -LiteralPath $sramMask -PathType Leaf)) {
        throw "SRAM readback requires the matching .smsk mask from the same build: $sramMask. For SRAM debugging omit -Verify. Flash verification (-Mode flash -Verify) does not require a SRAM mask."
    }
}
Write-Host "Flash plan:"
Write-Host "  Mode       : $Mode"
Write-Host "  Provenance : $provenance"
Write-Host "  Bitstream  : $targetSbit ($($sbitInfo.Length) bytes)"
Write-Host "  SHA-256    : $expectedSha"
if ($sramMask) { Write-Host "  SRAM mask  : $sramMask (staged beside image.sbit as image.smsk)" }
Write-Host "  Tool       : $cfgShell"
Write-Host "  JTAG Target: ${HostIp}:${Port} cable=$CableIndex device=$DeviceIndex"
if ($CableFreq) { Write-Host "  Cable Freq : $CableFreq" }
if ($Mode -eq 'flash') { Write-Host "  SPI Flash  : device=$FlashDevice opcode=$FlashOpcode" }

# 2. Build Tcl script using ASCII staging paths (cdt_cfg_shell requires ASCII cwd & paths).
$workDir = Join-Path ([IO.Path]::GetTempPath()) ('pango_flash_' + [guid]::NewGuid().ToString('N'))
if ($workDir -match '[^\x20-\x7e]|[{}]') { throw "TEMP must be a Tcl-safe ASCII path for cdt_cfg_shell: $workDir" }
$stagedSbit = (Join-Path $workDir 'image.sbit').Replace('\','/')
$stagedSfc = (Join-Path $workDir 'image.sfc').Replace('\','/')

$tclLines = [Collections.Generic.List[string]]::new()
$tclLines.Add([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'flash_preflight.tcl')))
$tclLines.Add('if {[catch {')
$tclLines.Add('cfg_set_tcl_break -flag true')
$tclLines.Add("require_completed cfg_connect -ip $HostIp -port $Port")
$tclLines.Add('cfg_set_options -report_detail TRUE')
$tclLines.Add("require_completed cfg_set_cable_property -index $CableIndex -freq $CableFreq")
$tclLines.Add('require_completed cfg_scan_chain')
$tclLines.Add("require_pgl50h [require_completed cfg_read_device_property -mode 0 -device_index $DeviceIndex]")
if ($Mode -eq 'sram') {
    $tclLines.Add("require_completed cfg_assign_file -file {$stagedSbit} -device_index $DeviceIndex")
    $tclLines.Add("cfg_program -device_index $DeviceIndex")
    if ($Verify) { $tclLines.Add("cfg_verify -device_index $DeviceIndex") }
} else {
    $tclLines.Add("require_board_flash [require_completed cfg_jtag_flash_scan_device -device_index $DeviceIndex] $catalogPart $jedec")
    $tclLines.Add("require_completed cfg_gen_sfc -sbit {$stagedSbit} -sfc {$stagedSfc} -device_name $catalogPart -opcode $FlashOpcode -fast_mode TRUE")
    $tclLines.Add("require_completed cfg_jtag_flash_assign_file -device_index $DeviceIndex -file {$stagedSfc}")
    $tclLines.Add("cfg_jtag_flash_program -device_index $DeviceIndex")
    if ($Verify) { $tclLines.Add("cfg_jtag_flash_verify -device_index $DeviceIndex") }
}
$tclLines.Add('cfg_disconnect')
$tclLines.Add('} reason]} { puts stderr "E: $reason"; exit 1 }')
$tclLines.Add('exit')
$tclText = ($tclLines -join "`n") + "`n"

if ($DryRun) {
    Write-Host "`n[DRY-RUN] Generated Tcl (hardware identity is checked only at execution; no JTAG access):"
    Write-Host $tclText
    $sw.Stop()
    Write-Host ("DRY_RUN PASS ({0:F2}s)." -f $sw.Elapsed.TotalSeconds)
    exit 0
}

if (!$Yes) {
    $ans = Read-Host "Proceed to program physical FPGA ($Mode)? Type YES to continue"
    if ($ans -ne 'YES') {
        Write-Host 'Aborted by user.'
        exit 2
    }
}

# 3. Ensure resident JTAG server (cdt_js.exe) is running so repeated flashes skip startup.
$jsProc = Get-Process -Name 'cdt_js' -ErrorAction SilentlyContinue
if (!$jsProc) {
    if (!(Test-Path -LiteralPath $jtagServer -PathType Leaf)) { throw "Missing JTAG server: $jtagServer" }
    Write-Host "Starting resident JTAG server: $jtagServer"
    Start-Process -FilePath $jtagServer -WorkingDirectory $PdsBin -WindowStyle Hidden | Out-Null
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    $ready = $false
    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            $tcp = New-Object Net.Sockets.TcpClient
            $ar = $tcp.BeginConnect($HostIp, $Port, $null, $null)
            if ($ar.AsyncWaitHandle.WaitOne(200) -and $tcp.Connected) {
                $tcp.EndConnect($ar)
                $tcp.Close()
                $ready = $true
                break
            }
            $tcp.Close()
        } catch {}
        Start-Sleep -Milliseconds 150
    }
    if (!$ready) { Write-Host "Warning: TCP ${HostIp}:${Port} did not answer within 5s; continuing with cfg_connect." }
}

# 4. Execute cdt_cfg_shell in ASCII work directory.
[void][IO.Directory]::CreateDirectory($workDir)
[void][IO.Directory]::CreateDirectory((Join-Path $workDir 'log'))
try {
    $localSbit = Join-Path $workDir 'image.sbit'
    Copy-Item -LiteralPath $targetSbit -Destination $localSbit -Force
    if ((Get-FileSha256 $localSbit) -ne $expectedSha) { throw 'Staged ASCII copy SHA-256 mismatch' }
    if ($sramMask) { Copy-Item -LiteralPath $sramMask -Destination (Join-Path $workDir 'image.smsk') -ErrorAction Stop }
    $tclPath = Join-Path $workDir 'program.tcl'
    [IO.File]::WriteAllText($tclPath, $tclText, [Text.Encoding]::ASCII)

    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $cfgShell
    $psi.Arguments = "-work_dir `"$($workDir.Replace('\','/'))`" -file program.tcl"
    $psi.WorkingDirectory = $workDir
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = New-Object Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $proc.WaitForExit()
    $rc = $proc.ExitCode
    $stdout = $outTask.GetAwaiter().GetResult()
    $stderr = $errTask.GetAwaiter().GetResult()
    $proc.Dispose()

    $fullLog = ($stdout + "`n" + $stderr).Trim()
    Write-Host $fullLog
    foreach ($name in 'cfg.log','configuration.log') {
        $cfgLogPath = Join-Path $workDir "log/$name"
        if (Test-Path -LiteralPath $cfgLogPath -PathType Leaf) { $fullLog += "`n" + [IO.File]::ReadAllText($cfgLogPath) }
    }
    if (!(Test-ProgrammingLog $fullLog $Mode $Verify $rc)) {
        throw "Programming failed (exit=$rc, mode=$Mode). Check JTAG cable, power, and output above."
    }
    $sw.Stop()
    Write-Host ("FLASH PASS mode=$Mode provenance=$provenance sha256=$expectedSha time={0:F2}s" -f $sw.Elapsed.TotalSeconds)
} finally {
    if (Test-Path -LiteralPath $workDir) {
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
