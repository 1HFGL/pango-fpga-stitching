[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Stage,
    [Parameter(Mandatory)][string]$PdsShell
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
foreach ($port in @($ports) + 'outputs') {
    $native = Join-Path $query ($port.Replace('[','_').Replace(']',''))
    [void][IO.Directory]::CreateDirectory($native)
    [IO.File]::WriteAllText((Join-Path $native 'report_io_paths.tcl'),"set port {$port}`nset routed {$database}`n" + $template)
    Push-Location -LiteralPath $native
    try {
        & $PdsShell -file report_io_paths.tcl *> native.log
        $code = $LASTEXITCODE
        $log = [IO.File]::ReadAllText((Join-Path $native 'native.log'))
        [IO.File]::AppendAllText($combined,$log + [Environment]::NewLine)
        if ($code -ne 0 -or $log -match '(?m)^E:|Program Error Out' -or
            $log -notmatch 'Report timing is finished successfully\.') {
            throw "PDS path query failed for $port. See $native/native.log"
        }
        $report = Join-Path $native "report_timing/$design.rtr"
        Copy-Item -LiteralPath $report -Destination (Join-Path $paths "$port.rtr") -Force
    } finally { Pop-Location }
}
