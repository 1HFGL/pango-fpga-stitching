# 2026 华南理工大学“紫光同创杯” — 纯 FPGA 双目实时拼接与融合系统

## v0.1.0 上板联调预发布

本版面向 MES50HP 的网口 1 和双目 OV5640。六个 ModelSim 自检台与四个 Python 工具已通过，整板已完成 PDS 布局布线并生成工程位流。[PDS 离线工程包](pds_prj/reports/board/ddr_routed/mes50hp_pds_project.zip) · [本版工程位流](pds_prj/reports/board/ddr_routed/production/engineering/mes50hp_board_top.sbit) · [位流 SHA-256](pds_prj/reports/board/ddr_routed/production/engineering/bitstream.json)

正式源端约束下，52 位高速 I/O 的 228 项检查中有 188 项通过。其余 40 项集中在五根 RGMII 输出，慢角最差 setup / hold 为 −0.394 / −0.405 ns，快角为 −0.255 / −0.232 ns。工程位流标记为 `timing_met=false`。KEY4 热复位后，原厂 DDR3 模型在第二轮初始化报刷新超时。千兆收流、PCB 偏斜、DDR 热复位恢复和实屏显示均待实板验收。[正式整板验证报告](docs/VERIFICATION_REPORT.md)

上板时连接网口 1，按 KEY8 打开上传，运行 `python scripts/pc_host_terminal.py` 可接收 UDP 6102 图像。KEY4 复位后，板面 LED2 对应 `ddr_init_done`，可结合读写数据或画面恢复判断运行状态。[上位机工具](scripts/README.md) · [按键和 LED 管脚表](pds_prj/reports/board_pin_audit.csv)

## 工程目标

- **目标开发板**：紫光同创 盘古50（MES50HP，`PGL50H-6FBG484`）
- **实施路线**：**路线 A · 方案 2（50K 最稳高分定稿）**
  - 输入：双路 OV5640 `640×480@60fps`（RGB565，硬件共源 24MHz XCLK + 同复位）
  - 显示：直驱 7 寸 **CLB7INH Rev2.0 (`1024×600@60.096Hz`, `49.20 MHz`)**，中间 `1024×480` 全景 1:1 满宽铺屏
  - 上传：板载千兆以太网 RGMII 旁路 UDP 图像上传至 Python/Web 上位机
  - 冲分组合：基础必做（70分）+ 提高2（亮色均衡）+ 提高3（2×2 降采样 DP 缝合线）+ 提高4（真 60fps 性能优化）+ 提高5（车载/安防 OSD + 千兆网终端上位机）

## 文档索引

- [ModelSim 回归、整板布线、时序裕量与待验项](docs/VERIFICATION_REPORT.md)
- [MES50HP PDS 工程](pds_prj/mes50hp_stitch.pds) · [经独立布局布线复核的离线工程包](pds_prj/reports/board/ddr_routed/mes50hp_pds_project.zip)
- [PDS 批处理入口](pds_prj/run_implementation.ps1) · [156 个球位与原理图连接器对照](pds_prj/reports/schematic_pins.csv) · [电气属性](pds_prj/reports/board_pin_audit.csv)
- **实现与交付总指南（交给 astra6.2 / 三人开发必读）**：[IMPLEMENTATION_GUIDE.md](docs/IMPLEMENTATION_GUIDE.md)
- **三人接口契约与冻结命名字典**：[INTERFACE_CONTRACT.md](docs/INTERFACE_CONTRACT.md)
- 交互式可视化架构图（直接用浏览器打开）：[pango_fpga_stitching_architecture.html](docs/pango_fpga_stitching_architecture.html)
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

当前分支的入口严格编译硬件与仿真两个分支，运行 4 个 Python 工具和 7 个测试台。新增的 `tb_production_stress` 在双路 VGA 输入下逐包核对 RGMII 数据和 HDMI 像素。可用 `.\sim\run_all_tests.ps1 -Test tb_production_stress -StallCycles 10000` 重现一次 100 µs 的 DDR 服务停顿。原有缩小尺寸回归继续导出四种视图及 OSD 全景。[OSD 全景采样](sim/out/view0_osd.png) · [验证报告](docs/VERIFICATION_REPORT.md)
