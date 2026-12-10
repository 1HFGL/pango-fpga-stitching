# MES50HP 双目实时拼接与融合

当前主线使用 MES50HP V1.0 核心板、MES-HDMI-BASE V1.1 视频底板和双目 OV5640。MS7210 输出 1024×600，活动拼接区为 1024×480。USB HDMI 采集卡用于上位机采集，J16.15/16 用于 TTL 串口。脱机标定使用板载 KEY7。

| 操作 | 板上行为 |
|---|---|
| 短按 KEY7 后释放 | 在下一帧边界切换平行双目预设；上电预设以约 40 cm 实测视差 +132/+10 px 为起点 |
| 长按 KEY7 约 0.5 秒 | 对静止自然纹理执行片上自标定；底栏显示 CAL RUN、CAL OK 或 CAL FAIL |
| 标定中再按 KEY7 | 取消试探，保留原 live 矩阵 |
| UART 参数提交 | 20 字参数在帧边界原子提交，优先于片上试探 |

**当前发布状态**　25 项 Python 验收通过。已有指定纹理场景的 RTL 收敛记录。原生 ModelSim 全套冷启动和 PDS 双角签核仍待完成；历史位流尚未包含本次手动白平衡和自标定。当前版本没有可烧录确认单。

- [本轮验收报告和空目录重建命令](docs/online-calib/验收报告.md) · [PDF](docs/online-calib/验收报告.pdf) · [机器可读状态](docs/online-calib/release-status.json)
- [实板操作手册](docs/实板联调与验收测试手册.md) · [上位机采集、标定与导出](scripts/README.md)
- [PDS 工程](pds_prj/mes50hp_stitch.pds) · [官方冷重建入口](scripts/verify_and_rebuild_video_base.ps1) · [149 锁脚审计](pds_prj/reports/board_pin_audit.csv)
- [模块接口](docs/接口契约与命名字典.md) · [架构图](docs/工程架构图.html) · [历史报告](docs/验证报告.md)

## 三人并行分工速查（模块目录）

| 成员 | 拥有目录 | 负责模块 |
|---|---|---|
| **成员 A（采集、帧存与上传）** | `rtl/clk_rst/`、`rtl/capture/`、`rtl/ddr3_hub/`、`rtl/net/`、`pds_prj/` | `sys_clk_rst`、`sccb_dual_master`、`dvp_rx_channel`、`cam_sync_mon`、`ddr3_frame_hub`、`eth_udp_tx` |
| **成员 B（标定与映射）** | `rtl/stitch/`、`scripts/` | `auto_calib_engine`、`auto_calib_geometry`、`calib_param_reg`、`warp_coord_gen`、`strip_cache_4b`、`bilinear_interp`、Python 标定/定点/上位机脚本 |
| **成员 C（融合与显示）** | `rtl/blend/`、`rtl/display/` | `vout_timing_gen`、`color_equalizer`、`dp_seam_finder`、`alpha_blender`、`osd_overlay`、`hdmi_tx_packer`、`board_hmi_ctrl` |

## 运行回归

在工程根目录运行 `sim/run_all_tests.ps1 -NoCache` 以执行 11 个 ModelSim 测试台。完整发布使用 `scripts/verify_and_rebuild_video_base.ps1 -FullHdl`，核对本次确认单后执行 `scripts/flash_board.ps1 -Mode sram -DryRun`。复现环境、通过标准和本版实测结果见上方验收报告。
