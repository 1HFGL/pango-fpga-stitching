# MES50HP 文档总导航

本目录集中存放 **MES50HP V1.0（PGL50H-6FBG484）+ MES-HDMI-BASE V1.1** 双目实时拼接与植被恢复监测系统的设计文档、验证报告、联调手册、配套标定/测试资产与历史归档。

> **当前基线状态（`2026-12-19`）**
> - **源码基线**：`main` 分支已固化 OV5640 ISP/出厂白平衡（`R=0x528 / G=0x400 / B=0x485`，247 项 SCCB）、18 格橄榄绿 `veg_monitor`（`112×128` 格 / `96×112` 内缩统计区、`V ≥ 9,677`、`2G-R-B ≥ 36 && G+28>R && G>B`）、IOL `hdmi_tx_packer`、`rtl/lab/` 光学与 MS7200 `HDMI_IN1` 联调闭环及新版 `pc_host_gui.py`（共 **29** 个可综合 RTL：24 个正式核心模块 + 5 个默认隔离的 `rtl/lab/` 联调模块）。
> - **公开正式签收位流**：`pds_prj/reports/board/ddr_routed/production/` 仍保留 `2026-12-14` 的 `7D71F186` 签收版，因此当前 `video_bitstream_guard.py status --repo .` 返回 `bitstream_stale=true`；下次正式冻结前需运行 `scripts/verify_and_rebuild_video_base.ps1 -FullHdl`（`OPT_CTRL_EN=0`、`OPT_HDMI_RX=0`）并经 `pds_prj/diagnostics/export_public_evidence.py` 刷新公开证据。

---

## 一、现行核心文档

| 文档 | 内容与用途 |
|---|---|
| [系统设计报告](系统设计报告.md) | 参赛完整版技术报告：赛题对标、总体架构、时钟树/CDC、核心算法、DDR3 带宽核算、PDS 8 角 STA 与待实测验收表 |
| [实现与交付指南](实现与交付指南.md) | 硬件基线、Verilog-2001 编码红线、流水线阶段分工、资源概要与官方交付签收流程 |
| [接口契约与命名字典](接口契约与命名字典.md) | 三人模块分工与目录所有权、全局时钟/复位、五条冻结跨模块接口、UART `AA55` 与 UDP 6102 协议 |
| [验证报告](验证报告.md) | 静态门禁（`check_rtl.py`）、ModelSim 回归、Python 核验套件、PDS 8 角 STA、高速 I/O 与 CDC 审计汇总 |
| [交互式工程架构图](工程架构图.html) | 浏览器打开的可视化架构、CDC 边界、带宽/延迟/资源估算器与交付里程碑页 |
| [仓库首页 README](../README.md) | 版本状态摘要、板上按键表（`KEY0..KEY7`）、目录速查与常用命令 |
| [工程打开说明](../00_打开说明.md) | 首次打开 PDS 前的指纹校验命令、工程参数及快速迭代/正式冷重建入口区分 |

---

## 二、实板操作与联调工具

| 文档 | 内容与用途 |
|---|---|
| [实板联调与验收测试手册](实板联调与验收测试手册.md) | SRAM 烧录前核对、色彩与融合检查、`KEY7` 自标定、`KEY6` 植被监测闭环演示、可选 `-LabOptCtrl` 联调流与现场验收表 |
| [视频底板复测与采集](video_base_verification.md) | USB HDMI 采集卡（UVC）自动视口锁定、双目眼图抓取、验收 JSON/Markdown 导出与证据复算方法 |
| [视频底板联调与签收结果](video_base_validation_results.md) | 仿真、Python、PDS STA、高速 I/O 与实板状态一页式总览表 |
| [实验室光学与 HDMI_IN1 闭环控制设计](lab-opt-ctrl/design.md) | `-DevFast -LabOptCtrl` 专用：5 个 `rtl/lab/` 模块、MS7200 `HDMI_IN1` 数字命令接收、64-bit HDMI 遥测条、槽位 `0x31` 与上位机桥接协议 |
| [上位机与烧录脚本说明](../scripts/README.md) | `pc_host_gui.py`（4 主页签、自动事件抓拍、无感取帧 IPC）、`opt_ctrl_bridge.py`、`pc_host_terminal.py`、`hdmi_capture.py`、离线标定与 JTAG 烧录脚本说明 |

---

## 三、专题与历史归档（保留原实测证据，不随源码改写）

| 文档 / 文件 | 说明 |
|---|---|
| [植被监测修复与时序验证（7D71F186）](veg-monitor/README.md) | `2026-12-14` `7D71F186` 签收版 `REBASE` 修复、十次 PnR 种子预选与 8 角 STA 实测记录 |
| [7D71F186 回归摘要 JSON](veg-monitor/regression.json) · [图像用例 CSV](veg-monitor/image-regression.csv) | `2026-12-14` 签收回归日志哈希、计时复核与 37 组自标定合成回归结果 |
| [在线标定修正说明（2026-12-12）](online-calib/2026-12-12-calib-fix.md) | `A7CE57F7` 四相位 Census 与三带一致性修正说明（历史对照） |
| [历史在线标定验收报告（2026-12-11）](online-calib/验收报告.md) · [PDF](online-calib/验收报告.pdf) | `88c1374d` 首次 JTAG SRAM `FLASH PASS` 验收归档 |
| [历史发布状态快照](online-calib/release-status.json) | `2026-12-10` 签收前历史快照（已标注由 `7D71F186` 替代） |
| [历史交付修正说明（2026-12-12）](../delivery/修正说明.md) | 对应 `delivery/MES50HP_A7CE57F7.zip` 的历史说明 |

---

## 四、配套视觉与标定资产

| 目录 | 内容 |
|---|---|
| [`calibration_chart/`](calibration_chart/) | `A3` / `40×30 cm`（30 mm）、`A4`（18 mm）矢量棋盘格 PDF/PNG 与 `12×8` 防混叠微标记 4K 标定图 |
| [`veg-monitor/test_scenes/`](veg-monitor/test_scenes/) | 3 张 1080p 航拍样地全屏测试图（`01_baseline_healthy.png`、`02_degraded_patch.png`、`03_recovered_replant.png`） |
