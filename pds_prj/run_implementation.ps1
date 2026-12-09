[CmdletBinding()]
param(
    [ValidateSet('board','core','core_pnr','strip','dp','clocks','pins','io')][string]$Scope = 'board',
    [string]$PdsBin = '',
    [switch]$IoZeroReference,
    [switch]$OemDdrReference,
    [string]$EvidenceDir,
    [string]$Python = ''
)
$ErrorActionPreference = 'Stop'
function Get-PdsSha256([string]$Path) {
    $hasher = [Security.Cryptography.SHA256]::Create()
    try {
        $stream = [IO.File]::OpenRead($Path)
        try { return [BitConverter]::ToString($hasher.ComputeHash($stream)).Replace('-','') }
        finally { $stream.Dispose() }
    } finally { $hasher.Dispose() }
}
function Find-VideoPdsBin([string]$Requested) {
    if ($Requested) {
        if ([IO.Path]::GetFileName($Requested) -eq 'pds_shell.exe') { $Requested = Split-Path $Requested -Parent }
        $candidates = @(Join-Path $Requested 'pds_shell.exe')
    } else {
        $candidates = @('D:\PDS\PDS_2021.4-SP1.2\bin\pds_shell.exe', 'D:\PDS\bin\pds_shell.exe',
            'C:\Library\PDS_2021.4-SP1.2-win64\PDS_2021.4-SP1.2-win64\PDS_2021.4-SP1.2\bin\pds_shell.exe')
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
        if ($identifier -match '2021\.4-SP1\.2(?![\d.])') { return $item.DirectoryName }
        if ($identifier -notmatch '20\d\d\.\d+[- ]SP') { $unknown += $item.DirectoryName }
    }
    # Some unpacked vendor programs have no version resource. The native STA release evidence must
    # still identify the exact tool version before the image can be approved.
    if ($unknown.Count -eq 1) { return $unknown[0] }
    throw "PDS 2021.4-SP1.2 pds_shell.exe missing or ambiguous. Checked $($candidates -join ', '). Specify -PdsBin for a custom installation."
}

if ($Scope -eq 'board' -and !$OemDdrReference) {
    $PdsBin = Find-VideoPdsBin $PdsBin
} elseif (!$PdsBin) {
    $full = 'C:/Library/PDS_2021.4-SP1.2-win64/PDS_2021.4-SP1.2-win64/PDS_2021.4-SP1.2/bin'
    $PdsBin = if ($Scope -eq 'board' -and (Test-Path (Join-Path $full 'pds_shell.exe'))) {
        $full
    } else { 'C:/Library/PDS_2022.2-SP1-Lite/bin' }
}
if (!$Python) {
    $installed = Join-Path $env:LOCALAPPDATA 'Python/pythoncore-3.14-64/python.exe'
    $Python = if (Test-Path -LiteralPath $installed) { $installed } else { 'python' }
}
if ($IoZeroReference -and $Scope -ne 'io') { throw 'The zero-delay reference requires -Scope io' }
if ($EvidenceDir) {
    if ($Scope -notin @('board','core_pnr','io')) { throw 'EvidenceDir requires a routed board, core or I/O run' }
    $EvidenceDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($EvidenceDir)
}
if ($OemDdrReference -and $Scope -ne 'board') { throw 'The original DDR PLL comparison requires -Scope board' }
$shell = Join-Path $PdsBin 'pds_shell.exe'
if (!(Test-Path -LiteralPath $shell -PathType Leaf)) { throw "Missing $shell" }
$stage = Join-Path ([IO.Path]::GetTempPath()) ("mes50hp_{0}_{1}" -f $Scope,[guid]::NewGuid().ToString('N'))
if ($stage -match '[^\x00-\x7f]') { throw "Set TEMP to an ASCII path for PDS." }
$project = Join-Path $stage 'pds_prj'
$videoBuild = $Scope -eq 'board' -and !$OemDdrReference
if ($videoBuild) {
    if (!$EvidenceDir) {
        $EvidenceDir = Join-Path $PSScriptRoot ("reports/board/ddr_routed/runs/" + (Split-Path $stage -Leaf))
    }
    if ((Test-Path -LiteralPath $EvidenceDir) -and @(Get-ChildItem -LiteralPath $EvidenceDir -Force).Count) {
        throw "A video board build requires an empty evidence directory: $EvidenceDir"
    }
    $videoGuard = Join-Path $PSScriptRoot 'diagnostics/video_bitstream_guard.py'
    $sourceRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
}
[void][IO.Directory]::CreateDirectory($project)
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../rtl') -Destination $stage -Recurse
foreach ($name in @('mes50hp_stitch.pds','stitch_params.vh','constraints','ip')) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $project -Recurse
}
$manifestPath = Join-Path $project 'mes50hp_stitch.pds'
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
Write-Output "PDS scope=$Scope action=$action stage=$stage"
Push-Location -LiteralPath $project
try {
    & $shell -project $manifestPath -run $action *> $log
    $nativeCode = $LASTEXITCODE
} finally { Pop-Location }
Get-Content -LiteralPath $log -Tail 12
$failed = Select-String -LiteralPath $log -Pattern '^E:|Program Error Out|[Pp]rocess .* failed' -Quiet
$finished = Select-String -LiteralPath $log -Pattern ('(?i)Action ' + $action + ': Real time elapsed') -Quiet
if ($nativeCode -ne 0 -or $failed -or !$finished) { exit 1 }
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
    $database = @(Get-ChildItem -LiteralPath (Join-Path $project 'place_route') -Filter '*_pnr.adf' -File)
    if ($database.Count -ne 1) { throw 'Expected a unique routed database for STA and SDF' }
    $designName = $database[0].BaseName -replace '_pnr$',''
    $report = @(Get-Item -LiteralPath (Join-Path $project "report_timing/$designName.rtr"))
    $met = Select-String -LiteralPath $report[0].FullName -Pattern 'Design Summary : All Constraints Met' -Quiet
    if ($Scope -in @('core_pnr','board')) {
        $dest = Join-Path $PSScriptRoot "reports/$Scope"
        if ($OemDdrReference) { $dest = Join-Path $dest 'oem_5pll' }
        elseif ($Scope -eq 'board') { $dest = Join-Path $dest 'ddr_routed/production' }
        elseif ($Scope -eq 'core_pnr') { $dest = Join-Path $dest 'ddr_phase21' }
        if ($EvidenceDir) { $dest = $EvidenceDir }
        & $Python -B (Join-Path $PSScriptRoot 'diagnostics/archive_pnr.py') $stage $dest
        if ($LASTEXITCODE -ne 0) { throw 'Native PNR evidence extraction failed' }
        & $Python -B (Join-Path $PSScriptRoot 'diagnostics/audit_gray_paths.py') --database $database[0].FullName $shell $dest
        if ($LASTEXITCODE -ne 0) { throw 'Routed Gray synchronizer audit failed' }
        if ($Scope -eq 'board') {
            & $Python -B (Join-Path $PSScriptRoot 'diagnostics/audit_ddr_endpoints.py') $database[0].FullName (Join-Path $dest 'phy_resets') --pds-bin $PdsBin
            if ($LASTEXITCODE -ne 0) { throw 'Routed DDC and ISERDES reset coverage failed' }
            if (!$OemDdrReference) {
                & $Python -B (Join-Path $PSScriptRoot 'diagnostics/audit_ddr_gate.py') $stage (Join-Path $dest 'phy_resets') $shell
                if ($LASTEXITCODE -ne 0) { throw 'Routed DDR clock restart audit failed' }
                & $Python -B (Join-Path $PSScriptRoot 'diagnostics/audit_ddr_routes.py') $stage $dest $shell
                if ($LASTEXITCODE -ne 0) { throw 'DDR reset routing differs from physical constraints' }
            }
        }
    }
    if ($Scope -in @('io','core_pnr','board')) {
        & (Join-Path $PSScriptRoot 'diagnostics/run_io_paths.ps1') -Stage $stage -PdsShell $shell
        $profile = if ($IoZeroReference) { 'reference' } else { 'board' }
        if ($Scope -ne 'io') {
            $EvidenceDir = Join-Path $dest 'highspeed_io'
        } elseif (!$EvidenceDir) {
            $folder = if ($IoZeroReference) { 'reference' } else { 'production' }
            $EvidenceDir = Join-Path $PSScriptRoot "reports/io/$folder"
        }
        & $Python -B (Join-Path $PSScriptRoot 'diagnostics/audit_io_timing.py') $stage $EvidenceDir $profile
        if ($LASTEXITCODE -ne 0) { throw 'I/O evidence checks failed' }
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
    if ($Scope -eq 'board' -and !$OemDdrReference) {
        $bitWork = Join-Path $stage 'checked_bitstream'
        [void][IO.Directory]::CreateDirectory($bitWork)
        $dbPath = $database[0].FullName.Replace('\','/')
        $tcl = "set_arch -family Logos -device PGL50H -speedgrade -6 -package FBG484`ngen_bit_stream -force_to_run -input_db_file {$dbPath}`n"
        [IO.File]::WriteAllText((Join-Path $bitWork 'bitstream.tcl'),$tcl)
        Push-Location -LiteralPath $bitWork
        try {
            & $shell -file bitstream.tcl *> bitstream.log
            if ($LASTEXITCODE -ne 0 -or !(Select-String -LiteralPath bitstream.log -Quiet -Pattern 'Action gen_bit_stream: Real time elapsed')) {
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
        } finally { Pop-Location }
    }
    if (!$met) {
        Write-Output "Review timing violations in $($report[0].FullName)"
        exit 2
    }
}
