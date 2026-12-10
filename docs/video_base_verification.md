# MES-HDMI-BASE V1.1 视频底板复测和位流重建

适用于 MES50HP V1.0 核心板、MES-HDMI-BASE V1.1 视频底板、双 OV5640。补丁以 `board/mes50hp@3671a5130bd1c9a926b09c59174291d7cbae2a93`（`v0.2.0-video-base`）为基线。HDMI 像素时钟球位为 F17。图像采集使用 HDMI-OUT 和 USB 采集卡，参数通过 J16.15/16 的 TTL 串口传输。板级引脚自检覆盖 149 个实际信号。

## 在 Windows 仓库根目录复测

请在该提交的干净工作树中应用补丁。如果已有本轮修复，从最后一条命令开始。

```powershell
git rev-parse HEAD
git apply --check ..\video-base-3671a51.patch
git apply ..\video-base-3671a51.patch
.\scripts\verify_and_rebuild_video_base.ps1
```

可显式指定本机环境。替换成实际的两个程序路径。

```powershell
.\scripts\verify_and_rebuild_video_base.ps1 -Python .\.venv\Scripts\python.exe -PdsBin 'C:\Library\PDS_2022.2-SP6.7.1-ads\bin'
```

脚本先记录 Git 状态和已有位流状态，再核对 `scripts/requirements.txt` 中的四个精确版本（含 `opencv-python==4.13.0.92`），执行标定、缓存、UVC、验收导出、真实 UDP 回环和桌面自检，再调用板级 PDS 实现。默认运行冷启动 10 台快速回归 `FAST(cold)`；正式生产尺寸（640×480 / 1024×480 / 480 行 115200 波特率）签核可附加 `-FullHdl` 运行 `FULL(lossless)`。每次运行的新目录在 `pds_prj/reports/video_base_runs/`；可用 `-OutputRoot` 指定其他输出目录。各步骤的日志保存在该次运行目录。单独复跑 ModelSim 时可用 `.\sim\run_all_tests.ps1 -Test all -ModelSimBin 'C:\Library\modelsim\win64'`，需要可用的仿真器和许可。

**本基线归档位流的状态为 `bitstream_stale=true (needs PDS 2022.2-SP6.7.1 rebuild)`。** 归档 SHA-256 为 `36117089950448C3249FBECA9DE843B0E6F20CD090B7F657FD19F8C514C58CF9`。当前 RTL 须使用 **PDS 2022.2-SP6.7.1** 重新综合、布局布线、生成位流。重建目录里的 `bitstream.json` 记录 RTL、完整实现输入、原始 STA 报告以及新位流的 SHA-256。慢角和快角的片内时序、脉宽以及 188 项外部 DVP/HDMI 检查通过后，该次运行才生成 `flash_confirmation.json`（`scripts/flash_board.ps1` 正式烧录入口强制校验该确认单，无确认单时拒绝访问 JTAG）。烧录前可再次核对；将下面的目录替换为本次构建的输出。

```powershell
python -B pds_prj/diagnostics/video_bitstream_guard.py status --evidence 'pds_prj/reports/video_base_runs/<本次运行>/pds'
```

确认单的 `physical_board_tested` 初始为 `false`。实际摄像头帧率、实体串口、真实场景接缝和采集至显示延迟由队友上板记录。正常全景输出的 DP 标志表示模式状态，逐行缝线要用对应 DEBUG 资料核实。

## 采集、标定和评分导出

```powershell
python -B scripts/pc_host_gui.py --source capture --capture-index 0 --capture-fourcc YUY2 --capture-min-fps 25 --auto-capture
```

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
