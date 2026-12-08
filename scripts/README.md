# 离线标定、定点仿真、刷参与千兆网监控脚本目录（成员 B 主导 / 对接全系统）

四个工具共用工程的定点格式、UART 寄存器地址和 UDP 半行协议。[冻结接口契约](../docs/接口契约与命名字典.md)

1. **`calib_stereo_h.py`**（成员 B）
   - 读取双目同步拍摄的棋盘格或自然纹理场景图像，默认 `--method auto`（优先亚像素棋盘格角点并自动适配官方 `Q12-50-3` 的 `11×8` 内角点及 `9×6`、`8×6`、`7×5` 常见规格，无棋盘格时自动回退至 4 层金字塔 ORB + Lowe 比率测试 + RANSAC 1.5 px，也可显式指定 `--method` 与 `--grid COLS ROWS`），计算左/右图到统一全景投影面（`1024×480`）的逆矩阵 $H_L^{-1}, H_R^{-1}$ 与重叠区边界 `[ov_x_start, ov_x_end]`。
   - 按 `signed 28-bit Q12.16`（乘以 `65536` 四舍五入取整）导出 Verilog 默认参数片段与 JSON 标定文件。重叠超过 256 像素时默认保留全宽羽化，`--clamp-dp-window` 将 DP 窗口居中裁为 256 像素，JSON 的 `footprint_overlap` 保留测量边界。
2. **`fixed_golden_model.py`**（成员 B）
   - 严格复现 `warp_coord_gen`（Q12.4）+ `bilinear_interp`（4-bit 小数）+ `color_equalizer`（Q3.9）+ `alpha_blender`（Q0.8）的位精确定点运算。
   - 输出浮点 vs 定点最大像素误差、行对齐误差（目标 `<= 2px`）与接缝灰阶跳变统计（目标 `<= 5 灰阶`），直接供设计文档与 ModelSim Testbench 逐像素比对。
3. **`uart_push_params.py`**（成员 B）
   - 按 `接口契约与命名字典.md` 第 4 节的 8 字节协议（`[0xAA][0x55][REG_ID][DATA_3..0][XOR_CRC]`，115200bps）向盘古50 `calib_param_reg` 一键热更新 18 个系数与重叠边界，并写 `0xFF` 触发场消隐原子切换（赛场 1 秒免重编译改参）。
4. **`pc_host_terminal.py`**（配合提高 5 与现场验收）
   - 监听千兆网 `UDP 6102` 端口，重组 `eth_udp_tx.v` 发来的半行分片图像（每包 512px = `1032B` 载荷），支持原图直览与 **`--cockpit` / `H` 键车载座舱 HUD 模式**（顶栏实时 FPS/丢包/左右盲区状态胶囊、侧边红色入侵告警条、底部快捷键栏与可选 `--beep` 提示音）。
   - 内置**现场 10 秒一键标定闭环**：切至 `VIEW 1` 按 `1` 锁左目、切至 `VIEW 2` 按 `2` 锁右目，按 `C` 自动运行 `auto`（棋盘格优先、自然场景自动回退 ORB）标定并做 32 行滑窗安全门禁检查，合格即自动调用 `uart_push_params.py` 经串口下发至 FPGA（超过 32 行时仅保存 JSON 供排查、自动拦截串口下发）。
   - 内置**答辩质检与延时留证工具**：`Z` 切换接缝放大与 RGB 灰阶曲线（含 `PASS <=5 / WARN >5` 判定，`,` / `.` 或 `[` / `]` 实时平移接缝检视列）；`T` 弹出高对比度毫秒级 **`Latency Stopwatch`** 窗口（带 8 格相位条，便于手机同框拍摄实证端到端 `<100 ms` 延迟）。
5. **`pc_host_gui.py` / `run_host_studio.bat` / `run_demo_mode.bat`**（原生桌面图形界面，支持双击零黑框启动与桌面快捷方式）
   - 纯标准库 `tkinter/ttk` + `Pillow`/`OpenCV`/`pyserial` 原生桌面客户端（零浏览器进程、不新增 `pip` 依赖），同时支持 **`MES-HDMI-BASE V1.1` 视频底板的 USB HDMI 采集卡输入**（默认自动将 `1024×600` 或 `1920×1080`/`1280×720` 采集帧裁切为 `y=48..527` 的 `1024×480` 有效全景区，也支持全帧缩放）和**旧底板 RGMII `UDP 6102` 半行流**；集成实时 `1024×480` 全景视口、可拖拽接缝质检图谱、1/2/C 现场一键标定（默认自动适配官方 `Q12-50-3` 的 `11×8` 内角点）与 `strip_cache_4b` 缓存安全门禁、串口扫描/热更新（视频底板接 `J16.15=Y12 RX` / `J16.16=W12 TX` 3.3V USB-TTL）、盲区入侵告警指示、事件日志与毫秒级延时秒表。
   - 正常接板使用双击 [run_host_studio.bat](run_host_studio.bat)（首次缺少虚拟环境时自动调用 [setup_host_env.ps1](setup_host_env.ps1) 初始化）；无板卡离线演示双击 [run_demo_mode.bat](run_demo_mode.bat) 启动内置真实 `UDP 6102` 模拟流；双击 [install_shortcuts.bat](install_shortcuts.bat) 可在桌面生成正常/模拟两个带专属图标的快捷方式（卸载快捷方式执行 `install_shortcuts.ps1 -Uninstall`）；自检可用 `python -B scripts/pc_host_gui.py --self-test`。

在 MES50HP 网口 1 已连续上传后，可运行 `python scripts/pc_host_terminal.py --stats-only --seconds 600` 记录十分钟的接收统计。终端每秒输出一次，结束时结算最后的乱序窗口。默认相邻发送帧号相差 2，每帧应收 960 个半行包。如果发送器配置为每帧上传，使用 `--frame-step 1`。按 KEY4 复位或人为停发后重新开始测量。预览窗口可按 R 开始新的计数区间。

`missing_frames` 统计连续开流期间、两个已观察帧号之间整帧缺失的次数，`partial_frames` 统计收过部分半行的残帧。`missing_halves` 包含两类缺失，`edge_missing_halves` 单列起止时可能被截断的残帧缺片。验收时同时记录 `complete_frames`、`interior_missing_halves`、`duplicates` 和 `late_halves`。乱序窗口保留最近两个帧号单位，逾期到达的包单列。收端只能观察交付给应用的报文，定位网线、网卡、系统缓冲或 FPGA 端的丢失还需发送端或抓包证据。

## Windows 上位机

在工程根目录打开 PowerShell。本机的 Python 3.14 x64 环境和离线 wheel 位于 `%LOCALAPPDATA%\MES50HP-Stitch`。预览用 Win32 HighGUI，串口用 115200 8N1。在同架构新电脑安装时，复制 `wheelhouse` 到对应目录，用已安装的 Python 3.14 x64 创建环境后从本地 wheel 安装。[锁定版本](requirements.txt)

```powershell
$appDir = Join-Path $env:LOCALAPPDATA 'MES50HP-Stitch'
$stitchPython = Join-Path $appDir 'venv/Scripts/python.exe'
# 新电脑首次安装
py -3.14 -m venv (Join-Path $appDir 'venv')
& $stitchPython -m pip install --no-index --find-links (Join-Path $appDir 'wheelhouse') -r scripts/requirements.txt
& $stitchPython -m pip check
```

采集左右同一时刻的 VGA 棋盘格照片。以下示例生成 JSON、Verilog 参数、离线全景和 UART 二进制，并使用网口 1 的 UDP 6102 预览。把 `COM7` 替换为板卡实际串口。预览中按 `U` 下发，板上于下一次可用的 SOF 切换参数。

```powershell
& $stitchPython scripts/calib_stereo_h.py left.png right.png --out calibration.json
& $stitchPython scripts/fixed_golden_model.py --params calibration.json --left left.png --right right.png --out panorama.png
& $stitchPython scripts/uart_push_params.py calibration.json --out calibration.bin
& $stitchPython scripts/pc_host_terminal.py --params calibration.json --port COM7 --cockpit --clamp-dp-window
```

采图时保持目标静止，在板上依次选择 `VIEW 1`、`VIEW 2`。预览收到对应完整帧后可按 `S/s` 保存居中 640×480 无损 PNG（列范围 192–831），或直接按 `1` 锁左目、`2` 锁右目、`C` 一键自动标定（棋盘格优先、无棋盘格自动回退 ORB）并在通过 32 行滑窗检查后立即经 `--port` 串口热更新。`--capture-dir` 指定保存目录，`H/h` 切换座舱 HUD，`Z/z` 切换接缝窗口（`,` / `.` 或 `[` / `]` 每次平移 8 列），`T/t` 切换毫秒级光学延时秒表。KEY7 导引线及上位机 HUD/运动框均不会写入单眼原图与 `1/2/S` 采样图。标定导出的 `max_row_v_span` 是同一扫描线上有效源行号的最大差，`required_source_rows` 计入双线性相邻行。超过 32 行时终端会指出具体眼别与峰值行，并在 `C` 键闭环中自动拦截串口下发。

接缝面板和定点工具都用 `Y8=(R+2G+B)>>2`。`max_gray_step` 包含场景纹理的相邻列对比。`flat_max_gray_step` 只统计两眼均有效、且各眼在这两列之间亮度相同的行，`flat_overlap_rows` 给出样本数。该数为 0 时输出 `null`。可用 `python -B sim/check_host_loopback.py` 复测收包计数，用 `& $stitchPython -B sim/check_host_preview.py` 复测真实预览窗与接缝窗。[上位机实跑记录](../pds_prj/reports/project_validation/host.txt)
