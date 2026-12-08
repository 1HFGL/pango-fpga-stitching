[CmdletBinding()]
param(
    [string]$ShortcutDirectory = [Environment]::GetFolderPath('Desktop'),
    [switch]$Uninstall
)
$ErrorActionPreference = 'Stop'
$env:PYTHONDONTWRITEBYTECODE = '1'

$appDir = Join-Path $env:LOCALAPPDATA 'MES50HP-Stitch'
$venvDir = Join-Path $appDir 'venv'
$pythonExe = Join-Path $venvDir 'Scripts/python.exe'
$pythonwExe = Join-Path $venvDir 'Scripts/pythonw.exe'
$iconPath = Join-Path $appDir 'mes50hp_stitch.ico'
$guiScript = Join-Path $PSScriptRoot 'pc_host_gui.py'
$repoRoot = Split-Path -Parent $PSScriptRoot

$items = @(
    @{ Name = 'MES50HP 双目拼接上位机'; Args = "-B `"$guiScript`"" },
    @{ Name = 'MES50HP 双目拼接上位机（模拟模式）'; Args = "-B `"$guiScript`" --demo" }
)

if ($Uninstall) {
    foreach ($item in $items) {
        $lnk = Join-Path $ShortcutDirectory ($item.Name + '.lnk')
        if (Test-Path -LiteralPath $lnk) {
            Remove-Item -LiteralPath $lnk -Force
            Write-Output "Removed shortcut: $lnk"
        }
    }
    return
}

if (-not (Test-Path -LiteralPath $pythonwExe)) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'setup_host_env.ps1')
    if ($LASTEXITCODE -ne 0) { throw 'Environment setup failed.' }
}

& $pythonExe -B $guiScript --write-icon $iconPath
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $iconPath)) {
    throw 'Failed to generate branded MES50HP icon.'
}

New-Item -ItemType Directory -Path $ShortcutDirectory -Force | Out-Null
$shell = New-Object -ComObject WScript.Shell
foreach ($item in $items) {
    $linkPath = Join-Path $ShortcutDirectory ($item.Name + '.lnk')
    $link = $shell.CreateShortcut($linkPath)
    $link.TargetPath = $pythonwExe
    $link.Arguments = $item.Args
    $link.WorkingDirectory = $repoRoot
    $link.IconLocation = "$iconPath,0"
    $link.Description = 'MES50HP 双目实时拼接上位机'
    $link.Save()
    Write-Output "Created shortcut: $linkPath"
}
