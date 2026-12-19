[CmdletBinding()]
param(
    [ValidateSet('board','core','core_pnr','strip','dp','clocks','pins','io')][string]$Scope = 'board',
    [string]$PdsBin = '',
    [switch]$IoZeroReference,
    [switch]$OemDdrReference,
    [string]$EvidenceDir,
    [string]$Python = '',
    [switch]$DevFast,
    [switch]$LabOptCtrl,
    [ValidateRange(0,9999)][int]$PnRSeed = 0,
    [switch]$Compress,
    [switch]$ReuseValid,
    [switch]$Force,
    [ValidateRange(0,24)][int]$IoJobs = 0
)
$ErrorActionPreference = 'Stop'
$totalSw = [Diagnostics.Stopwatch]::StartNew()
function Get-PdsSha256([string]$Path) {
    $hasher = [Security.Cryptography.SHA256]::Create()
    try {
        $stream = [IO.File]::OpenRead($Path)
        try { return [BitConverter]::ToString($hasher.ComputeHash($stream)).Replace('-','') }
        finally { $stream.Dispose() }
    } finally { $hasher.Dispose() }
}
function Format-ProcArg([string]$Arg) {
    if ($Arg -eq '') { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = $Arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}
function Start-AsyncJob([string]$Name, [string]$FileName, [string[]]$Arguments, [string]$WorkingDir, [string]$LogFile = '') {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.Arguments = (($Arguments | ForEach-Object { Format-ProcArg $_ }) -join ' ')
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
        Proc = $proc
        OutTask = $proc.StandardOutput.ReadToEndAsync()
        ErrTask = $proc.StandardError.ReadToEndAsync()
        Sw = $sw
        LogFile = $LogFile
        Done = $false
    }
}
function Complete-AsyncJob([hashtable]$Job) {
    if (!$Job.Done) {
        $Job.Proc.WaitForExit()
        $Job.Sw.Stop()
        $Job.Done = $true
    }
    $rc = $Job.Proc.ExitCode
    $stdout = $Job.OutTask.GetAwaiter().GetResult()
    $stderr = $Job.ErrTask.GetAwaiter().GetResult()
    $Job.Proc.Dispose()
    $text = if ($stderr) { $stdout + $stderr } else { $stdout }
    if ($Job.LogFile) { [IO.File]::WriteAllText($Job.LogFile, $text) }
    return @{ ExitCode = $rc; Output = $text; Seconds = $Job.Sw.Elapsed.TotalSeconds }
}
function Sync-DirectoryIfChanged([string]$SrcDir, [string]$DstDir) {
    [void][IO.Directory]::CreateDirectory($DstDir)
    $srcRoot = (Resolve-Path -LiteralPath $SrcDir).Path.TrimEnd('\','/')
    $srcFiles = @{}
    foreach ($f in Get-ChildItem -LiteralPath $srcRoot -File -Recurse) {
        $rel = $f.FullName.Substring($srcRoot.Length + 1)
        $srcFiles[$rel] = $f
        $dstPath = Join-Path $DstDir $rel
        $needCopy = $true
        if (Test-Path -LiteralPath $dstPath -PathType Leaf) {
            $df = Get-Item -LiteralPath $dstPath
            if ($df.Length -eq $f.Length -and (Get-PdsSha256 $df.FullName) -eq (Get-PdsSha256 $f.FullName)) {
                $needCopy = $false
            }
        }
        if ($needCopy) {
            [void][IO.Directory]::CreateDirectory((Split-Path $dstPath -Parent))
            Copy-Item -LiteralPath $f.FullName -Destination $dstPath -Force
        }
    }
    foreach ($df in Get-ChildItem -LiteralPath $DstDir -File -Recurse -ErrorAction SilentlyContinue) {
        $rel = $df.FullName.Substring($DstDir.TrimEnd('\','/').Length + 1)
        if (!$srcFiles.ContainsKey($rel)) { Remove-Item -LiteralPath $df.FullName -Force }
    }
}
function Sync-FileIfChanged([string]$SrcPath, [string]$DstPath) {
    if (Test-Path -LiteralPath $DstPath -PathType Leaf) {
        if ((Get-Item -LiteralPath $SrcPath).Length -eq (Get-Item -LiteralPath $DstPath).Length -and
            (Get-PdsSha256 $SrcPath) -eq (Get-PdsSha256 $DstPath)) { return }
    }
    [void][IO.Directory]::CreateDirectory((Split-Path $DstPath -Parent))
    Copy-Item -LiteralPath $SrcPath -Destination $DstPath -Force
}
function Find-VideoPdsBin([string]$Requested) {
    if ($Requested) {
        if ([IO.Path]::GetFileName($Requested) -eq 'pds_shell.exe') { $Requested = Split-Path $Requested -Parent }
        $candidates = @(Join-Path $Requested 'pds_shell.exe')
    } else {
        $candidates = @('C:\Library\PDS_2022.2-SP6.7.1-ads\bin\pds_shell.exe',
            'D:\PDS\PDS_2022.2-SP6.7.1-ads\bin\pds_shell.exe', 'D:\PDS\bin\pds_shell.exe')
        if (Test-Path -LiteralPath 'D:\PDS' -PathType Container) {
            $candidates += @(Get-ChildItem -LiteralPath 'D:\PDS' -Filter 'pds_shell.exe' -File -Recurse -ErrorAction SilentlyContinue |
                Select-Object -ExpandProperty FullName)
        }
        $candidates += @(Get-Command pds_shell.exe -CommandType Application -All -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty Source)
    }
    $unknown = @()
    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        if (!(Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
        $item = Get-Item -LiteralPath $candidate
        $version = "$($item.VersionInfo.ProductVersion) $($item.VersionInfo.FileVersion)"
        # Prefer native executable metadata; install-directory names also identify normal PDS layouts.
        $identifier = if ($version -match '20\d\d\.\d+-SP') { $version } else { "$version $($item.FullName)" }
        if ($identifier -match '2022\.2-SP6\.7\.1(?![\d.])') { return $item.DirectoryName }
        if ($identifier -notmatch '20\d\d\.\d+[- ]SP') { $unknown += $item.DirectoryName }
    }
    # Some unpacked vendor programs have no version resource. The native STA release evidence must
    # still identify the exact tool version before the image can be approved.
    if ($unknown.Count -eq 1) { return $unknown[0] }
    throw "PDS 2022.2-SP6.7.1 pds_shell.exe missing or ambiguous. Checked $($candidates -join ', '). Specify -PdsBin for a custom installation."
}

if ($Scope -eq 'board' -and !$OemDdrReference) {
    $PdsBin = Find-VideoPdsBin $PdsBin
} elseif (!$PdsBin) {
    $full = 'C:/Library/PDS_2022.2-SP6.7.1-ads/bin'
    $PdsBin = if (Test-Path (Join-Path $full 'pds_shell.exe')) {
        $full
    } else { 'C:/Library/PDS_2022.2-SP1-Lite/bin' }
}
. (Join-Path $PSScriptRoot '../scripts/video_guard.ps1')
$Python = Resolve-RepoPython $Python (Join-Path $PSScriptRoot '..')
if ($IoZeroReference -and $Scope -ne 'io') { throw 'The zero-delay reference requires -Scope io' }
if ($DevFast -and ($Scope -ne 'board' -or $OemDdrReference)) { throw '-DevFast requires -Scope board without -OemDdrReference' }
if ($LabOptCtrl -and !$DevFast) { throw '-LabOptCtrl is restricted to -DevFast dev builds (official signoff bitstream is locked to OPT_CTRL_EN=0)' }
if ($PnRSeed -gt 0 -and !$DevFast) { throw '-PnRSeed is restricted to -DevFast dev builds (official signoff seed is locked in mes50hp_stitch.pds)' }
if ($Compress -and !$DevFast) { throw '-Compress is restricted to -DevFast dev builds (official signoff bitstream flags are locked)' }
if ($ReuseValid -and ($DevFast -or $Scope -ne 'board' -or $OemDdrReference)) { throw '-ReuseValid requires official -Scope board build' }
if ($EvidenceDir) {
    if ($Scope -notin @('board','core_pnr','io')) { throw 'EvidenceDir requires a routed board, core or I/O run' }
    $EvidenceDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($EvidenceDir)
}
if ($OemDdrReference -and $Scope -ne 'board') { throw 'The original DDR PLL comparison requires -Scope board' }
$shell = Join-Path $PdsBin 'pds_shell.exe'
if (!(Test-Path -LiteralPath $shell -PathType Leaf)) { throw "Missing $shell" }
$videoGuard = Join-Path $PSScriptRoot 'diagnostics/video_bitstream_guard.py'
$sourceRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$videoBuild = $Scope -eq 'board' -and !$OemDdrReference -and !$DevFast

# Optional input-hash reuse for official board builds: if an existing evidence dir
# cryptographically passes video_bitstream_guard.py status for current inputs, skip rebuilding.
if ($ReuseValid -and !$Force) {
    $candidates = [Collections.Generic.List[IO.DirectoryInfo]]::new()
    $runsDir = Join-Path $PSScriptRoot 'reports/board/ddr_routed/runs'
    if (Test-Path -LiteralPath $runsDir -PathType Container) {
        Get-ChildItem -LiteralPath $runsDir -Directory -Filter 'mes50hp_board_*' -ErrorAction SilentlyContinue | ForEach-Object { $candidates.Add($_) }
    }
    $vbRuns = Join-Path $PSScriptRoot 'reports/video_base_runs'
    if (Test-Path -LiteralPath $vbRuns -PathType Container) {
        Get-ChildItem -LiteralPath $vbRuns -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $p = Join-Path $_.FullName 'pds'
            if (Test-Path -LiteralPath (Join-Path $p 'bitstream.json') -PathType Leaf) { $candidates.Add((Get-Item -LiteralPath $p)) }
        }
    }
    $prodDir = Join-Path $PSScriptRoot 'reports/board/ddr_routed/production'
    if (Test-Path -LiteralPath (Join-Path $prodDir 'bitstream.json') -PathType Leaf) { $candidates.Add((Get-Item -LiteralPath $prodDir)) }
    foreach ($cand in ($candidates | Sort-Object LastWriteTime -Descending)) {
        if (!(Test-Path -LiteralPath (Join-Path $cand.FullName 'bitstream.json') -PathType Leaf)) { continue }
        $guardOut = Invoke-GuardStatus $Python $videoGuard $sourceRoot $cand.FullName
        if ($guardOut.ExitCode -eq 0) {
            if ($EvidenceDir -and ($EvidenceDir -ne $cand.FullName)) {
                if ((Test-Path -LiteralPath $EvidenceDir) -and @(Get-ChildItem -LiteralPath $EvidenceDir -Force).Count) {
                    throw "A video board build requires an empty evidence directory: $EvidenceDir"
                }
                [void][IO.Directory]::CreateDirectory($EvidenceDir)
                foreach ($child in (Get-ChildItem -LiteralPath $cand.FullName -Force)) {
                    Copy-Item -LiteralPath $child.FullName -Destination $EvidenceDir -Recurse -Force
                }
                $verifyOut = Invoke-GuardStatus $Python $videoGuard $sourceRoot $EvidenceDir
                if ($verifyOut.ExitCode -ne 0) { throw "Reused evidence copy failed verification: $($verifyOut.Output)" }
                Write-Output "REUSED_VALID_BUILD source=$($cand.FullName) copied_to=$EvidenceDir"
                Write-Output $verifyOut.Output
            } else {
                Write-Output "REUSED_VALID_BUILD evidence=$($cand.FullName)"
                Write-Output $guardOut.Output
            }
            $totalSw.Stop()
            Write-Output ("PDS build reused in {0:F2}s (inputs unchanged, SHA-256 verified)." -f $totalSw.Elapsed.TotalSeconds)
            exit 0
        }
    }
}

if ($DevFast) {
    $stageName = if ($LabOptCtrl) { 'mes50hp_devfast_lab' } else { 'mes50hp_devfast' }
    $stage = Join-Path ([IO.Path]::GetTempPath()) $stageName
} else {
    $stage = Join-Path ([IO.Path]::GetTempPath()) ("mes50hp_{0}_{1}" -f $Scope,[guid]::NewGuid().ToString('N'))
}
if ($stage -match '[^\x00-\x7f]') { throw "Set TEMP to an ASCII path for PDS." }
$project = Join-Path $stage 'pds_prj'
if ($videoBuild) {
    if (!$EvidenceDir) {
        $EvidenceDir = Join-Path $PSScriptRoot ("reports/board/ddr_routed/runs/" + (Split-Path $stage -Leaf))
    }
    if ((Test-Path -LiteralPath $EvidenceDir) -and @(Get-ChildItem -LiteralPath $EvidenceDir -Force).Count) {
        throw "A video board build requires an empty evidence directory: $EvidenceDir"
    }
}
[void][IO.Directory]::CreateDirectory($project)
$manifestPath = Join-Path $project 'mes50hp_stitch.pds'

if ($DevFast) {
    # DevFast persistent incremental workspace: sync only changed files so PDS preserves unchanged artifacts.
    $devOutDir = if ($EvidenceDir) { $EvidenceDir } else { Join-Path $stage 'out' }
    [void][IO.Directory]::CreateDirectory($devOutDir)
    $devStampPath = Join-Path $stage 'devfast_inputs.json'
    $curFp = Get-VideoFingerprint $Python $videoGuard $sourceRoot
    $devBitPath = Join-Path $devOutDir 'mes50hp_board_top.sbit'
    $devDescPath = Join-Path $devOutDir 'devfast_bitstream.json'
    $effLabSeed = if ($PnRSeed -gt 0) { $PnRSeed } elseif ($LabOptCtrl) { 19 } else { 58 }
    $labCdcSrc = Join-Path $PSScriptRoot 'diagnostics/mes50hp_lab_opt_cdc.fdc'
    $labHdmiSrc = Join-Path $PSScriptRoot 'diagnostics/mes50hp_lab_hdmi_in.fdc'
    $curLabCdcSha = if ($LabOptCtrl) {
        if (!(Test-Path -LiteralPath $labCdcSrc -PathType Leaf)) { throw "Missing $labCdcSrc" }
        Get-PdsSha256 $labCdcSrc
    } else { '' }
    $curLabHdmiSha = if ($LabOptCtrl) {
        if (!(Test-Path -LiteralPath $labHdmiSrc -PathType Leaf)) { throw "Missing $labHdmiSrc" }
        Get-PdsSha256 $labHdmiSrc
    } else { '' }
    if (!$Force -and (Test-Path -LiteralPath $devDescPath -PathType Leaf) -and (Test-Path -LiteralPath $devBitPath -PathType Leaf)) {
        try {
            $prevDesc = Get-Content -LiteralPath $devDescPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ([bool]$prevDesc.compressed -eq [bool]$Compress -and
                [bool]$prevDesc.lab_opt_ctrl -eq [bool]$LabOptCtrl -and
                [string]$prevDesc.lab_cdc_sha256 -eq $curLabCdcSha -and
                [string]$prevDesc.lab_hdmi_fdc_sha256 -eq $curLabHdmiSha -and
                [int]($prevDesc.pnr_seed) -eq $effLabSeed -and
                (Invoke-GuardStatus $Python $videoGuard $sourceRoot $devOutDir -DevFast).ExitCode -eq 0) {
                $totalSw.Stop()
                Write-Output ("DEVFAST_CACHE_HIT sbit=$devBitPath timing_met=$($prevDesc.timing_met) lab_opt_ctrl=$([bool]$prevDesc.lab_opt_ctrl) compressed=$($prevDesc.compressed) time={0:F2}s (NOT FOR OFFICIAL SIGNOFF)" -f $totalSw.Elapsed.TotalSeconds)
                exit 0
            }
        } catch {}
    }

    Sync-DirectoryIfChanged (Join-Path $PSScriptRoot '../rtl') (Join-Path $stage 'rtl')
    Sync-FileIfChanged (Join-Path $PSScriptRoot 'stitch_params.vh') (Join-Path $project 'stitch_params.vh')
    foreach ($dirName in @('constraints','ip')) {
        Sync-DirectoryIfChanged (Join-Path $PSScriptRoot $dirName) (Join-Path $project $dirName)
    }
    $labTag = 'OPT=0'
    if ($LabOptCtrl) {
        Sync-FileIfChanged $labHdmiSrc (Join-Path $project 'constraints/mes50hp_lab_hdmi_in.fdc')
        Sync-FileIfChanged $labCdcSrc (Join-Path $project 'constraints/mes50hp_lab_opt_cdc.fdc')
        $stagedBoard = Join-Path $stage 'rtl/board/mes50hp_board_top.v'
        $boardSrc = [IO.File]::ReadAllText($stagedBoard)
        $optRegex = 'parameter integer OPT_CTRL_EN\s*=\s*0'
        $hdmiRegex = 'parameter integer OPT_HDMI_RX\s*=\s*0'
        $portMarker = '/\*\s*LAB_HDMI_IN_PORTS\s*\*/'
        $declBlock = '(?s)/\*\s*LAB_HDMI_IN_DECLS_BEGIN\s*\*/.*?/\*\s*LAB_HDMI_IN_DECLS_END\s*\*/'
        if ([regex]::Matches($boardSrc, $optRegex).Count -ne 1) {
            throw 'Cannot locate OPT_CTRL_EN = 0 default in staged mes50hp_board_top.v'
        }
        if ([regex]::Matches($boardSrc, $hdmiRegex).Count -ne 1) {
            throw 'Cannot locate OPT_HDMI_RX = 0 default in staged mes50hp_board_top.v'
        }
        if ([regex]::Matches($boardSrc, $portMarker).Count -ne 1) {
            throw 'Cannot locate LAB_HDMI_IN_PORTS marker in staged mes50hp_board_top.v'
        }
        if ([regex]::Matches($boardSrc, $declBlock).Count -ne 1) {
            throw 'Cannot locate LAB_HDMI_IN_DECLS_BEGIN..END block in staged mes50hp_board_top.v'
        }
        $hdmiPortDecl = ",`r`n    output wire        hdmi_rx_rst_n,`r`n    output wire        hdmi_rx_scl,`r`n    inout  wire        hdmi_rx_sda,`r`n    input  wire        hdmi_rx_pclk,`r`n    input  wire        hdmi_rx_de,`r`n    input  wire [7:0]  hdmi_rx_g"
        $boardPatched = [regex]::Replace($boardSrc, $optRegex, 'parameter integer OPT_CTRL_EN = 1')
        $boardPatched = [regex]::Replace($boardPatched, $hdmiRegex, 'parameter integer OPT_HDMI_RX = 1')
        $boardPatched = [regex]::Replace($boardPatched, $portMarker, $hdmiPortDecl)
        $boardPatched = [regex]::Replace($boardPatched, $declBlock, '/* LAB_HDMI_IN_PORTS expanded to physical pins */')
        if ($boardPatched -ne $boardSrc) { [IO.File]::WriteAllText($stagedBoard, $boardPatched) }
        $labTag = 'OPT=1|HDMI=1|' + $curLabCdcSha + '|' + $curLabHdmiSha
    }
    $fastPnrCmd = "(_command cmd_pnr (_gci_state (_integer 0)) (_option mode (_string `"fast`")) (_option fix_hold_violation (_switch ON)) (_option fix_hold_violation_in_route (_switch ON)) (_option fix_hold_violation_threshold_for_clk_tree (_integer 150)) (_option refineplacement_iteration (_integer 10)) (_option gplace_seed (_integer $effLabSeed)))"
    # Keep the tuned performance PnR settings when -LabOptCtrl is enabled so the hardware bring-up bitstream meets DDR3 & video STA cleanly.
    $pnrModeTag = if ($LabOptCtrl) { "PNR=perf|seed=$effLabSeed" } else { $fastPnrCmd }
    $srcPdsHash = (Get-PdsSha256 (Join-Path $PSScriptRoot 'mes50hp_stitch.pds')) + '|' + $pnrModeTag + '|' + $labTag
    $pdsStamp = Join-Path $stage 'devfast_pds.sha256'
    $pdsChanged = $Force -or !(Test-Path -LiteralPath $manifestPath -PathType Leaf) -or
                  !(Test-Path -LiteralPath $pdsStamp -PathType Leaf) -or
                  ([IO.File]::ReadAllText($pdsStamp).Trim() -ne $srcPdsHash)
    if ($pdsChanged) {
        $devManifest = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'mes50hp_stitch.pds'))
        if (!$LabOptCtrl) {
            $pnrRegex = '\(_command cmd_pnr[^\r\n]+\)'
            if ([regex]::Matches($devManifest, $pnrRegex).Count -ne 1) { throw 'Cannot locate cmd_pnr in mes50hp_stitch.pds for -DevFast' }
            $devManifest = [regex]::Replace($devManifest, $pnrRegex, $fastPnrCmd)
        } else {
            $seedRegex = '\(_option gplace_seed \(_integer \d+\)\)'
            if ([regex]::Matches($devManifest, $seedRegex).Count -ne 1) { throw 'Cannot locate gplace_seed in mes50hp_stitch.pds' }
            $devManifest = [regex]::Replace($devManifest, $seedRegex, "(_option gplace_seed (_integer $effLabSeed))")
        }
        if ($LabOptCtrl) {
            $cdcEntry = '(_file "constraints/mes50hp_cdc.fdc" (_format fdc) (_timespec "2026-11-22T10:00:00"))'
            if (!$devManifest.Contains($cdcEntry)) { throw 'Cannot locate mes50hp_cdc.fdc entry in mes50hp_stitch.pds' }
            $devManifest = $devManifest.Replace(
                $cdcEntry,
                $cdcEntry +
                "`r`n            (_file `"constraints/mes50hp_lab_hdmi_in.fdc`" (_format fdc) (_timespec `"2026-12-19T17:15:00`"))" +
                "`r`n            (_file `"constraints/mes50hp_lab_opt_cdc.fdc`" (_format fdc) (_timespec `"2026-12-18T09:30:00`"))"
            )
        }
        [IO.File]::WriteAllText($manifestPath, $devManifest)
        [IO.File]::WriteAllText($pdsStamp, $srcPdsHash)
    }
    if ($Force) {
        foreach ($d in @('compile','synthesize','device_map','place_route','report_timing')) {
            $p = Join-Path $project $d
            if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force }
        }
    }
} else {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../rtl') -Destination $stage -Recurse
    foreach ($name in @('mes50hp_stitch.pds','stitch_params.vh','constraints','ip')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $project -Recurse
    }
}
# Also stage the PDS simulation-only source and its shared UART test driver.
foreach ($simFile in @('tb_auto_calib.v','board_uart_tasks.vh')) {
    Sync-FileIfChanged (Join-Path $sourceRoot "sim/$simFile") (Join-Path $stage "sim/$simFile")
}
if ($videoBuild) {
    & $Python -B $videoGuard capture --repo $sourceRoot --stage $stage
    if ($LASTEXITCODE -ne 0) { throw 'Staged video source check failed' }
}
if ($Scope -ne 'board' -or $OemDdrReference) {
    # The partial-design probes and supplier reference do not have the eight placed reset drivers.
    $manifest = [IO.File]::ReadAllText($manifestPath)
    $routeWidget = '(?ms)^ *\(_widget wgt_edit_route_cons \(_input\r?\n.*?^ *\)\)\r?\n'
    if ([regex]::Matches($manifest,$routeWidget).Count -ne 1) { throw 'Missing board RCF widget' }
    [IO.File]::WriteAllText($manifestPath,[regex]::Replace($manifest,$routeWidget,''))
}
if ($OemDdrReference) {
    $package = Join-Path $PSScriptRoot '../MES50HP_v2.rar'
    $memberRoot = 'MES50HP_v2/2_Demo/10_HDMI_DDR3_OV5640_test/source/rtl/DDR3_50H'
    $originals = @{
        'DDR3_50H.v' = 'AE813469959C26ACC528A7348DC6DA3DF55CECF892182C9CB4BBABC8301EF6F3'
        'DDR3_50H_ddrphy_top.v' = 'D1F0D0A75419FA4C6386AAD3F8CF063C9F39BBF863B35E91B298A4EBDA3BBD1F'
        'rtl/ipsxb_rst_sync_v1_1.v' = '6A2BED550881E00A4343AF4628A3047F0852CB8D28DD03FF1D3BBBD64C2C72E9'
        'rtl/pll/ipsxb_ddrphy_pll_v1_0.v' = '0A47F7F471E89F5F3C32C6DE7F46DEBB5C3EC522CF3D2593BEBF2530A63BA866'
        'rtl/ddrphy/ipsxb_ddrphy_slice_top_v1_4.v' = '674603E7131EC40D10BB16665C93585174B132139BCDF6DC846AA16DA6171783'
    }
    foreach ($file in $originals.Keys) {
        $member = "$memberRoot/$file"
        & tar -xf $package -C $stage $member
        if ($LASTEXITCODE -ne 0) { throw "Cannot extract the MES50HP wrapper $file" }
        $original = Join-Path $stage $member
        if ((Get-PdsSha256 $original) -ne $originals[$file]) {
            throw "Unexpected MES50HP wrapper revision for $file"
        }
        Copy-Item -LiteralPath $original -Destination (Join-Path $project "ip/DDR3_50H/$file") -Force
    }
    $boardFile = Join-Path $stage 'rtl/board/mes50hp_board_top.v'
    $boardText = [IO.File]::ReadAllText($boardFile)
    $sharedPorts = 'DDR3_50H phy\(\.ref_clk\(clk_50m\),\.ref50_global\(ref50_global\),\s*\.phy_pll_reset\(phy_pll_reset\),\.phy_ioclk_gate\(phy_ioclk_gate\),\s*\.shared_ioclk\(shared_ioclk\),\.shared_locked\(shared_locked\),'
    if ([regex]::Matches($boardText,$sharedPorts).Count -ne 1) { throw 'Cannot identify shared DDR clock connections' }
    $connections = @(
        'assign ref50_global=clk_50m;'
        '    assign phy_pll_reset=!sys_rst_n;'
        "    assign phy_ioclk_gate=1'b1;"
        '    DDR3_50H phy(.ref_clk(clk_50m),'
    ) -join [Environment]::NewLine
    [IO.File]::WriteAllText($boardFile,[regex]::Replace($boardText,$sharedPorts,$connections))
    $constraintFile = Join-Path $project 'constraints/mes50hp_timing_template.fdc'
    $constraintText = [IO.File]::ReadAllText($constraintFile)
    # The five-PLL supplier reference retains its original reset placement.
    $projectResetLoc = '(?m)^define_attribute \{i:phy\.u_ddrphy_top\.ddrphy_reset_ctrl\.(?:ddrphy_(?:rst_n|dll_rst)_rg|u_ddrphy_rstn_sync\.sig_async_r[12]\[0\]|u_(?:ddrphy_rstn|dll_rst)_sync\.align_release\.release_on_fall)\} \{PAP_LOC\} [^\r\n]+\r?\n?'
    $constraintText = [regex]::Replace($constraintText, $projectResetLoc, '')
    $localReleaseLoc = '(?m)^define_attribute \{i:phy\.u_ddrphy_top\.ddrphy_slice_top\.[^}]+\} \{PAP_LOC\} [^\r\n]+\r?\n?'
    $constraintText = [regex]::Replace($constraintText, $localReleaseLoc, '')
    $phase = '(?m)^(create_generated_clock -name \{(clk_ddr_ui|ddr_gate_clk|ddr_ioclk[0-2])\}[^\r\n]*?) -edges \{1 2 3\} -edge_shift \{[^}]+\}'
    if ([regex]::Matches($constraintText,$phase).Count -ne 5) { throw 'Cannot restore five OEM clock waveforms' }
    $constraintText = [regex]::Replace($constraintText,$phase,{
        param($m)
        $ratio = if ($m.Groups[2].Value -like 'ddr_ioclk*') { 8 } else { 2 }
        $m.Groups[1].Value + " -multiply_by {$ratio} -divide_by {1}"
    })
    $sharedLoc = 'define_attribute {i:core.u_sys_clk_rst.master_pll.pll} {PAP_LOC} {PLL_158_179}'
    $originalLoc = 'define_attribute {i:phy.u_ipsxb_ddrphy_pll_1.u_pll_e3} {PAP_LOC} {PLL_158_179}'
    if (!$constraintText.Contains($sharedLoc)) { throw 'Missing DDR region 2 PLL placement' }
    [IO.File]::WriteAllText($constraintFile,$constraintText.Replace($sharedLoc,$originalLoc))
}
$action = 'report_timing'
if ($Scope -notin @('board','core_pnr')) {
    $manifest = [regex]::Replace([IO.File]::ReadAllText($manifestPath),'(?m)^\s*\(_file "constraints/mes50hp_cdc\.fdc".*$', '')
    [IO.File]::WriteAllText($manifestPath,$manifest)
}
if ($Scope -notin @('board','core_pnr','io')) {
    $manifest = [IO.File]::ReadAllText($manifestPath)
    $manifest = [regex]::Replace($manifest,'(?m)^\s*\(_file "constraints/mes50hp_(io|dvp_budget)\.fdc".*$', '')
    [IO.File]::WriteAllText($manifestPath,$manifest)
}
if ($Scope -in @('clocks','core_pnr','io')) {
    $inputs = @('../rtl/common/stitch_primitives.v','../rtl/clk_rst/sys_clk_rst.v')
    if ($Scope -in @('clocks','core_pnr')) {
        $source = [IO.File]::ReadAllText((Join-Path $project 'ip/DDR3_50H/DDR3_50H.v'))
        $divider = [regex]::Match($source,'(?s)localparam real\s+CLKIN_FREQ.*?localparam\s+PLL_DUTY1\s*=\s*\d+\s*;')
        $cells = [regex]::Match($source,'(?s)GTP_CLKBUFG u_clkbufg\s*\(.*?GTP_CLKBUFG u_clkbufg_gate\s*\(.*?\);')
        if (!$divider.Success -or !$cells.Success) { throw 'Missing production PHY clock declarations' }
        [IO.File]::WriteAllText((Join-Path $project 'probe_phy_clock_cells.vh'),$divider.Value + [Environment]::NewLine + $cells.Value)
        $probeTop = 'mes50hp_clock_probe'
        if ($Scope -eq 'core_pnr') {
            $probeTop = 'mes50hp_core_pnr_probe'
            $board = [IO.File]::ReadAllText((Join-Path $stage 'rtl/board/mes50hp_board_top.v'))
            $prefix = $board.Substring(0,$board.IndexOf('`ifdef SIM'))
            $portPattern = '(?s)output wire mem_rst_n,mem_ck,.*?inout wire \[31:0\] mem_dq'
            if ([regex]::Matches($prefix,$portPattern).Count -ne 1 -or !$prefix.Contains('mes50hp_ms7210_init hdmi_init')) {
                throw 'Cannot identify production core, HDMI and DDR interface boundary'
            }
            $prefix = [regex]::Replace($prefix,$portPattern,'output wire [2:0] region_pin')
            $prefix = $prefix.Replace('module mes50hp_board_top','module '+$probeTop)
            $prefix = $prefix.Replace('    top_dual_stitch #(', "    wire [5:0] digit_select;`n    wire [7:0] digit_segments;`n    top_dual_stitch #(")
            $prefix = $prefix.Replace('.seg_sel(),','.seg_sel(digit_select),').Replace('.seg_data(),','.seg_data(digit_segments),')
            [IO.File]::WriteAllText((Join-Path $project 'probe_core_board.vh'),$prefix)
            $clockProbe = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'diagnostics/mes50hp_clock_probe.v'))
            $phy = [regex]::Match($clockProbe,'(?s)module mes50hp_probe_phy\b.*?endmodule')
            if (!$phy.Success) { throw 'Missing native clock probe' }
            [IO.File]::WriteAllText((Join-Path $project 'probe_phy.v'),$phy.Value)
            $production = [regex]::Matches([IO.File]::ReadAllText($manifestPath),'\(_file "(\.\./rtl/[^"]+\.v)"')
            $inputs = @($production | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -notmatch 'mes50hp_board_top\.v$' })
            $inputs += 'probe_phy.v'
        }
        $inputs += 'ip/DDR3_50H/rtl/pll/ipsxb_ddrphy_pll_v1_0.v'
    } else {
        $probeTop = 'mes50hp_io_probe'
        $inputs += '../rtl/capture/dvp_rx_channel.v','../rtl/display/hdmi_tx_packer.v','../rtl/net/eth_udp_tx.v'
        if ($IoZeroReference) {
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'diagnostics/ov5640_aperture.fdc') -Destination (Join-Path $project 'constraints/mes50hp_dvp_budget.fdc') -Force
        }
    }
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot "diagnostics/$probeTop.v") -Destination $project
    $manifest = [IO.File]::ReadAllText($manifestPath)
    $inputs += "$probeTop.v"
    $rows = foreach ($file in $inputs) {
        $top = if ($file -eq "$probeTop.v") { ' + "'+$probeTop+'"' } else { '' }
        '(_file "'+$file+'"'+$top+' (_format verilog) (_timespec "2026-11-21T00:00:00"))'
    }
    $sourceWidget = '(_widget wgt_my_design_src (_input '+($rows -join [Environment]::NewLine)+'))'
    $manifest = [regex]::Replace($manifest,'(?s)\(_widget wgt_my_design_src.*?(?=\(_widget wgt_import_logic_con_file)',$sourceWidget+[Environment]::NewLine)
    [IO.File]::WriteAllText($manifestPath,$manifest)
    $timing = Join-Path $project 'constraints/mes50hp_timing_template.fdc'
    $commands = Get-Content -LiteralPath $timing | Where-Object {
        ($Scope -eq 'core_pnr' -or $_ -notmatch '^set_false_path') -and $_ -notmatch 'define_attribute.*(?:ddrphy_reset_ctrl|ddrphy_slice_top)'
    }
    [IO.File]::WriteAllLines($timing,[string[]]$commands)
    $pads = Join-Path $project 'constraints/mes50hp_pins.fdc'
    if ($Scope -eq 'io') {
        $commands = foreach ($line in Get-Content -LiteralPath $timing) {
            if ($line -match '^create_generated_clock -name \{(clk_ddr_ui|ddr_)' -or $line -match '^define_attribute \{i:phy\.') { continue }
            if ($line -match '^\s*-group ') {
                $line -replace ' (?:clk_ddr_ui|ddr_ioclk[0-2]|ddr_gate_clk)(?=[ }])',''
            } else { $line }
        }
        [IO.File]::WriteAllLines($timing,[string[]]$commands)
        $padLines = Get-Content -LiteralPath $pads | Where-Object {
            $_ -match '\{p:(clk_50m|sys_rst_n|cam_[lr]_(pclk|data\[\d\]|href|vsync)|hdmi_(pclk|rgb\[\d+\]|de|hsync|vsync)|eth_(txc|txd\[\d\]|tx_ctl)|led\[[01]\])\}'
        }
    } else {
        $padLines = foreach ($line in Get-Content -LiteralPath $pads) {
            if ($Scope -eq 'core_pnr') {
                if ($line -notmatch '\{p:mem_') { $line }
            } elseif ($line -match '\{p:(clk_50m|sys_rst_n|cam_[lr]_pclk|hdmi_pclk|eth_txc|eth_tx_ctl|led\[\d\])\}') { $line }
            foreach ($pair in @(@('mem_a[3]','region_pin[0]'),@('mem_dq[16]','region_pin[1]'),@('mem_a[0]','region_pin[2]'))) {
                if ($line.Contains('{p:'+$pair[0]+'}') -and $line -notmatch 'PAP_IO_(DDR_|VREF_)') {
                    $line.Replace($pair[0],$pair[1])
                }
            }
        }
    }
    [IO.File]::WriteAllLines($pads,[string[]]$padLines)
} elseif ($Scope -eq 'pins') {
    $source = [IO.File]::ReadAllText((Join-Path $stage 'rtl/board/mes50hp_board_top.v'))
    $header = [regex]::Match($source,'(?s)module mes50hp_board_top\b.*?\);')
    if (!$header.Success) { throw 'Missing board top port declarations' }
    [IO.File]::WriteAllText((Join-Path $project 'probe_board_ports.vh'),$header.Value.Replace('mes50hp_board_top','mes50hp_pad_probe'))
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'diagnostics/mes50hp_pad_probe.v') -Destination $project
    $manifest = [IO.File]::ReadAllText($manifestPath)
    $widget = '(_widget wgt_my_design_src (_input (_file "mes50hp_pad_probe.v" + "mes50hp_pad_probe" (_format verilog) (_timespec "2026-11-21T00:00:00"))))'
    $manifest = [regex]::Replace($manifest,'(?s)\(_widget wgt_my_design_src.*?(?=\(_widget wgt_import_logic_con_file)',$widget+[Environment]::NewLine)
    [IO.File]::WriteAllText($manifestPath,$manifest)
    [IO.File]::WriteAllText((Join-Path $project 'constraints/mes50hp_timing_template.fdc'),'create_clock -name {clk_50m} [get_ports {clk_50m}] -period {20.000}')
} elseif ($Scope -ne 'board') {
    $tops = @{core='top_dual_stitch'; strip='strip_cache_4b'; dp='dp_seam_finder'}
    $top = $tops[$Scope]
    $manifest = [IO.File]::ReadAllText($manifestPath).Replace(' + "mes50hp_board_top"','')
    $target = [regex]::new('(\(_file "[.][.]/rtl/[^"]*/?' + $top + '\.v")')
    if (($target.Matches($manifest)).Count -ne 1) { throw "Cannot select diagnostic top $top" }
    $manifest = $target.Replace($manifest,('$1 + "' + $top + '"'))
    $manifest = [regex]::Replace($manifest,'(?s)\(_widget wgt_my_ips_src.*?(?=\(_widget wgt_import_logic_con_file)','')
    $manifest = $manifest.Replace('constraints/mes50hp_timing_template.fdc','kernel.fdc')
    $manifest = [regex]::Replace($manifest,'(?m)^\s*\(_file "constraints/mes50hp_pins\.fdc".*$', '')
    if ($Scope -eq 'core') {
        $action = 'synthesize'
        $constraint = "# Core-only area measurement. Board and PHY are outside this top."
    } else {
        $constraint = 'create_clock -name {clk_vout} [get_ports {clk_vout}] -period {20.325203} -waveform {0 10.162602}'
    }
    [IO.File]::WriteAllText((Join-Path $project 'kernel.fdc'),$constraint)
    [IO.File]::WriteAllText($manifestPath,$manifest)
}
$log = Join-Path $stage 'shell.log'
$modeTag = if ($DevFast -and $LabOptCtrl) { 'DEVFAST+LAB_OPT_CTRL(non-signoff)' } elseif ($DevFast) { 'DEVFAST(non-signoff)' } else { 'OFFICIAL' }
Write-Output "PDS scope=$Scope mode=$modeTag action=$action stage=$stage"
$pdsSw = [Diagnostics.Stopwatch]::StartNew()
Push-Location -LiteralPath $project
try {
    & $shell -project $manifestPath -run $action *> $log
    $nativeCode = $LASTEXITCODE
} finally { Pop-Location }
$pdsSw.Stop()
Get-Content -LiteralPath $log -Tail 12
$failed = Select-String -LiteralPath $log -Pattern '^E:|Program Error Out|[Pp]rocess .* failed' -Quiet
$finished = Select-String -LiteralPath $log -Pattern ('(?i)Action ' + $action + ': Real time elapsed') -Quiet
if ($nativeCode -ne 0 -or $failed -or !$finished) { exit 1 }
Write-Output ("Core PDS ($action) completed in {0:F1}s." -f $pdsSw.Elapsed.TotalSeconds)

# DevFast path: skip the 34 post-PnR read-only audits and emit a dev-only bitstream directly.
if ($DevFast) {
    $database = @(Get-ChildItem -LiteralPath (Join-Path $project 'place_route') -Filter '*_pnr.adf' -File)
    if ($database.Count -ne 1) { throw 'Expected a unique routed database for -DevFast bitstream' }
    $designName = $database[0].BaseName -replace '_pnr$',''
    $report = Get-Item -LiteralPath (Join-Path $project "report_timing/$designName.rtr")
    if ($designName -ne 'mes50hp_board_top' -or
        !(Select-String -LiteralPath $report.FullName -Quiet -Pattern '^\| Device\s*:\s*PGL50H\s*$') -or
        !(Select-String -LiteralPath $report.FullName -Quiet -Pattern '^\| Design\s*:\s*mes50hp_board_top\s*$')) {
        throw 'DevFast routed timing report does not identify the PGL50H board top'
    }
    $met = [bool](Select-String -LiteralPath $report.FullName -Pattern 'Design Summary : All Constraints Met' -Quiet)
    $bitWork = Join-Path $stage 'devfast_bitstream'
    [void][IO.Directory]::CreateDirectory($bitWork)
    $dbPath = $database[0].FullName.Replace('\','/')
    $compFlag = if ($Compress) { ' -compress_bitstream TRUE' } else { '' }
    $tcl = "set_arch -family Logos -device PGL50H -speedgrade -6 -package FBG484`ngen_bit_stream -force_to_run -input_db_file {$dbPath}$compFlag`n"
    [IO.File]::WriteAllText((Join-Path $bitWork 'bitstream.tcl'), $tcl)
    $bitSw = [Diagnostics.Stopwatch]::StartNew()
    Push-Location -LiteralPath $bitWork
    try {
        & $shell -file bitstream.tcl *> bitstream.log
        if ($LASTEXITCODE -ne 0 -or !(Select-String -LiteralPath bitstream.log -Quiet -Pattern 'Action gen_bit_stream: Real time elapsed')) {
            throw 'PDS -DevFast bitstream generation failed'
        }
    } finally { Pop-Location }
    $bitSw.Stop()
    $files = @(Get-ChildItem -LiteralPath (Join-Path $bitWork 'generate_bitstream') -Filter '*.sbit' -File)
    if ($files.Count -ne 1 -or $files[0].Length -eq 0) { throw 'Missing unique generated -DevFast bitstream' }
    if ((Get-VideoFingerprint $Python $videoGuard $sourceRoot).build_inputs_sha256 -ne $curFp.build_inputs_sha256 -or
        ($LabOptCtrl -and (Get-PdsSha256 $labCdcSrc) -ne $curLabCdcSha)) {
        throw 'Build inputs changed during the DevFast run'
    }
    $outSbit = Join-Path $devOutDir 'mes50hp_board_top.sbit'
    Copy-Item -LiteralPath $files[0].FullName -Destination $outSbit -Force
    Copy-Item -LiteralPath (Join-Path $bitWork 'bitstream.log') -Destination $devOutDir -Force
    Copy-Item -LiteralPath $report.FullName -Destination $devOutDir -Force
    $descriptor = [ordered]@{
        dev_fast = $true
        top = 'mes50hp_board_top'
        device = 'PGL50H'
        official_signoff = $false
        bitstream_stale = $true
        timing_met = $met
        lab_opt_ctrl = [bool]$LabOptCtrl
        lab_cdc_sha256 = $curLabCdcSha
        lab_hdmi_fdc_sha256 = $curLabHdmiSha
        pnr_seed = $effLabSeed
        compressed = [bool]$Compress
        rtl_sha256 = $curFp.rtl_sha256
        build_inputs_sha256 = $curFp.build_inputs_sha256
        routed_sha256 = Get-PdsSha256 $database[0].FullName
        sbit_sha256 = Get-PdsSha256 $outSbit
        bytes = $files[0].Length
        file = 'mes50hp_board_top.sbit'
        sbit = $outSbit
        warning = 'DEVFAST non-signoff bitstream (34 post-PnR audits skipped). Do not use for official acceptance.'
    }
    [IO.File]::WriteAllText($devDescPath, ($descriptor | ConvertTo-Json))
    $totalSw.Stop()
    Write-Output ("DEVFAST PASS timing_met=$met lab_opt_ctrl=$([bool]$LabOptCtrl) compressed=$([bool]$Compress) bytes=$($files[0].Length) bit_s={0:F1}s total_s={1:F1}s sbit=$outSbit (NOT FOR OFFICIAL SIGNOFF)" -f $bitSw.Elapsed.TotalSeconds, $totalSw.Elapsed.TotalSeconds)
    if (!$met) { Write-Output "WARNING: -DevFast timing not met; review $(Join-Path $devOutDir "$designName.rtr")" }
    exit 0
}
if ($Scope -eq 'pins' -or $Scope -eq 'board') {
    $placed = @(Get-ChildItem -LiteralPath (Join-Path $project 'place_route') -Filter '*_prr.prt')
    $mapped = @(Get-ChildItem -LiteralPath (Join-Path $project 'device_map') -Filter '*.pcf')
    if ($placed.Count -ne 1 -or $mapped.Count -ne 1) { throw 'Missing pad reports' }
    $balls = @{}
    foreach ($line in Get-Content -LiteralPath $placed[0].FullName) {
        $columns = $line.Split('|')
        # 2022 inserts an extra I/O-site column before the port. Both end
        # with the logical port, direction, and explicit lock status.
        if ($columns.Count -ge 6 -and $columns[-1] -eq 'YES') { $balls[$columns[-3]] = $columns[0] }
    }
    $electrical = @{}
    foreach ($line in Get-Content -LiteralPath $mapped[0].FullName) {
        if ($line -match '^def_port \{([^}]+)\} (.*)$') { $electrical[$Matches[1]] = $Matches[2] }
    }
    $audit = @(Import-Csv -LiteralPath (Join-Path $PSScriptRoot 'reports/board_pin_audit.csv'))
    foreach ($row in $audit) {
        $options = @($electrical[$row.port] -split ' ')
        $expected = @("LOC=$($row.ball)","VCCIO=$($row.bank_voltage_V)","IOSTANDARD=$($row.io_standard)")
        if ($row.port -match '^mem_dq(s(_n)?)?\[') { $expected += 'DDR_TERM_MODE=ON','DDR_RES=60' }
        if ($row.port -match '^mem_dq\[') { $expected += 'VREF_MODE=IN','VREF_MODE_VALUE=0.5' }
        if ($balls[$row.port] -ne $row.ball -or @($expected | Where-Object {$_ -notin $options}).Count) {
            throw "Pad mismatch for $($row.port) on $($row.ball)"
        }
    }
    if ($balls.Count -ne $audit.Count) { throw 'Unexpected additional locked pads' }
    Write-Output "Verified $($balls.Count) locked physical pads and electrical settings."
}
if ($action -eq 'report_timing') {
    $postSw = [Diagnostics.Stopwatch]::StartNew()
    $database = @(Get-ChildItem -LiteralPath (Join-Path $project 'place_route') -Filter '*_pnr.adf' -File)
    if ($database.Count -ne 1) { throw 'Expected a unique routed database for STA and SDF' }
    $designName = $database[0].BaseName -replace '_pnr$',''
    $report = @(Get-Item -LiteralPath (Join-Path $project "report_timing/$designName.rtr"))
    $met = Select-String -LiteralPath $report[0].FullName -Pattern 'Design Summary : All Constraints Met' -Quiet
    $dest = ''
    if ($Scope -in @('core_pnr','board')) {
        $dest = Join-Path $PSScriptRoot "reports/$Scope"
        if ($OemDdrReference) { $dest = Join-Path $dest 'oem_5pll' }
        elseif ($Scope -eq 'board') { $dest = Join-Path $dest 'ddr_routed/production' }
        elseif ($Scope -eq 'core_pnr') { $dest = Join-Path $dest 'ddr_phase21' }
        if ($EvidenceDir) { $dest = $EvidenceDir }
        & $Python -B (Join-Path $PSScriptRoot 'diagnostics/archive_pnr.py') $stage $dest
        if ($LASTEXITCODE -ne 0) { throw 'Native PNR evidence extraction failed' }
    }
    if ($Scope -in @('strip','dp','pins','clocks')) {
        $dest = Join-Path $PSScriptRoot "reports/$Scope"
        [void][IO.Directory]::CreateDirectory($dest)
        Copy-Item -LiteralPath $report[0].FullName -Destination $dest -Force
        if ($Scope -in @('pins','clocks')) {
            $prr = Get-ChildItem -LiteralPath (Join-Path $project 'place_route') -Filter '*.prr'
            Copy-Item -LiteralPath $prr.FullName -Destination $dest -Force
        }
        if ($Scope -eq 'pins') {
            Copy-Item -LiteralPath $placed[0].FullName,$mapped[0].FullName -Destination $dest -Force
        }
        if ($Scope -eq 'clocks') {
            Copy-Item -LiteralPath (Join-Path $project 'place_route/clock_utilization.txt') -Destination $dest -Force
        }
    }
    if ($Scope -in @('clocks','core_pnr','board')) {
        $timing = [IO.File]::ReadAllText($report[0].FullName)
        $summary = [regex]::Match($timing,'(?s)Clock Summary:(.*?)Clock Groups:').Groups[1].Value
        $fdc = [IO.File]::ReadAllText((Join-Path $project 'constraints/mes50hp_timing_template.fdc'))
        $clocks = [regex]::Matches($fdc,'(?m)^create_(generated_)?clock -name \{([^}]+)\}')
        foreach ($entry in $clocks) {
            $name = $entry.Groups[2].Value
            if ($summary -notmatch ('(?m)^\s*'+[regex]::Escape($name)+'\s+\d+\.\d+')) {
                throw "STA has no clock summary for $name"
            }
        }
        $placement = @(Get-ChildItem -LiteralPath (Join-Path $project 'place_route') -Filter '*.prr')
        $regionPll = if ($OemDdrReference) { 'phy/u_ipsxb_ddrphy_pll_1/u_pll_e3/goppll' } else { 'master_pll/pll/goppll' }
        & $Python -B (Join-Path $PSScriptRoot 'diagnostics/archive_pnr.py') --check-region2 $placement[0].FullName $regionPll
        if ($LASTEXITCODE -ne 0) {
            throw "Missing region 2 dedicated route from $regionPll"
        }
        Write-Output "Verified $($clocks.Count) declared clocks and the region 2 PLL route."
    }

    # Parallel post-PnR DAG: run independent read-only PDS audits and gen_bit_stream concurrently.
    $doGray = $Scope -in @('core_pnr','board')
    $doEndpoints = $Scope -eq 'board'
    $doGateAndRoutes = $Scope -eq 'board' -and !$OemDdrReference
    $doIo = $Scope -in @('io','core_pnr','board')
    $doBitstream = $Scope -eq 'board' -and !$OemDdrReference
    $ioDest = ''
    $profile = if ($IoZeroReference) { 'reference' } else { 'board' }
    if ($doIo) {
        if ($Scope -ne 'io') {
            $ioDest = Join-Path $dest 'highspeed_io'
        } elseif ($EvidenceDir) {
            $ioDest = $EvidenceDir
        } else {
            $folder = if ($IoZeroReference) { 'reference' } else { 'production' }
            $ioDest = Join-Path $PSScriptRoot "reports/io/$folder"
        }
    }
    $bitWork = ''
    if ($doBitstream) {
        $bitWork = Join-Path $stage 'checked_bitstream'
        [void][IO.Directory]::CreateDirectory($bitWork)
        $dbPath = $database[0].FullName.Replace('\','/')
        $tcl = "set_arch -family Logos -device PGL50H -speedgrade -6 -package FBG484`ngen_bit_stream -force_to_run -input_db_file {$dbPath}`n"
        [IO.File]::WriteAllText((Join-Path $bitWork 'bitstream.tcl'), $tcl)
    }

    if ($doGray -or $doEndpoints -or $doIo -or $doBitstream) {
        $psExe = (Get-Process -Id $PID).Path
        $ioConcurrency = if ($IoJobs -gt 0) { $IoJobs } elseif ($Scope -eq 'io') { 12 } else { 10 }
        $running = [Collections.Generic.List[hashtable]]::new()
        $allJobs = [Collections.Generic.List[hashtable]]::new()
        $finished = @{}
        $started = @{}

        function Add-PostJob([string]$Name, [string]$Exe, [string[]]$ArgList, [string]$Cwd, [string]$LogFile = '') {
            $j = Start-AsyncJob -Name $Name -FileName $Exe -Arguments $ArgList -WorkingDir $Cwd -LogFile $LogFile
            $running.Add($j)
            $allJobs.Add($j)
            $started[$Name] = $true
        }

        try {
            if ($doGray) {
                Add-PostJob 'gray' $Python @('-B', (Join-Path $PSScriptRoot 'diagnostics/audit_gray_paths.py'), '--database', $database[0].FullName, $shell, $dest) $stage
            }
            if ($doEndpoints) {
                Add-PostJob 'endpoints' $Python @('-B', (Join-Path $PSScriptRoot 'diagnostics/audit_ddr_endpoints.py'), $database[0].FullName, (Join-Path $dest 'phy_resets'), '--pds-bin', $PdsBin) $stage
            }
            if ($doIo) {
                Add-PostJob 'io_paths' $psExe @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $PSScriptRoot 'diagnostics/run_io_paths.ps1'),'-Stage',$stage,'-PdsShell',$shell,'-Jobs',"$ioConcurrency") $stage
            }
            if ($doBitstream) {
                Add-PostJob 'bitstream' $shell @('-file','bitstream.tcl') $bitWork (Join-Path $bitWork 'bitstream.log')
            }

            while ($running.Count -gt 0) {
                $doneIdx = -1
                for ($i = 0; $i -lt $running.Count; $i++) {
                    if ($running[$i].Proc.HasExited) { $doneIdx = $i; break }
                }
                if ($doneIdx -lt 0) {
                    Start-Sleep -Milliseconds 30
                    continue
                }
                $job = $running[$doneIdx]
                $running.RemoveAt($doneIdx)
                $res = Complete-AsyncJob $job
                if ($res.Output -and $job.Name -ne 'bitstream') {
                    Write-Output $res.Output.TrimEnd()
                }
                if ($res.ExitCode -ne 0) {
                    $errMap = @{
                        gray = 'Routed Gray synchronizer audit failed'
                        endpoints = 'Routed DDC and ISERDES reset coverage failed'
                        gate = 'Routed DDR clock restart audit failed'
                        routes = 'DDR reset routing differs from physical constraints'
                        io_paths = 'I/O path queries failed'
                        io_audit = 'I/O evidence checks failed'
                        bitstream = 'PDS bitstream generation failed'
                    }
                    $msg = if ($errMap.ContainsKey($job.Name)) { $errMap[$job.Name] } else { "Post-PnR job $($job.Name) failed" }
                    throw "$msg (exit $($res.ExitCode))"
                }
                $finished[$job.Name] = $res.Seconds
                Write-Output ("Post-PnR [{0}] passed in {1:F1}s." -f $job.Name, $res.Seconds)

                # Launch downstream jobs the instant their prerequisites finish.
                if ($doGateAndRoutes -and $finished.ContainsKey('endpoints') -and !$started.ContainsKey('routes')) {
                    Add-PostJob 'routes' $Python @('-B', (Join-Path $PSScriptRoot 'diagnostics/audit_ddr_routes.py'), $stage, $dest, $shell) $stage
                }
                if ($doGateAndRoutes -and $finished.ContainsKey('endpoints') -and $finished.ContainsKey('gray') -and !$started.ContainsKey('gate')) {
                    Add-PostJob 'gate' $Python @('-B', (Join-Path $PSScriptRoot 'diagnostics/audit_ddr_gate.py'), $stage, (Join-Path $dest 'phy_resets'), $shell) $stage
                }
                if ($doIo -and $finished.ContainsKey('io_paths') -and !$started.ContainsKey('io_audit')) {
                    Add-PostJob 'io_audit' $Python @('-B', (Join-Path $PSScriptRoot 'diagnostics/audit_io_timing.py'), $stage, $ioDest, $profile) $stage
                }
            }
        } finally {
            foreach ($j in $allJobs) {
                if (!$j.Done) {
                    try {
                        if (!$j.Proc.HasExited) {
                            & taskkill.exe /T /F /PID $j.Proc.Id 2>&1 | Out-Null
                            $j.Proc.WaitForExit(5000) | Out-Null
                        }
                        $j.Proc.Dispose()
                    } catch {}
                    $j.Done = $true
                }
            }
        }
    }

    if ($doBitstream) {
        if (!(Select-String -LiteralPath (Join-Path $bitWork 'bitstream.log') -Quiet -Pattern 'Action gen_bit_stream: Real time elapsed')) {
            throw 'PDS bitstream generation failed'
        }
        $files = @(Get-ChildItem -LiteralPath (Join-Path $bitWork 'generate_bitstream') -Filter '*.sbit' -File)
        if ($files.Count -ne 1 -or $files[0].Length -eq 0) { throw 'Missing unique generated board bitstream' }
        $outputDir = if ($met) { $dest } else { Join-Path $dest 'engineering' }
        [void][IO.Directory]::CreateDirectory($outputDir)
        $descriptor = [ordered]@{
            timing_met = [bool]$met
            routed_sha256 = Get-PdsSha256 $database[0].FullName
            sbit_sha256 = Get-PdsSha256 $files[0].FullName
            bytes = $files[0].Length
            file = 'mes50hp_board_top.sbit'
        }
        Copy-Item -LiteralPath $files[0].FullName -Destination (Join-Path $outputDir 'mes50hp_board_top.sbit') -Force
        Copy-Item -LiteralPath (Join-Path $bitWork 'bitstream.log') -Destination $outputDir -Force
        [IO.File]::WriteAllText((Join-Path $outputDir 'bitstream.json'),($descriptor | ConvertTo-Json))
        if ($videoBuild -and $met) {
            & $Python -B $videoGuard record --repo $sourceRoot --stage $stage --evidence $outputDir
            if ($LASTEXITCODE -ne 0) { throw 'Video bitstream evidence gate failed' }
        }
    }
    $postSw.Stop()
    $totalSw.Stop()
    Write-Output ("Post-PnR parallel audits+bitstream completed in {0:F1}s (total {1:F1}s)." -f $postSw.Elapsed.TotalSeconds, $totalSw.Elapsed.TotalSeconds)
    if (!$met) {
        Write-Output "Review timing violations in $($report[0].FullName)"
        exit 2
    }
}
