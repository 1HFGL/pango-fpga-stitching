[CmdletBinding()]
param(
    [string]$ModelSimBin = 'C:/Library/modelsim/win64',
    [string]$Python = '',
    [ValidateSet('all','tb_top_skeleton','tb_dvp_sync_mon','tb_warp_bilinear','tb_dp_color_blend','tb_eth_udp_tx','tb_full_system','tb_production_stress','tb_uart_calibration','tb_board_bringup','tb_flat_preset','tb_auto_calib','tb_veg_monitor','tb_opt_ctrl')]
    [string]$Test = 'all',
    [ValidateRange(-1,14)][int]$BringupCase = -1,
    [ValidateSet('none','warp','blend','uart','redisplay')][string]$Fault = 'none',
    [ValidateRange(0,100000)][int]$StallCycles = 0,
    [ValidateRange(0,1000000)][int]$StallPeriod = 0,
    [switch]$FullRateWindow,
    [switch]$VegFull,
    [switch]$Fast,
    [switch]$NoCache,
    [ValidateRange(0,64)][int]$Jobs = 0
)
$ErrorActionPreference = 'Stop'
$totalSw = [Diagnostics.Stopwatch]::StartNew()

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
if ($Fast -and ($FullRateWindow -or $StallCycles -ne 0 -or $StallPeriod -ne 0 -or $Fault -eq 'redisplay')) {
    throw '-Fast cannot be combined with FullRateWindow, StallCycles/StallPeriod, or redisplay fault checks'
}

$project = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$scripts = Join-Path $project 'scripts'
if (!$PSBoundParameters.ContainsKey('ModelSimBin') -and !(Test-Path -LiteralPath (Join-Path $ModelSimBin 'vlog.exe'))) {
    $vlog = Get-Command vlog.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($vlog) { $ModelSimBin = Split-Path -Parent $vlog.Source }
}
$base = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\')
$tempName = 'pango_' + [Guid]::NewGuid().ToString('N')
$runDir = Join-Path $base $tempName
if ($runDir -match '[^\x00-\x7F]') { throw 'ModelSim requires an ASCII TEMP path' }
if (Test-Path -LiteralPath $runDir) { throw 'Temporary path collision' }
New-Item -ItemType Directory -Path $runDir | Out-Null

$maxJobs = if ($Jobs -gt 0) { $Jobs } else { [Math]::Min([Math]::Max([Environment]::ProcessorCount, 1), 24) }
$vsimExe = Join-Path $ModelSimBin 'vsimk.exe'
$vsimMode = '-batch'
if (!(Test-Path -LiteralPath $vsimExe -PathType Leaf)) {
    $vsimExe = Join-Path $ModelSimBin 'vsim.exe'
    $vsimMode = '-c'
}
$voptExe = Join-Path $ModelSimBin 'vopt.exe'
$hasVopt = Test-Path -LiteralPath $voptExe -PathType Leaf
$baseIni = Join-Path (Split-Path $ModelSimBin -Parent) 'modelsim.ini'
if (!(Test-Path -LiteralPath $baseIni -PathType Leaf)) { $baseIni = '' }

if (!$Python) {
    $desktop = Join-Path $env:LOCALAPPDATA 'MES50HP-Stitch/venv/Scripts/python.exe'
    $installed = Join-Path $env:LOCALAPPDATA 'Python/pythoncore-3.14-64/python.exe'
    $Python = if (Test-Path -LiteralPath $desktop) { $desktop } elseif (Test-Path -LiteralPath $installed) { $installed } else { 'python' }
}

function Format-Arg([string]$Arg) {
    if ($Arg -eq '') { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = $Arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Get-TreeHash([string[]]$Paths, [string]$Salt = '') {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $ms = New-Object IO.MemoryStream
        $enc = [Text.Encoding]::UTF8
        if ($Salt) {
            $b = $enc.GetBytes("SALT:$Salt`n")
            $ms.Write($b, 0, $b.Length)
        }
        foreach ($p in ($Paths | Sort-Object -Unique)) {
            if (!(Test-Path -LiteralPath $p -PathType Leaf)) { throw "Missing hash input: $p" }
            $hdr = $enc.GetBytes("FILE:$p`n")
            $ms.Write($hdr, 0, $hdr.Length)
            $bytes = [IO.File]::ReadAllBytes($p)
            $ms.Write($bytes, 0, $bytes.Length)
        }
        $ms.Position = 0
        return ([BitConverter]::ToString($sha.ComputeHash($ms)).Replace('-', '')).Substring(0, 20)
    } finally {
        if ($ms) { $ms.Dispose() }
        $sha.Dispose()
    }
}

function Prune-CacheEntries([string]$Parent, [string]$Prefix, [string]$KeepName) {
    if (!(Test-Path -LiteralPath $Parent)) { return }
    $items = @(Get-ChildItem -LiteralPath $Parent -Filter "$Prefix*" -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne $KeepName } | Sort-Object LastWriteTime -Descending)
    for ($i = 1; $i -lt $items.Count; $i++) {
        try { Remove-Item -LiteralPath $items[$i].FullName -Recurse -Force -ErrorAction SilentlyContinue } catch {}
    }
}

$activeHandles = [Collections.Generic.List[hashtable]]::new()

function Start-ManagedProcess([string]$Name, [string]$FileName, [string[]]$Arguments, [string]$WorkingDir, [hashtable]$Meta = @{}) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.Arguments = (($Arguments | ForEach-Object { Format-Arg $_ }) -join ' ')
    $psi.WorkingDirectory = $WorkingDir
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = New-Object Diagnostics.Process
    $proc.StartInfo = $psi
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { [void]$proc.Start() }
    catch {
        $cause = $_.Exception.GetBaseException()
        $proc.Dispose()
        if ($cause -is [ComponentModel.Win32Exception]) {
            throw "Cannot start $FileName for $Name (Win32 $($cause.NativeErrorCode)): $($cause.Message)"
        }
        throw
    }
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $h = @{
        Name = $Name
        Program = $FileName
        Args = $Arguments
        Proc = $proc
        OutTask = $outTask
        ErrTask = $errTask
        Sw = $sw
        Meta = $Meta
        Done = $false
    }
    $activeHandles.Add($h)
    return $h
}

function Complete-ManagedProcess([hashtable]$Handle, [switch]$StrictCheck) {
    if (!$Handle.Done) {
        $Handle.Proc.WaitForExit()
        $Handle.Sw.Stop()
        $Handle.Done = $true
    }
    $rc = $Handle.Proc.ExitCode
    $stdout = $Handle.OutTask.GetAwaiter().GetResult()
    $stderr = $Handle.ErrTask.GetAwaiter().GetResult()
    $Handle.Proc.Dispose()
    $combined = if ($stderr) { $stdout + "`n" + $stderr } else { $stdout }
    $log = @($combined -split "`r?`n" | Where-Object { $_ -ne '' })
    $log | ForEach-Object { Write-Host $_ }
    if ($rc -ne 0) {
        throw "Command returned exit code ${rc} [$($Handle.Name)]: $($Handle.Program) $($Handle.Args -join ' ')"
    }
    if ($StrictCheck) {
        $diagnostics = @($log -match '(?i)(?:\*\*\s+|^#\s*)(Warning|Error|Fatal)\s*:|\bFAIL\b|Errors:\s*[1-9]|Warnings:\s*[1-9]')
        if ($diagnostics.Count) {
            throw "Strict check failed in $($Handle.Name) ($($Handle.Program)). $($diagnostics[0])"
        }
    }
    return $log
}

function Invoke-Checked([string]$Program, [string[]]$Arguments, [string]$WorkingDir = '') {
    if (!$WorkingDir) { $WorkingDir = (Get-Location).Path }
    $h = Start-ManagedProcess -Name ([IO.Path]::GetFileName($Program)) -FileName $Program -Arguments $Arguments -WorkingDir $WorkingDir
    return Complete-ManagedProcess $h -StrictCheck
}

function Run-ParallelQueue([hashtable[]]$Tasks, [int]$Concurrency) {
    if (!$Tasks -or $Tasks.Count -eq 0) { return @{} }
    $results = @{}
    $queue = New-Object 'Collections.Generic.Queue[hashtable]'
    foreach ($t in $Tasks) { $queue.Enqueue($t) }
    $running = [Collections.Generic.List[hashtable]]::new()
    while ($queue.Count -gt 0 -or $running.Count -gt 0) {
        while ($queue.Count -gt 0 -and $running.Count -lt $Concurrency) {
            $t = $queue.Dequeue()
            $h = Start-ManagedProcess -Name $t.Name -FileName $t.Program -Arguments $t.Args -WorkingDir $t.Cwd -Meta $t
            $running.Add($h)
        }
        $finishedIdx = -1
        for ($i = 0; $i -lt $running.Count; $i++) {
            if ($running[$i].Proc.HasExited) { $finishedIdx = $i; break }
        }
        if ($finishedIdx -lt 0) {
            Start-Sleep -Milliseconds 15
            continue
        }
        $doneHandle = $running[$finishedIdx]
        $running.RemoveAt($finishedIdx)
        $log = Complete-ManagedProcess $doneHandle -StrictCheck
        $results[$doneHandle.Name] = @{ Log = $log; Seconds = $doneHandle.Sw.Elapsed.TotalSeconds; Meta = $doneHandle.Meta }
        if ($doneHandle.Meta.ContainsKey('PostCheck') -and $null -ne $doneHandle.Meta.PostCheck) {
            & $doneHandle.Meta.PostCheck $log
        }
        if ($doneHandle.Meta.ContainsKey('FollowUp') -and $null -ne $doneHandle.Meta.FollowUp) {
            foreach ($next in @($doneHandle.Meta.FollowUp)) { $queue.Enqueue($next) }
        }
    }
    return $results
}

function Write-LibIni([string]$Path, [string]$SimLibPath, [string[]]$OptTops, [string]$OptLibRoot) {
    $lines = @('[Library]')
    if ($baseIni) { $lines += ('others = ' + $baseIni.Replace('\', '/')) }
    $lines += ('simlib = ' + $SimLibPath.Replace('\', '/'))
    $lines += ('work = ' + $SimLibPath.Replace('\', '/'))
    foreach ($t in $OptTops) {
        $lines += ("optlib_$t = " + (Join-Path $OptLibRoot "optlib_$t").Replace('\', '/'))
    }
    [IO.File]::WriteAllLines($Path, $lines)
}

$benches = @('tb_top_skeleton','tb_dvp_sync_mon','tb_warp_bilinear','tb_dp_color_blend','tb_eth_udp_tx','tb_full_system','tb_production_stress','tb_uart_calibration','tb_board_bringup','tb_flat_preset','tb_auto_calib','tb_veg_monitor')
if ($Test -ne 'all') { $benches = @($Test) }

Push-Location -LiteralPath $runDir
try {
    # Use real files under the ASCII scratch path. Creating junctions can require
    # privileges the simulator itself does not need.
    $rtl = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'filelist.f') | Where-Object { $_ -match '^\.\./rtl/.*\.v$' } | ForEach-Object { $_.Substring(3) })
    $sims = @($benches | ForEach-Object { "sim/$_.v" })
    if ($Test -in @('tb_production_stress','tb_board_bringup')) { $sims += 'sim/tb_full_system.v' }
    elseif ($StallCycles -ne 0 -or $StallPeriod -ne 0) { throw 'Stall parameters apply to tb_production_stress' }
    if ($StallPeriod -gt 0 -and $StallPeriod -le $StallCycles) { throw 'StallPeriod must exceed StallCycles' }
    if ($benches -contains 'tb_veg_monitor') { $sims += @('sim/veg_frame_checks.v','sim/veg_timer_checks.v') }
    foreach ($rel in ($rtl + $sims + @('sim/board_uart_tasks.vh'))) {
        $dest = Join-Path $runDir $rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Copy-Item -LiteralPath (Join-Path $project $rel) -Destination $dest
    }
    Copy-Item -LiteralPath (Join-Path $project 'rtl/include') -Destination 'rtl/include' -Recurse
    foreach ($rel in @('rtl/pll/ipsxb_ddrphy_pll_v1_0.v','DDR3_50H.v')) {
        $dest = Join-Path 'ddrip' $rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent (Join-Path $runDir $dest)))
        Copy-Item -LiteralPath (Join-Path $project ('pds_prj/ip/DDR3_50H/' + $rel)) -Destination $dest
    }

    $useCache = $Fast -and !$NoCache -and ($Fault -eq 'none') -and !$FullRateWindow
    $cacheRoot = Join-Path $base 'pango_fast_cache'
    if ($useCache) { [void][IO.Directory]::CreateDirectory($cacheRoot) }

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

    # Build list of top-level simulation targets to vopt and execute.
    $splitVegOsd = ($benches -contains 'tb_board_bringup') -and ($BringupCase -lt 0)
    $optTargets = [Collections.Generic.List[string]]::new()
    foreach ($b in $benches) {
        if ($b -eq 'tb_board_bringup') {
            if ($BringupCase -lt 0 -or $BringupCase -ne 11) { $optTargets.Add('tb_board_bringup') }
            if ($BringupCase -lt 0 -or $BringupCase -eq 11) { $optTargets.Add('tb_vga_polarity') }
            if ($splitVegOsd) { $optTargets.Add('tb_veg_osd') }
        } else {
            $optTargets.Add($b)
        }
    }

    # Compute cache keys if -Fast caching is active.
    $hwCacheHit = $false
    $libCacheHit = $false
    $vecCacheHit = $false
    $workLibDir = Join-Path $runDir 'simlib'
    $optLibRoot = $runDir
    $hwStamp = ''
    $libCacheDir = ''
    $vecCacheDir = ''

    if ($useCache) {
        $rtlFullPaths = @($rtl | ForEach-Object { Join-Path $project $_ })
        $incPaths = @(Get-ChildItem -LiteralPath (Join-Path $project 'rtl/include') -File | ForEach-Object { $_.FullName })
        $ddripPaths = @(
            (Join-Path $project 'pds_prj/ip/DDR3_50H/rtl/pll/ipsxb_ddrphy_pll_v1_0.v'),
            (Join-Path $project 'pds_prj/ip/DDR3_50H/DDR3_50H.v')
        )
        $simFullPaths = @($sims | ForEach-Object { Join-Path $project $_ }) + @((Join-Path $PSScriptRoot 'board_uart_tasks.vh'))
        $hwHash = Get-TreeHash ($rtlFullPaths + $incPaths + $ddripPaths) "hw|$ModelSimBin"
        $libHash = Get-TreeHash ($rtlFullPaths + $incPaths + $simFullPaths) ("fast3|$ModelSimBin|" + ($optTargets -join ','))
        $pyFiles = @(Get-ChildItem -LiteralPath $scripts -Filter '*.py' | ForEach-Object { $_.FullName }) + @(
            (Join-Path $PSScriptRoot 'prepare_calibration_flow.py'),
            (Join-Path $PSScriptRoot 'check_calibration_gate.py'),
            (Join-Path $PSScriptRoot 'check_bringup_host.py')
        )
        $vecHash = Get-TreeHash $pyFiles "vec|$Python"

        $hwStamp = Join-Path $cacheRoot "hw_$hwHash.ok"
        $libCacheDir = Join-Path $cacheRoot "lib_$libHash"
        $vecCacheDir = Join-Path $cacheRoot "vec_$vecHash"

        $hwCacheHit = Test-Path -LiteralPath $hwStamp -PathType Leaf
        $libCacheHit = (Test-Path -LiteralPath (Join-Path $libCacheDir 'ready.ok') -PathType Leaf) -and
                       (Test-Path -LiteralPath (Join-Path $libCacheDir 'simlib') -PathType Container)
        $vecCacheHit = (Test-Path -LiteralPath (Join-Path $vecCacheDir 'ready.ok') -PathType Leaf)

        if ($libCacheHit) {
            $workLibDir = Join-Path $libCacheDir 'simlib'
            $optLibRoot = $libCacheDir
        }
    }

    # Phase 1: check_rtl (pre) + hardware compile + work compile + independent Python prep IN PARALLEL.
    $phase1Tasks = [Collections.Generic.List[hashtable]]::new()
    $phase1Tasks.Add(@{
        Name = 'check_rtl_pre'
        Program = $Python
        Args = @('-B', (Join-Path $PSScriptRoot 'check_rtl.py'))
        Cwd = $runDir
    })

    if (!$hwCacheHit) {
        $null = Invoke-Checked "$ModelSimBin/vlib.exe" @('hardware')
        $hwFlags = @('-work','hardware','-vlog01compat','-pedanticerrors','-lint','+incdir+rtl/include')
        $hwSources = @($rtl) + @('ddrip/rtl/pll/ipsxb_ddrphy_pll_v1_0.v','ddrip/DDR3_50H.v')
        $phase1Tasks.Add(@{
            Name = 'vlog_hardware'
            Program = "$ModelSimBin/vlog.exe"
            Args = ($hwFlags + $hwSources)
            Cwd = $runDir
            PostCheck = {
                param($log)
                if (($log -join "`n") -notmatch '(?m)^Top level modules:\s+mes50hp_board_top\s+End time:') {
                    throw 'Expected exactly one hardware root, mes50hp_board_top'
                }
                if (!($log -match 'Errors:\s*0,\s*Warnings:\s*0')) {
                    throw 'Missing strict compile summary for hardware'
                }
            }
        })
    }

    if (!$libCacheHit) {
        $null = Invoke-Checked "$ModelSimBin/vlib.exe" @('simlib')
        $workFlags = @('-work','simlib','-vlog01compat','-pedanticerrors','-lint','+incdir+rtl/include','+define+SIM')
        if ($Fast) { $workFlags += '+define+FAST_SIM' }
        $phase1Tasks.Add(@{
            Name = 'vlog_work'
            Program = "$ModelSimBin/vlog.exe"
            Args = ($workFlags + @($rtl) + $sims)
            Cwd = $runDir
            PostCheck = {
                param($log)
                if (!($log -match 'Errors:\s*0,\s*Warnings:\s*0')) {
                    throw 'Missing strict compile summary for simlib'
                }
            }
        })
    }

    # Python vector prep + independent host self-tests (overlapped with compile & sim!).
    $needWarpVec = ($benches -contains 'tb_warp_bilinear')
    $needUartVec = ($benches -contains 'tb_uart_calibration')
    $bgPythonHandles = [Collections.Generic.List[hashtable]]::new()

    if ($vecCacheHit) {
        if ($needWarpVec) {
            foreach ($f in @('left.hex','right.hex','warp.hex','matrices.hex')) {
                Copy-Item -LiteralPath (Join-Path $vecCacheDir $f) -Destination (Join-Path $runDir $f) -Force
            }
        }
        if ($needUartVec) {
            foreach ($f in @('flow_registers.hex','flow_coords.hex','flow_uart.bin')) {
                Copy-Item -LiteralPath (Join-Path $vecCacheDir $f) -Destination (Join-Path $runDir $f) -Force
            }
        }
    } else {
        if ($needWarpVec) {
            $phase1Tasks.Add(@{
                Name = 'py_warp_vectors'
                Program = $Python
                Args = @('-B', "$scripts/fixed_golden_model.py", '--vectors', '.')
                Cwd = $runDir
            })
        }
        if ($needUartVec) {
            $phase1Tasks.Add(@{
                Name = 'py_uart_flow'
                Program = $Python
                Args = @('-B', (Join-Path $PSScriptRoot 'prepare_calibration_flow.py'))
                Cwd = $runDir
            })
        }
        # Independent Python checks that do NOT feed any vsim run: launch immediately in background!
        if ($Test -eq 'all') {
            $allPy = @(Get-ChildItem -LiteralPath $scripts -Filter '*.py' | ForEach-Object { $_.FullName })
            $bgPythonHandles.Add((Start-ManagedProcess -Name 'py_compile' -FileName $Python -Arguments (@('-X','pycache_prefix=cache','-m','py_compile') + $allPy) -WorkingDir $runDir))
            foreach ($name in @('calib_stereo_h','uart_push_params','pc_host_terminal')) {
                $bgPythonHandles.Add((Start-ManagedProcess -Name "py_selftest_$name" -FileName $Python -Arguments @('-B', "$scripts/$name.py", '--self-test') -WorkingDir $runDir))
            }
            $bgPythonHandles.Add((Start-ManagedProcess -Name 'py_calib_gate' -FileName $Python -Arguments @('-B', (Join-Path $PSScriptRoot 'check_calibration_gate.py')) -WorkingDir $runDir))
            # fixed_golden_model --params depends on calib_stereo_h --self-test generating calibration.json / checker_*.png,
            # so run it in its own isolated workdir via calib_stereo_h or wait for py_selftest_calib_stereo_h below.
        }
        if (($benches -contains 'tb_board_bringup') -and ($Test -eq 'all' -or $BringupCase -lt 0)) {
            $bgPythonHandles.Add((Start-ManagedProcess -Name 'py_bringup_host' -FileName $Python -Arguments @('-B', (Join-Path $PSScriptRoot 'check_bringup_host.py'), '--project', $project, '--out', (Join-Path $runDir 'host')) -WorkingDir $runDir))
        }
    }

    # Execute Phase 1 in parallel (wait only for vlog_work & required vectors before vopt/vsim!).
    # Start all Phase 1 tasks together.
    $p1Handles = @{}
    foreach ($t in $phase1Tasks) {
        $p1Handles[$t.Name] = Start-ManagedProcess -Name $t.Name -FileName $t.Program -Arguments $t.Args -WorkingDir $t.Cwd -Meta $t
    }

    # Wait for vlog_work first so vopt can start immediately while py_uart_flow / vlog_hardware finish!
    if ($p1Handles.ContainsKey('vlog_work')) {
        $log = Complete-ManagedProcess $p1Handles['vlog_work'] -StrictCheck
        & $p1Handles['vlog_work'].Meta.PostCheck $log
    }

    # Phase 2: Run vopt ONCE per unique top-level IN PARALLEL into isolated libraries (zero lock contention!).
    $voptHandles = [Collections.Generic.List[hashtable]]::new()
    if (!$libCacheHit -and $hasVopt) {
        $vlibHandles = [Collections.Generic.List[hashtable]]::new()
        foreach ($top in $optTargets) {
            $vlibHandles.Add((Start-ManagedProcess -Name "vlib_opt_$top" -FileName "$ModelSimBin/vlib.exe" -Arguments @("optlib_$top") -WorkingDir $runDir))
        }
        foreach ($vlh in $vlibHandles) { $null = Complete-ManagedProcess $vlh -StrictCheck }
        $voptIni = (Join-Path $runDir 'vopt.ini').Replace('\', '/')
        Write-LibIni $voptIni (Join-Path $runDir 'simlib') $optTargets $runDir
        foreach ($top in $optTargets) {
            $voptArgs = @('-quiet','-modelsimini',$voptIni,'-work',"optlib_$top",'-L','simlib','-O4','-nodebug','-memopt=4','-nocover','+nospecify','+notimingchecks')
            if ($top -eq 'tb_production_stress' -and $FullRateWindow) { $voptArgs += '-gFULL_RATE_WINDOW=1' }
            $voptArgs += @("simlib.$top", '-o', "opt_$top")
            $voptHandles.Add((Start-ManagedProcess -Name "vopt_$top" -FileName $voptExe -Arguments $voptArgs -WorkingDir $runDir))
        }
    }

    # While vopt runs, reap remaining Phase 1 tasks (check_rtl_pre, vlog_hardware, py_warp_vectors, py_uart_flow).
    foreach ($k in @('check_rtl_pre','vlog_hardware','py_warp_vectors','py_uart_flow')) {
        if ($p1Handles.ContainsKey($k)) {
            $log = Complete-ManagedProcess $p1Handles[$k] -StrictCheck
            if ($p1Handles[$k].Meta.ContainsKey('PostCheck') -and $null -ne $p1Handles[$k].Meta.PostCheck) {
                & $p1Handles[$k].Meta.PostCheck $log
            }
        }
    }
    if ($useCache -and !$hwCacheHit) {
        [IO.File]::WriteAllText($hwStamp, 'ok')
        Prune-CacheEntries $cacheRoot 'hw_' (Split-Path $hwStamp -Leaf)
    }
    foreach ($vh in $voptHandles) {
        $null = Complete-ManagedProcess $vh -StrictCheck
    }

    # Populate library cache on miss (before launching parallel vsimk workers!).
    if ($useCache -and !$libCacheHit) {
        $tmpLib = $libCacheDir + '.tmp_' + [Guid]::NewGuid().ToString('N')
        [void][IO.Directory]::CreateDirectory($tmpLib)
        Copy-Item -LiteralPath (Join-Path $runDir 'simlib') -Destination (Join-Path $tmpLib 'simlib') -Recurse -Force
        foreach ($top in $optTargets) {
            $srcOpt = Join-Path $runDir "optlib_$top"
            if (Test-Path -LiteralPath $srcOpt) {
                Copy-Item -LiteralPath $srcOpt -Destination (Join-Path $tmpLib "optlib_$top") -Recurse -Force
            }
        }
        [IO.File]::WriteAllText((Join-Path $tmpLib 'ready.ok'), 'ok')
        if (!(Test-Path -LiteralPath $libCacheDir)) {
            Move-Item -LiteralPath $tmpLib -Destination $libCacheDir -Force
            $workLibDir = Join-Path $libCacheDir 'simlib'
            $optLibRoot = $libCacheDir
            Prune-CacheEntries $cacheRoot 'lib_' (Split-Path $libCacheDir -Leaf)
        } else {
            Remove-Item -LiteralPath $tmpLib -Recurse -Force
        }
    }

    $simIni = (Join-Path $runDir 'modelsim.ini').Replace('\', '/')
    Write-LibIni $simIni $workLibDir $optTargets $optLibRoot
    $runDo = (Join-Path $runDir 'run.do').Replace('\', '/')
    [IO.File]::WriteAllLines($runDo, @('onerror {quit -code 1 -f}', 'run -all', 'quit -f'))

    # Launch fixed_golden_model --params once calib_stereo_h --self-test finishes (in background).
    $checkerHandle = $null
    if (!$vecCacheHit -and $Test -eq 'all') {
        $calibH = $bgPythonHandles | Where-Object { $_.Name -eq 'py_selftest_calib_stereo_h' } | Select-Object -First 1
        if ($calibH) {
            $null = Complete-ManagedProcess $calibH -StrictCheck
            $checkerHandle = Start-ManagedProcess -Name 'py_golden_checker' -FileName $Python -Arguments @('-B',"$scripts/fixed_golden_model.py",'--params','calibration.json','--left','checker_left.png','--right','checker_right.png','--out','checker_panorama.png') -WorkingDir $runDir
        }
    }

    # Phase 3: Build ALL ModelSim jobs (longest jobs FIRST for optimal LPT parallel scheduling!) + chained post-checks!
    $simTasks = [Collections.Generic.List[hashtable]]::new()
    $outFramesDir = if ($Fast) { Join-Path $runDir 'out_fast' } else { Join-Path $PSScriptRoot 'out' }

    function New-SimArgs([string]$TopName, [string[]]$ExtraArgs = @()) {
        $unit = if ($hasVopt) { "optlib_$TopName.opt_$TopName" } else { "simlib.$TopName" }
        $a = @($vsimMode, '-modelsimini', $simIni, '-t', '1ps', '-nolog', '-onfinish', 'stop', $unit, '-do', $runDo)
        if (!$hasVopt -and $TopName -eq 'tb_production_stress' -and $FullRateWindow) { $a += '-gFULL_RATE_WINDOW=1' }
        if ($ExtraArgs.Count -gt 0) { $a += $ExtraArgs }
        return $a
    }

    # Order longest tasks first so the critical path starts immediately.
    $orderedBenches = @('tb_auto_calib','tb_flat_preset','tb_veg_monitor','tb_production_stress','tb_full_system','tb_board_bringup','tb_opt_ctrl','tb_dvp_sync_mon','tb_uart_calibration','tb_eth_udp_tx','tb_warp_bilinear','tb_dp_color_blend','tb_top_skeleton')
    foreach ($bench in $orderedBenches) {
        if ($benches -notcontains $bench) { continue }
        if ($bench -eq 'tb_board_bringup') {
            if ($splitVegOsd) {
                $simTasks.Add(@{
                    Name = 'vsim_tb_veg_osd'
                    Program = $vsimExe
                    Args = (New-SimArgs 'tb_veg_osd')
                    Cwd = $runDir
                    PostCheck = {
                        param($log)
                        if (!($log -match 'tb_veg_osd PASS')) { throw 'Missing tb_veg_osd PASS' }
                    }
                })
            }
            $cases = if ($BringupCase -lt 0) { @(4,5,6,7,8,9,10,14,2,3,1,0,12,13,11) } else { @($BringupCase) }
            foreach ($case in $cases) {
                $top = if ($case -eq 11) { 'tb_vga_polarity' } else { 'tb_board_bringup' }
                $caseDir = Join-Path $runDir "bringup_$case"
                [void][IO.Directory]::CreateDirectory($caseDir)
                $extra = @("+AUDIT=$case")
                if ($splitVegOsd -and $case -eq 0) { $extra += '+NO_VEG_OSD' }
                $followUp = @()
                if (($case -ge 5 -and $case -le 10) -or $case -eq 14) {
                    $followUp += @{
                        Name = "py_bringup_pixels_$case"
                        Program = $Python
                        Args = @('-B', (Join-Path $PSScriptRoot 'check_bringup_pixels.py'), "$case")
                        Cwd = $caseDir
                    }
                }
                $expectedTop = $top
                $expectedCase = $case
                $simTasks.Add(@{
                    Name = "vsim_bringup_$case"
                    Program = $vsimExe
                    Args = (New-SimArgs $top $extra)
                    Cwd = $caseDir
                    FollowUp = $followUp
                    PostCheck = {
                        param($log)
                        if (!($log -match "$expectedTop PASS")) { throw "Missing $expectedTop PASS for case $expectedCase" }
                    }.GetNewClosure()
                })
            }
            continue
        }

        $extra = @()
        if ($bench -eq 'tb_production_stress') { $extra += @("+STALL=$StallCycles","+PERIOD=$StallPeriod") }
        if ($bench -eq 'tb_uart_calibration' -and $Fault -eq 'uart') { $extra += '+BAD_UART_VALUE' }
        if ($VegFull -and $bench -eq 'tb_veg_monitor') { $extra += '+VEG_FULL' }
        $marker = if ($bench -eq 'tb_top_skeleton') { 'SKELETON_COMPILE_AND_ELAB_PASS' } else { "$bench PASS" }
        $followUp = @()
        if ($bench -eq 'tb_eth_udp_tx') {
            $followUp += @{
                Name = 'py_check_wire'
                Program = $Python
                Args = @('-B', "$scripts/pc_host_terminal.py", '--check-wire', 'wire.hex')
                Cwd = $runDir
            }
        } elseif ($bench -eq 'tb_dp_color_blend') {
            $followUp += @{
                Name = 'py_blend_reference'
                Program = $Python
                Args = @('-B', (Join-Path $PSScriptRoot 'check_blend_reference.py'))
                Cwd = $runDir
            }
        } elseif ($bench -eq 'tb_full_system') {
            $followUp += @{
                Name = 'py_export_frames'
                Program = $Python
                Args = @('-B', "$scripts/fixed_golden_model.py", '--frames', '.', '--out', $outFramesDir)
                Cwd = $runDir
            }
        }
        $localBench = $bench
        $localMarker = $marker
        $localFault = $Fault
        $localFaultTarget = if ($Fault -ne 'none') { $faultBench[$Fault] } else { '' }
        $simTasks.Add(@{
            Name = "vsim_$bench"
            Program = $vsimExe
            Args = (New-SimArgs $bench $extra)
            Cwd = $runDir
            FollowUp = $followUp
            PostCheck = {
                param($log)
                if (!($log -match [regex]::Escape($localMarker))) { throw "Missing $localMarker" }
                if ($localFault -ne 'none' -and $localBench -eq $localFaultTarget) {
                    throw "Injected fault $localFault escaped detection in $localBench"
                }
            }.GetNewClosure()
        })
    }

    $null = Run-ParallelQueue $simTasks $maxJobs

    # Reap all background Python checks.
    foreach ($bh in $bgPythonHandles) {
        if (!$bh.Done) { $null = Complete-ManagedProcess $bh -StrictCheck }
    }
    if ($null -ne $checkerHandle) {
        $null = Complete-ManagedProcess $checkerHandle -StrictCheck
    }

    # Populate vector cache on miss (after all Python checks passed!).
    if ($useCache -and !$vecCacheHit -and $Test -eq 'all') {
        $tmpVec = $vecCacheDir + '.tmp_' + [Guid]::NewGuid().ToString('N')
        [void][IO.Directory]::CreateDirectory($tmpVec)
        foreach ($f in @('left.hex','right.hex','warp.hex','matrices.hex','flow_registers.hex','flow_coords.hex','flow_uart.bin')) {
            $src = Join-Path $runDir $f
            if (Test-Path -LiteralPath $src -PathType Leaf) {
                Copy-Item -LiteralPath $src -Destination (Join-Path $tmpVec $f) -Force
            }
        }
        [IO.File]::WriteAllText((Join-Path $tmpVec 'ready.ok'), 'ok')
        if (!(Test-Path -LiteralPath $vecCacheDir)) {
            Move-Item -LiteralPath $tmpVec -Destination $vecCacheDir -Force
            Prune-CacheEntries $cacheRoot 'vec_' (Split-Path $vecCacheDir -Leaf)
        } else {
            Remove-Item -LiteralPath $tmpVec -Recurse -Force
        }
    }
} finally {
    # Terminate any still-running child process trees before removing the temp dir.
    foreach ($h in $activeHandles) {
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
    Pop-Location
    $resolved = (Resolve-Path -LiteralPath $runDir).Path
    if ((Split-Path $resolved -Parent) -ne $base -or (Split-Path $resolved -Leaf) -ne $tempName -or
        (Get-ChildItem -LiteralPath $resolved -Force -Recurse -Attributes ReparsePoint) -or
        ((Get-Item -LiteralPath $resolved -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unsafe temporary path' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}

$null = Invoke-Checked $Python @('-B',(Join-Path $PSScriptRoot 'check_rtl.py'))
$totalSw.Stop()
$modeTag = if ($Fast) { if ($libCacheHit -and $vecCacheHit) { 'FAST(cached)' } else { 'FAST(cold)' } } else { 'FULL(lossless)' }
Write-Host ("PASS $($benches.Count) testbench(es) [$modeTag, jobs=$maxJobs] in {0:F2}s. Temporary library and transcript removed." -f $totalSw.Elapsed.TotalSeconds)
