[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Stage,
    [Parameter(Mandatory)][string]$PdsShell,
    [ValidateRange(0,32)][int]$Jobs = 0
)
$ErrorActionPreference = 'Stop'
$databases = @(Get-ChildItem -LiteralPath (Join-Path $Stage 'pds_prj/place_route') -Filter '*_pnr.adf' -File)
if ($databases.Count -ne 1) { throw 'Expected one routed database for the I/O path audit' }
$design = $databases[0].BaseName -replace '_pnr$',''
$database = $databases[0].FullName.Replace('\','/')
$query = Join-Path $Stage 'io_paths'
$paths = Join-Path $query 'paths'
[void][IO.Directory]::CreateDirectory($paths)
$templatePath = Join-Path $PSScriptRoot 'report_io_paths.tcl'
$template = [IO.File]::ReadAllText($templatePath)
Copy-Item -LiteralPath $templatePath -Destination $query -Force
$combined = Join-Path $query 'query.log'
[IO.File]::WriteAllText($combined,'')
$ports = foreach ($side in 'l','r') {
    "cam_${side}_href"
    "cam_${side}_vsync"
    for ($bit = 0; $bit -lt 8; $bit++) { "cam_${side}_data[$bit]" }
}
$allPorts = @($ports) + 'outputs'
$concurrency = if ($Jobs -gt 0) { $Jobs } else { [Math]::Min([Math]::Max([int]([Environment]::ProcessorCount / 3), 6), 10) }

# Prepare all isolated port query directories up front.
$items = [Collections.Generic.List[hashtable]]::new()
foreach ($port in $allPorts) {
    $native = Join-Path $query ($port.Replace('[','_').Replace(']',''))
    [void][IO.Directory]::CreateDirectory($native)
    [IO.File]::WriteAllText((Join-Path $native 'report_io_paths.tcl'),"set port {$port}`nset routed {$database}`n" + $template)
    $items.Add(@{ Port = $port; Native = $native; LogPath = (Join-Path $native 'native.log'); ExitCode = -1 })
}

# Execute pds_shell queries in parallel with deterministic post-aggregation.
$queue = New-Object 'Collections.Generic.Queue[hashtable]'
foreach ($it in $items) { $queue.Enqueue($it) }
$running = [Collections.Generic.List[hashtable]]::new()
$allHandles = [Collections.Generic.List[hashtable]]::new()
try {
    while ($queue.Count -gt 0 -or $running.Count -gt 0) {
        while ($queue.Count -gt 0 -and $running.Count -lt $concurrency) {
            $it = $queue.Dequeue()
            $psi = New-Object Diagnostics.ProcessStartInfo
            $psi.FileName = $PdsShell
            $psi.Arguments = '-file report_io_paths.tcl'
            $psi.WorkingDirectory = $it.Native
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $proc = New-Object Diagnostics.Process
            $proc.StartInfo = $psi
            [void]$proc.Start()
            $h = @{
                Item = $it
                Proc = $proc
                OutTask = $proc.StandardOutput.ReadToEndAsync()
                ErrTask = $proc.StandardError.ReadToEndAsync()
                Done = $false
            }
            $running.Add($h)
            $allHandles.Add($h)
        }
        $doneIdx = -1
        for ($i = 0; $i -lt $running.Count; $i++) {
            if ($running[$i].Proc.HasExited) { $doneIdx = $i; break }
        }
        if ($doneIdx -lt 0) {
            Start-Sleep -Milliseconds 25
            continue
        }
        $h = $running[$doneIdx]
        $running.RemoveAt($doneIdx)
        $h.Proc.WaitForExit()
        $h.Done = $true
        $code = $h.Proc.ExitCode
        $stdout = $h.OutTask.GetAwaiter().GetResult()
        $stderr = $h.ErrTask.GetAwaiter().GetResult()
        $h.Proc.Dispose()
        $logText = if ($stderr) { $stdout + $stderr } else { $stdout }
        [IO.File]::WriteAllText($h.Item.LogPath, $logText)
        $h.Item.ExitCode = $code
        if ($code -ne 0 -or $logText -match '(?m)^E:|Program Error Out' -or
            $logText -notmatch 'Report timing is finished successfully\.') {
            throw "PDS path query failed for $($h.Item.Port). See $($h.Item.Native)/native.log"
        }
    }
} finally {
    foreach ($h in $allHandles) {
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
}

# Assemble combined query.log and paths/*.rtr in deterministic port order.
foreach ($it in $items) {
    $log = [IO.File]::ReadAllText($it.LogPath)
    [IO.File]::AppendAllText($combined, $log + [Environment]::NewLine)
    $report = Join-Path $it.Native "report_timing/$design.rtr"
    Copy-Item -LiteralPath $report -Destination (Join-Path $paths "$($it.Port).rtr") -Force
}
