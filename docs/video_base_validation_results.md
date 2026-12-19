# 视频底板联调与签收结果

目标硬件：MES50HP V1.0 核心板 + MES-HDMI-BASE V1.1 视频底板（`hdmi_pclk = F17`，无 RGMII）。最近公开正式签收位流：`7D71F186`（`2026-12-14`，详见 [植被监测修复与时序验证](veg-monitor/README.md)）；**当前源码基线已推进至 `2026-12-19`**（合入 `bb46f0c` / `7d49258` / `0026831`），`video_bitstream_guard.py status --repo .` 当前返回 `bitstream_stale=true`。

| 检查项 | 当前状态 | 关键指标 / 备注 |
|---|---|---|
| `check_rtl.py` 静态门禁（`2026-12-19`） | **已通过** | `STATIC PASS rtl=29 runtime_divmod=0 ddr_ref=clk_50m ddr_pads=15 root=mes50hp_board_top artifacts=0`（24 核心 + 5 `rtl/lab/` 隔离） |
| `check_camera_profile.py` / `check_opt_ctrl.py`（`2026-12-19`） | **已通过** | `CAMERA PASS writes=247 MANUAL_RGB=0528/0400/0485`；`CHECK_OPT_CTRL PASS perturbations=6 charts=5 veg_scenes=3 telemetry_slots=4 fault_injection=A01..A04+guard` |
| ModelSim 12 测试台回归（`7D71F186` 签收基线） | **历史签收通过 / 待刷新** | `7D71F186` 为 12/12 `FULL(lossless)` PASS（`0 Errors, 0 Warnings`）；`2026-12-19` 变更后待重跑正式冷签收 |
| Python 自动化核验（`7D71F186` 签收基线） | **历史签收通过 / 待刷新** | `7D71F186` 为 25/25 PASS |
| 官方 PDS `2022.2-SP6.7.1` 8 角 STA（`7D71F186`） | **历史签收通过 / 待刷新** | `All Constraints Met.`（`gplace_seed=3`），`Slow_Setup +0.480 ns`，`clk_vout +3.401 ns`（`59.09 MHz`）；因 `2026-12-19` RTL 更新当前 `bitstream_stale=true` |
| 高速 I/O 与 CDC 审计（`7D71F186`） | **历史签收通过 / 待刷新** | `188/188` PASS：`HDMI +5.067 / +9.788 ns`，`DVP_l +2.745 / +0.838 ns`，`DVP_r +2.880 / +0.264 ns`，`wb_gains 1,093 ps` |
| JTAG SRAM 烧录与正式位流实板终验 | **待完成** | 实验台已用 `-DevFast -LabOptCtrl` 完成 ISP/WB 固化与 18 格状态机联调；正式签收位流（`OPT_CTRL_EN=0`，待 `2026-12-19` 重建）终验后按需执行 SPI Flash 固化 |

复测入口：[`scripts/verify_and_rebuild_video_base.ps1`](../scripts/verify_and_rebuild_video_base.ps1)（正式签收）与根目录 `dev_fast_flow.ps1`（快速迭代 / `-LabOptCtrl`）；现场取证步骤见[视频底板复测与采集](video_base_verification.md)与[实板联调与验收手册](实板联调与验收测试手册.md)。
