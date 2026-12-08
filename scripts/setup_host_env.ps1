$ErrorActionPreference = 'Stop'
$env:PYTHONDONTWRITEBYTECODE = '1'
$appDir = Join-Path $env:LOCALAPPDATA 'MES50HP-Stitch'
$venvDir = Join-Path $appDir 'venv'
$venvPython = Join-Path $venvDir 'Scripts/python.exe'
$wheelhouse = Join-Path $appDir 'wheelhouse'
$reqs = Join-Path $PSScriptRoot 'requirements.txt'

if (-not (Test-Path -LiteralPath $venvPython)) {
    $candidates = @()
    $installed314 = Join-Path $env:LOCALAPPDATA 'Python/pythoncore-3.14-64/python.exe'
    if (Test-Path -LiteralPath $installed314) { $candidates += $installed314 }
    $sysPy = Get-Command python -ErrorAction SilentlyContinue
    if ($sysPy) { $candidates += $sysPy.Source }

    $basePy = $null
    foreach ($cand in $candidates) {
        if (Test-Path -LiteralPath $cand) {
            & $cand -B -c 'import sys, tkinter; assert sys.version_info >= (3, 10)' 2>$null
            if ($LASTEXITCODE -eq 0) { $basePy = $cand; break }
        }
    }
    if (-not $basePy) {
        $pyLauncher = Get-Command py -ErrorAction SilentlyContinue
        if ($pyLauncher) {
            $exe = (& py -3.14 -c 'import sys; print(sys.executable)' 2>$null)
            if ($LASTEXITCODE -eq 0 -and $exe -and (Test-Path -LiteralPath $exe.Trim())) {
                $basePy = $exe.Trim()
            }
        }
    }
    if (-not $basePy) {
        throw 'Python 3.10+ (with tkinter) is required to set up MES50HP-Stitch.'
    }
    New-Item -ItemType Directory -Path $appDir -Force | Out-Null
    & $basePy -B -m venv $venvDir
    if ($LASTEXITCODE -ne 0) { throw 'Could not create MES50HP-Stitch virtual environment.' }
}

$hasWheels = (Test-Path -LiteralPath $wheelhouse) -and (@(Get-ChildItem -LiteralPath $wheelhouse -Filter '*.whl' -ErrorAction SilentlyContinue).Count -gt 0)
if ($hasWheels) {
    & $venvPython -B -m pip install --no-index --find-links $wheelhouse -r $reqs
} else {
    & $venvPython -B -m pip install --index-url https://pypi.org/simple -r $reqs
}
if ($LASTEXITCODE -ne 0) {
    throw 'Dependency installation failed. Ensure wheelhouse or network is available.'
}
& $venvPython -B -m pip check
if ($LASTEXITCODE -ne 0) { throw 'pip check reported broken dependencies.' }
Write-Output 'Ready. Double-click run_host_studio.bat or run_demo_mode.bat.'
