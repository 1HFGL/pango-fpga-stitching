# MES50HP 双目植被恢复监测与实时拼接系统

基于紫光同创 **MES50HP V1.0（PGL50H-6FBG484）**、**MES-HDMI-BASE V1.1** 视频底板、双目 **OV5640** 与 **MS7210** 的纯 FPGA 60 fps 双目实时拼接与植被恢复监测系统。HDMI 输出 `1024×600@60Hz`，有效全景区 `1024×480`，支持脱机片上自标定、1D 动态规划最佳拼接缝、流式双频段融合、一次触发灰世界白平衡，以及基于超绿指数 `ExG` 的 3×6 分区（`A1..C6`）植被覆盖率实时监测与补植定位。

## 2026-12-19 最新源码基线（RTL 实板调优 · 联调闭环 · 上位机升级）

- **RTL 实板调优固化（`bb46f0c`）**：
  - OV5640（247 项 SCCB 序列）：出厂共享手动白平衡更新为 **`R=0x528 / G=0x400 / B=0x485`**；开启 UV 平均（`0x5001=0xA7`）、手动 CIP 抗光晕（`0x5302/06/07=0x00`、`0x530B=0x18`、`0x5308=0x65`）、对称 2-luma AEC 滞回（`0x3A0F=0x36 / 0x3A10=0x32 / 0x3A1B=0x38 / 0x3A1E=0x30`）与 LENC BR 偏置标定（`0x583D=0xCD`）。
  - `veg_monitor` 18 格橄榄绿调优：居中网格 `x=176..847, y=48..431`（每格 `112×128`，内缩 `8 px` 统计区 `96×112 = 10,752 px`，90% 有效门限 `V ≥ 9,677`），超绿判定 `2G-R-B ≥ 36 && G+28 > R && G > B`。
  - `hdmi_tx_packer`：添加 `(* PAP_IO_REGISTER = 1 *)` 打包输出寄存器入 IOL。
- **实验室闭环控制（`dc64e50..7d49258`，仅 `-DevFast -LabOptCtrl`）**：`rtl/lab/` 含 5 个联调专用模块（左目 DVP 光学解码 + MS7200 `HDMI_IN1` 150 MHz 数字命令接收、100 kHz I2C 初始化与 720p60/1080p60 EDID、297-bit 跨域邮箱及槽 `0x31` 链路诊断），配套 `sim/tb_opt_ctrl.v` 与 `sim/check_opt_ctrl.py`。正式构建默认 `OPT_CTRL_EN = 0`、`OPT_HDMI_RX = 0`（零例化、保持 149 物理锁脚）。
- **上位机升级（`0026831`）**：`scripts/pc_host_gui.py` 新增 **“光学闭环”** 主页签、`--opt-monitor -1` 自动优先外接 `HDMI_IN1`、`--show-osd`、18 格植被状态变化自动事件抓拍（默认开启）与 `_snap_req.json` 无感取帧 IPC。
- **正式签收位流提示**：仓库公开签收目录 `pds_prj/reports/board/ddr_routed/production/` 仍停留在下方 `2026-12-14` 的 `7D71F186` 版本，因此当前 `video_bitstream_guard.py status --repo .` 返回 `bitstream_stale=true`；待下次执行 `scripts/verify_and_rebuild_video_base.ps1 -FullHdl`（`OPT_CTRL_EN=0`）并经 `export_public_evidence.py` 刷新公开正式签收位流。

## 最近公开正式签收位流（2026-12-14 · 7D71F186）

[下载 SRAM 位流](pds_prj/reports/board/ddr_routed/production/mes50hp_board_top.sbit) · [本版验证和上板步骤](docs/veg-monitor/README.md) · [PDS 签收摘要](pds_prj/reports/board/ddr_routed/production/summary.json) · [I/O 时序摘要](pds_prj/reports/board/ddr_routed/production/highspeed_io/summary.json)

- **换取景后重新建档。** 切换预设、片上标定或串口提交使矩阵或重叠区实际变化时，已经建档或正在建档的系统显示 `REBASE`。画面稳定后用 `KEY6` 重新确认。相同参数重复写入和取消标定保留档案。
- **本版验证。** ModelSim 全量回归 12/12，Python 检查 25/25。PDS 2022.2-SP6.7.1 布线后慢、快角共 8 项时序检查通过，高速 I/O 188/188。Slow Setup +0.480 ns，Slow Hold +0.223 ns，Fast Hold +0.167 ns，视频域 +3.401 ns。尚有 98 个端口缺少至少一项外部延时约束，范围见验证记录。
- **资源与位流。** LUT 25,347，FF 19,348，DRM 80.5，APM 66，I/O 149，PLL 4。位流 SHA-256 为 `7D71F18679EA4C97DAD6DDFA79A3059EE2F8E107A7049F1EF00A6E055D57F739`。**尚未上板验证。** [构建指纹与报告哈希](pds_prj/reports/board/ddr_routed/production/bitstream.json)可随工程校验，编程回执在本机生成。

## 历史发布参考（2026-12-11 / 2026-12-12）

- `2026-12-12` 自标定修正包：[历史工程 ZIP](delivery/MES50HP_A7CE57F7.zip) · [回归结果](delivery/图像回归.csv) · [改动与实板复测方法](docs/online-calib/2026-12-12-calib-fix.md)（位流 `A7CE57F7...` 已由 2026-12-14 植被监测版替代）。

## 板上按键与功能

| 按键（引脚） | 板上行为 |
|---|---|
| `KEY0` (`B1`) | 切换视图：`VIEW 0` 全景 / `VIEW 1` 左原图 / `VIEW 2` 右原图 / `VIEW 3` 拼接缝调试 |
| `KEY1` (`R9`) | 切换融合：`BLEND 0` 硬切 / `BLEND 1` 宽羽化 / `BLEND 2` DP 窄羽化 / `BLEND 3` 流式双频段融合 |
| `KEY2` (`R8`) | 短按清错；长按 `1 s` 查看诊断 LED；长按 `≥ 2.5 s` 释放强制拉低 `hdmi_rst_n` 1 ms 并重初始化 MS7210 |
| `KEY3` (`U6`) | 系统低有效复位（`sys_rst_n`） |
| `KEY4` (`T7`) | 开关重叠区 RGB 色彩均衡（`COLOR`，不改写 OV5640 白平衡寄存器） |
| `KEY5` (`W9`) | 开关 DP 最佳拼接缝（`DP`） |
| `KEY6` (`Y8`) | 短按开关监测叠加。长按约 1 秒，见 `BASE? KEY6` 后松手，在提示出现后 3 秒内再短按并松开。超时取消，持续按住不会延长时限。 |
| `KEY7` (`Y7`) | 短按切换平行双目预设并恢复出厂白平衡；长按 `~0.5 s` 触发片上自标定（`CAL RUN / OK / FAIL`）与一次触发灰世界 AWB；标定中再按取消 |

## 历史发布状态（2026-12-11）

- **全套自动化签收通过**（证据批次 `20261211-084748-447dc3fa31`）：ModelSim **11/11 PASS**（`0 Errors, 0 Warnings`）、Python **25/25 PASS**、官方 PDS `2022.2-SP6.7.1` 8 角 STA **`All Constraints Met.`**（`Slow_Setup +0.221 ns`, `clk_vout +4.343 ns`, `HDMI +5.493 / +9.441 ns`, `LUT 21,480`, `DRM 66.5`）。
- **SRAM 烧录已通过**（`done bit = 1`，SHA-256 `88c1374d7f4685dd5961cffb70c23c0ed081b90efb741016868fce54c489bcc3`）；SPI Flash 固化与实机全场景拍照归档待用户终验后执行。

## 核心文档与入口

- **[文档总导航](docs/README.md)** · **[系统设计报告（参赛完整版）](docs/系统设计报告.md)** · [植被监测修复与时序验证（7D71F186）](docs/veg-monitor/README.md) · [验证报告](docs/验证报告.md) · [视频底板联调结果](docs/video_base_validation_results.md)
- [实板联调与验收手册](docs/实板联调与验收测试手册.md) · [视频底板复测与采集](docs/video_base_verification.md) · [实验室光学与 HDMI_IN1 闭环设计](docs/lab-opt-ctrl/design.md) · [上位机脚本说明](scripts/README.md)
- [系统实现与交付指南](docs/实现与交付指南.md) · [接口契约与命名字典](docs/接口契约与命名字典.md) · [交互式工程架构图](docs/工程架构图.html) · [历史在线标定验收报告](docs/online-calib/验收报告.md)
- [PDS 工程](pds_prj/mes50hp_stitch.pds) · [官方冷重建与签收](scripts/verify_and_rebuild_video_base.ps1) · [149 锁脚审计](pds_prj/reports/board_pin_audit.csv) · [标定图集](docs/calibration_chart/) · [植被测试图集](docs/veg-monitor/test_scenes/)

## 模块目录速查

| 分工 | 目录 | 核心模块 / 内容 |
|---|---|---|
| **采集与帧存** | `rtl/clk_rst/`、`rtl/capture/`、`rtl/ddr3_hub/`、`rtl/net/`、`pds_prj/` | `sys_clk_rst`、`sccb_dual_master`、`dvp_rx_channel`、`cam_sync_mon`、`ddr3_frame_hub`、`eth_udp_tx` |
| **标定与监测** | `rtl/stitch/`、`scripts/` | `auto_calib_engine`（`160×60` Census + `4-px` 梯度）、`auto_calib_geometry`、`calib_param_reg`、`warp_coord_gen`、`strip_cache_4b`、`bilinear_interp`、`veg_monitor`（3×6 分区 ExG 植被恢复监测） |
| **融合与显示** | `rtl/blend/`、`rtl/display/` | `color_equalizer`、`dp_seam_finder`、`alpha_blender`（含 `BLEND 3` 双频段）、`vout_timing_gen`、`osd_overlay`、`hdmi_tx_packer`（IOL 打包）、`board_hmi_ctrl` |
| **联调隔离** | `rtl/lab/`（默认不例化） | `opt_ctrl_rx`、`opt_hdmi_rx`、`opt_ms7200_init`、`opt_ctrl_hub`、`opt_vout_bridge`（仅 `-DevFast -LabOptCtrl` 启用） |
| **文档与素材** | `docs/`、`sim/`、`delivery/`、`vendor_ref/`（本地忽略） | [文档总导航](docs/README.md)、A3 / 40×30 cm / A4 标定板（`docs/calibration_chart/`）、1080p 航拍生态测试图（`docs/veg-monitor/test_scenes/`）、本地硬件资料压缩包（`vendor_ref/`） |

## 常用验证与烧录命令

```powershell
# 1. ModelSim 12 测试台回归
powershell -ExecutionPolicy Bypass -File sim\run_all_tests.ps1 -NoCache

# 2. 官方全套冷重建 + 时序/CDC/IO 签收 + 生成烧录确认单
powershell -ExecutionPolicy Bypass -File scripts\verify_and_rebuild_video_base.ps1

# 3. 按确认单烧录 SRAM（先 DryRun，确认后加 -Yes）
powershell -ExecutionPolicy Bypass -File scripts\flash_board.ps1 -Mode sram -Confirmation <run_dir>\flash_confirmation.json -DryRun
```
