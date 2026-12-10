function Resolve-RepoPython([string]$Requested, [string]$RepoRoot) {
    $ErrorActionPreference = 'Continue'
    if ($Requested) {
        $candidates = @($Requested)
    } else {
        $candidates = @()
        foreach ($root in @($env:VIRTUAL_ENV, (Join-Path $RepoRoot '.venv'), (Join-Path $RepoRoot 'venv'))) {
            if ($root) { $candidates += Join-Path $root 'Scripts/python.exe' }
        }
        if ($env:LOCALAPPDATA) {
            $candidates += Join-Path $env:LOCALAPPDATA 'MES50HP-Stitch/venv/Scripts/python.exe'
            $candidates += Join-Path $env:LOCALAPPDATA 'Python/pythoncore-3.14-64/python.exe'
        }
        $candidates += @(Get-Command python -CommandType Application -All -ErrorAction SilentlyContinue | ForEach-Object Source)
    }
    foreach ($candidate in $candidates) {
        $command = Get-Command $candidate -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (!$command) { continue }
        try {
            $probe = & $command.Source -B -c 'print(chr(79)+chr(75))' 2>$null
            if ($LASTEXITCODE -eq 0 -and (($probe -join "`n").Trim() -eq 'OK') -and (Test-Path -LiteralPath $command.Source -PathType Leaf)) { return $command.Source }
        } catch { continue }
    }
    throw "No working Python executable found. Specify -Python (requested: $Requested)."
}

function Invoke-GuardStatus([string]$Python, [string]$Guard, [string]$RepoRoot, [string]$Evidence,
                            [string]$Receipt = '', [switch]$DevFast, [switch]$Json) {
    $ErrorActionPreference = 'Continue'
    $action = if ($DevFast) { 'devfast-status' } else { 'status' }
    $guardArgs = @('-B', $Guard, $action, '--repo', $RepoRoot, '--evidence', $Evidence)
    if ($Receipt) { $guardArgs += @('--confirmation', $Receipt) }
    if ($Json) { $guardArgs += '--json' }
    $output = & $Python @guardArgs 2>&1 | ForEach-Object { $_.ToString() }
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output -join "`n") }
}

function Get-VideoFingerprint([string]$Python, [string]$Guard, [string]$RepoRoot) {
    $value = & $Python -B $Guard fingerprint --repo $RepoRoot
    if ($LASTEXITCODE -ne 0) { throw 'Unable to fingerprint video build inputs' }
    return ($value | ConvertFrom-Json)
}
