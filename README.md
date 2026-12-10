# 2026 华南理工大学“紫光同创杯” — 纯 FPGA 双目实时拼接与融合系统

## MES-HDMI-BASE V1.1 视频底板联调

本工作树基于 `board/mes50hp@3671a51`，包含 A/B/C 联调后的新 RTL。随基线归档的 `36117089…` 位流状态为 **`bitstream_stale=true (needs PDS 2022.2-SP6.7.1 rebuild)`**。在本机运行 `scripts/verify_and_rebuild_video_base.ps1`。确认单 `flash_confirmation.json` 绑定本次 HDL 回归、布线审计和位流 SHA-256，不代表实板已验收。下列历史版本保留各自的测试和时序记录。

[视频底板复测与采集说明](docs/video_base_verification.md)

先用 `scripts/flash_board.ps1 -DryRun -Confirmation <确认单路径>` 检查位流和 Tcl，不连接 JTAG。PDS 2022.2-SP6.7.1 的 `cfg_set_cable_property` 要求同时给出 `-index` 和 `-freq`；未指定 `-CableFreq` 时脚本用 1 MHz。写 SPI Flash 须按芯片丝印指定 `-FlashDevice GD25Q128E` 或 `W25Q256JV`，并匹配所选器件的扫描结果。`-AllowDevFast` 只接受带当前描述文件的 SRAM 位流；无描述文件的 SRAM 恢复须单独指定 `-AllowRawSbit -Sbit <路径>`，不能用于签核。

## v0.1.3 车载动态盲区告警与座舱上位机

7 寸 HDMI 屏现内置纯 FPGA `clk_vout` 域左右 4×4 粗网格亮度变化检测（`osd_overlay.v` 零额外 BRAM/DSP，零运行期除模）：KEY7 在帧边界循环切换 `FLAT_PRESET`（0 → 1 → 2 → 3 → 0）；开启 KEY6 车载 OSD 后，左右盲区平时显示青绿警戒框，检测到持续运动入侵时自动切为 3 px 粗红/琥珀闪烁框并维持 16 帧防抖，顶栏同步弹出 `BLIND L` / `BLIND R` / `BLIND LR` 徽章；切至 `VIEW 1/2` 单眼原图时像素仍 100% 干净无叠加。PC 上位机新增 `--cockpit` / `H` 键车载座舱 HUD 模式、`1`/`2`/`C` 10 秒现场一键标定闭环（棋盘格优先，无棋盘格时自动回退 4 层金字塔 ORB，超 32 行滑窗自动拦截串口下发）、接缝窗口 `,`/`.` 实时平移与 `PASS <=5` 判定，以及 `T` 键毫秒级光学延时秒表窗口（零新增第三方依赖）。[板载按键与联调手册](docs/实板联调与验收测试手册.md) · [上位机用法](scripts/README.md)

9 个 ModelSim 测试台（含 1024×480 生产尺寸 `audit_blind_zones` 闭环审计）、裸 Python `-S` UDP 回环与 Win32 HighGUI 真窗复测全部通过。PDS 2021.4-SP1.2（种子 58）完成整板综合、布局布线与位流生成，位流 SHA-256 为 `4FAB40C35911FCC5F923CF197F26FE5E3A7D74A75AACED1CB3BF9D3837DE5FCB`。双角片内及 DVP/HDMI 违例均为 **0**（`clk_vout` 慢角 Fmax 59.729 MHz，LUT 17,890 / FF 16,526 / DRM18K 60.5 / APM 43.5），正式 RGMII 源端模型在 5 根输出上仍维持原 40 项负裕量。板上冷启、实屏、实景盲区告警与千兆收流待实板验收。[工程位流](pds_prj/reports/board/ddr_routed/production/engineering/mes50hp_board_top.sbit) · [双角时序与实测明细](docs/验证报告.md)

## v0.1.2 上板联调版

双目接收能适应两种 OV5640 VSYNC 极性。初始化期间的单边脉冲不进入同步计数，短按 KEY3 可重新对齐。全景底栏 DP 显示本帧实际使用的窄带融合，左右单眼模式可在开启车载 OSD 时通过 UDP 采集干净原图。诊断页 LED8 指示 MS7210 的 49 笔配置写入全部获应答。上位机按 S 保存居中 640×480 无损 PNG，Z 切换接缝窗口。标定工具会标出超过 32 行缓存的输出行。[板载按键与 LED](docs/实板联调与验收测试手册.md) · [上位机用法](scripts/README.md)

9 个 ModelSim 测试台通过。PDS 2021.4-SP1.2 的整板位流 SHA-256 为 `106B8DD3B3208C955A890D1A9051F1019B42AE8CE4D9900F5A69C32BF31C9A97`。双角片内违例为 0，正式 RGMII 源端模型在 5 根输出上仍有 40 项负裕量。板上冷启、实屏与千兆收流待验。[工程位流](pds_prj/reports/board/ddr_routed/production/engineering/mes50hp_board_top.sbit) · [双角时序及反例](docs/验证报告.md) · [v0.1.2 验证归档](pds_prj/reports/v0.1.2/index.json)

## v0.1.1 上板联调版

本版可测出垂直消隐内的双目起帧偏差。屏幕顶栏分别显示左目采集率 CAP、DDR 帧对提交率 PAIR 和 HDMI 实际新帧率 OUT。运行页用八颗板灯显示新帧心跳、速率档位、视图、融合、同步及丢帧。长按 KEY3 查看原诊断页，短按释放清除告警。[板载按键和 LED 对照](docs/实板联调与验收测试手册.md)

8 个 ModelSim 测试台已通过。生产尺寸下，DDR 停顿 10,811 拍触发拒帧，HDMI 引脚帧戳证实重复刷页，OUT 正确保持。PDS 2021.4-SP1.2 已完成整板重建。双角片内违例为 0，正式源端约束下的 5 根 RGMII 输出仍有 40 项负裕量。位流 SHA-256 为 `D465C15CE1864E003207C500BF9DC258E0494E0045B8B4BE1DFB1DD7C795B780`。[v0.1.1 工程位流](https://github.com/1HFGL/pango-fpga-stitching/blob/v0.1.1/pds_prj/reports/board/ddr_routed/production/engineering/mes50hp_board_top.sbit) · [完整验收与 Fmax](docs/验证报告.md) · [证据索引](pds_prj/reports/v0.1.1/index.json)

v0.1.0 的 PDS 2021.4-SP1.2 独立重建复现了原资源与裕量。以相同输入运行 2022.2-SP6.7.1，整板减少 457 个 LUT，五根 RGMII 输出的裕量相同，DDR 校准到复位控制器新增三条慢角 setup 违例。[两版工具的整板对照](docs/验证报告.md) · [v0.1.0 独立重建的位流与 STA](pds_prj/reports/project_validation/board_rebuild.zip)

## v0.1.0 上板联调预发布

本版面向 MES50HP 的网口 1 和双目 OV5640。六个 ModelSim 自检台与四个 Python 工具已通过，整板已完成 PDS 布局布线并生成工程位流。[PDS 离线工程包](pds_prj/reports/v0.1.0/mes50hp_pds_project.zip) · [本版工程位流](pds_prj/reports/v0.1.0/production/engineering/mes50hp_board_top.sbit) · [位流 SHA-256](pds_prj/reports/v0.1.0/production/engineering/bitstream.json)

正式源端约束下，52 位高速 I/O 的 228 项检查中有 188 项通过。其余 40 项集中在五根 RGMII 输出，慢角最差 setup / hold 为 −0.394 / −0.405 ns，快角为 −0.255 / −0.232 ns。工程位流标记为 `timing_met=false`。KEY4 热复位后，原厂 DDR3 模型在第二轮初始化报刷新超时。千兆收流、PCB 偏斜、DDR 热复位恢复和实屏显示均待实板验收。[正式整板验证报告](docs/验证报告.md)

上板时连接网口 1，按 KEY8 打开上传，使用下文的上位机专用 Python 运行 `scripts/pc_host_terminal.py` 接收 UDP 6102 图像。KEY4 复位后，板面 LED2 对应 `ddr_init_done`，可结合读写数据或画面恢复判断运行状态。[上位机工具](scripts/README.md) · [按键和 LED 管脚表](pds_prj/reports/board_pin_audit.csv)

## 工程目标

- **目标开发板**：紫光同创 盘古50（MES50HP，`PGL50H-6FBG484`）
- **实施路线**：**路线 A · 方案 2（50K 最稳高分定稿）**
  - 输入：双路 OV5640 `640×480@60fps`（RGB565，硬件共源 24MHz XCLK + 同复位）
  - 显示：直驱 7 寸 **CLB7INH Rev2.0 (`1024×600@60.096Hz`, `49.20 MHz`)**，中间 `1024×480` 全景 1:1 满宽铺屏
  - 上传：板载千兆以太网 RGMII 旁路 UDP 图像上传至 Python/Web 上位机
  - 冲分组合：基础必做（70分）+ 提高2（亮色均衡）+ 提高3（2×2 降采样 DP 缝合线）+ 提高4（真 60fps 性能优化）+ 提高5（车载/安防 OSD + 千兆网终端上位机）

## 文档索引

- **实板联调与验收测试手册（上板必读）**：[实板联调与验收测试手册.md](docs/实板联调与验收测试手册.md)
- [ModelSim 回归、整板布线、时序裕量与待验项](docs/验证报告.md)
- [MES50HP PDS 工程](pds_prj/mes50hp_stitch.pds) · [经独立布局布线复核的离线工程包](pds_prj/reports/board/ddr_routed/mes50hp_pds_project.zip)
- [PDS 批处理入口](pds_prj/run_implementation.ps1) · [156 个球位与原理图连接器对照](pds_prj/reports/schematic_pins.csv) · [电气属性](pds_prj/reports/board_pin_audit.csv)
- **实现与交付总指南（交给 astra6.2 / 三人开发必读）**：[实现与交付指南.md](docs/实现与交付指南.md)
- **三人接口契约与冻结命名字典**：[接口契约与命名字典.md](docs/接口契约与命名字典.md)
- 交互式可视化架构图（直接用浏览器打开）：[工程架构图.html](docs/工程架构图.html)
- 全局冻结参数头文件：[stitch_params.vh](rtl/include/stitch_params.vh)
- 板级综合顶层与拼接核心。[mes50hp_board_top.v](rtl/board/mes50hp_board_top.v) · [top_dual_stitch.v](rtl/top_dual_stitch.v)

## 三人并行分工速查（17 类 RTL 子模块）

| 成员 | 拥有目录 | 负责模块 |
|---|---|---|
| **成员 A（采集、帧存与上传）** | `rtl/clk_rst/`、`rtl/capture/`、`rtl/ddr3_hub/`、`rtl/net/`、`pds_prj/` | `sys_clk_rst`、`sccb_dual_master`、`dvp_rx_channel`、`cam_sync_mon`、`ddr3_frame_hub`、`eth_udp_tx` |
| **成员 B（标定与映射）** | `rtl/stitch/`、`scripts/` | `calib_param_reg`、`warp_coord_gen`、`strip_cache_4b`、`bilinear_interp`、Python 标定/定点/上位机脚本 |
| **成员 C（融合与显示）** | `rtl/blend/`、`rtl/display/` | `vout_timing_gen`、`color_equalizer`、`dp_seam_finder`、`alpha_blender`、`osd_overlay`、`hdmi_tx_packer`、`board_hmi_ctrl` |

## 运行 ModelSim 离线回归

在工程根目录用 PowerShell 运行以下命令。

```powershell
.\sim\run_all_tests.ps1
```

当前分支的入口严格编译硬件与仿真两个分支，运行 4 个 Python 工具和 8 个测试台。`tb_uart_calibration` 把棋盘格标定文件经 UART 送入 RTL，逐点核对一幅 1024×480 全景的映射坐标。`tb_production_stress` 在双路 VGA 输入下核对 RGMII 与 HDMI 像素，并测量 DVP 到 HDMI 的延迟。可用 `.\sim\run_all_tests.ps1 -Test tb_production_stress -StallCycles 10000` 重现一次 100 µs 的 DDR 服务停顿。缩小尺寸的整机测试另导出四种视图和 OSD 全景。[OSD 全景采样](sim/out/view0_osd.png) · [验证报告](docs/验证报告.md)

在本机装有 ModelSim、PDS 且项目根目录有板厂资料 `MES50HP_v2.rar` 时，运行 `python -B pds_prj/diagnostics/run_frame_hub_native.py` 可单独复测双路 DVP 经过生产帧存、原厂 DDR3 控制器和两颗 x16 模型的写入与读回。加 `--flip-read-bit` 会翻转首个左目读回像素的一位，预期返回 1。原始日志也能在没有 ModelSim 的电脑上用 Python 复核。[物理 DQ 读写核对脚本](pds_prj/diagnostics/check_frame_hub_dq.py) · [原厂模型运行记录](pds_prj/reports/modelsim/native_frame_hub/native_clean.zip)

同一入口加 `--row-sweep` 会对六个帧槽每行的前 16 个像素做真实 DVP 写入与预取读回，覆盖行号 0–479。加 `--row-sweep --alias-row-bit` 可重现第 256 行覆盖第 0 行。[480 行原厂器件日志](pds_prj/reports/modelsim/native_frame_hub/native_rows480.zip)

本机上位机的解释器为 `%LOCALAPPDATA%\MES50HP-Stitch\venv\Scripts\python.exe`。它包含有窗口的 OpenCV 和 pySerial。只统计 UDP 收包时，标准 Python 也能直接运行 `python -B scripts/pc_host_terminal.py --stats-only --seconds 600`。[桌面环境、标定、串口和预览命令](scripts/README.md)
