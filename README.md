# MES50HP 双目实时拼接与融合

基于紫光同创 **MES50HP V1.0（PGL50H-6FBG484）**、**MES-HDMI-BASE V1.1** 视频底板、双目 **OV5640** 与 **MS7210** 的纯 FPGA 60 fps 双目实时拼接系统。HDMI 输出 `1024×600@60Hz`，有效全景区 `1024×480`，支持脱机片上自标定、1D 动态规划最佳拼接缝、流式双频段融合与一次触发灰世界白平衡。

## 2026-12-12 自标定修正版

[下载完整工程 ZIP](delivery/MES50HP_A7CE57F7.zip) · [下载 SRAM 位流](pds_prj/reports/board/ddr_routed/production/mes50hp_board_top.sbit) · [回归结果](delivery/图像回归.csv) · [修正与验证说明](delivery/修正说明.md)

[改动与实板复测方法](docs/online-calib/2026-12-12-calib-fix.md) 覆盖了棋盘跳列、俯仰误配和底部裁切。板级编译、布局布线和时序检查已通过，尚未进行实板复测。位流 SHA-256 为 `A7CE57F71E1DABFE99562CF1CFC6A083BE141F0D26441E71FC70B44DA63296A1`。请优先下载上方完整工程包，它保留了 PDS 签收时的文件换行格式。GitHub 自动生成的源码归档可能使用不同的换行格式。

## 板上按键与功能

| 按键（引脚） | 板上行为 |
|---|---|
| `KEY0` (`B1`) | 切换视图：`VIEW 0` 全景 / `VIEW 1` 左原图 / `VIEW 2` 右原图 / `VIEW 3` 拼接缝调试 |
| `KEY1` (`R9`) | 切换融合：`BLEND 0` 硬切 / `BLEND 1` 宽羽化 / `BLEND 2` DP 窄羽化 / `BLEND 3` 流式双频段融合 |
| `KEY2` (`R8`) | 短按清错；长按 `1 s` 查看诊断 LED；长按 `≥ 2.5 s` 释放强制拉低 `hdmi_rst_n` 1 ms 并重初始化 MS7210 |
| `KEY3` (`U6`) | 系统低有效复位（`sys_rst_n`） |
| `KEY4` (`T7`) | 开关重叠区 RGB 色彩均衡（`COLOR`，不改写 OV5640 白平衡寄存器） |
| `KEY5` (`W9`) | 开关 DP 最佳拼接缝（`DP`） |
| `KEY6` (`Y8`) | 开关 OSD 状态栏叠加（`OSD`） |
| `KEY7` (`Y7`) | 短按切换平行双目预设并恢复出厂白平衡；长按 `~0.5 s` 触发片上自标定（`CAL RUN / OK / FAIL`）与一次触发灰世界 AWB；标定中再按取消 |

## 历史发布状态（2026-12-11）

- **全套自动化签收通过**（证据批次 `20261211-084748-447dc3fa31`）：ModelSim **11/11 PASS**（`0 Errors, 0 Warnings`）、Python **25/25 PASS**、官方 PDS `2022.2-SP6.7.1` 8 角 STA **`All Constraints Met.`**（`Slow_Setup +0.221 ns`, `clk_vout +4.343 ns`, `HDMI +5.493 / +9.441 ns`, `LUT 21,480`, `DRM 66.5`）。
- **SRAM 烧录已通过**（`done bit = 1`，SHA-256 `88c1374d7f4685dd5961cffb70c23c0ed081b90efb741016868fce54c489bcc3`）；SPI Flash 固化与实机全场景拍照归档待用户终验后执行。

## 核心文档与入口

- [在线标定验收报告](docs/online-calib/验收报告.md) · [验证报告](docs/验证报告.md) · [视频底板联调结果](docs/video_base_validation_results.md)
- [实板联调与验收手册](docs/实板联调与验收测试手册.md) · [视频底板复测与采集](docs/video_base_verification.md) · [上位机脚本说明](scripts/README.md)
- [系统实现与交付指南](docs/实现与交付指南.md) · [接口契约与命名字典](docs/接口契约与命名字典.md) · [架构图](docs/工程架构图.html)
- [PDS 工程](pds_prj/mes50hp_stitch.pds) · [官方冷重建与签收](scripts/verify_and_rebuild_video_base.ps1) · [149 锁脚审计](pds_prj/reports/board_pin_audit.csv) · [标定图集](docs/calibration_chart/)

## 模块目录速查

| 分工 | 目录 | 核心模块 |
|---|---|---|
| **采集与帧存** | `rtl/clk_rst/`、`rtl/capture/`、`rtl/ddr3_hub/`、`rtl/net/`、`pds_prj/` | `sys_clk_rst`、`sccb_dual_master`、`dvp_rx_channel`、`cam_sync_mon`、`ddr3_frame_hub`、`eth_udp_tx` |
| **标定与映射** | `rtl/stitch/`、`scripts/` | `auto_calib_engine`（`160×60` Census + `4-px` 梯度）、`auto_calib_geometry`、`calib_param_reg`、`warp_coord_gen`、`strip_cache_4b`、`bilinear_interp` |
| **融合与显示** | `rtl/blend/`、`rtl/display/` | `color_equalizer`、`dp_seam_finder`、`alpha_blender`（含 `BLEND 3` 双频段）、`vout_timing_gen`、`osd_overlay`、`hdmi_tx_packer`、`board_hmi_ctrl` |

## 常用验证与烧录命令

```powershell
# 1. ModelSim 11 测试台回归
powershell -ExecutionPolicy Bypass -File sim\run_all_tests.ps1 -NoCache

# 2. 官方全套冷重建 + 时序/CDC/IO 签收 + 生成烧录确认单
powershell -ExecutionPolicy Bypass -File scripts\verify_and_rebuild_video_base.ps1

# 3. 按确认单烧录 SRAM（先 DryRun，确认后加 -Yes）
powershell -ExecutionPolicy Bypass -File scripts\flash_board.ps1 -Mode sram -Confirmation <run_dir>\flash_confirmation.json -DryRun
```
