# MES-HDMI-BASE V1.1 视频底板复测与采集

当前 `main` 已推进至 **`2026-12-19`** 基线（最近公开正式签收位流仍为 `2026-12-14` 的 `7D71F186`，待重跑正式冷重建刷新）。复测命令、原生工具版本、STA 签收与待完成的实板验证项见[植被监测修复与时序验证](veg-monitor/README.md)与[验证报告](验证报告.md)（历史 `2026-12-11` 自标定验收记录保留于[旧版验收报告](online-calib/验收报告.md)）。

- **推荐免改板联调链路**：开发板 `HDMI-OUT` 经 **USB HDMI 采集卡（UVC）** 接入主机抓图与量化评测；片上标定直接长按 `KEY7` 触发，固件迭代通过 JTAG 烧录 **SRAM**（`scripts/flash_board.ps1` / `dev_fast_flow.ps1`），无需焊接或飞线。
- **可选实验室闭环控制（`-DevFast -LabOptCtrl`）**：支持通过 `scripts/pc_host_gui.py`（内置“光学闭环”页签、`--opt-monitor -1` 自动优先外接 `HDMI_IN1`、`--show-osd`、18 格自动事件抓拍与 `_snap_req.json` 无感取帧 IPC）或 `scripts/opt_ctrl_bridge.py` 远程下发指令与回读遥测，详见[实验室闭环控制设计](lab-opt-ctrl/design.md)。
- **可选 UART 通道说明**：RTL 保留了 `calib_param_reg` 的 `AA55` 串口热更新协议（约束于 `J16.15/16`），但双目子板直插 `J16` 且板卡不可焊接时不可外接杜邦线，仅在具备分线转接条件或离线仿真时使用。

## 采集、标定和评分导出

```powershell
python -B scripts/pc_host_gui.py --source capture --capture-index 0 --capture-fourcc YUY2 --capture-min-fps 25 --auto-capture --show-osd --opt-monitor -1
```

> 说明：`pc_host_gui.py` 默认开启 18 格植被状态变化自动事件抓拍（可加 `--no-auto-event-shot` 关闭），并支持通过 `<capture-dir>/_snap_req.json`（或 `--snap-req-path`）无感抓取最新 `1024×600` PNG 与 `.meta.json` 而不中断采集。

日志同时显示实际协商到的 FOURCC、分辨率、FPS 和后端。驱动报告的 FPS 和采集线程测到的到帧频率含义不同；屏幕的独立更新率和端到端光学延迟需单独测。自动视口使用 FPGA 的上下 OSD 栏定位。若采集卡偏置或加了不对称黑边，可用 `--capture-viewport x,y,w,h` 指定**原始 UVC 像素**中的完整 1024×600 光栅边界。`full` 表示整幅传输完整光栅，`active` 用于已经裁成 1024×480 的有效带。

切到左目视图后锁存左图，再切到右目视图锁存右图；选用同一静止标定场景。可用棋盘格，也可选自动模式回退到 ORB。日志的 `calibration_ms` 包含从取到两幅图以后，特征提取、定点拟合至门禁计算的耗时。它没有计入操作员切换视图、取图和下一帧 FPGA 生效的时间。只有实际发送的定点矩阵、32 行缓存、视野、融合窗口和匹配点证据经过复核，才会打开物理串口。旧 JSON 如缺少可复核的训练、开发和独立验证点，需用原始眼图重新标定。

在 GUI 的接缝页选择与板上相符的视图，点击“导出 JSON / Markdown”。每次保存有效带 PNG、结构化指标和可读摘要。也可直接在终端从采集卡或保存的图片导出。

```powershell
python -B scripts/pc_host_terminal.py --capture-index 0 --params calibration.json --report-view panorama --export-acceptance results/trial01
python -B scripts/pc_host_terminal.py --frame results/trial01.png --capture-viewport active --params calibration.json --report-view panorama --evidence trial01-evidence.json --export-acceptance results/trial01_review
```

第一份 JSON 给出 `active_bgr_sha256`。若有同帧 DEBUG 或逐行轨迹、同场景补偿前后眼图，可写入证据清单并复算。图像路径相对于清单；将下面的示例值换成本次实验的数据。只有已确认取样关系才可填 `true`。离线单张图片的采集 FPS 保持未知。

```json
{
  "active_bgr_sha256": "<第一份 JSON 中的值>",
  "debug_bgr": "paired_debug_active.png",
  "left_bgr": "left_before.png",
  "right_bgr": "right_before.png",
  "pair_stage": "before",
  "after_left_bgr": "left_after.png",
  "after_right_bgr": "right_after.png",
  "matched_eyes": true,
  "matched_after": true,
  "dp_active": true,
  "osd_enabled": true
}
```

字段可省略。可以用 `seam_x_by_row` 替代 DEBUG 帧，整数数组长度等于有效图像高度，缺行写 `-1`。切换视图分次截取移动场景时，不能据此确认同一帧。普通全景没有可信轨迹时报告保留“证据不足”；DEBUG 标线遮住中心像素时，跨标线指标标为估计。RGB/Y 差以双眼定点映射交集为统计区域。仅有合成帧或部分有效覆盖时，报告中保留来源、画布尺寸及真实支持的行列数。评分权重不作为自动得分。
