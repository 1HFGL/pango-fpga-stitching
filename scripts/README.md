# 上位机采集、离线标定、定点模型与烧录脚本说明

本目录工具共用工程冻结的定点格式（`Q12.16 / Q12.4 / Q3.9 / Q0.8`）、`1024×600` 光栅布局与验收指标口径，详见[接口契约与命名字典](../docs/接口契约与命名字典.md)与[验证报告](../docs/验证报告.md)。

> **当前硬件与源码基线（`MES-HDMI-BASE V1.1` · `2026-12-19`）**：视频底板无 RGMII 网口，且 `J16` 由双目摄像头子板占用（不可焊线/飞线）。正式实板调试与取证优先使用 **HDMI OUT + USB HDMI 采集卡**、**片上 `KEY7` 自标定**与 **JTAG SRAM 烧录**；实验台可选配合 `-DevFast -LabOptCtrl` 启用光学/MS7200 `HDMI_IN1` 闭环控制（`opt_ctrl_bridge.py` 与 `pc_host_gui.py`）。文末的 UDP 6102 与 UART `AA55` 协议工具保留用于离线回归与旧通用底板兼容。

## 一、核心工具清单（视频底板主用）

1. **`verify_and_rebuild_video_base.ps1` / 根目录 `dev_fast_flow.ps1` / `flash_board.ps1`（冷重建、快速迭代与 JTAG 烧录）**
   - `verify_and_rebuild_video_base.ps1`：官方正式签收入口（`OPT_CTRL_EN=0`、`OPT_HDMI_RX=0`），执行 ModelSim 12 测试台全量回归、25 项 Python 核验、PDS 2022.2-SP6.7.1 冷重建与 Post-PnR 审计，并生成本机 `flash_confirmation.json` 回执。
   - 根目录 `dev_fast_flow.ps1`：日常快速仿真、`-DevFast` 增量编译与 SRAM 烧录入口；追加 `-LabOptCtrl` 可在独立暂存目录内启用 `rtl/lab/` 光学与 MS7200 `HDMI_IN1` 闭环（默认 PnR 种子 `19`，不污染工作区正式源码，详见[实验室闭环控制设计](../docs/lab-opt-ctrl/design.md)）。
   - `flash_board.ps1`：校验位流指纹后通过 `cdt_cfg_shell.exe` + 常驻 `cdt_js.exe` 烧录 SRAM（默认 `-Mode sram`，先 `-DryRun` 核对再加 `-Yes` 执行）。
2. **`hdmi_capture.py` / `acceptance_report.py`（USB HDMI 采集卡几何解码与验收评分）**
   - `hdmi_capture.py`：自动协商 UVC `YUY2/MJPG`，通过 FPGA 上下 OSD 栏自动锁定 `1024×600` 完整光栅并裁切为 `y=48..527` 的 `1024×480` 有效全景区（支持 `--capture-viewport auto|full|active|x,y,w,h`）。
   - `acceptance_report.py`：从采集卡实时帧或无损 PNG 计算接缝亮度跳变（`max_gray_step` / `flat_max_gray_step`）、对齐指标与结构化 JSON/Markdown 验收摘要。
3. **`pc_host_gui.py` / `pc_host_terminal.py` / `run_host_studio.bat`（桌面端与命令行采集预览）**
   - `pc_host_gui.py`：纯标准库 `tkinter/ttk` + `Pillow`/`OpenCV` 原生桌面客户端，支持 **USB HDMI 采集卡输入**（视频底板主模式）与旧底板 `UDP 6102` 模拟/接收模式。界面包含 4 个主功能页签：**光学闭环**（实时遥测与 Ping、HMI 接管 `0x30`、一键板载动作 `0x31`、WB/SCCB/VEG 联调与全槽位回读）、**接缝质检**（实时视口、接缝放大、RGB 灰阶曲线与验收报告导出）、**标定 & 刷参**（`1/2/C` 离线标定与 32 行滑窗门禁检查）及 **诊断日志**。支持以下关键参数与自动化能力：
     - `--opt-monitor -1`（自动优先选择外接 `HDMI_IN1` 弹出编码卡，`0` 为主屏）、`--opt-scale 0.85`、`--show-osd`（默认显示 `1024×600` 含 OSD 全画面）；
     - 默认开启 **18 格植被状态变化自动事件抓拍**（可通过 `--no-auto-event-shot` 关闭）；
     - **无感取帧 IPC**（默认轮询 `<capture-dir>/_snap_req.json`，可通过 `--snap-req-path` 自定义），在不关闭 GUI 且不断流的情况下导出最新 `1024×600` PNG 与 `.meta.json`；
     - `--run-opt-test` / `--screenshot-path` 用于自动化实机光学闭环自测与窗口截图。
   - `pc_host_terminal.py`：命令行采集与验收工具，支持 `--capture-index 0 --export-acceptance <prefix>` 直接从 USB 采集卡抓图出表，或用 `--frame <png> --capture-viewport active` 对历史抓图复算；交互预览下按 `Z` 切接缝放大与灰阶曲线、按 `T` 弹出毫秒级光学延时秒表（便于同框实拍 `< 100 ms` 端到端延迟）、按 `S` 保存居中 `640×480` 无损原图。
   - 双击 [run_host_studio.bat](run_host_studio.bat) 启动桌面端（缺环境时自动调用 [setup_host_env.ps1](setup_host_env.ps1)）；无板卡离线演示双击 [run_demo_mode.bat](run_demo_mode.bat)；桌面快捷方式管理见 [install_shortcuts.bat](install_shortcuts.bat) / [install_shortcuts.ps1](install_shortcuts.ps1)；自检运行 `python -B scripts/pc_host_gui.py --self-test` 与 `--self-test-hdmi`。
4. **`opt_ctrl_bridge.py`（实验室光学 / `HDMI_IN1` 闭环桥接 CLI，仅配合 `-DevFast -LabOptCtrl`）**
   - 实现 4 条带 BMC 编码卡生成、完整 `1024×600` 帧内 `64-bit` 黑白遥测条解码及自动回执步进重试；支持 `list-monitors`、`decode-frame`、`render`、`ping`、`cmd`（支持 `--view/--blend/--color/--dp/--osd/--release/--action/--sccb/--wb/--veg/--color-gain`）、`read`、`push-calib`、`capture-pair` 与 `--self-test`。详见[实验室光学与 HDMI_IN1 闭环控制设计](../docs/lab-opt-ctrl/design.md)。
5. **`calib_stereo_h.py` / `fixed_golden_model.py`（离线双目标定与位精确定点黄金模型）**
   - `calib_stereo_h.py`：读取同步拍摄的左右原图，默认 `--method auto`（优先亚像素棋盘格角点，自动适配 `11×8`、`9×6`、`8×6`、`7×5` 规格，无棋盘格时回退至 4 层金字塔 ORB + Lowe + RANSAC 1.5 px），输出 `signed 28-bit Q12.16` 逆单应矩阵 $H_L^{-1}, H_R^{-1}$、重叠区 `[ov_x_start, ov_x_end]` 与 Verilog 参数片段。
   - `fixed_golden_model.py`：严格复现 `warp_coord_gen`（Q12.4）+ `bilinear_interp`（4-bit 小数）+ `color_equalizer`（Q3.9）+ `alpha_blender`（Q0.8）位精确定点流水线，输出浮点 vs 定点最大误差、行对齐误差（目标 `≤ 2 px`）与接缝灰阶跳变统计（目标 `≤ 5` 灰阶）。

## 二、兼容保留工具（旧通用底板 / 离线回归）

- **`uart_push_params.py`**：按 [接口契约与命名字典](../docs/接口契约与命名字典.md) 第 4 节的 8 字节 `AA55` 协议（`115200 8N1`）编码并通过 32 行滑窗/质量/视野安全门禁校验后下发矩阵参数至 `calib_param_reg`。仅用于带串口分线转接的实验台或 `--out` / `--self-test` 离线回归（借用且不可焊线的 `MES-HDMI-BASE V1.1` 不使用飞线串口）。
- **`pc_host_terminal.py` 的 UDP 6102 统计与 `--cockpit` 演示模式**：用于旧通用底板 RGMII 千兆网半行分片流（每包 512 px = 1032 B）接收与 `sim/check_host_loopback.py` 回归测试。常用统计命令：`python scripts/pc_host_terminal.py --stats-only --seconds 600`（默认相邻帧号步进 2，每帧 960 包；`--frame-step 1` 适配逐帧上传）。统计输出区分 `complete_frames`、`missing_frames`、`partial_frames`、`interior_missing_halves`、`edge_missing_halves`、`duplicates` 与 `late_halves`。

## 三、Windows 上位机环境与常用命令

在工程根目录打开 PowerShell。本机的 Python 3.14 x64 虚拟环境与离线 wheel 位于 `%LOCALAPPDATA%\MES50HP-Stitch`（依赖锁版本见 [requirements.txt](requirements.txt)）：

```powershell
$appDir = Join-Path $env:LOCALAPPDATA 'MES50HP-Stitch'
$stitchPython = Join-Path $appDir 'venv/Scripts/python.exe'
# 新电脑首次离线安装
py -3.14 -m venv (Join-Path $appDir 'venv')
& $stitchPython -m pip install --no-index --find-links (Join-Path $appDir 'wheelhouse') -r scripts/requirements.txt
& $stitchPython -m pip check
```

视频底板常用采集、离线标定与定点核验命令：

```powershell
# 1. USB HDMI 采集卡实时预览（桌面端）
& $stitchPython -B scripts/pc_host_gui.py --source capture --capture-index 0 --capture-fourcc YUY2 --capture-min-fps 25 --auto-capture

# 2. USB HDMI 采集卡抓取全景并导出 JSON / Markdown 验收摘要
& $stitchPython -B scripts/pc_host_terminal.py --capture-index 0 --params calibration.json --report-view panorama --export-acceptance results/trial01

# 3. 离线双目标定与定点黄金模型对比
& $stitchPython -B scripts/calib_stereo_h.py left.png right.png --out calibration.json
& $stitchPython -B scripts/fixed_golden_model.py --params calibration.json --left left.png --right right.png --out panorama.png
```

说明：
- 板上按键行为以 [README](../README.md) 为准：`KEY6` 控制全景 `3×6` 植被恢复监测网格与基线建档（单眼原图 `VIEW 1/2` 下不叠加），`KEY7` 短按切换平行双目预设、长按 `~0.5 s` 触发片上自标定与一次灰世界 AWB。
- 接缝面板和定点工具均使用 `Y8 = (R + 2G + B) >> 2`：`max_gray_step` 包含场景纹理对比，`flat_max_gray_step` 仅统计两眼均有效且单眼内相邻两列亮度一致的平坦行（样本数 `flat_overlap_rows = 0` 时输出 `null`）。
- 自动化复测：`python -B sim/check_host_loopback.py` 与 `& $stitchPython -B sim/check_host_preview.py`（历史记录见 [host.txt](../pds_prj/reports/project_validation/host.txt)）。
