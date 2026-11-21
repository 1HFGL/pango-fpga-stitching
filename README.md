# 2026 华南理工大学“紫光同创杯” — 纯 FPGA 双目实时拼接与融合系统

- **目标开发板**：紫光同创 盘古50（MES50HP，`PGL50H-6FBG484`）
- **实施路线**：**路线 A · 方案 2（50K 最稳高分定稿）**
  - 输入：双路 OV5640 `640×480@60fps`（RGB565，硬件共源 24MHz XCLK + 同复位）
  - 显示：直驱 7 寸 **CLB7INH Rev2.0 (`1024×600@60.096Hz`, `49.20 MHz`)**，中间 `1024×480` 全景 1:1 满宽铺屏
  - 上传：板载千兆以太网 RGMII 旁路 UDP 图像上传至 Python/Web 上位机
  - 冲分组合：基础必做（70分）+ 提高2（亮色均衡）+ 提高3（2×2 降采样 DP 缝合线）+ 提高4（真 60fps 性能优化）+ 提高5（车载/安防 OSD + 千兆网终端上位机）

## 文档索引

- [离线验证报告、复现命令与板级待验项](docs/VERIFICATION_REPORT.md)
- [MES50HP PDS 工程](pds_prj/mes50hp_stitch.pds)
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

入口核对时钟拓扑、工程清单和临时文件，严格编译硬件与仿真两个分支，运行 4 个 Python 工具和 6 个测试台。输出含四种 HDMI 视图和一帧同时开启颜色补偿、倒车线及盲区框的全景。单独核对编译与顶层展开可运行 `.\sim\run_compile_check.ps1`。[OSD 全景采样](sim/out/view0_osd.png)
