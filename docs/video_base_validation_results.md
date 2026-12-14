# 视频底板联调与签收结果

目标硬件：MES50HP V1.0 核心板 + MES-HDMI-BASE V1.1 视频底板（`hdmi_pclk = F17`，无 RGMII）。当前正式签收位流：`7D71F186`（`2026-12-14`，详见 [植被监测修复与时序验证](veg-monitor/README.md)）。

| 检查项 | 当前状态 | 关键指标 / 备注 |
|---|---|---|
| ModelSim 12 测试台回归 | **已通过** | 12/12 `FULL(lossless)` PASS（`0 Errors, 0 Warnings`），含 `tb_veg_monitor`（`veg_frame_checks`/`veg_timer_checks`）、`tb_veg_osd` 及 37 组自标定用例 |
| Python 自动化核验 | **已通过** | 25/25 PASS（含 `dx4=1536` 全光栅 0-miss、6 块缩略图 DRM、脱敏证据与干净克隆守卫校验） |
| 官方 PDS `2022.2-SP6.7.1` 8 角 STA | **已通过** | `All Constraints Met.`（`gplace_seed=3`），`Slow_Setup +0.480 ns`，`clk_vout +3.401 ns`（`59.09 MHz`） |
| 高速 I/O 与 CDC 审计 | **已通过** | `188/188` PASS：`HDMI +5.067 / +9.788 ns`，`DVP_l +2.745 / +0.838 ns`，`DVP_r +2.880 / +0.264 ns`，`wb_gains 1,093 ps` |
| JTAG SRAM 烧录与实板终验（`7D71F186`） | **待完成** | `7D71F186` 尚未上板验证（历史上 `2026-12-11` 旧版 `88c1374d` 曾通过 SRAM `FLASH PASS`）；待实板完成自标定、拼接指标与育苗盘植被监测终验后执行 SPI Flash 固化 |

复测入口：[`scripts/verify_and_rebuild_video_base.ps1`](../scripts/verify_and_rebuild_video_base.ps1)；现场取证步骤见[视频底板复测与采集](video_base_verification.md)与[实板联调与验收手册](实板联调与验收测试手册.md)。
