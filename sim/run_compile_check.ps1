#==============================================================================
# Script     : run_compile_check.ps1
# Description: 使用 ModelSim (vlib / vlog -vlog01compat -pedanticerrors / vsim)
#              验证全部 17 类 Verilog-2001 空壳模块与冻结顶层的编译及端口互连
# Note       : ModelSim SE 10.6e 的 sqlite3 (_lib.qdb) 不支持含中文路径的 work 库，
#              因此将编译产物临时放在全英文路径 ($env:TEMP\pango_stitch_sim) 中执行。
#==============================================================================
[CmdletBinding(PositionalBinding=$false)]
param(
    [string]$ModelSimBin = ""
)

$ErrorActionPreference = "Stop"
$SimDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RtlDir = Resolve-Path (Join-Path $SimDir "..\rtl")
$WorkRoot = Join-Path $env:TEMP "pango_stitch_sim"
$WorkLib = Join-Path $WorkRoot "work"

if (-not $ModelSimBin) {
    if (Test-Path "C:/Library/modelsim/win64/vsim.exe") {
        $ModelSimBin = "C:/Library/modelsim/win64"
    } elseif (Test-Path "C:/Library/modelsim_ase/win32aloem/vsim.exe") {
        $ModelSimBin = "C:/Library/modelsim_ase/win32aloem"
    } else {
        throw "未找到 ModelSim (请通过 -ModelSimBin 指定包含 vlib/vlog/vsim 的目录)"
    }
}

$vlib = Join-Path $ModelSimBin "vlib.exe"
$vmap = Join-Path $ModelSimBin "vmap.exe"
$vlog = Join-Path $ModelSimBin "vlog.exe"
$vsim = Join-Path $ModelSimBin "vsim.exe"

if (Test-Path $WorkRoot) {
    Remove-Item -Recurse -Force $WorkRoot
}
New-Item -ItemType Directory -Path $WorkRoot -Force | Out-Null

# 使用 ASCII 相对路径从 filelist.f 构造仿真命令 (避免 vlog -f 解析非 ASCII 绝对路径)
Push-Location $WorkRoot

try {
    # 在全英文临时目录下创建指向工程 rtl/ 与 sim/ 的目录联接 (Junction)，彻底规避 ModelSim 中文路径 bug
    $RtlLink = Join-Path $WorkRoot "rtl"
    $SimLink = Join-Path $WorkRoot "sim"
    cmd /c mklink /J "`"$RtlLink`"" "`"$RtlDir`"" | Out-Null
    cmd /c mklink /J "`"$SimLink`"" "`"$SimDir`"" | Out-Null

    Write-Host "[1/3] Creating ModelSim work library ($WorkLib)..."
    & $vlib $WorkLib
    if ($LASTEXITCODE -ne 0) { throw "vlib failed with exit code $LASTEXITCODE" }

    # 注意: Remove-Item 在部分 PowerShell 版本下对 Junction 会递归删除目标源目录, 必须用 cmd /c rmdir 仅拆联接本身！
    # 先切换回 $WorkRoot 并映射逻辑库 work 到 $WorkLib
    Set-Location $SimLink
    Write-Host "[2/3] Compiling RTL skeleton + top_dual_stitch (strict Verilog-2001 + lint)..."
    & $vlog -work $WorkLib -vlog01compat -pedanticerrors -lint -f filelist.f
    if ($LASTEXITCODE -ne 0) { throw "vlog failed with exit code $LASTEXITCODE" }

    Write-Host "[3/3] Elaborating and running tb_top_skeleton..."
    Set-Location $WorkRoot
    & $vmap work $WorkLib | Out-Null
    & $vsim -c -t 1ps work.tb_top_skeleton -do "onerror {quit -code 1 -f}; run -all; quit -f"
    if ($LASTEXITCODE -ne 0) { throw "vsim failed with exit code $LASTEXITCODE" }
}
finally {
    Pop-Location
    if (Test-Path $RtlLink) { cmd /c rmdir "`"$RtlLink`"" | Out-Null }
    if (Test-Path $SimLink) { cmd /c rmdir "`"$SimLink`"" | Out-Null }
    if (Test-Path $WorkRoot) {
        Remove-Item -Recurse -Force $WorkRoot -ErrorAction SilentlyContinue
    }
}
