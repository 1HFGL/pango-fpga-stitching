# Strict compile and skeleton elaboration through the shared junction-safe runner.
[CmdletBinding(PositionalBinding=$false)]
param([string]$ModelSimBin = '')
$ErrorActionPreference = 'Stop'
if (!$ModelSimBin) {
    $ModelSimBin = 'C:/Library/modelsim/win64'
    if (!(Test-Path -LiteralPath "$ModelSimBin/vsim.exe")) {
        $ModelSimBin = 'C:/Library/modelsim_ase/win32aloem'
    }
}
& (Join-Path $PSScriptRoot 'run_all_tests.ps1') -ModelSimBin $ModelSimBin -Test tb_top_skeleton
