# 盘古50双目拼接系统 ModelSim 与 PDS 验证报告

## 2026-11-24 · v0.1.2 双目启动、原图采集与板级诊断

PDS 2021.4-SP1.2 build 96435 以 MES50HP 正式工程和种子 58 完成综合、布局布线、双角 STA 及位流生成。位流共 **2,101,696 字节**，SHA-256 为 `106B8DD3B3208C955A890D1A9051F1019B42AE8CE4D9900F5A69C32BF31C9A97`。97 个工程输入中，本轮修改 8 个 RTL 文件及布局种子。与 v0.1.1 相比，板顶物理端口声明、管脚 FDC 和管脚 CSV 逐字节一致。PDS 实际放置的 156 个球位、I/O 标准和 bank 电压均与底板、核心板、双目板原理图相符。[工程位流](../pds_prj/reports/board/ddr_routed/production/engineering/mes50hp_board_top.sbit) · [版本索引与哈希](../pds_prj/reports/v0.1.2/index.json) · [97 个工程输入](../pds_prj/reports/v0.1.2/mes50hp_pds_project.zip)

### 五项反例与修复后实测

| 检查 | v0.1.1 反例 | v0.1.2 结果 |
|---|---|---|
| OV5640 的两种 VSYNC 极性 | 同一帧 614,400 个 HREF 有效字节，极性翻转后输出 0 像素、0 EOF | 640×480、VTS=500，按默认设置跳过 8 帧。两种极性都逐像素核对了 **307,200 个 RGB565 和 1 个 EOF**。缩尺板顶覆盖左右目四种极性组合，每眼四帧收 43,520 像素，均观察到 DDR 提交 |
| 初始化与 KEY3 | 开机单边多一次 VSYNC，短按 KEY3 后连续 8 对零行差帧仍有 8 对报错 | 左、右分别注入，上电阶段均计为 0/0。运行中注入真实的单边脉冲会报警，短按释放产生 1 个清除脉冲，下一对合格帧重建同步监测基准，此后两组各 **0/8 对误报**。消隐期双向 0、1、2、5 行实测分别读回 0、1、2、5，后两组同步位拉低 |
| DP 状态与 UDP 单眼原图 | KEY6 已关而底栏仍显示 1。KEY7 打开后，左右 UDP 原图各有 674 个像素/帧被导引线改色 | 从 HDMI 引脚读底栏字形。KEY6 关、实际窄带生效、KEY6 开但 UART 设置 272 像素宽重叠导致路径未就绪，依次显示 **0、1、0**。VIEW 1/2 各测 KEY7 开和关，每个工况重组 2 帧、校验 160 个 Ethernet FCS。HDMI 与 UDP 的居中 272×40 眼图均为 **0/10,880 像素差异** |
| MS7210 配置 | 持续 NACK 和 49 笔 ACK 的诊断页同为 0x8F | 386 次未获应答时为 **0x0F**，全部 49 笔写入得到应答后为 **0x8F**。诊断页 LED8 指示配置写完成。运行页 LED8 继续指示两目丢帧汇总，KEY3 长按可查看诊断 |
| 上位机与 32 行滑窗 | 大写 Z 未开接缝窗，S/s 均未存图，超出滑窗时缺少定量提示 | 实际 UDP 6102 收齐 960 个半行和 491,520 像素。Z/z 切换接缝窗，S/s 两次从完整帧的 `x=192…831` 保存 640×480 PNG，解码后逐像素一致。恒等图需 2 行，倾斜图右目纵向跨度 57 加双线性邻行后需 **59 行**，480 个输出行中有 **474 行**超限。32 行通过、33 行告警的边界分别覆盖 |

两路 SCCB 引脚都读回 `4740=22, 3035=31, 3036=5A, 3037=03`。按 24 MHz 输入计算，VCO 从 480 提至 720 MHz，字节时钟名义值为 48 MHz。每路在自己的 PCLK 域用 HREF 有效期间的 VSYNC 电平识别空闲极性。实物的 VCO 锁定和 DVP 电平、时钟波形还须上板测量。[原厂时钟说明](https://files.waveshare.com/upload/d/da/OV5640_DataSheet.pdf#page=25) · [Linux 驱动的 DVP 极性处理](https://code.googlesource.com/linux/torvalds/linux/+/826c484166f0f74bd8fc09220f99dc937c9297cf/drivers/media/i2c/ov5640.c#2646) · [v0.1.1 五项核查原始记录](../pds_prj/reports/project_validation/v011_five_findings.md)

### ModelSim、故障注入与产线尺寸吞吐

- ModelSim SE-64 10.6e 在 `hardware`、`work` 两库均以 `-vlog01compat -pedanticerrors -lint` 编译，**0 Errors、0 Warnings**。全量 9 个测试台通过，新板级测试包含 15 个工况。整机缩尺实测 4 种视图、3 种融合、57 次帧对提交和 22 次新显示。透视插值最大 RGB 误差 0 LSB，DP 对运动目标的鬼影像素 0，全宽羽化对照为 1,536，最大亮跳 0 灰阶。静态门禁通过，`runtime_divmod=0`、`artifacts=0`。
- 生产尺寸实测两个完整统计窗。CAP 从 SCCB 就绪后开始计时，PAIR 与 OUT 从控制复位释放后开始计时。最初在第二个 DDR 窗口结束时一并检查 CAP，此时 CAP 显示上一窗口的 59 fps，距离当前 CAP 窗口结束还差 67,392 拍（1.348 ms），长测触发断言。原日志保留在 `regression.zip!logs/steady_second.log`。修订后的测试还从左右 VSYNC 引脚独立计数，各自完整的第二窗口读到 **60 帧**，CAP/PAIR/OUT 为 **60/60/60 fps**，HDMI 画面帧戳变化 116 次，重复 0 次。完整窗口的板灯读数为 `0x63`。
- DDR 连续停顿 **10,810 拍**仍完整交付。10,811 拍触发拒收 1 对，HDMI 引脚帧戳重复 1 次，OUT 多计 0。原四项故障注入均由对应断言抓到，分别为透视 RGB 误差 8、鬼影宽 36 像素、UART 寄存器 9 的最低位翻转、重复显示伪造一个新帧脉冲。最后全量回归使用原始无注入输入。
- 默认分辨率三帧压力测试逐眼各计时 1,437 个 DVP 至 HDMI 引脚样本，范围为 **30.481–33.724 ms**。4,220,864 个 100 MHz native 周期内，写/读 98,096/96,621 个 32 B 拍，合计 **147.622 MB/s**，占 3,200 MB/s 双向共享峰值的 **4.613%**。双目 640×480 RGB565 写入和逐显示刷新预取的预算为 147.574 MB/s。每行 2 KiB 地址步长中实际传输 1,280 B，即 40 个 BL8。原厂 DDR3 器件模型分别读回 28,160、46,080 个像素，逐行样例覆盖 6 个槽各 480 行。[仿真命令、日志与测试源](../pds_prj/reports/v0.1.2/regression.zip) · [双芯片 DQ 回读](../pds_prj/reports/v0.1.2/native_clean.zip) · [480 行地址检查](../pds_prj/reports/v0.1.2/native_rows480.zip)

### 双角 STA、资源与未约束项

下表是同一器件和正式 FDC 下的布线后最差裕量，单位 ns。片内与 DVP、HDMI 在两角均为 0 违例。慢角最差 setup 增加 0.130 ns，慢角最差 hold 减少 0.017 ns，快角最差 setup 减少 0.223 ns。种子 2、13、19、37、58 的布线摘要以及最终种子 58 的独立正式重建结果随证据包保存。[原生 STA、种子比较与逐引脚结果](../pds_prj/reports/v0.1.2/board_run.zip)

| 最差裕量（ns） | v0.1.1 慢 | v0.1.2 慢 | v0.1.1 快 | v0.1.2 快 |
|---|---:|---:|---:|---:|
| Setup (excl. RGMII TX) | +0.413 | +0.543 | +1.323 | +1.100 |
| Hold (excl. RGMII TX) | +0.154 | +0.137 | +0.109 | +0.108 |
| DDC recovery | +0.109 | +0.105 | +0.122 | +0.119 |
| DDC removal | +0.088 | +0.088 | +0.328 | +0.333 |
| MPW | +0.397 | +0.397 | +0.568 | +0.568 |
| DDR UI → 50 MHz setup | +0.413 | +0.674 | +3.554 | +3.798 |
| DDR UI → 50 MHz hold | +6.365 | +6.280 | +4.133 | +4.093 |
| RGMII TX setup | -0.394 | -0.394 | -0.255 | -0.255 |
| RGMII TX hold | -0.405 | -0.405 | -0.232 | -0.232 |

| 布线后资源 | LUT | FF | DRM18K 等效 | APM 等效 | PLL | I/O |
|---|---:|---:|---:|---:|---:|---:|
| v0.1.1 | 16,584 | 15,574 | 60.5 | 43.5 | 4 | 156 |
| v0.1.2 | 16,713 | 15,619 | 60.5 | 43.5 | 4 | 156 |

左右 32 行滑窗各推断 20 块 DRM18K，DP 前驱表使用 4 块 DRM18K。工具核对了 15 个声明时钟、共享 DDR PHY PLL 的 region 2 专用布线、8 路 DDC 复位以及慢/快角各 10 组 94 位 Gray CDC。PAIR/OUT 两条事件同步链已在双角布线后原语网表和 SDF 中逐级核对。

| 时钟域 | 约束 MHz | v0.1.1 慢角 Fmax MHz | v0.1.2 慢角 Fmax MHz |
|---|---:|---:|---:|
| cam_l_pclk | 50 | 63.540 | 61.418 |
| cam_r_pclk | 50 | 67.907 | 65.462 |
| clk_50m | 50 | 200.280 | 198.413 |
| clk_ctrl | 50 | 119.346 | 98.951 |
| clk_ddr_ui | 100 | 105.820 | 105.742 |
| clk_eth_tx | 125 | 136.780 | 135.593 |
| clk_vout | 49.2 | 66.370 | 60.616 |
| ddr_ioclk0 | 400 | 1237.624 | 1237.624 |
| ddr_ioclk1 | 400 | 1237.624 | 1237.624 |

Fmax 取自 PDS 布线后 `Performance Summary`，对应同域路径的估计。52 根高速信号的 228 项逐位边沿/角检查中有 188 项通过。DVP 左目、右目及 HDMI 最差 setup/hold 分别为 **+1.100 / +0.988、+1.564 / +0.206、+6.126 / +9.780 ns**。5 个 RGMII 输出在两角的上升沿/下降沿共 40 项负裕量。源端时钟与数据偏斜采用正式 ±0.500 ns 约束。整板入口按设计返回 2，位流元数据保留 `timing_met=false`。剩余未指定外部延时的端口按方向计输入 52、输出 90，双向重叠 43，合计 99 个不同端口。其中有 DDR 专用接口及低速控制。备用 `clk_eth_tx90` 无端点。[逐边沿报告](../pds_prj/reports/board/ddr_routed/production/highspeed_io/io_paths.csv) · [99 个端口明细](../pds_prj/reports/board/ddr_routed/production/unconstrained_ports.csv)

### 复跑与上板边界

在工程根目录运行以下 PowerShell。完整命令行、原始退出码、每个故障的首个错误与两次原厂器件仿真的入口均归档在本版本。正式位流和逐位 STA 对应同一布线库 `4cc12a681fb72430a338f42defec58ee705bb5888780521af0f7695e4a1bfd2a`。[版本索引](../pds_prj/reports/v0.1.2/index.json)

```powershell
$venvPython = "$env:LOCALAPPDATA\MES50HP-Stitch\venv\Scripts\python.exe"
$pdsBin = 'C:/Library/PDS_2021.4-SP1.2-win64/PDS_2021.4-SP1.2-win64/PDS_2021.4-SP1.2/bin'
python -B sim/check_rtl.py
.\sim\run_all_tests.ps1 -Python $venvPython
.\sim\run_all_tests.ps1 -Python $venvPython -Test tb_production_stress -FullRateWindow
.\sim\run_all_tests.ps1 -Python $venvPython -Test tb_production_stress -StallCycles 10810
.\sim\run_all_tests.ps1 -Python $venvPython -Test tb_production_stress -StallCycles 10811
.\sim\run_all_tests.ps1 -Python $venvPython -Test tb_warp_bilinear -Fault warp
.\sim\run_all_tests.ps1 -Python $venvPython -Test tb_dp_color_blend -Fault blend
.\sim\run_all_tests.ps1 -Python $venvPython -Test tb_uart_calibration -Fault uart
.\sim\run_all_tests.ps1 -Python $venvPython -Test tb_production_stress -StallCycles 10811 -Fault redisplay
.\pds_prj\run_implementation.ps1 -Scope board -PdsBin $pdsBin
Get-FileHash -Algorithm SHA256 pds_prj/reports/board/ddr_routed/production/engineering/mes50hp_board_top.sbit
```

**待实板验收。** 两路 OV5640 的冷启、VSYNC/HREF 电平及 48 MHz PCLK，MS7210 的实屏锁定与颜色，RTL8211E 延时配置、PCB 偏斜和千兆持续丢包率，DDR3 冷启动长跑与 KEY4 热复位后的首次刷新，均需在 MES50HP 上记录。传感器曝光至显示发光的整机延迟、实景标定和运动物体接缝效果也在实板验收范围内。[上板步骤及 LED 速查](BOARD_BRINGUP_TEST.md)

## 2026-11-24 · v0.1.1 双目同步、输出帧率与板载指示验收

PDS 2021.4-SP1.2 build 96435 已在 MES50HP 正式工程上重建 **v0.1.1** 位流。97 个工程输入中，6 个 RTL 文件相对 v0.1.0 有更新，PDS 工程固定了本版布局布线选项。156 个球位已按三份原理图与布线报告复核。双角片内违例均为 0。整板仍有 5 个 RGMII 输出的源端偏斜检查为负，位流记录为 `timing_met=false`。[正式位流](https://github.com/1HFGL/pango-fpga-stitching/blob/v0.1.1/pds_prj/reports/board/ddr_routed/production/engineering/mes50hp_board_top.sbit) · [验收索引](../pds_prj/reports/v0.1.1/index.json)

### 已离线验证项

| 检查 | 激励 | 实测 |
|---|---|---|
| 垂直消隐内的帧起点差 | 50 MHz 控制时钟，500 行帧，480 个 HREF，行周期 33,333 ns；两个 VSYNC 之间 HREF 上升沿数为 0 | 左、右目各领先 0 / 1 / 2 / 5 行时，读数均为 0 / 1 / 2 / 5，同步位依次为 1 / 1 / 0 / 0。旧版在双向 66,666 ns 偏差均读出 0 行且同步正常 |
| 采集与同步边界 | 原缩尺 DVP、自适应行周期、5 拍零行偏采样差、缺失同伴、同侧重复、丢帧锁存清零 | 双目各跳过 8 帧并核对 35 个有效像素，同步状态毛刺 0，超时后恢复。运行期除法及取模 0 处 |
| 多个写入对应一个显示 | 缩尺整机覆盖 4 视图、3 融合和 1 个损坏帧对，按写入时的传感器序号为每个 bank 标记代次 | 44 次提交、44 个 PAIR 脉冲；17 次采纳、17 个 OUT 脉冲。180,000 拍窗口内最高分别为 8 和 3，6 个已结束窗口逐拍匹配 |
| 完整一秒的真实输出率 | 生产尺寸 640×480 双目、1024×600 HDMI，实际模拟 2.000000240 s，每个统计窗 50,000,000 拍 | 第二个完整窗口 **CAP=60、PAIR=60、OUT=60**。含启动段全程 118 次提交、118 次新显示；引脚采样区内相邻画面帧戳变化 116 次、重复 0 次，完整接收 UDP 帧 58 幅。板灯读到 `0x63`，60 fps 档常亮 |
| 上电、运行及诊断页 | 板顶引脚采样、90 个受控新帧事件、停帧、KEY3 长短按 | 启动页核对 67,392 次。第 30、60、90 个新帧翻转，停帧保持。24 / 25 / 59 / 60 四个边界正确。长按和释放保留右目告警，短按释放只产生 1 次清除 |
| 其余数据链 | 严格 Verilog-2001 编译及全套 8 台，四个 Python 工具通过语法及合成输入试跑 | hardware / work 均为 0 Errors、0 Warnings。透视插值最大误差 0 LSB，接缝最大亮跳 0 灰阶，DP / 宽羽化鬼影像素 0 / 1,536。独立解包的 6 个半行包全部通过 FCS |

控制域以 50,000,000 拍为一个生产统计窗口。CAP 计左目 VSYNC，PAIR 计完整性、行数及序号检查均通过后发布的帧对，OUT 计 HDMI 页实际采用的新提交代次。每种事件从 DDR UI 域以翻转位跨域，两级同步后在控制域形成单拍。全景、左图、右图共享场消隐更新的 OSD 快照。长短按和灯位定义见板测手册。[8 键与 8 灯速查](BOARD_BRINGUP_TEST.md)

| 生产尺寸 DDR 停顿（100 MHz UI 拍） | 观测段接受 / 拒绝 | 全程提交 / 新显示 | HDMI 相邻帧戳变化 / 重复 | OUT 多计数 | 原完整性检查 |
|---:|---:|---:|---:|---:|---|
| 0 | 3 / 0 | 5 / 4 | 2 / 0 | 0 | PASS |
| 10,810 | 3 / 0 | 5 / 4 | 2 / 0 | 0 | PASS |
| 10,811 | 2 / 1 | 4 / 3 | 1 / 1 | 0 | **预期 FAIL**，右 FIFO 溢出、拒绝一个帧对 |

完整性观测区含 3 帧、1,474,560 个全景像素和 1,920 个 UDP 半行包。右目首先在停顿起点后第 10,848 个 UI 周期报告溢出。停顿 10,811 拍时，重复画面仍可逐像素比较且无撕裂，最老有效探针像素延迟增至 50.338 ms。无停顿时，两路各核对 1,437 个 DVP 到 HDMI 引脚采样点，合并范围 30.481–33.724 ms。2,500,000 拍缩短窗口的 PAIR / OUT 峰值分别为 3 / 3，拒帧用例为 2 / 2。[回归原始输出](../pds_prj/reports/v0.1.1/regression.zip)

故障注入只改临时副本。warp 首像素出现 8 LSB 偏差，blend 第 0 行出现宽 36 像素的鬼影，UART 寄存器 9 的实收值 `00103ae` 与 `00103af` 差 1。另将每次 HDMI 换页都误计为新帧，独立代次检查器在 99.844230 ms 报 `control pulse without source generation`，早于原有 DDR 截止期断言。四个注入入口均返回 1。本轮按相同方法重现四种失败，移除临时注入后全量复跑 8 台仍全部 PASS。[注入与消隐漏报对照日志](../pds_prj/reports/v0.1.1/regression.zip)

### 提高项 4 · DDR3 有效带宽

以下 GB/s 和 MB/s 按十进制，KiB 按 1,024 字节。两颗 x16 DDR3 合为 32 位 DQ，400 MHz 时钟双沿传输的峰值为 **3,200 MB/s**。等价的 native UI 为 100 MHz × 256 bit。读和写共用物理数据总线。

| 项目 | 核算 | 有效流量 |
|---|---|---:|
| 双目写入 | 2 × 640 × 480 × 2 B × 60 fps | 73.728 MB/s |
| 双目整行预取 | 每次显示刷新读两路各 480 行；49.2 MHz / (1,312 × 624) = 60.096154 Hz | 73.846 MB/s |
| 合计 | 每次刷新均完整预取两眼；包含重复刷页的读流量 | **147.574 MB/s，占峰值 4.612%** |
| 行地址 | 每行有效 1,280 B，步长 2 KiB，跳过 768 B；每眼每页有效 614,400 B，480 行地址跨度按整行保留为 983,040 B | 行空间利用率 62.5% |
| BL8 | 8 × 32 bit = 32 B，每眼每行 40 个 BL8。64 位桥分 64 + 64 + 32 拍，折合 16 + 16 + 8 个 native 拍 | 尾突发整除 32 B，有效行填充 0 B |
| 生产仿真观测 | 4,220,864 个 UI 周期内写 98,096、读 96,621 个 32 B 拍 | 写 74.370、读 73.252、合计 **147.622 MB/s，占 4.613%** |

按完整行，双目每秒约发送 230.40 万个写 BL8 及 230.77 万个读 BL8。2 KiB 步长包含的空地址没有读写握手。ACT/PRE、刷新、读写换向、仲裁及 FIFO 水位影响可持续服务和最长停顿。短观测窗覆盖半帧边界，因此实测读写量可与整秒预算略有出入。本版还通过原厂 PHY 与两颗 x16 器件模型读回 28,160 个像素；4 对提交、1 对拒收，每颗器件观测到 1,600 个写、1,760 个读 BL8 及 104 次刷新。实板持续吞吐待测。[v0.1.1 原厂 DDR3 满行回归](../pds_prj/reports/v0.1.1/native_clean.zip)

逐行原厂回归覆盖 6 个槽各 480 行、每行 16 个带标签的像素，共写读 46,080 个物理字。三个帧对依次发布到 bank 1、2、0，每颗器件有 2,880 个写、2,880 个读 BL8 和 456 次刷新。最长 AR 到首拍为 267 个 UI 周期。工程 RTL 严格编译 0 警告；额外原厂模型展开报告 17 条已建档的保护端口位宽警告，器件校准前 92 条警告，器件 ERROR 为 0。原厂工具首次在加深的临时路径找不到 FIFO 源文件，改用默认短 ASCII TEMP 后，两种用例均通过。[v0.1.1 逐行 DQS 重放、日志与输入指纹](../pds_prj/reports/v0.1.1/native_rows480.zip)

### 提高项 4 · PDS 资源、双角时序与 Fmax

以下数据取自两个版本相同器件、五份正式 FDC 与 DDR 分支路由约束下的整板结果。LUT 和 FF 采用布局布线报告的实际占用，DRM 与 APM 按整块等效计数。

| 资源 | 器件总量 | v0.1.0 | v0.1.1 | v0.1.1 占比 |
|---|---:|---:|---:|---:|
| LUT | 42,800 | 16,340 | 16,584 | 38.75% |
| FF | 64,200 | 15,332 | 15,574 | 24.26% |
| DRM18K | 134 | 60.5 | 60.5 | 45.15% |
| APM | 84 | 43.5 | 43.5 | 51.79% |
| PLL | 5 | 4 | 4 | 80.00% |
| I/O | 296 | 156 | 156 | 52.70% |

左右 32 行滑窗各映射到 20 个 DRM18K，DP 前驱存储映射到 4 个 DRM18K。共享 DDR PHY PLL 实走 `PLL_158_179 → IOCKGATE_6_64` 专用通路，8 条 DDC 分支的布线均已逐支回读。[双角原生报告](https://github.com/1HFGL/pango-fpga-stitching/blob/v0.1.1/pds_prj/reports/board/ddr_routed/production/pds_reports.zip)

| 路径或检查（ns） | v0.1.0 慢角 | v0.1.1 慢角 | v0.1.0 快角 | v0.1.1 快角 |
|---|---:|---:|---:|---:|
| 含 DVP、HDMI 的最差 setup / hold，排除 RGMII 源端 | +0.066 / +0.146 | +0.413 / +0.154 | +1.180 / +0.104 | +1.323 / +0.109 |
| clk_ddr_ui 同域 setup / hold | +0.066 / +0.153 | +0.550 / +0.154 | +2.825 / +0.109 | +3.138 / +0.109 |
| clk_ddr_ui → clk_50m setup / hold | +0.555 / +6.274 | +0.413 / +6.365 | +3.671 / +4.110 | +3.554 / +4.133 |
| DDC recovery / removal | +0.109 / +0.088 | +0.109 / +0.088 | +0.122 / +0.325 | +0.122 / +0.328 |
| 最小脉宽 MPW | +0.397 | +0.397 | +0.568 | +0.568 |
| 含 RGMII 的全板最差 setup / hold | −0.394 / −0.405 | −0.394 / −0.405 | −0.255 / −0.232 | −0.255 / −0.232 |

默认布局慢角的 DDR 校准错误标志到 50 MHz 复位计数器使能有 5 个 setup 端点失败，WNS 为 −0.145 ns。共记录 97 组布局布线试验，同一布局使用不同布线选项时分别计数。正式工程固定 `gplace_seed=19` 后从空目录重新综合、映射、布线并执行 STA，原生慢、快角的时钟对检查表逐行复现所选布局。DDR UI → 50 MHz 的 setup 为慢角 +0.555 → +0.413 ns、快角 +3.671 → +3.554 ns，两角均无端点违例。[布局对照、逐位审计与本轮回归](../pds_prj/reports/v0.1.1/board_run.zip)

PAIR 和 OUT 各自的翻转位、两级同步及历史寄存器已在布线后网表中识别。每个第一级 Q 仅扇出到第二级 D。由 SDF 提取的两条一级至二级最大 CK→D 延时为慢角 1211 ps、快角 807 ps。原有 Gray 通道每角核对 10 组、94 位，最宽数据散布为 782 / 489 ps。8 个 DDC 与 32 个 ISERDES 复位端点已复核，32 项重启检查的每角最小裕量为 17,460 / 18,224 ps。[布局对照、逐位审计与本轮回归](../pds_prj/reports/v0.1.1/board_run.zip)

**高速 I/O 与未约束项。** 下表为两角、全部有效边沿中各自最差的 setup / hold 裕量。

| 接口 | 位数 | v0.1.0（ns） | v0.1.1（ns） |
|---|---:|---:|---:|
| 左 DVP | 10 | +1.180 / +0.883 | +1.323 / +0.877 |
| 右 DVP | 10 | +1.596 / +0.146 | +1.755 / +0.214 |
| HDMI | 27 | +6.540 / +9.289 | +6.746 / +9.031 |
| RGMII TX，双沿 | 5 | −0.394 / −0.405 | −0.394 / −0.405 |

52 位高速端口的 228 项检查中，188 项通过，40 项负裕量均落在 `eth_txd[3:0]` 和 `eth_tx_ctl`，与基线逐端口、逐边沿、逐角一致。原生外部 delay 缺项为 99 个不同端口（输入 52、输出 90、两类重叠 43），与基线逐名一致，涉及 DDR 专用接口及异步、低速控制。PHY 内部延时生效情况与 PCB 时钟/数据偏斜待实板测量。[228 项逐位检查](https://github.com/1HFGL/pango-fpga-stitching/blob/v0.1.1/pds_prj/reports/board/ddr_routed/production/highspeed_io/io_paths.csv) · [99 个端口清单](https://github.com/1HFGL/pango-fpga-stitching/blob/v0.1.1/pds_prj/reports/board/ddr_routed/production/unconstrained_ports.csv)

**慢角 Fmax。** 下列 9 行取自本次布线后的原生 `Performance Summary`，对应同域 setup 的慢角模型估计。DVP 使用工具给出的双沿周期。运行频率取正式约束。

| 时钟域 | 约束 MHz | v0.1.0 Fmax MHz | v0.1.1 Fmax MHz | v0.1.1 同域 setup ns |
|---|---:|---:|---:|---:|
| `clk_50m` | 50 | 191.975 | 200.280 | +15.007 |
| `cam_l_pclk` | 50 | 61.851 | 63.540 | +2.131 |
| `cam_r_pclk` | 50 | 65.694 | 67.907 | +2.637 |
| `clk_ctrl` | 50 | 134.716 | 119.346 | +11.621 |
| `clk_ddr_ui` | 100 | 100.664 | 105.820 | +0.550 |
| `ddr_ioclk0` | 400 | 1,237.624 | 1,237.624 | +1.692 |
| `ddr_ioclk1` | 400 | 1,237.624 | 1,237.624 | +1.692 |
| `clk_eth_tx` | 125 | 134.372 | 136.780 | +0.689 |
| `clk_vout` | 49.2 | 61.470 | 66.370 | +5.258 |

15 个声明时钟均已核对。其余 6 个时钟没有独立 Fmax 行。`clk_cam24` 为 24 MHz 参考，`ddr_ioclk2`（400 MHz）参与 DDR 复位检查，`ddr_gate_clk`（100 MHz）参与跨域控制，备用 `clk_eth_tx90`（125 MHz）无使用端点。`rgmii_txc`（125 MHz）和 `hdmi_pclk`（49.2 MHz）作为逐引脚输出时钟参考。[双角原生报告](https://github.com/1HFGL/pango-fpga-stitching/blob/v0.1.1/pds_prj/reports/board/ddr_routed/production/pds_reports.zip)

### 实跑命令与上板边界

在工程根目录运行下列 PowerShell 命令。单项故障及 10,811 拍边界均应返回 1，正常回归返回 0。ModelSim 入口在独立 ASCII 临时目录建库，结束时拆除联接并删除库和 transcript。

```powershell
$py = "$env:LOCALAPPDATA\Python\pythoncore-3.14-64\python.exe"
& $py -B sim/check_rtl.py
.\sim\run_all_tests.ps1 -Test tb_dvp_sync_mon
.\sim\run_all_tests.ps1 -Fault warp -Test tb_warp_bilinear
.\sim\run_all_tests.ps1 -Fault blend -Test tb_dp_color_blend
.\sim\run_all_tests.ps1 -Fault uart -Test tb_uart_calibration
.\sim\run_all_tests.ps1 -Test tb_production_stress -StallCycles 10810
.\sim\run_all_tests.ps1 -Test tb_production_stress -StallCycles 10811
.\sim\run_all_tests.ps1 -Test tb_production_stress -StallCycles 10811 -Fault redisplay
.\sim\run_all_tests.ps1 -Test tb_production_stress -FullRateWindow
.\sim\run_all_tests.ps1
& $py -B pds_prj/diagnostics/run_frame_hub_native.py --backend native --out "$env:TEMP\mes50hp_v011_dq"
& $py -B pds_prj/diagnostics/run_frame_hub_native.py --backend native --row-sweep --out "$env:TEMP\mes50hp_v011_dq"
$pds21 = 'C:\Library\PDS_2021.4-SP1.2-win64\PDS_2021.4-SP1.2-win64\PDS_2021.4-SP1.2\bin'
$userLicense = [Environment]::GetEnvironmentVariable('PANGO_LICENSE_FILE', 'User')
if ($userLicense) { $env:PANGO_LICENSE_FILE = $userLicense }
$candidate = Join-Path $env:TEMP ('mes50hp_v011_' + [guid]::NewGuid().ToString('N'))
.\pds_prj\run_implementation.ps1 -Scope board -PdsBin $pds21 -EvidenceDir $candidate
```

正式入口本次用时 908.5 s，完成位流生成并返回 2。入口用该退出码保留源端 RGMII 的 STA 告警。工程记录的 `timing_met=false`、228 项逐位记录、双角的片内检查与位流均绑定到同一布线数据库。正式位流 SHA-256 为 `D465C15CE1864E003207C500BF9DC258E0494E0045B8B4BE1DFB1DD7C795B780`。[97 项工程输入](../pds_prj/reports/v0.1.1/mes50hp_pds_project.zip) · [布局对照、逐位审计与本轮回归](../pds_prj/reports/v0.1.1/board_run.zip) · [位流校验记录](https://github.com/1HFGL/pango-fpga-stitching/blob/v0.1.1/pds_prj/reports/board/ddr_routed/production/engineering/bitstream.json)

**待上板验收。** 实屏连续新帧率与光学端到端延时、传感器 VSYNC 偏差与镜头标定、DDR3 训练及 KEY4 热复位、RGMII 源端偏斜及 PHY 实际接收窗口、长时间千兆收包、板灯实际电平和按键手感均需 MES50HP 实物取证。归档回退位流 v0.1.0 的 SHA-256 为 `BD65D5B9AEDA226C3AF8B62C09DC9B702EC348092D4A344D46651020A469851B`。[板测步骤与读数表](BOARD_BRINGUP_TEST.md)

## 2026-11-23 PDS 2022.2-SP6.7.1 与 v0.1.0 整板对照

MES50HP 的 97 个发布输入逐文件通过 SHA-256 比对。使用 PGL50H、FBG484、速度等级 −6 和正式板级 FDC，Fabric Compiler 2022.2-SP6.7.1 build 188940 完成编译、综合、映射、布局布线、双角 STA 和工程位流生成。旧版基线为 PDS 2021.4-SP1.2。新版节省 457 个 LUT、312 个 FF 和 1 个 DRM18K，RGMII 五根输出的裕量逐项复现，DDR 校准逻辑到复位控制器增加三条慢角 setup 违例。首次上板仍以 v0.1.0 为基线。[两版量化数据与输入指纹](../pds_prj/reports/board/sp671_comparison/comparison.json) · [新版原生报告、逐位记录及工程位流](../pds_prj/reports/board/sp671_comparison/board_native.zip)

| 资源或 STA 项目 | PDS 2021.4-SP1.2 | PDS 2022.2-SP6.7.1 |
|---|---:|---:|
| LUT / FF | 16,340 / 15,332 | 15,883 / 15,020 |
| DRM18K 等效 / APM / PLL / I/O | 60.5 / 43.5 / 4 / 156 | 59.5 / 43.5 / 4 / 156 |
| 整板慢角 setup / hold（ns） | −0.394 / −0.405 | **−0.416 / −0.405** |
| 整板快角 setup / hold（ns） | −0.255 / −0.232 | −0.255 / −0.232 |
| DDR UI 域内慢角 setup（ns） | +0.066 | +0.506 |
| DDR UI → 50 MHz 慢角 setup（ns） | +0.555 | **−0.416** |
| 整板慢角 recovery / removal（ns） | +0.109 / +0.088 | +0.138 / +0.043 |
| 整板快角 recovery / removal（ns） | +0.122 / +0.325 | +0.155 / +0.285 |

**DDR。** 两个时钟有固定频率和相位关系。新版 100 MHz `clk_ddr_ui` 上升沿到 50 MHz `clk_50m` 上升沿的 45 个端点对中，DQS 组 2 的 `gate_check_error` 到 `state_reg[5]/L4` 为 −0.416 ns，其中逻辑 1.165 ns、布线 2.958 ns。组 0 到 `state_reg[5]/CE`、`state_reg[6]/CE` 各为 −0.173 ns。三条合计 TNS 为 −0.762 ns。旧版该时钟对有 44 个端点对，全部通过。新旧工具映射后的端点数也有差异。[三个失败端点及延时分解](../pds_prj/reports/board/sp671_comparison/ddr_slow_setup.csv)

从新版布线库沿 `clkout0_wl_1` 追踪到 `PLL_158_179/CLK_OUT0_WL → IOCKGMUX_6_63 → IOCKGMUX_OUT_6_63 → IOCKGATE_6_64/CLK`，对应 DDR 区域 2 的 `I_GTP_IOCLKBUF_2`。八条 DDC 复位分支与 RCF 的每个开关一致。160 项 DDC、128 项 ISERDES 复位检查均通过。32 项门控后首次恢复边沿的保守余量最低为慢角 17.448 ns、快角 18.220 ns。Gray 总线每角覆盖 94 位，最坏延迟/束内偏斜为慢角 1.359/0.797 ns、快角 0.872/0.521 ns。左右滑窗各推断 20 个 DRM18K，DP 前驱表 4 个 DRM18K，另外 5 个 DP 存储器各 1 个 DRM9K。[布线树、RAM 推断、复位及 CDC 原始证据](../pds_prj/reports/board/sp671_comparison/board_native.zip)

**高速 I/O。** 以下为每个接口跨两个角、各引脚与有效边沿的最差值，单位 ns。52 位共 228 项，188 项通过。其余 40 项全部落在 RGMII 的 5 位发送数据/控制线上。每个 RGMII 值均与旧版相同，慢角 setup/hold 为 −0.394/−0.405，快角为 −0.255/−0.232。

| 接口 | 位数 | 旧版 setup / hold | 新版 setup / hold |
|---|---:|---:|---:|
| 左 DVP | 10 | +1.180 / +0.883 | +1.204 / +0.927 |
| 右 DVP | 10 | +1.596 / +0.146 | +1.616 / +0.271 |
| MS7210 HDMI | 27 | +6.540 / +9.289 | +6.388 / +9.291 |
| RTL8211E RGMII | 5 | −0.394 / −0.405 | −0.394 / −0.405 |

G16（TXC）和 F17（TXD0）各独立重建 10 种驱动强度和摆率，覆盖 80 组引脚早/晚延时、100 个驱动组合及 400 个方向上界。两张结果 CSV 与旧版逐字节相同。仅由这两个焊球的缓冲器延时计算，正式 ±0.500 ns 源端要求下最优组合仍为 G16 24 mA FAST、F17 16 mA FAST，最差裕量上界 **−88.25 ps**。该数值用于判断源端约束，板上 PHY 采样质量还需报文错误计数和板级测量。[20 次原生测量、完整 CSV 和复跑脚本](../pds_prj/reports/board/sp671_comparison/pads_native.zip)

**约束覆盖与板测边界。** 整板布线的 156 个球位、I/O 电平和标准已与 MES50HP 底板、核心板和双目扩展板原理图核对。两版报告外部 delay 缺项的端口集合相同，共 99 个，覆盖 DDR 物理端口、异步控制和低速接口。新版按方向计为输入 44、输出 90、双向重复 35。高速 52 位及其 4 根参考时钟均在约束覆盖内，备用 `clk_eth_tx90` 无时序端点。实板 DDR 训练及 KEY4 热复位、网口在目标链路上的长时间收包、PCB 偏斜及 PHY 实际延时仍待测。工程位流元数据为 `timing_met=false`。[逐端口诊断、原理图链路表和工程位流元数据](../pds_prj/reports/board/sp671_comparison/board_native.zip)

新版约束编辑器的 `Unconstrained ports` 锁脚清单为空。另有 124 条 `ConstraintEditor-2029` 提示端口未显式指定 `BUS_KEEPER`。上述 99 个端口来自 STA 对外部输入/输出延时的检查，全芯片未计时路径总数未在该报告中列出。

在工程根目录用以下 PowerShell 命令复跑。整板入口把原生报告与工程位流写入独立目录。若当前 PowerShell 启动早于用户级授权设置更新，先将用户级设置传给本次工具进程。

```powershell
$env:PANGO_LICENSE_FILE = [Environment]::GetEnvironmentVariable('PANGO_LICENSE_FILE', 'User')
$pdsBin = 'C:\Library\PDS_2022.2-SP6.7.1-ads\bin'
$runDir = Join-Path $env:TEMP ('mes50hp_sp671_' + [guid]::NewGuid().ToString('N'))
$boardEvidence = Join-Path $runDir 'board'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\pds_prj\run_implementation.ps1 -Scope board -PdsBin $pdsBin -EvidenceDir $boardEvidence
$boardExit = $LASTEXITCODE
Expand-Archive -LiteralPath .\pds_prj\reports\board\sp671_comparison\pads_native.zip -DestinationPath (Join-Path $runDir 'replay')
python -B (Join-Path $runDir 'replay\sweep_pads.py') $pdsBin (Join-Path $runDir 'pads')
```

**独立复跑。** 初次运行时，旧脚本把新版额外生成的 `_exception.rtr` 当成第二份主报告，后续又遇到 PRR 用省略号显示多负载时钟的格式差异。更新审计入口后，从空目录完整运行用时 **671.381 秒**，核对了 15 个 FDC 时钟，生成工程位流，最后因真实 STA 违例返回 **2**。两次整板布线的 132 行双角时钟对统计完全相同，逐位 I/O、Gray、DDR 复位及未约束端口共 8 张 CSV 逐字节一致。两个 2,101,696 字节的位流仅头部生成时刻有 5 个 ASCII 字节不同。将网表中的空 LUT 输入改为能影响输出、改动 DVP 时钟边沿 0.1 ps、错配共享 PLL 或移除一条 DDC 分支时，相应检查均报错。归档日志已遮蔽本机许可文件路径。[完整入口日志、复跑位流与一致性记录](../pds_prj/reports/board/sp671_comparison/verified_entry.zip)

## 2026-11-22 整机回归、上位机及整板独立重建

本轮在同一份工程上复核了从标定到映射、从双目采集到显示及上传的两条数据链。ModelSim SE-64 10.6e 用 `-vlog01compat -pedanticerrors -lint` 编译硬件与 SIM 两个分支，均为 **0 Errors、0 Warnings**。统一入口的 8 个测试台全部通过，四个 Python 工具通过语法及合成图试跑。PDS 生成了工程位流，正式源端约束仍有 RGMII 违例。[统一回归日志](../pds_prj/reports/project_validation/all.zip) · [独立编译与展开日志](../pds_prj/reports/project_validation/compile.zip) · [整板 PDS 原始报告、位流和逐项比较](../pds_prj/reports/project_validation/board_rebuild.zip)

证据索引记录了当前工作树所用 30 个验证源文件、29 份实跑证据和图像的 SHA-256，以及 97 个 PDS 输入所在的原工程包指纹。[实测数据与文件指纹索引](../pds_prj/reports/project_validation/index.json)

### 已离线验证项

| 数据链 | 激励与检查 | 实测结果 |
|---|---|---|
| DVP 同步 | 两路各跳过 8 帧，分别让左右领先，并送入 0、1、2 行偏移 | 两个方向均检出，丢帧锁存清零两次，超时后恢复。零行偏激励含 5 个采样周期的相位差。 |
| 标定 → UART → 映射 | 两张 640×480 合成透视棋盘格经生产工具导出参数。按 115200 8N1 将 21 个包送入 RTL，先发坏校验的提交，再发正确提交并跨 SOF | 35 个内点，角点行残差最大 **0.100525 px**。右目透视项为 7、−3，DP 窗口 361–616。20 个寄存器及 1024×480 全部 **491,520 个双目坐标与有效位**均匹配，左右有效点分别 306,081、328,498。 |
| 映射与插值 | 非平凡透视、原图旁路及倾斜图样共 24,192 个像素，与定点黄金参考逐通道比对 | 21,843 个有效眼样本，最大误差 **0 LSB**。另一组透视棋盘格上，右目浮点与定点的纵向坐标最大差为 **0.488842 px**，8 位颜色通道最大差为 23.5734。 |
| 均衡与去鬼影 | 双向 ±2 EV 激励和重叠区运动物体，硬切、宽羽化与 DP 分别采样 | 原亮差 82 灰阶，均衡残差和最大接缝跳变均为 **0**。同一 1,536 个视差样本，宽羽化保留 1,536 个鬼影像素，DP 为 **0**。 |
| 接缝质检 | PC 面板与 FPGA 同用 `Y8=(R+2G+B)>>2`。RGB565 黑到蓝色值 0x0003 是门槛边缘的反例 | 面板由旧值 3 修正为 **6**。透视棋盘格接缝两列含真实图案边缘，原始最大跳变 237。两眼均有效、且各眼在这两列亮度相同的 308 行，最大跳变 **0**。没有合格行时输出 `null`。 |
| 整机、OSD 与上传 | 缩小尺寸下切换工作模式，抓取 HDMI 图和真实 RGMII 引脚 | 13 帧覆盖 4 种视图、3 种融合、11 次帧中切换请求。以太网专项检查 6 个 UDP 6102 包，载荷各 1,032 B，6 个 FCS 全对。独立主机解码另验 2 个 IPv4 校验和、2 个 FCS 和 1,024 个 RGB565 像素。 |
| 上位机收流、显示及串口 | 用项目专用 Windows Python 启动实际收包与 HighGUI 窗口，发出 960 个 UDP 半行包并核对像素。另以无第三方库的 `python -S` 复测统计模式。 | 预览重组 **491,520 个 BGR 像素**全部一致，接缝窗 480×400。丢包激励得到 4 个完整帧、1 个整帧缺失、1 个残帧和 2 个重复包。pySerial 软件回环逐字节收回 168 字节。 |

RGB565 显示改用 65,536 项查表，每个码值均与原转换核对。此机 11 次 1024×480 帧转换的中位耗时从 18.724 ms 降到 4.908 ms，计时范围只包括颜色转换。Windows 专用环境位于 `%LOCALAPPDATA%\MES50HP-Stitch\venv`，离线 wheel、版本和 SHA-256 已记录。另验证了左右照片与标定尺寸不符、重叠区越界、JSON 与头文件重名、串口短写及无有效平坦行的处理。[桌面实跑记录](../pds_prj/reports/project_validation/host.txt) · [异常输入记录](../pds_prj/reports/project_validation/field_cases.txt) · [工具使用说明](../scripts/README.md)

浮点与定点的图像误差只在两种投影都有定义的像素上统计。在 5×3 亮条图上，第 3 列的浮点分母恰为零，Q12.16 分母舍入为 1。旧工具把该列计入比较，误报右目最大颜色误差 255。修正后，共同有效区域的最大误差为 0.011673，统一回归包含该反例。[浮点奇点复现记录](../pds_prj/reports/project_validation/horizon.txt)

### 生产尺寸数字链路延迟与 DDR 服务边界

双目 640×480 激励下，从 DVP 引脚收到指定像素的第二个 RGB565 字节计时，直到同一帧号、同一行的完整 RGB565 值出现在 HDMI 引脚。左目取源 x=64，右目取源 x=576，分别出现在全景 x=64、960。每眼覆盖 3 个显示帧的有效行 0–478，共 1,437 个匹配样本。第 479 行位于双线性插值下边界，未计入。DDR 采用整机行为后端。

| 激励 | 左目最短 / 最长 | 右目最短 / 最长 | 接收结果 |
|---|---:|---:|---|
| 无停顿 | 30.484091 / **33.723864 ms** | 30.480968 / **33.720740 ms** | HDMI 核对 1,474,560 个像素，RGMII 核对 1,920 个包。3 对均接收，撕裂、漏取和 FIFO 溢出均为 0。 |
| 单次停顿 10,810 个 100 MHz UI 周期 | 30.484091 / 33.723864 ms | 30.480968 / 33.720740 ms | 停顿 108.10 µs，右 FIFO 峰值 512，3 对均接收。 |
| 同一位置停顿 10,811 个 UI 周期 | 30.510639 / 50.337969 ms | 30.507516 / 50.334845 ms | 右 FIFO 溢出一次，拒收一对，保留旧读页，检查器返回 1。 |

HDMI 输出帧周期为 16.640652 ms。上表给出指定相位和激励下的数字引脚测量。实际曝光到屏幕发光的时间须用光学方法另测。[无停顿的整机日志](../pds_prj/reports/project_validation/all.zip) · [108.10 µs 正例](../pds_prj/reports/project_validation/stall10810.zip) · [108.11 µs 反例](../pds_prj/reports/project_validation/stall10811.zip)

### 原厂 DDR3 的 480 行物理读回

以真实行步长 2 KiB 和帧槽间距 4 MiB，对六个槽的每一行写入并读回前 16 个像素，共 **46,080 个物理字**。3 对图像发布到 bank 1、2、0。每颗 x16 器件接受 2,880 次写、2,880 次读、456 次刷新，DQS 引脚各有 23,040 个写样本和 23,040 个读样本。独立检查器核对像素标签、物理地址一一对应、每字读写各一次以及 BL8 数量。原厂模型中，AW 到首拍最多 258 个 UI 周期，AR 到首拍最多 267 个，16 像素短行取完最长 3.603547 µs。原厂 IP 展开保留 17 条工具警告，器件校准前 92 条 WARNING，校准后 0 条，全程器件 ERROR 为 0。[原厂 480 行日志](../pds_prj/reports/modelsim/native_frame_hub/native_rows480.zip) · [同行为模型对照](../pds_prj/reports/modelsim/native_frame_hub/behavioral_rows480.zip)

将控制器 AW、AR 的物理地址 bit 17 同时置零，使行 256 与行 0 重合。原厂模型在 **2,476,833,239 ps** 的右目 (0,0) 读到 `26a5`，期望 `36a5`。DQS 重放独立定位到芯片 0、bank 0、物理行 8192、列 0 被逻辑行 256 覆盖。行为模型同一像素也失败。原有 640×4 满行激励另行复跑，正常读回 28,160 像素，单比特读错亦被检出。两种原厂激励分别覆盖完整行宽和全部行号。[物理地址别名首错](../pds_prj/reports/modelsim/native_frame_hub/native_rows480_alias.zip) · [行为模型别名首错](../pds_prj/reports/modelsim/native_frame_hub/behavioral_rows480_alias.zip) · [640×4 正例](../pds_prj/reports/project_validation/frame_hub/native_clean.zip) · [640×4 读错注入](../pds_prj/reports/project_validation/frame_hub/native_read_bit.zip)

离线重放原厂日志时，独立翻转第一个 DQ 读样本的一位，检查器拒绝了芯片 0 上错误的像素列标签。用原样日志复跑通过，两次输入 SHA-256 一致。[物理 DQ 重放及反例输出](../pds_prj/reports/project_validation/dq_replay.txt)

### PDS 布局布线、管脚及尚待验收项

PDS 2021.4-SP1.2 build 96435 独立重跑正式整板综合、映射、布局布线、双角 STA 和位流生成。资源为 **16,340 LUT、15,332 FF、60.5 DRM18K、43.5 APM、4 PLL、156 I/O**。左右滑窗各推断 20 个 DRM18K，DP 前驱表推断 4 个 DRM18K。15 个时钟命中，共享 DDR PHY PLL 到区域 2 的专用路由命中。把板厂底板、核心板和双目子卡原理图与本轮布局逐位核对，156 个管脚的球位、bank 电压和 I/O 标准全部一致。[本轮 PDS 证据](../pds_prj/reports/project_validation/board_rebuild.zip) · [原理图审计日志与逐球结果](../pds_prj/reports/project_validation/schematic.zip)

| 正式约束检查范围 | 最差 setup / hold（ns） |
|---|---:|
| 整板慢角 / 快角 | **−0.394 / −0.405**，**−0.255 / −0.232** |
| 除 RGMII 输出的已计时路径，慢角 / 快角 | +0.066 / +0.146，+1.180 / +0.104 |
| 左 DVP / 右 DVP，取双角最差 | +1.180 / +0.883，+1.596 / +0.146 |
| HDMI 并行口，取双角最差 | +6.540 / +9.289 |

DVP 20 位、HDMI 27 位和 RGMII 5 位合计 52 位。228 项检查中有 188 项通过，其余 40 项均位于 `eth_txd[3:0]` 和 `eth_tx_ctl` 的两条边沿，使用正式 ±0.500 ns 源端模型。另有 **99 个唯一端口缺外部延时**，其中 DDR 71 个，其余复位、控制和人机接口 28 个。逐位表、逐边沿表、99 端口表、每角 94 条 Gray 路径及 DDR 160/128/32 条端点表均与发布记录逐字节一致。工程入口如实返回 2，`timing_met=false`。[逐位 I/O 表](../pds_prj/reports/v0.1.0/production/highspeed_io/io_bits.csv) · [外部延时缺项](../pds_prj/reports/v0.1.0/production/unconstrained_ports.csv)

工作树中 97 个 PDS 设计输入与发布包逐字节一致。PDS 在临时目录重写项目清单，保留原顺序的 27 个输入项，新增 22 个工具结果项，其余 96 个文件与输入完全一致。重建的 2,101,696 字节工程位流与发布位流只在头部生成时刻的 6 个 ASCII 数字上有差异，两份位流的 SHA-256、不同字节的偏移和两份项目清单均已归档。[独立重建包内 comparison.json](../pds_prj/reports/project_validation/board_rebuild.zip)

DDR 端点审计现在会在成功或失败后清除私有 PDS 临时库，先保存命令和工具日志。以发布版布线数据库复跑，160 项 DDC、128 项 ISERDES 的 CSV 与本轮整板输出逐字节相同。另用无布线数据的输入触发失败，原始日志已保存，两次运行的专用临时目录均为空。本轮另清理了已归档的三处构建临时目录，共 610,270,232 字节。[端点审计正反例及原始日志](../pds_prj/reports/project_validation/endpoint_cleanup.zip)

**待实板验收。** 需在网口 1 核对 PHY 的 TXDLY 锁存值并测量五路数据与 TXC 双边沿偏斜，再按实测核算 STA。DVP 排线、MS7210 的 PCB 偏斜、双目连续满帧 DDR 读写、网口长时间收流、真实标定与屏幕光学延迟也需板测。KEY4 单颗原厂模型本轮再次在 902,788,750 ps 报首个 tRFC，两个对照分别通过。实板复位后的重新校准和读回仍待验证。[本轮 KEY4 波形和三个用例](../pds_prj/reports/project_validation/key4.zip)

### 反空测与复跑命令

映射注入在第一个像素报通道误差 8 LSB。融合注入在第 0 行抓到宽 36 像素的鬼影。UART 注入修改右目系数并重算包校验，首错是第 9 号参考字 `00103af → 00103ae`。三次均返回 1。旧入口把 `-Fault warp` 与骨架测试组合时曾误报 PASS。现入口在启动仿真前核对故障与对应测试台，对三种错误组合均报错退出。[映射注入](../pds_prj/reports/project_validation/warp_fault.zip) · [融合注入](../pds_prj/reports/project_validation/blend_fault.zip) · [UART 注入](../pds_prj/reports/project_validation/uart_fault.zip) · [修复前误通过](../pds_prj/reports/project_validation/fault_target_before.zip) · [修复后三种入口反例](../pds_prj/reports/project_validation/fault_target_guard.zip)

在工程根目录运行以下 PowerShell 命令。标有预期退出码的反例应逐条执行，随后重新运行正常回归。原厂器件复跑使用工程根目录的 `MES50HP_v2.rar`。原理图审计使用已安装 PyMuPDF 的 Python。

```powershell
$py = Join-Path $env:LOCALAPPDATA 'MES50HP-Stitch/venv/Scripts/python.exe'
$pdfPy = Join-Path $env:LOCALAPPDATA 'Python/pythoncore-3.14-64/python.exe'
.\sim\run_compile_check.ps1
.\sim\run_all_tests.ps1 -Test tb_warp_bilinear -Fault warp        # 预期 1
.\sim\run_all_tests.ps1 -Test tb_dp_color_blend -Fault blend     # 预期 1
.\sim\run_all_tests.ps1 -Test tb_uart_calibration -Fault uart    # 预期 1
.\sim\run_all_tests.ps1 -Test tb_top_skeleton -Fault warp        # 预期 1
.\sim\run_all_tests.ps1 -Test tb_production_stress -StallCycles 10810
.\sim\run_all_tests.ps1 -Test tb_production_stress -StallCycles 10811  # 预期 1
.\sim\run_all_tests.ps1
& $py -B sim/check_host_loopback.py
& $py -B sim/check_host_preview.py
& $py -B scripts/uart_push_params.py --self-test
$diag = 'pds_prj/diagnostics/run_frame_hub_native.py'
& $py -B $diag --backend behavioral --row-sweep
& $py -B $diag --backend native --row-sweep
& $py -B $diag --backend behavioral --row-sweep --alias-row-bit   # 预期 1
& $py -B $diag --backend native --row-sweep --alias-row-bit       # 预期 1
& $py -B pds_prj/diagnostics/check_frame_hub_dq.py pds_prj/reports/modelsim/native_frame_hub/native_rows480.zip
$fresh = Join-Path $env:TEMP ('mes50hp_board_review_' + [guid]::NewGuid().ToString('N'))
.\pds_prj\run_implementation.ps1 -Scope board -EvidenceDir $fresh   # 正式 RGMII 约束下预期 2
& $pdfPy -B pds_prj/diagnostics/audit_schematic.py --kit MES50HP_v2.rar --pnr (Join-Path $fresh 'pds_reports.zip') pds_prj/reports/board_pin_audit.csv (Join-Path $fresh 'schematic_pins.csv')
```

## 2026-11-22 双路 DVP 经生产帧存和原厂 DDR3 模型读回

双路 `dvp_rx_channel` 通过生产 `ddr3_frame_hub`、64→256 位总线桥、共享 PHY PLL 和 `DDR3_50H` 控制器，将可识别左右目、帧号、行号和列号的 RGB565 图样写入两颗 x16 DDR3 模型。视频侧从同一条预取接口读回 28,160 个像素，颜色、行列和行尾全部相符。在板级顶层与测试台之间逐项对照了 `DDR3_50H` 的 57 个已连接端口。测试台另外显式留空 13 个板顶未使用的输出。[板级接线](../rtl/board/mes50hp_board_top.v) · [测试台](../pds_prj/diagnostics/tb_frame_hub_native.v) · [原厂模型运行日志](../pds_prj/reports/modelsim/native_frame_hub/native_clean.zip)

### 帧对发布、物理存储和全 VGA 地址

每路输入保留 640 像素行宽、每行 1,600 个字节时钟和标称 48 MHz PCLK，右目时钟错开 1.25 ns。实际送入原厂模型的是每帧 4 行、共 5 对画面。场标记和行预取在两路独立时钟下运行。帧存就绪后开始送图，第 3 对的右目末行少一个像素。第 2 对发布后，测试台在下一次扫描换页前又从两眼各读一行第 1 对画面，逐像素检查旧页仍有效。

| 检查 | 原厂模型实测 |
|---|---|
| 三缓冲换页与坏帧隔离 | 第 1、2、4、5 对依次发布到 bank 1、2、0、1。第 3 对被拒绝，左右目继续读到第 2 对。读写均覆盖六个帧槽。 |
| 原生 256 位总线 | 写入 80 个 16 拍突发和 40 个 8 拍突发，合计 1,600 拍。读出 88 个 16 拍突发和 44 个 8 拍突发，合计 1,760 拍。逐拍核对字节选通、末拍和地址。 |
| 采集和预取并行 | 预取期间接受 48 笔写地址，采集期间接受 96 笔读地址。所有读地址均指向已锁定读页，写地址均避开该页。 |
| 每颗 x16 器件 | 应用就绪后各接受 1,600 条 WRITE、1,760 条 READ、104 条 REF。BL8 对应每颗 12,800 个 16 位写样本和 14,080 个读样本。 |
| 两颗器件独立的 DQ 核对 | 按芯片、bank、行、列重建末次写值。28,160 个读样本均与同址末次写值相同，覆盖 15,360 个物理字和 20,480 个不同帧像素。重复预取的像素计入读样本。坏帧的右目第 3 行第 636–639 列留下 4 个被 DM 屏蔽的未知字，下一次写入覆盖，读回未知值为 0。 |

另在 ModelSim 中直接调用生产 RTL 的 `address` 和 `beats` 函数，以独立算式 `槽号 × 4 MiB + 行号 × 2,048 + 64 位字号 × 8` 检查六个帧槽的完整 640×480 地址空间。460,800 个有效 64 位字地址、5,760 个 64 拍及 2,880 个 32 拍尾突发均匹配，最后一个 64 位字的字节地址为 `0x14EFCF8`。这项穷举覆盖行号 0–479。上述 DQS 数据与物理刷新计数覆盖实际送入器件的行号 0–3。[完整 VGA 地址与原厂读回摘要见包内 verdict.txt](../pds_prj/reports/modelsim/native_frame_hub/native_clean.zip) · [物理 DQ 核对脚本](../pds_prj/diagnostics/check_frame_hub_dq.py)

### 同一激励下的最长服务时间

地址延迟从 UI 接受 AW 或 AR 的上升沿计数，到首拍或末拍数据到达为止。整行延迟从视频侧采到预取 ACK 算到第 640 个有效像素，包含跨时钟传输。下表记录这组冷启动、五对短帧中的最大观测值，通过判定仍逐像素执行。

| 观测量 | 行为帧存 | 原厂控制器、PHY 和双 x16 |
|---|---:|---:|
| AW 到首 / 末写数据（UI 周期） | 1 / 21 | 232 / 247 |
| AR 到首 / 末读数据（UI 周期） | 2 / 22 | 209 / 224 |
| 预取 ACK 到整行末像素 | 15.651020 µs | 18.343481 µs |

ModelSim SE-64 10.6e 采用 1 ps 分辨率，原厂器件使用 `den4096Mb/sg25E/x16` 配置，200/500 µs 等待分别为 20,000/50,000 个周期。原厂模型在 1,515,359,983 ps 完成校准。工程 RTL 与测试台使用 `-vlog01compat -pedanticerrors -lint`，与单独编译的厂商文件均为 0 Errors、0 Warnings。原厂 IP 展开有 17 条受保护端口位宽警告，器件模型在校准前报告 92 条 WARNING，校准后 WARNING 为 0，器件全程 ERROR 为 0。行为模型展开及运行均无警告。[行为模型正例](../pds_prj/reports/modelsim/native_frame_hub/behavioral_clean.zip) · [原厂日志与输入指纹](../pds_prj/reports/modelsim/native_frame_hub/native_clean.zip)

### 故障注入与复跑

| 故障 | 首个可观测错误 | 退出码 |
|---|---|---:|
| 只在控制器返回端翻转首个左目读数据的 bit 0 | 原厂模型在 1,653,208,908 ps 的第 1 帧左目 `(0,0)` 报 `expected=86a5 got=86a4`。行为模型在同一像素报相同错误。 | 1 |
| 只在 RTL 临时副本中清除行号 bit 8 | 槽 0 第 256 行第 0 字首次映射回第 0 行，`expected=0080000 got=0000000`。 | 1 |
| 在内存中翻转日志重放的首个物理 DQ 读样本 | 芯片 0、bank 0、物理行 8192、列 0 的末次写为 `06a5`，重放读为 `06a4`。原日志再次原样重放通过。 | 1 |

DQ 重放前后存档的 SHA-256 一致。此次使用的板厂 `MES50HP_v2.rar` 的 SHA-256 为 `0d4dbec5da3a40d0cf1c4aea4e0516f9b052d3e65d3244f5003efbdd55a35a91`。[DQ 重放命令、输出和退出码](../pds_prj/reports/modelsim/native_frame_hub/dq_replay.txt)

在工程根目录运行以下 PowerShell 命令。两个模型的正常运行及原样 DQ 重放预期返回 0。三个故障选项预期返回 1。仿真入口将工具、编译、覆盖不足等异常单独以 2 返回。每次运行在 ASCII `%TEMP%` 目录建库，通过 `mklink /J` 引用工程，结束后先用 `cmd /c rmdir` 拆除联接。默认原厂包为工程根目录的 `MES50HP_v2.rar`，也可用 `--archive` 指定。[仿真入口](../pds_prj/diagnostics/run_frame_hub_native.py) · [原厂读位注入](../pds_prj/reports/modelsim/native_frame_hub/native_read_bit.zip) · [行地址注入](../pds_prj/reports/modelsim/native_frame_hub/behavioral_row_bit8.zip)

```powershell
$py = Join-Path $env:LOCALAPPDATA 'Python/pythoncore-3.14-64/python.exe'
$diag = 'pds_prj/diagnostics/run_frame_hub_native.py'
$dq = 'pds_prj/diagnostics/check_frame_hub_dq.py'
$trace = 'pds_prj/reports/modelsim/native_frame_hub/native_clean.zip'
& $py -B $diag --backend behavioral
& $py -B $diag --backend native
& $py -B $diag --backend behavioral --flip-read-bit
& $py -B $diag --backend native --flip-read-bit
& $py -B $diag --backend behavioral --mask-row-bit
& $py -B $dq $trace --flip-first-read
& $py -B $dq $trace
.\sim\run_all_tests.ps1
```

原有整机回归同轮实跑通过 7 个测试台及 4 个 Python 工具，`tb_full_system` 实跑 13 帧并覆盖 4 种视图、3 种融合。生产位流与 FDC 沿用原发布基线。持续 640×480 双目 60 fps 下的原厂器件模型长跑、实板 DDR 稳定性、KEY4 热复位恢复及千兆链路均未在本项测试中验收。[统一回归原始日志](../pds_prj/reports/modelsim/native_frame_hub/regression.zip) · [行为模型读位注入](../pds_prj/reports/modelsim/native_frame_hub/behavioral_read_bit.zip)

## 2026-11-22 KEY4 热复位首次 tRFC 的最小复现

ModelSim SE-64 10.6e 在两种规模上报出同一条 `tRFC maximum violation during No Op`。生产四 PLL 的原厂 BIST 夹具经等价的板级复位入口拉低 KEY4。另一组仿真只实例化一颗原厂 x16 DDR3，用理想的 400 MHz 差分时钟直接驱动器件引脚。两组均保留器件的严格时序检查。核心源码基线为 `3e6fce4`。板级输入为 K16、低有效的 `sys_rst_n`，产品顶层将它接到 DDR IP 的 `resetn`。[板级连接](../rtl/board/mes50hp_board_top.v) · [单颗器件测试台](../pds_prj/diagnostics/tb_key4_trfc.v)

| 观测点（绝对时间，ps） | 原生双 x16 / 第 0 颗 | 最小单 x16 |
|---|---:|---:|
| 复位前末次 REF，模型 `tm_refresh` | 1,524,755,541 | 701,786,250 |
| DDR 封装 RESET# 拉低 | 1,533,750,000 | 702,787,500 |
| DDR 封装 RESET# 首次释放 | 1,758,076,519 | 902,787,500 |
| 首条 tRFC 报错，`er_trfc_max` 从 0 变 1 | **1,758,076,769** | **902,788,750** |
| RESET# 释放到报错 | 250 | 1,250 |
| 从末次 REF 到报错 | 233,321,228 | 201,002,500 |

在原生夹具中，读返回出现在 1,533,704,695 ps，KEY4 在 1,533,706,428 ps 拉低，在 1,535,706,428 ps 释放。物理 RESET# 低电平持续 224.326519 µs，第 1 颗在 1,758,076,819 ps 报同一错误。夹具给第 1 颗时钟再串联 50 ps 延时。错误时两颗器件均处于第一段热复位释放后的首个有效时钟上升沿，CKE 为低，解码命令为 NOP。两份 1 ps VCD 使用原仿真的绝对时间，各保留首错前后 25 ns。可观察 `rst_n`、`cke`、`cmd_pins`、`ck0/1`、`last_ref0/1` 及 `latched0/1`，单颗夹具使用下标 0。[双颗首错波形](../pds_prj/reports/modelsim/key4_trfc/native_first.vcd) · [单颗首错波形](../pds_prj/reports/modelsim/key4_trfc/minimal_warm.vcd) · [双颗原始编译与运行日志](../pds_prj/reports/modelsim/key4_trfc/native_first.zip)

### 对照与已排除的原因

| 单颗引脚激励 | 实测结果 | 退出码 |
|---|---|---:|
| 冷初始化完成，发一条 REF，约 1 µs 后拉低 RESET# 200 µs | 释放时仍保存旧 REF 时间。首个上升沿出现一条模型 ERROR。 | 1 |
| 只将上述 REF 换为 NOP，相同的 RESET#、CKE、时钟及观察终点 | 全程 REF 计数为 0，刷新时间和错误锁存器均为 X，窗口内没有模型 ERROR。 | 0 |
| 同样先发一条 REF，保持正常运行，每 7.8 µs 刷新，到同一仿真终点 | 共 27 条 REF，锁存器保持 0，模型无 ERROR。 | 0 |

两组热复位用例的单颗激励只相差一条命令。原厂器件的 `cmd_task` 在接受 REF 时清零 `er_trfc_max` 并写入 `tm_refresh`。`reset_task` 重置初始化和自刷新状态，两项刷新历史跨 RESET# 保留。`cmd_task` 在判断 CKE 之前用当前时间减去旧 REF 时间，超过 `TRFC_MAX=70,200,000 ps` 即报错并锁存。该模型还定义了独立的刷新恢复下限 `TRFC_MIN=260,000 ps`。单颗激励在冷启动使用完整 200/500 µs 等待，依次执行 MR2、MR3、MR1、MR0 和 ZQCL，并检查器件初始化与 DLL 锁定。[热复位日志](../pds_prj/reports/modelsim/key4_trfc/minimal_warm.log) · [去掉唯一 REF 的对照](../pds_prj/reports/modelsim/key4_trfc/minimal_no-prior-ref.log) · [连续刷新对照](../pds_prj/reports/modelsim/key4_trfc/minimal_cold.log)

由单颗复现可排除共享 PHY PLL、第二颗器件的时钟偏移、AXI 读写、DQS 写突发、视频负载及缩短初始化等待是这条模型消息的必要条件。原生读中断时，第 0 颗在 RESET# 置位和释放处的两个 DQS 写等待掩码也均为零。实板按键抖动、跨温压恢复、在途写事务完整性及外部 DDR3 的实际热复位行为仍待板测。既有的写中断 DQS 告警单独保留。

原生第二轮校准和读回也已跑完。BIST 记录 145 次写地址接受、133 拍读返回，133 拍均为已知值。独立记分板核对了冷、热两轮分别 58 和 61 个不同地址，其中 58 个同址换了数据图样。每颗器件再初始化后各记录 16 次 REF，最大相邻间隔为 67.283784 µs。严格入口因两条 tRFC 模型错误返回 1。原生工程和板厂文件编译均为 0 Errors、0 Warnings，双颗原生运行另有 17 条 ModelSim 工具警告及 184 条器件 WARNING，原文保存在日志包内。

### 复跑与查看波形

在项目根目录用 PowerShell 执行。入口从本机 `MES50HP_v2.rar` 读取板厂模型，选项为 `den4096Mb/sg25E/x16`。单颗模型和测试台两次编译均为 0 Errors、0 Warnings。每次重放写入新的输出目录。两条热复位命令预期返回 1，两个对照预期返回 0。单颗入口用退出码 2 标识复现条件、波形或工具出错。

```powershell
$py = Join-Path $env:LOCALAPPDATA 'Python/pythoncore-3.14-64/python.exe'
$out = Join-Path $env:TEMP ('key4-replay-' + [guid]::NewGuid().ToString('N'))
& $py -B pds_prj/diagnostics/run_key4_trfc.py --case warm --out $out
$LASTEXITCODE
& $py -B pds_prj/diagnostics/run_key4_trfc.py --case no-prior-ref --out $out
$LASTEXITCODE
& $py -B pds_prj/diagnostics/run_key4_trfc.py --case cold --out $out
$LASTEXITCODE
& $py -B pds_prj/diagnostics/run_vendor_ddr_sim.py --warm-reset read --trfc-wave (Join-Path $out 'native_first.vcd')
$LASTEXITCODE
& 'C:/Library/modelsim/win64/vcd2wlf.exe' (Join-Path $out 'native_first.vcd') (Join-Path $out 'native_first.wlf')
& 'C:/Library/modelsim/win64/vsim.exe' -view (Join-Path $out 'native_first.wlf')
```

原始模型 `ddr3.v` 的 SHA-256 为 `55cc64087412dde7e628be6132d6f41252343f6f5b394defe8d0e73df76a354d`，参数文件为 `e93d207748abaff5406e6243d34c6b1696dc1f6a1716cca7f9a256146376ab6e`。波形提取器逐颗核对日志报错时间、错误锁存上升沿、CKE、刷新门限及窗口两侧的时钟。[单颗复跑入口](../pds_prj/diagnostics/run_key4_trfc.py) · [首错波形校验](../pds_prj/diagnostics/trfc_wave.py)

两份交付 VCD 均经 `vcd2wlf` 转换，再由 ModelSim 的 `examine -time` 只读回查。双颗和单颗的第 0 颗在首错前 1 ps 均读到 0，报错当刻均读到 1。双颗中的第 1 颗在首错后 49 ps 仍为 0，下一皮秒变为 1。单独把日志副本里的首错时间推迟 1 ps，校验器拒绝了该日志与原波形的组合。[逐点回读记录](../pds_prj/reports/modelsim/key4_trfc/wave_readback.log)

## 2026-11-22 第一版后的收包统计、生产尺寸压力和 KEY4 热复位

本轮以 `v0.1.0` 提交 `4fc9b6e` 为硬件基线，使用 ModelSim SE-64 10.6e。发布位流的 SHA-256 仍为 `bd65d5b9aeda226c3af8b62c09dc9b702ec348092d4a344d46651020a469851b`。板级时序状态沿用该位流的 `timing_met=false`。本机连接设备中，对 PDS 随附 FTDI 驱动 VID 及 Pango JTAG 名称的匹配数为 0。以下数值来自仿真或 PC 回环。[测试输入指纹与结果](../pds_prj/reports/modelsim/offline_bringup/summary.json) · [原生运行日志](../pds_prj/reports/modelsim/offline_bringup/evidence.zip)

### UDP 6102 接收统计

在 `127.0.0.1:6102` 通过正式 CLI 收包。默认发送帧号步长为 2，单帧应收 960 个半行。已完整交付帧 100、104、108、110，整帧跳过 102。帧 106 只交付一个半行。另发送两份重复包，其中一份在整帧重组完成后到达。

| 观测量 | 期望 | 实收统计 |
|---|---:|---:|
| 完整帧 / 缺失整帧 / 残帧 | 4 / 1 / 1 | 4 / 1 / 1 |
| 唯一半行 / 缺失半行 / 重复包 | 3,841 / 1,919 / 2 | 3,841 / 1,919 / 2 |
| 乱序窗口外的迟到包 / 起止截断缺片 | 0 / 0 | 0 / 0 |

旧接收器单独漏掉帧 102 时 `dropped=0`。新回归另覆盖跨帧乱序、16 位回绕、起止残帧和重复结算。无报文的限时运行返回非零。应用只能对持续发送的两个已知帧号之间推断整帧缺失。限时测量的首尾残帧另列，接收端也无法由包计数发现 FPGA 重复输出了旧画面。[现场统计方法和字段](../scripts/README.md) · [回环用例](../sim/check_host_loopback.py)

### 生产分辨率下的 DDR 服务停顿

`tb_production_stress` 通过两套 SCCB 从机驱动双路 640×480 RGB565。每路 48 MHz 标称 PCLK，每行 1,600 个字节时钟，每帧 800,000 个字节时钟，两路 PCLK 错开 1.25 ns。HDMI 使用生产 1,312×624 总时序，DP 和隔帧网传均开启。缩短了初始化、去抖和启动跳帧等待。原有端到端回归继续覆盖首笔 NACK、四种视图与三种融合。

首个有效双目帧已经入库后，在全景第 220 行、第 64 列对应的下一 DDR UI 下降沿开始注入。通过行为帧存同时停住原生读写地址握手、写数据接收和读数据返回，UI 为 100 MHz。三幅 HDMI 全景共采样 1,474,560 个像素。两幅 UDP 图像共 1,920 个半行包，逐包核对物理 RGMII 双沿、帧号、半行序、FCS 及其与物理 HDMI 像素的 RGB565 对应关系。缓存失配计数只统计映射坐标有效而所需源行尚不可读的采样。

| 单次停顿 | 左 / 右采集溢出 | 拒绝的双目帧对 | 左 / 右缓存未命中像素 | 严格结果 |
|---|---:|---:|---:|---|
| 0 µs | 0 / 0 | 0 | 0 / 0 | PASS |
| 108.10 µs | 0 / 0 | 0 | 0 / 0 | PASS |
| 108.11 µs | 0 / 1 | 1 | 0 / 0 | FAIL |
| 284.25 µs | 1 / 1 | 1 | 0 / 0 | FAIL |
| 284.26 µs | 1 / 1 | 1 | 1 / 0 | FAIL |
| 400.00 µs | 1 / 1 | 1 | 5,592 / 5,529 | FAIL |

共归档 51 个独立压力点。上述两个切换点均在相邻的 10 ns UI 周期复跑。开始停顿时，左右采集 FIFO 水位分别为 1 和 22 个 64 位字。108.11 µs 用例中，右 FIFO 的溢出标记在开始后第 10,848 个 UI 周期出现，服务恢复到数据真正出队还有延迟。该用例的 1,920 个 UDP 包仍完整，错误由采集侧帧对拒绝检查检出。

另以 1,000 UI 周期即 10 µs 为一周期，从同一位置重复暂停。每周期停 844 拍时三对帧均发布，左右缓存均命中。停 845 拍时两路采集仍无溢出，但分别出现 115,207、117,780 个预取未命中。停 880 拍时采集仍未溢出，881 拍时两侧各溢出 3 次。周期性停 800 拍的实测原生读写合计为 147.622 MB/s，停 850 拍时仍有 147.616 MB/s，但已错过显示行期限。吞吐量按实际 32 字节传输拍及测量区间计算。这些边界适用于所列图样、注入位置和模型仲裁，实板 DDR 服务时延仍需测量。[全部压力点逐项数据](../pds_prj/reports/modelsim/offline_bringup/stress.csv) · [生产尺寸测试台](../sim/tb_production_stress.v)

### KEY4 在原生读写期间触发

在板厂双 x16 模型上运行生产四 PLL 及原厂五 PLL 对照。先校准并读回数据，再于一次有效读返回或写地址接受后的 1.733 ns 断言板级复位，保持 2 µs。沿用真实 200/500 µs 等待，二次校准后才切换新数据图样。独立检查器从原生地址、长度、写选通、读数据及 RLAST 重建按地址的参考内容，另从两颗器件的外部引脚解码 RESET、CKE、MRS、ZQ 和 REF 命令。原厂 BIST 与存储模型的告警检查均参与判定。

| 工程 / 复位时机 | 冷 / 热读回的不同地址数 | 同址新图样核对 | 原厂模型 ERROR | 严格退出码 |
|---|---:|---:|---|---:|
| 四 PLL / 读返回 | 58 / 61 | 58 | 2 次 tRFC | 1 |
| 四 PLL / 写地址接受 | 61 / 61 | 61 | 2 次 tRFC，8 次 DQS/DQS_N 边沿 | 1 |
| 板厂五 PLL / 写地址接受 | 61 / 61 | 61 | 2 次 tRFC | 1 |

每个地址对应一个 256 位原生数据拍。四 PLL 两组均在最终 RESET 释放后约 500.468 µs 观察到 CKE 拉高，ZQ 到首个 REF 为 8.927136 µs。两颗器件各记录 16 个 REF，最大相邻间隔为 67.283784 µs，模型选择的上限为 70.200 µs。三组在首次校准前、后各有 92 条原厂存储模型 WARNING，完整原文随日志归档。

四 PLL 写中断时，两颗模型在第一段 RESET 的置位和释放处均保留 `check_write_dqs_low=0000000300000003`，CKE 为低。释放后约 1.5 ns，各颗器件的等待标志清零并报告 DQS/DQS_N 缺沿。读中断对照在相同位置的等待标志为零。板厂写对照的低沿等待标志也为零。三组的 `tm_refresh` 均跨越第一段 RESET，释放后仍记着复位前的刷新时间。离线已定位这些模型消息的触发状态。KEY4 的实物恢复和运行中写事务的电气表现仍待验。[独立读回及引脚检查器](../pds_prj/diagnostics/check_warm_reset.py) · [原厂模型测试入口](../pds_prj/diagnostics/run_vendor_ddr_sim.py)

### 实跑命令与反空测

在工程根目录执行。原厂 DDR 专项使用本机 `MES50HP_v2.rar`。日志包按 `application`、`stress`、`warm` 保留运行输出及各测试的失败原因。

```powershell
.\sim\run_all_tests.ps1
python -B sim/check_host_loopback.py
.\sim\run_all_tests.ps1 -Test tb_production_stress -StallCycles 10810
.\sim\run_all_tests.ps1 -Test tb_production_stress -StallCycles 10811
.\sim\run_all_tests.ps1 -Test tb_production_stress -StallCycles 844 -StallPeriod 1000
.\sim\run_all_tests.ps1 -Test tb_production_stress -StallCycles 845 -StallPeriod 1000
.\sim\run_all_tests.ps1 -Test tb_warp_bilinear -Fault warp
.\sim\run_all_tests.ps1 -Test tb_dp_color_blend -Fault blend
python -B pds_prj/diagnostics/run_vendor_ddr_sim.py --warm-reset read
python -B pds_prj/diagnostics/run_vendor_ddr_sim.py --warm-reset write
python -B pds_prj/diagnostics/run_vendor_ddr_sim.py --oem --warm-reset write
```

标准回归的两个项目库均严格编译为 0 Errors、0 Warnings，七个测试台与四个 Python 工具通过。warp 注入在首像素报 8 LSB 偏差，blend 注入报 36 像素宽鬼影，两个入口均返回 1。另在只读日志副本翻转一个热复位后的读回数据位，检查器在原生地址 `0x808` 报错。延后一个 REF 后检出 70,500,241 ps 的刷新间隔，两次返回 1。对归档中的 `warm/board_read/vendor_run.log` 运行 `python -B pds_prj/diagnostics/check_warm_reset.py <日志路径> read` 可复查独立判据，附加 `--fault readback` 或 `--fault refresh-gap` 可重放这两次注入。

## 2026-11-22 整板 DDR 双角收敛

PDS 2021.4-SP1.2 完整版 build 96435 在 MES50HP、PGL50H-6 FBG484 上完成 800 Mbit/s DDR3 整板的综合、映射、布局布线和双角 STA。正式 `-Scope board` 布线库的 SHA-256 为 `4d5bdebd8f61e398fd1f521c70ba2082376253b66552d996aa02ffa629d68c26`。两个工艺角的片内 setup、hold、recovery、removal 失败端点均为 0。五个 RGMII 输出在 MAC 端 ±0.500 ns 预算下有违例，整板状态为 `Some Constraints Violated.`。[正式 PDS 工程](../pds_prj/mes50hp_stitch.pds) · [97 个输入文件的离线 PDS 工程包](../pds_prj/reports/v0.1.0/mes50hp_pds_project.zip) · [正式入口原始报告](../pds_prj/reports/v0.1.0/production/pds_reports.zip)

| PDS 检查，ns | 慢角 | 快角 |
|---|---:|---:|
| 除 RGMII 外的最差 setup / hold | +0.066 / +0.146 | +1.180 / +0.104 |
| 全板最差 recovery / removal | +0.109 / +0.088 | +0.122 / +0.325 |
| 含 RGMII 的全局最差 setup / hold | −0.394 / −0.405 | −0.255 / −0.232 |

该布局使用 16,340 LUT、15,332 FF、60.5 个 DRM18K、43.5 个 APM、4 个 PLL 和 156 个 I/O。156 个球位及电气属性与原理图引脚表一致，区域 2 使用共享 PLL 的专用 `CLKOUT0_WL → IOCKGATE` 布线。八个 DDC 的 160 项检查最小裕量 +0.088 ns，32 个 ISERDES 的 128 项检查最小裕量 +2.472 ns。10 组 Gray 指针共 94 位，慢角最大点到点延时和组内偏差分别为 1.341、0.778 ns，快角为 0.862、0.494 ns。两角各 15,207 个端点通过最小脉宽检查。[正式整板摘要](../pds_prj/reports/v0.1.0/production/summary.json) · [DDR 硬端点](../pds_prj/reports/v0.1.0/production/phy_resets/summary.json) · [Gray 路径](../pds_prj/reports/v0.1.0/production/gray_summary.json)

整板 ADS 推断的左右目 32 行缓存各含 4 个奇偶 Bank，每个 Bank 的 5 页均为 1024×16，各占 1 块 DRM18K，双目共 40 块。DP 的 128×240×2 bit 有效回溯表映射为 4 块 16K×1 DRM18K，`cell_energy`、`seam`、`upper` 各占 1 块 DRM9K。`cost` 和 `cost_1` 在正式整板中各用 72 个 `GTP_RAM32X1DP`，在全核心探针中各用 1 块 DRM9K。原始综合报告逐页列出了存储器名称、形状与原语。[整板综合与 RAM 明细](../pds_prj/reports/v0.1.0/production/pds_reports.zip) · [全核心 RAM 明细摘要](../pds_prj/reports/core_pnr/ddr_phase21/summary.json)

两颗 DDR PLL 的实际相位码为 21。原厂模型在三次重启后分别测量三区 400 MHz I/O 时钟、100 MHz UI 和门控时钟，15 次相对参考配置均为 +521 ps。FDC 三个边沿均根据物理相位及各自周期核对。DQS 复位由 50 MHz 参考下降沿释放，训练复位仍由原有 100 MHz 门控时钟下降沿释放。四个校准状态寄存器集中放置。八条 DDC 复位分支在映射时固定两端，原生 RCF 固定中间走线。PDS 从正式布线库回读的每个开关节点及顺序均与 RCF 一致。根据实际关钟网络、复位到达时间和原语恢复要求，首个重启沿的最小保守裕量为慢角 +17.455、快角 +18.224 ns。[八条原生布线回读](../pds_prj/reports/v0.1.0/production/ddr_routes.zip) · [首次时钟边沿逐项裕量](../pds_prj/reports/v0.1.0/production/phy_resets/restart.csv)

仅选用原端点曾出现的完整走线也能通过内部检查，但慢角最小 removal 恰为 0 ps。交付配置将它提高到 +88 ps。以遗漏接收端定位和无效交换节点作反向检查，PDS 分别报 `RouteConstraintEditor-2004` 和 `Adm-0017`。另对实际映射网表的副本翻转关钟逻辑真值或 KEY4 极性，检查器分别检出关钟 OR 错误和外部复位极性错误。[两种布线、反向检查和原始日志](../pds_prj/reports/board/ddr_routed/route_trials.zip)

### 正式整板的 52 位高速 I/O

下表从同一份布线库的 228 项原生逐位路径取最小值。每个角各报 setup 与 hold，RGMII 还分别核对 TXC 上升、下降沿。52 位均命中约束，188 项通过，40 项负裕量全在五位 RGMII 输出。[逐位路径](../pds_prj/reports/v0.1.0/production/highspeed_io/io_paths.csv) · [52 位收发窗口](../pds_prj/reports/v0.1.0/production/highspeed_io/io_bits.csv)

| 接口 | 位数 / 检查数 | 慢角 setup / hold，ns | 快角 setup / hold，ns |
|---|---:|---:|---:|
| OV5640 左目 DVP | 10 / 40 | +1.916 / +0.883 | +1.180 / +2.584 |
| OV5640 右目 DVP | 10 / 40 | +2.389 / +0.146 | +1.596 / +2.054 |
| MS7210 视频输出 | 27 / 108 | +6.540 / +9.501 | +7.412 / +9.289 |
| RTL8211E-VB 网口 1 | 5 / 40 | −0.394 / −0.405 | −0.255 / −0.232 |

OV5640 手册未给出这 20 位相对 PCLK 的 tCO 上、下限，−5.000 至 +9.000 ns 是 FPGA 端验收预算。两路摄像头和扩展线须分别测量，右目慢角仅剩 +0.146 ns 保持裕量。MS7210 采用手册的 0.879 ns 建立、0.220 ns 保持，PCB 上视频线相对转发 PCLK 的偏斜待测。网口 1 原理图上，R78 将 RTL8211E 的 TXDLY 上拉，实装 strap、内部延时和 TXC 相对五根信号的偏斜待板测。99 个缺少外部 I/O 延时的端口另有逐球清单，其中 71 个属于 DDR，28 个属于复位、控制、按键、LED 等。该清单与上述 52 位没有交集。[缺外部延时端口](../pds_prj/reports/v0.1.0/production/unconstrained_ports.csv) · [原理图逐脚核对](../pds_prj/reports/schematic_pins.csv)

在本机两个版本的 PDS 中，固定 G16/F17、LVCMOS33、共用发送时钟和 MAC 端 ±0.500 ns 后，穷举每脚十种合法电气配置，仅计这对输出缓冲的早晚延时，最坏裕量最高也只有 **−88.25 ps**。固定相位平移无法消除此界。原生 STA 的剩余问题是同一器件跨引脚的早晚延时相关性，需厂商时序模型支持。实物端另需测量发射偏斜并读回 PHY 模式。[双版本电气上界](../pds_prj/reports/io/full_2021/pad_transitions/source_skew_bounds.csv) · [最佳组合的独立重建](../pds_prj/reports/io/full_2021/pad_transitions/replay_best.zip)

### RGMII 封装球位、复位和整板对照

MES50HP 核心板原理图第 3 页显示，Bank 0 的 VCCIO_0 经 L1 接 A3V3，通向 ADJ 和 HSST_1V2 的 L2、L3 标为 NC。底板第 3 页显示，网口 1 的 R78、R79 均为 4.7 kΩ 上拉至 PHY_AVDD33，分别接 U134 的 16 脚 RXD1/TXDLY 和 14 脚 RXD0/SELRGV。随板 RTL8211E-VB Rev. 1.6 手册第 18、20、25 页给出相应配置，第 74 页表 65 给出发送端 ±0.500 ns。板厂资料包共 2,506 个条目，`3_Hardware` 内七份文件均为 PDF。按图设计，PHY 在复位时选择 3.3 V RGMII 和约 2 ns 内部 TXC 延时。实板的装配、复位采样及六根信号的传播偏斜待测。用本次正式 PDS 放置报告重新核对 156 个球位，所得逐球 CSV 与原理图链表逐字节相同。[MES50HP 板厂资料包](https://pan.baidu.com/s/1W5owptqSzWDB-syMqK98sg?pwd=oq69) · [图纸局部、资料包目录核查和逐球复核日志](../pds_prj/reports/io/source_pins/pin_checks.zip)

逐位检查器增加了两个读数，从每条原生详细路径读取数据球位及参考时钟球位，并检验参考脚的实际转换方向。左右 DVP 的 PCLK 分别为 T12、W6，HDMI PCLK 为 M22，RGMII TXC 为 G16。正式整板、全核心和两种 I/O 专项的四份存档各核对 228 项，原始数值逐项一致。另用本机 PDS 2022.2-SP1-Lite 从源码分别重跑生产和零参考专项，两次均为 52/52 位命中、188/228 项通过，入口均返回 2。对复制的原始路径分别注入五种球位错误和一次右目 PCLK 物理边沿翻转，六次全部被检出。[逐路径数据脚与时钟脚](../pds_prj/reports/v0.1.0/production/highspeed_io/io_paths.csv) · [两次专项原生报告与六项故障记录](../pds_prj/reports/io/source_pins/pin_checks.zip)

从交付工程 ZIP 核对 97 个输入的 SHA-256 后，在空目录重跑正式 `board` 和 `core_pnr` 入口。两次各自的 228 条详细路径与对应存档逐字节一致，均返回 2。整板还复现了 160 条 DDC、128 条 ISERDES 检查、八条 DDC 布线和两角各 94 位 Gray 指针的延时。新生成的工程位流仍为 2,101,696 字节，与存档仅有两个字节不同，偏移 0x65、0x68 均位于文件头的生成时间字段，其余字节全部相同。`timing_met` 为 `false`。本轮另从正式源码重跑 warp 和 blend 故障注入及正常应用回归，退出码依次为 1、1、0。[整板、核心和位流逐字节对照，包内 formal_rebuild](../pds_prj/reports/io/source_pins/pin_checks.zip) · [模型回归与故障日志，包内 application](../pds_prj/reports/io/source_pins/txc_trials.zip)

99 是整板 `Timing-4086/4087` 诊断涉及的唯一端口数。两版的 `report_timing -help` 及已注册的 Tcl 命令均未列出全设计未约束内部路径计数。在正式整板与全核心布线库上分别执行 `report_timing -report_exception TRUE`，返回的报告也未列出这个总数。因此全设计未约束内部路径总数记为**工具未提供**。[两版命令帮助、调用和原始报告，包内 native_coverage](../pds_prj/reports/io/source_pins/pin_checks.zip)

下表各候选均由完整版 PDS 从完整工程重新综合、布局布线。RGMII 五个数据与控制输出仍以 G16 为 0° 参考，使用原生产 FDC。复位观测在 125 MHz 上升沿后 1.750 ns 置位，分别计数最初 20 ns 和进入稳定复位后的 12 个时钟周期。表内裕量只取 RGMII。[15 次布局的 600 条原生路径、整板报告与 ModelSim 日志](../pds_prj/reports/io/source_pins/txc_trials.zip)

| 整板 TXC 实现 | 慢角 setup / hold，ns | 快角 setup / hold，ns | RGMII 通过项 | 复位两段内的 TXC 上升沿数 |
|---|---:|---:|---:|---:|
| 正式六路 ODDR | −0.394 / −0.405 | −0.255 / −0.232 | 0/40 | 0 / 0 |
| 共享 CLKBUFG 直接转发 | −0.375 / −0.380 | −0.196 / −0.201 | 0/40 | 2 / 12 |
| 共享 CLKBUFGCE，低电平停钟 | −0.375 / −0.380 | −0.196 / −0.201 | 0/40 | 1 / 0 |
| 异步清零使能、下降沿允许转发 | +1.041 / −2.312 | +0.750 / −1.506 | 20/40 | 0 / 0 |

对共享 CLKBUFG 直出，先实跑十种统一驱动电流和边沿速率，按球位组合出 500 个时钟脚、数据脚配置。额外独立布线一组混合配置和一组最佳配置，80 项预测与 PDS 原生裕量的最大差值为 0 ps。该版 PDS 的最佳组合取 G16 为 8 mA SLOW，F17 为 12 mA SLOW，D17、C18 为 16 mA FAST，A18、B18 为 12 mA FAST。整板复现专项的四个最差值，复位稳定期间仍连续发钟。CLKBUFGCE 方案另在 DDR DQ1 的 RST_TRAINING_N 增加一处慢角 recovery −0.057 ns。异步清零方案在 16 个复位相位、24,008 个采样点与正式 TXC 波形一致，整板却新增两个片内慢角 setup 失败端点，最差 −0.026 ns。这三种候选均通过六包 UDP 数据和 FCS 校验。正式工程与交付位流继续使用六路 ODDR。[逐个候选的裕量和布线库指纹](../pds_prj/reports/io/source_pins/summary.json)

PDS 的 I/O 数据表显示 TXD 总线偏斜为慢角 0.000 ns、快角 0.027 ns，其比较对象为 TXD[3:0] 相对 TXD[0]。另在生产约束之后为 G16 与每根数据脚增加上下沿 `set_max_skew`，从两版 PDS 的 `rtr.db` 读取每一对实际到达路径。两版均列出每角 10 个约束行，其中 G16 与任一数据球的成对比较均为 0。把限值从 0.500 收紧到 0.010 ns 后，每项裕量均减少 0.490 ns，比较球位不变。拆成五个独立工程并给 G16 增加观测路径后，两角均能找到 G16 与每根数据脚的比较，报告也包含数据脚与自身的比较，以及与 TXC 实际翻转方向不同的路径。G16/D17 单独从交付包重建，两角共 16 条明细逐项复现。正式 40 项判定采用球位、物理边沿及外部延时均已核实的 `set_output_delay` 详细路径。[12 组原生偏斜对照、376 条成对路径和数据表摘录](../pds_prj/reports/io/source_pins/skew_reports.zip)

在工程根目录执行以下命令，从交付包另行重建。三次均返回 2。最佳电气组合和整板门控候选分别复现 40 条 RGMII 路径的到达时间、要求时间和裕量，门控候选还复现全部 132 行整板时钟对统计。[独立布线结果与原生日志，包内 portable_rebuild](../pds_prj/reports/io/source_pins/txc_trials.zip)

```powershell
$python = Join-Path $env:LOCALAPPDATA 'Python/pythoncore-3.14-64/python.exe'
$full = 'C:/Library/PDS_2021.4-SP1.2-win64/PDS_2021.4-SP1.2-win64/PDS_2021.4-SP1.2/bin'
$proof = '.\pds_prj\reports\io\source_pins'
$boardZip = '.\pds_prj\reports\board\ddr_routed\mes50hp_pds_project.zip'
& $python -B "$proof/replay_case.py" "$proof/skew_reports.zip" single_1 $full
& $python -B "$proof/replay_case.py" "$proof/txc_trials.zip" winner $full
& $python -B "$proof/replay_case.py" "$proof/txc_trials.zip" board_gated $full --board-inputs $boardZip
```

### 全核心、正式位流与独立重建

全核心探针保留两路采集、完整拼接流水线、MS7210 初始化及 DDR UI 寄存收发逻辑。PDS 2022.2-SP1-Lite 使用 12,179 LUT、11,357 FF、59.5 DRM18K、43.5 APM、4 PLL、88 I/O。除 RGMII 外，慢角最差 setup / hold 为 +0.313 / +0.049 ns，快角为 +0.405 / +0.033 ns。五组异步时钟均出现在原生 STA 中，15 个声明时钟均命中。`clk_eth_tx90` 是保留的 PLL 输出。同沿发送器使用 0° 输出，因而该备用时钟没有捕获端点。[全核心时序和资源](../pds_prj/reports/core_pnr/ddr_phase21/summary.json) · [全核心逐位 I/O](../pds_prj/reports/core_pnr/ddr_phase21/highspeed_io/io_paths.csv)

完整版 PDS 从正式 `-Scope board` 的已核验布线库直接生成工程位流，2,101,696 字节，SHA-256 为 `bd65d5b9aeda226c3af8b62c09dc9b702ec348092d4a344d46651020a469851b`，元数据记录 `timing_met=false`。板厂原版五 PLL 对照使用 16,298 LUT、15,277 FF，慢角 recovery / removal 为 −5.099 / −4.321 ns，快角为 −3.242 / −2.590 ns。[正式工程位流](../pds_prj/reports/v0.1.0/production/engineering/mes50hp_board_top.sbit) · [生成日志和库指纹](../pds_prj/reports/v0.1.0/production/engineering/bitstream.json) · [五 PLL 原生摘要](../pds_prj/reports/board/oem_5pll/summary.json)

另在空的 ASCII 临时目录解出交付 ZIP，逐一验证 97 个输入的 SHA-256，其中包括 57 个加密 IP 文件。以相同工程入口从编译开始独立布局布线，所得库 SHA-256 为 `d354790ea9277c7674f2919338082527c634da9e1b2421e1c64fc3950474f585`。与正式入口相比，132 行双角时钟对统计均相同，160 行 DDC、128 行 ISERDES 逐路径 CSV 逐字节相同，八条复位走线的开关序列逐条相同。另三份独立布线也复现全部 132 行统计。工程 ZIP 的 SHA-256 为 `54da59116ec1aa1032aef1494b4baab68731b903d4c88df7ec0f2c78afb3f909`。[独立复跑统计](../pds_prj/reports/board/ddr_routed/reproduction.json) · [各次 PDS 日志、两角时序报告及端点查询](../pds_prj/reports/board/ddr_routed/reproduction.zip)

### 实跑命令与验收状态

以下命令在工程根目录执行。`clocks`、`pins`、`strip`、`dp` 均返回 0，原生状态为 `All Constraints Met.`。`io`、`io -IoZeroReference`、`core_pnr`、`board`、`board -OemDdrReference` 均返回 2。正式整板和全核心剩余负裕量全部来自 RGMII，原厂五 PLL 对照另有上述复位违例。正式整板的 99 个缺外部延时端口中有 52 个缺输入延时、90 个缺输出延时，其中 43 个两者都缺。[全部九次入口的原始日志和退出码](../pds_prj/reports/board/ddr_routed/reproduction.zip)

```powershell
$python = Join-Path $env:LOCALAPPDATA 'Python/pythoncore-3.14-64/python.exe'
foreach ($scope in @('clocks','pins','strip','dp','io','core_pnr','board')) {
    .\pds_prj\run_implementation.ps1 -Scope $scope -Python $python
}
.\pds_prj\run_implementation.ps1 -Scope io -IoZeroReference -Python $python
.\pds_prj\run_implementation.ps1 -Scope board -OemDdrReference -Python $python
.\sim\run_all_tests.ps1 -Python $python -Test tb_warp_bilinear -Fault warp
.\sim\run_all_tests.ps1 -Python $python -Test tb_dp_color_blend -Fault blend
.\sim\run_all_tests.ps1 -Python $python
& $python -B .\pds_prj\diagnostics\run_vendor_ddr_sim.py --exercise-dll-freeze
& $python -B .\pds_prj\diagnostics\run_vendor_ddr_sim.py --fault early-ca1
& $python -B .\pds_prj\diagnostics\run_vendor_ddr_sim.py --fault early-ioclk
$replay = Join-Path $env:TEMP ('mes50hp_models_' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath .\pds_prj\reports\board\ddr_routed\modelsim.zip -DestinationPath $replay
& $python -B (Join-Path $replay 'replay\cold.py')
& $python -B (Join-Path $replay 'replay\warm.py')
```

正式源码的两次应用故障注入分别以首像素 8 LSB 偏差、36 像素重影触发 `FAIL`，入口均返回 1。恢复后六个测试台和四个 Python 工具全部通过，返回 0。两套工程 RTL 库严格编译均为 0 Errors、0 Warnings。warp 比对 24,192 像素，最大误差 0 LSB。DP 接缝最大灰阶跳变为 0，重影像素为 0，固定 alpha 对照为 1,536。UDP 的 6 个 1,032 B 负载全部通过 FCS 检查。全系统连续运行 13 帧，覆盖 4 视图与 3 融合，导出 5 张 PNG。结束后检查到临时仿真库和 transcript 已清理。[故障注入及完整应用回归日志](../pds_prj/reports/board/ddr_routed/modelsim.zip)

原厂完整 DDR 模型采用 200/500 µs 标称等待。正式源码冷启动通过，69 个写地址、34 拍读数据全部已知。校准后 DLL 冻结两拍生效，异步清除通过。单独提前释放 CA1 和提前产生 I/O 时钟沿的注入分别在 22.261508 µs 和仅 1.000 ns 的时钟间隔被检出，均返回 1。原厂模型冷启动另记录 17 条展开警告及 92 条校准前写均衡警告，正常数据传输期间存储模型告警和错误均为 0。[原厂模型判定与指纹](../pds_prj/reports/board/ddr_routed/model_summary.json) · [原始 ModelSim 日志](../pds_prj/reports/board/ddr_routed/modelsim.zip)

**KEY4 热复位仍未通过严格验收。** 八个本地复位脚与三个 I/O 时钟区域的 24 组观测均显示复位置位时门控有效、三区时钟为零，距离上一实际时钟沿 52.488 ns。复位前后两轮 BIST 各完成 69 个写地址、34 拍已知读数据。第二轮初始化期间，两个原厂 x16 模型分别于 1,756,936,785 ps 和 1,756,936,835 ps 报 `tRFC maximum violation during No Op`，严格入口返回 1。原版五 PLL 对照同样在第二次初始化报错。当前仅确认冷启动与测试流量，运行中复位后的 DDR 协议和实板恢复仍待验收。[正式源码热复位的 24 组观测、错误和两轮 BIST](../pds_prj/reports/board/ddr_routed/modelsim.zip) · [两颗原厂模型的刷新计时及对照记录](../pds_prj/reports/board/ddr_reset/clock_trials/model_summary.json)

## 2026-11-22 MES50HP 整板基线与对照

本节记录采用相位码 16 的早期整板及后续对照。`reports/board/pds_reports.zip` 和对应的工程位流保留当时的运行结果。复跑本节的时钟、布局和热复位对照时，先将当时的输入恢复到新的临时目录。当前交付的工程和实测裕量见本报告首节。[基线源码与恢复脚本](../pds_prj/reports/board/ddr_reset/placement_trials/previous_source.zip)

**156 个球位已与原理图逐一核对。** PDS 在 PGL50H-6、FBG484 上完成了 800 Mbit/s DDR3 整板的综合、映射、布局布线、多角 STA 和工程位流生成。整板的内部 setup/hold 和全部 removal 通过。剩余负裕量位于 RGMII 的五个发送端口，以及八个 DDR DDC 的 DQS 复位 recovery。最终状态为 `Some Constraints Violated.`，时序签核与实板验收待完成。[板级工程](../pds_prj/mes50hp_stitch.pds) · [整板原生报告](../pds_prj/reports/board/pds_reports.zip) · [工程位流指纹](../pds_prj/reports/board/engineering/bitstream.json)

运行中按复位另有一项失败。原厂双 x16 模型在第二次初始化期间各报一次刷新超时，共享 PLL 和板厂原版均能复现。生产布线、物理相位对照、两次初始化的 BIST 和存储模型判定分别记录于下文。[DDR 热复位实跑](../pds_prj/reports/board/ddr_reset/clock_trials/model_summary.json)

### 完整核心与整板的资源、时序

整板使用 PDS 2021.4-SP1.2 完整版 build 96435 和原厂 HMIC_S v1.4。完整核心与独立专项使用 PDS 2022.2-SP1-Lite build 132640。两种 I/O 预算另在完整版独立重跑。下表的 DRM 以 18 Kbit 折算，APM 以整块折算。时序单位为 ns。“同钟”取同一发射、捕获时钟的最小值，“全局”包含外部引脚。整板使用 42,800 个 LUT 的 38.16%、64,200 个 FF 的 23.87%、DRM 的 45.15% 和 APM 的 51.79%。

| 布线顶层 | LUT / FF | DRM / 134 | APM / 84 | PLL / 5 | I/O | 同钟慢角 setup / hold | 同钟快角 setup / hold |
|---|---:|---:|---:|---:|---:|---:|---:|
| 全核心＋MS7210＋DDR UI 寄存收发器 | 12,168 / 11,357 | 59.5 | 43.5 | 4 | 88 | +0.300 / +0.143 | +1.234 / +0.104 |
| 整板，共享 DDR PHY PLL | 16,331 / 15,325 | 60.5 | 43.5 | 4 | 156 | +0.689 / +0.150 | +1.173 / +0.106 |
| 整板，板厂原版 DDR 双 PLL 对照 | 16,298 / 15,277 | 60.5 | 43.5 | 5 | 156 | +0.549 / +0.150 | +1.229 / +0.105 |

| 指标 | 共享四 PLL 整板慢角 | 共享四 PLL 整板快角 | 原厂五 PLL 整板慢角 | 原厂五 PLL 整板快角 |
|---|---:|---:|---:|---:|
| setup，ns（按时钟对累加的失败端点） | −0.394（5 个） | −0.255（5 个） | −0.394（5 个） | −0.255（5 个） |
| hold，ns（按时钟对累加的失败端点） | −0.405（5 个） | −0.232（5 个） | −0.405（5 个） | −0.232（5 个） |
| recovery，ns（按时钟对累加的失败端点） | −1.727（8 个） | −0.639（8 个） | −5.099（16 个） | −3.242（16 个） |
| removal，ns（按时钟对累加的失败端点） | +0.010（0 个） | +0.109（0 个） | −4.321（363 个） | −2.590（45 个） |

整板所有捕获时钟中，除 RGMII 转发时钟外，慢角最差 setup/hold 为 +0.386 / +0.150 ns，快角为 +1.173 / +0.106 ns。慢角 setup 对应 `clk_ddr_ui → clk_50m`。完整核心对应两角分别为 +0.300 / +0.143 和 +1.234 / +0.104 ns。[整板原生时钟对报告](../pds_prj/reports/board/pds_reports.zip)

`core_pnr` 保留生产尺寸的左右图像流水线、四银行行窗、DP、以太网和 MS7210，物理 DDR 侧接 256 位寄存读写激励。核心全局最差 setup/hold 和整板一致，均落在 RGMII 引脚。完整核心与整板的布局报告同时列出 `PLL_158_179.CLKOUT0_WL → phy/I_GTP_IOCLKBUF_2 → IOCKGATE_6_64`。板上 DDR 时钟为 400 MHz，每根数据线双沿传输 800 Mbit/s，用户侧为 100 MHz。独立时钟专项命中 15/15 个时钟，核实三区 PHY 的专用时钟网络。[全核心 STA](../pds_prj/reports/core_pnr/pds_reports.zip) · [整板统计](../pds_prj/reports/board/summary.json) · [专用时钟布局](../pds_prj/reports/clocks/mes50hp_clock_probe.prr)

`strip_cache_4b` 单目 32 行，每个奇偶银行映射 5 个 1024×16 子块，四银行共 20 个 DRM18K，双目合计 40 个。DP 回溯按 2×2 降采样，存 128×240×2 bit，原生映射为 4 个 16K×1 DRM18K，模块另用 5 个 DRM9K，总计 6.5 个 DRM18K 等效。行窗、DP 和独立时钟均得到 `All Constraints Met.`，对应最差 setup/hold 分别为 +13.589 / +0.241、+7.151 / +0.147、+6.520 / +0.196 ns。[行窗 RAM 推断](../pds_prj/reports/strip/memory.log) · [DP RAM 推断](../pds_prj/reports/dp/memory.log) · [时钟专项 STA](../pds_prj/reports/clocks/mes50hp_clock_probe.rtr)

### 52 位高速 I/O 的约束与双角结果

**正式工程位流对应的布线库实测通过 188/228 项。** 对 20 个 DVP 输入分别从引脚查询最差路径，对 32 个输出查询到引脚的路径。每项都核对原生起止点、时钟、有效沿、外部延时、捕获球位和裕量。五个 RGMII 输出在两个 TXC 沿和两个工艺角均有负 setup 和 hold。整板 99 个缺外部延时的端口均在这 52 位以外。[整板 52 位逐脚表](../pds_prj/reports/board/highspeed_io/io_bits.csv) · [整板 228 项及发射、捕获沿](../pds_prj/reports/board/highspeed_io/io_paths.csv) · [21 次原生查询](../pds_prj/reports/board/highspeed_io/pds_reports.zip)

| 四 PLL 整板 | 位数 | 慢角 setup / hold，ns | 快角 setup / hold，ns | 通过项 |
|---|---:|---:|---:|---:|
| 左 DVP | 10 | +1.947 / +0.921 | +1.173 / +2.619 | 40/40 |
| 右 DVP | 10 | +2.329 / +0.214 | +1.548 / +2.116 | 40/40 |
| HDMI | 27 | +5.816 / +9.552 | +6.900 / +9.327 | 108/108 |
| RGMII | 5 | −0.394 / −0.405 | −0.255 / −0.232 | 0/40 |

最窄的 DVP 保持裕量出现在右目 D4（W8）。HDMI 的最差建立位为 HS（Y21），最差保持位为 RGB6（R19）。RGMII 慢角建立最差的是 TXD1（D17）和 TXD2（C18）相对 TXC 下降沿，保持最差的是 TXD0（F17）相对 TXC 上升沿。完整核心的 HDMI 最差 setup/hold 为 +6.619 / +9.362 ns，板厂五 PLL 对照为 +6.204 / +9.646 ns。这两个实际布局也各有 188/228 项通过。[完整核心逐位结果](../pds_prj/reports/core_pnr/highspeed_io/io_paths.csv) · [五 PLL 整板逐位结果](../pds_prj/reports/board/oem_5pll/highspeed_io/io_paths.csv)

下表来自 Lite 版独立 I/O 专项。生产预算与零参考各从源码重新布线，各得到 52 个物理信号、228 项判定。DVP 每位核对上升沿采样的两角 setup/hold，HDMI 对反相转发 PCLK 的实际采样沿逐位核对，RGMII 五位在 TXC 上下沿均核对 setup/hold。零参考把 DVP 外部延时设为 0，用来测量 FPGA 输入口径。两个输出接口始终使用各自的真实器件预算。

| 接口 | 位 / 判定数 | 生产最差 setup / hold，ns | 零参考最差 setup / hold，ns | 生产负 setup / 负 hold 位数 |
|---|---:|---:|---:|---:|
| 左 DVP | 10 / 40 | +1.258 / +1.049 | +9.157 / +5.973 | 0 / 0 |
| 右 DVP | 10 / 40 | +1.737 / +0.272 | +9.683 / +5.346 | 0 / 0 |
| HDMI | 27 / 108 | +7.342 / +8.580 | +7.245 / +8.876 | 0 / 0 |
| RGMII | 5 / 40 | −0.394 / −0.405 | −0.394 / −0.405 | 5 / 5 |

生产与零参考各通过 188/228 项，40 项负裕量全部落在 RGMII 五个信号的双沿、双角 setup/hold 上。两套原生状态均为 `Some Constraints Violated.`，专项脚本均返回 2。原始表保留起点、终点、实际发射沿、采样沿、工艺角、外部延时与 slack。专项剩余缺外部延时的端口为 `sys_rst_n`、`led[0]` 和 `led[1]`。[生产 52 位](../pds_prj/reports/io/production/io_bits.csv) · [生产 228 条路径](../pds_prj/reports/io/production/io_paths.csv) · [零参考 52 位](../pds_prj/reports/io/reference/io_bits.csv) · [零参考 228 条路径](../pds_prj/reports/io/reference/io_paths.csv)

**OV5640。** 传感器配置 `0x4740[5]=1`，数据在 PCLK 下降沿发射，FPGA 在上升沿采样。OV5640 v2.01 第 94–95 页表 6-7 给出以像素/行计的帧时序，第 166 页表 8-5 给出时钟参数。供应资料中没有 D[7:0]、HREF、VSYNC 相对 PCLK 的最小和最大输出延时。生产约束采用 FPGA 引脚处可验收的相对到达时间 **−5.000 至 +9.000 ns**。本次零参考布线的两路共同可用范围为 −5.346 至 +9.157 ns。整板布局日志 `Route-2036` 记录右目 PCLK 从 W6 引脚输入缓冲到全局时钟缓冲器走 SRB 布线，该路延时计入布线后结果。两只摄像头及扩展线须在 FPGA 端分别测量二十个信号相对各自 PCLK 的偏移。[生产输入约束](../pds_prj/constraints/mes50hp_dvp_budget.fdc) · [零参考布线摘要](../pds_prj/reports/io/reference/summary.json)

按正式四 PLL 整板的逐位 setup/hold 反算，左目数据相对 PCLK 下降沿的共同可接收范围是 −5.921 至 +10.173 ns，右目是 −5.214 至 +10.548 ns。右目 D4 在生产预算下只剩 0.214 ns 保持裕量。测量点应在扩展线之后的 FPGA 输入端，覆盖 HREF、VSYNC 和 D[7:0]。[正式板顶逐位窗口](../pds_prj/reports/board/highspeed_io/io_bits.csv)

**MS7210。** 宏晶 HJ-BMJL-PD-002 B/0 第 13 页表 11.1、图四规定 SDR 上升沿输入，TDS ≥0.879 ns、TDH ≥0.220 ns，手册标明这些数值来自厂商仿真。`set_output_delay` 取 max +0.879、min −0.220 ns。FPGA 将转发像素时钟反相，使接收上升沿在像素发射约 10.162 ns 后到达。RGB、DE、HS、VS 共 27 位在两个配置、两个工艺角均超过 +5.0 ns。板外 RGB/控制相对 PCLK 的实际走线偏斜与屏端显示仍待测。[宏晶 B/0 原厂手册](https://datasheet.lcsc.com/datasheet/pdf/e4439f1d9c6dbcdd582eb2467d0e45cf.pdf?productCode=C2914249) · [输出约束](../pds_prj/constraints/mes50hp_io.fdc)

**RTL8211E-VB 网口 1。** 下载包 `3_Hardware/原理图/MES50HP底板原理图.pdf` 第 3 页 `ETHENET_1@1000M` 显示，U134 的 16 脚 `RXD1/TXDLY` 接 `PHY1_RXD1`，经 **R78（4.7 kΩ）上拉到 PHY_AVDD33**。该版本原理图确定 **TXDLY=1**。随包 Realtek Rev. 1.6 的 PDF 第 18 页表 3 说明复位采样为高时 PHY 在发送接收器内部延迟 TXC 约 2 ns，第 74 页表 65 给出 MAC 源端 TskewT 为 **−0.500 至 +0.500 ns**，集成延时接收模式的最小建立、保持各为 1.000 ns。底板图只给数字组内等长 100 mil 的布局要求。实际走线长度、板材传播延时和实物复位采样状态仍待取证。[板厂资料包](https://pan.baidu.com/s/1W5owptqSzWDB-syMqK98sg?pwd=oq69) · [PDS 映射与原理图逐脚表](../pds_prj/reports/schematic_pins.csv)

生产以太网 TXC 和 TXD[3:0]/TX_CTL 由同一 125 MHz 时钟和同源复位驱动六个 ODDR，FPGA 发射时钟相移为 0°。实际路径均经过 `USCM_84_113 clkbufg_1/gopclkbufg/CLKOUT`。按照 `Pango Design Suite User Guide` 图 6-34 “Source Skew Dual”（印刷页 197，PDF 页 198），半周期 4.000 ns，故 max = 4.000 − 0.500 = **+3.500 ns**，min = **+0.500 ns**。两个 TXC 边沿均以 FPGA 引脚处的转发时钟为参考。六根 RGMII 信号均为 LVCMOS33、16 mA。TXC（G16）、TXD0（F17）使用 SLOW，其余四根使用 FAST。D17 慢角最差 setup 的公共时钟悲观量回加 0.536 ns，时钟不确定度 0.050 ns。数据与时钟的 ODDR 弧为 0.527/0.336 ns，输出缓冲弧为 3.579/3.046 ns，后两者相差 0.533 ns。HDMI 时钟驱动 8 mA，数据及控制驱动 12 mA。[五位上下沿原始 STA](../pds_prj/reports/io/production/pds_reports.zip) · [映射和布局对照](../pds_prj/reports/io/electrical/native.zip)

| MAC 输出 | 球位 | 两角最早 / 最晚偏斜，ns | 最差 setup / hold，ns |
|---|---|---:|---:|
| `eth_txd[0]` | F17 | −0.905 / +0.889 | −0.389 / −0.405 |
| `eth_txd[1]` | D17 | −0.884 / +0.894 | −0.394 / −0.384 |
| `eth_txd[2]` | C18 | −0.884 / +0.894 | −0.394 / −0.384 |
| `eth_txd[3]` | A18 | −0.890 / +0.888 | −0.388 / −0.390 |
| `eth_tx_ctl` | B18 | −0.890 / +0.888 | −0.388 / −0.390 |

板厂随包的 Logos DS02001 V2.9（PDF 第 28 页，表 3-2）列出 LVCMOS33 的 4、8、12、16、24 mA 驱动。每种分别以 FAST、SLOW 实跑布线，取得十组引脚到达时间和时钟要求时间。对每根数据或控制线独立枚举十种设置，对公共 TXC 枚举十种设置，共计算 500 个单线组合。再以四组独立混合布线和最优组合的第五次独立布线检验，200 条有效边沿/工艺角的预测与 PDS 原生 slack 相差 **0 ps**（原生分辨率 1 ps）。在这组固定球位、单全局时钟和 ODDR 的布线中，六根全 FAST 的最差 slack 为 −0.448 ns，本次组合为 **−0.405 ns**。[原生时序和映射 PCF](../pds_prj/reports/io/electrical/native.zip) · [500 个组合](../pds_prj/reports/io/electrical/electrical_matrix.csv) · [200 条独立复核](../pds_prj/reports/io/electrical/independent_paths.csv)

若在同一原生延时模型上给数据发射沿加固定偏移，setup 和 hold 会一减一增。TXD0 要满足 hold 须延后至少 0.405 ns，要满足 setup 须提前至少 0.389 ns。把两个数据沿分别调节，并允许连续取值，遍历上述电气设置后的最佳公共裕量上界仍为 −0.383 ns。即使额外允许 TXC 的上、下沿分别调节，把每位两沿的 setup/hold 四式相加后偏移量抵消，得到的乐观上界为 −0.37775 ns。这两个数是从布线时序推导的上界。原生生产裕量见逐脚表。[复算程序](../pds_prj/diagnostics/audit_rgmii_electrical.py) · [计算摘要](../pds_prj/reports/io/electrical/electrical_summary.json)

另作一次只保留硬单元延时的计算。假设六个 IOL 的时钟输入完全对齐、所有布线延时和时钟不确定度均为零，只保留原生报告里的 IOL CLK→DO 和输出缓冲→PAD 两段弧。在每个工艺角，五根输出分别取上、下沿 setup/hold 四项裕量的均值，固定的独立边沿平移在和式中抵消。遍历上述 500 个组合，五根都要满足时的最佳上界为 **−0.28925 ns**。这个数只适用于当前 PGL50H 的 ODDR、LVCMOS33 和本机 PDS 的早到/晚到模型，实物偏斜须另测。[逐组合硬单元弧上界](../pds_prj/reports/io/electrical/electrical_matrix.csv)

PGL50H 的 UG020007 PDF 第 168–169 页规定每个 PAD 有一个 16 档 `GTP_IODELAY`，标称约 25 ps/档，`DELAY_STEP=0…15` 分别选第 1…16 档。在六根全 FAST 的对照板上，仅给数据及控制加第 1 档，慢角 setup/hold 为 −1.087/+0.003 ns。仅给 TXC 加同档为 −0.065/−1.016 ns。六根均加时得到 −0.704/−0.636 ns。把六根的参数分别设为 0、8、15 后，综合网表确认六颗硬单元的参数随之改变。三个布线数据库的 40 条有效路径到达时间、要求时间和 slack 在报告的 1 ps 分辨率下完全相同。另把转发时钟参考点移到同一 ODDR 的 RCLK，所得时钟波形和两角余量与六根全 FAST 的原始配置一致。[抽头参数、软硬参考对照和逐路径原始报告](../pds_prj/reports/io/electrical/native.zip)

RTL8211E 表 65 中 FPGA 输出偏斜与 PHY 内部延迟采样各有指标。按 PHY 内部 +2 ns、接收 setup/hold 1.000/1.000 ns、板外相对偏斜 0 ns，用 PDS 2022.2-SP1-Lite 对高速 I/O 专项顶层 `mes50hp_io_probe` 的混合驱动配置重新布线，原生时钟波形为 {2, 6} ns，最差值为慢角 **+0.089/+0.102 ns**、快角 **+0.239/+0.279 ns**。这些数值仅覆盖该专项的标称接收窗口。初始全 FAST 配置在该接收端模型下为慢角 +0.051/+0.110 ns、快角 +0.195/+0.274 ns。表 65 的 0.75 ns 上升与下降时间标注为 RXC。板厂包的 2,506 个条目含底板、核心板原理图和点位图，未提供可提取网长的布线文件或 IBIS 模型。TXC 与数据的实际边沿、负载、PHY 内部延时及 PCB 偏斜仍须实测。[当前接收端原生报告，包内 phy_receiver](../pds_prj/reports/io/electrical/native.zip) · [初始接收端对照](../pds_prj/reports/io/rgmii_experiments.zip)

下载包的 `2_Demo` 列出 01–10 共十个例程，网口资料位于 `4_IC_datasheet/Ethernet_PHY`，包中没有板厂以太网发射例程。用户提供的 ICIC 项目使用 PG2L100H-6 FBG676。它和 MES50HP 的 TXC 都在 G16，但数据与控制球位不同。其 TXC 还经过 Logos2 `GTP_IODELAY_E2`。本工程采用 MES50HP 底板原理图和 PGL50H 器件约束。[ICIC 器件型号](https://github.com/ETOH6O3/ICIC/blob/6014d66f5de13aa1324ebe6b9e493ea743e7b7e0/fpga/modules/__prj/2_11_ethernet_test_new/ethernet_test.pds#L13-L16) · [ICIC 的 TXC 发送实现](https://github.com/ETOH6O3/ICIC/blob/6014d66f5de13aa1324ebe6b9e493ea743e7b7e0/fpga/modules/ethernet/rgmii_interface.v#L87-L125)

**以太网输出硬件对照。** 在同一组六个球位、16 mA 驱动、既定 FAST/SLOW 配置和 ±0.500 ns 源端预算下，实跑了三种替代配置。用 LVTTL33 重跑时，六个映射球位均为 3.3 V。40 条有效路径的到达时间、要求时间及裕量与 LVCMOS33 逐项一致。存储接口 OMDDR 在器件映射阶段对六个 IOL 的 TCLK 均报 `DRC-0008`，该模式要求 DDC 驱动。通用 OSER4 能够布线，慢角 setup/hold 为 −0.373/−0.372 ns，快角为 −0.232/−0.208 ns，仍有 40 项负裕量。OSER4 用 62.5 MHz 装载两字节，原生网表将六路 125 MHz 串行输出改走 `RCKB → CLKROUTE → IOCKGATE_238_360`。生产配置使用同一棵 CLKBUFG 驱动六个 ODDR。[三种配置的网表差异、映射、逐沿 STA 与 DRC](../pds_prj/reports/io/serdes_trials.zip)

另用 Pango 的 `GTP_OSERDES` 原语模型分别运行生产 ODDR 和 OSER4，对两种配置都执行原有 `tb_eth_udp_tx` 的相位、帧头、像素、帧间隔和 FCS 断言。两次均收到 6 包、校验 6 个 FCS、接收 7,168 个视频输入像素，均通过溢出恢复和 12 ms PHY 复位检查，导出的首行两个半行包逐字节一致。[原语 ModelSim 实跑和线上字节，见包内 modelsim 目录](../pds_prj/reports/io/serdes_trials.zip)

**G16 与 F17 的输出缓冲对发送偏斜的限制。** 在同一 PGL50H-6 FBG484 上，用十个独立布线的测量工程令 F17 输出 125 MHz 方波。对 D17 的原生 setup/hold 报告同时追踪 F17 的上升和下降参考沿，从而分别读出 F17 输出缓冲在各角的最早、最晚传播时间。G16 的对应数值来自此前十个均匀驱动工程。两脚共取得 80 对早晚值，并用正常发送载荷时实见的 40 个 F17 缓冲延时逐一交叉核对，差值均为 0 ps。测量工程只用于表征端口，生产验收仍使用前表的 228 项。[十组测量的映射、查询及原生路径](../pds_prj/reports/io/pad_transitions/native.zip) · [逐球位、逐极性早晚值](../pds_prj/reports/io/pad_transitions/pad_arcs.csv)

令 Δ 为同一工艺角、同一物理转换方向的最晚减最早延时。对一种固定的数据转换方向，将时钟两个发射沿的 setup 与 hold 四项相加，各数据沿和时钟沿的固定偏移均相消。仅保留两个输出缓冲，可得最差裕量上界 `500 − (ΔTXC上升 + ΔTXC下降 + 2×ΔTXD0) / 4`，单位 ps。遍历 100 对驱动、两角、两种数据极性，共 400 个上界。最佳组合为 G16 24 mA FAST、F17 16 mA FAST。慢角三项展宽分别为 592、581、590 ps，代入得 **−88.25 ps**。该上界已将片内逻辑、布线和时钟不确定度全部置零。在本机 PDS 的独立早晚模型和这些 3.3 V 球位上，固定相移或固定的上升、下降沿补偿无法把 MAC 的 ±0.500 ns 门禁收敛。板上物理偏斜待测。[400 项计算](../pds_prj/reports/io/pad_transitions/source_skew_bounds.csv) · [复算脚本](../pds_prj/diagnostics/audit_rgmii_pad_arcs.py)

| 实际发送电路 | 与 TXC 共用同一物理 CLKBUFG 的路径 | 慢角 setup / hold，ns | 快角 setup / hold，ns | 通过项 / 40 |
|---|---:|---:|---:|---:|
| TXC 直接转发，自动分配时钟树 | 0/40 | −0.549 / −0.292 | −0.383 / −0.093 | 5 |
| 显式共用 CLKBUFG，TXC 直接转发 | 40/40 | −0.509 / −0.256 | −0.360 / −0.071 | 5 |
| 同树直出，TXC 8 mA SLOW，数据 12 mA | 40/40 | −0.378 / −0.373 | −0.200 / −0.189 | 0 |
| TXC 用 ODDR，数据用双边沿触发器及异或门 | 40/40 | −1.418 / +0.130 | −0.911 / +0.212 | 20 |

以上四个配置各核对五位、双沿、双角的 40 项发送端检查。另试通用 `GTP_ODDR` 时，PGL50H 编译报 `Sdm-4011`，没有生成布线库。自动直出、调节驱动后的同树直出和双边沿逻辑三个配置分别通过原厂 ModelSim 的 6 包及 6 个 FCS 检查。归档保留每项实际时钟树、RTL/FDC 差异和原生日志。[四组双角 STA、映射错误和 ModelSim 日志](../pds_prj/reports/io/output_topologies.zip)

引脚表征使用 PDS 2022.2-SP1-Lite build 132640。在工程根目录执行 `python -B pds_prj/diagnostics/audit_rgmii_pad_arcs.py pds_prj/reports/io/electrical/native.zip pds_prj/reports/io/pad_transitions/native.zip pds_prj/reports/io/pad_transitions` 可复算上述上界。从原生报告的内存副本移除 F17 慢角下降沿的两条 hold 路径时，程序报 `Missing a native pad transition`，原始报告可读出全部八种组合。每组的 PDS 查询命令和布线库 SHA-256 随原生报告归档。

**完整版的电气模型复核。** PDS 2021.4-SP1.2 从 HDL 和 FDC 独立完成十次正常发送器布线和十次 F17 方波校准布线。与 Lite 版逐项比较，G16 和 F17 的 80 组最早/最晚延时、400 个偏斜上界全部相同。正常载荷的 40 个 F17 实测弧也分别与校准弧一致。两版所得最优上界均为 **−88.25 ps**。在固定 G16/F17、LVCMOS33 与 MAC 源端 ±0.500 ns 约束下，两套本机模型给出相同的不可收敛边界。[完整版正常发送器输入与原生报告](../pds_prj/reports/io/full_2021/pad_transitions/uniform_native.zip) · [完整版 F17 校准输入与原生报告](../pds_prj/reports/io/full_2021/pad_transitions/f17_native.zip) · [400 个上界](../pds_prj/reports/io/full_2021/pad_transitions/source_skew_bounds.csv)

| 完整版独立 I/O 专项 | 左 DVP | 右 DVP | HDMI | RGMII | 通过项 |
|---|---:|---:|---:|---:|---:|
| 生产预算，最差 setup / hold（ns） | +1.266 / +0.928 | +1.757 / +0.218 | +7.386 / +8.755 | −0.394 / −0.405 | 188/228 |
| 零参考，最差 setup / hold（ns） | +9.072 / +5.936 | +9.740 / +5.342 | +6.886 / +9.117 | −0.394 / −0.405 | 188/228 |

两个完整版专项也分别核对了板级球位、库中的外部延时、时钟树和双沿。原厂 Logos 数据手册 V3.0 的表 4-11 至 4-13 给出片内时钟分配网络的偏斜指标。本工程的 RGMII 检查点在两个不同的 LVCMOS33 封装引脚。实物偏斜、探头负载，以及厂商可认可的同组输出相关性仍待取证。[完整版生产预算](../pds_prj/reports/io/full_2021/production/summary.json) · [完整版零参考](../pds_prj/reports/io/full_2021/reference/summary.json) · [两版实际弧值与安装模型指纹](../pds_prj/reports/io/full_2021/pad_transitions/version_comparison.json) · [紫光同创 DS02001 V3.0](https://www.pangomicro.com/en/uploads/43087615_1711095655.pdf)

在工程根目录执行以下命令可重建完整版 I/O 结果，并从归档的正常载荷和校准路径复算偏斜上界。

```powershell
$pds2021 = 'C:/Library/PDS_2021.4-SP1.2-win64/PDS_2021.4-SP1.2-win64/PDS_2021.4-SP1.2/bin'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ./pds_prj/run_implementation.ps1 -Scope io -PdsBin $pds2021 -EvidenceDir ./pds_prj/reports/io/full_2021/production
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ./pds_prj/run_implementation.ps1 -Scope io -IoZeroReference -PdsBin $pds2021 -EvidenceDir ./pds_prj/reports/io/full_2021/reference
py -3 -B ./pds_prj/diagnostics/audit_rgmii_pad_arcs.py ./pds_prj/reports/io/full_2021/pad_transitions/uniform_native.zip ./pds_prj/reports/io/full_2021/pad_transitions/f17_native.zip ./pds_prj/reports/io/full_2021/pad_transitions
```

另在两个空目录中，只从交付包中的 HDL 和 FDC 重建最佳组合所需的 G16、F17 测量工程。两次均重新执行编译、综合、映射、布局布线和双角 STA，共 16 个方向延时与首次结果一致，所得慢角两种数据极性的上界分别为 −88.25 和 −86.25 ps。复现包内的 `replay.py` 接受本机 PDS 的 bin 目录作为参数，在工程根目录运行。它可以用于比对后续厂商时序模型。[独立复现脚本、两次原生布线和测量结果](../pds_prj/reports/io/full_2021/pad_transitions/replay_best.zip)

### 2026-11-23 更换授权前的 PDS 启动记录

本机安装了 PDS 2022.2-SP6.7.1 ADS 完整版。首次用发布包的 97 个输入启动整板和 G16、F17 测量工程时，三个工程均在编译前报 `Flow-0183`，所需功能为 `fabric_shell`。当时尝试的两份授权文件分别报主机标识不匹配和授权格式不兼容。后续使用有效的用户级授权，已取得上节记录的整板及引脚实测值。[首次启动结果及输入指纹](../pds_prj/reports/io/sp671_probe.json) · [授权生效后的测量](../pds_prj/reports/board/sp671_comparison/comparison.json)

SP6.7.1 的 PGL50H 时序目录有 23 个同名文件，其 SHA-256 与两套旧版均不同。取得本机适用授权后，20 组新版引脚测量复现了旧版的 80 组早晚延时和 400 个偏斜上界。[G16/F17 三版本数据中的新版实测记录](../pds_prj/reports/board/sp671_comparison/pads_native.zip)

### 时钟域交叉、DDR 复位和未约束项

整板、全核心和时钟专项的原生时钟表均保留五组。组一为 `clk_50m clk_ctrl clk_cam24 clk_ddr_ui ddr_ioclk0 ddr_ioclk1 ddr_ioclk2 ddr_gate_clk`，组二为 `clk_vout hdmi_pclk`，组三为 `clk_eth_tx clk_eth_tx90 rgmii_txc`，左右摄像头 PCLK 各自成组。原先 0.0325 ns 的伪同步关系已消除，DDR 内部训练路径仍参与计时。I/O 专项仅从第一组移除该顶层没有实例化的 DDR 时钟。[时钟 FDC](../pds_prj/constraints/mes50hp_timing_template.fdc) · [完整核心五组与同钟余量](../pds_prj/reports/core_pnr/summary.json)

| 跨域对象 | 传递方式和实测范围 |
|---|---|
| 左右采集及预取的四个异步 FIFO | 每方向 10 位 Gray 指针，目标域双触发同步。加上标定命令 FIFO 的双向 7 位指针，共 10 束、94 位。 |
| 双目页号及预取行号 | 发布有效配对页和帧序号并等待应答。预取侧保持行号至该行数据返回 FIFO。读页在帧界切换。 |
| 标定、OSD、慢控制 | 33 位标定命令走异步 FIFO，帧界提交并回执。17 位显示状态使用请求/应答邮箱，在消隐期采纳。按键、故障清零等单比特事件同步进入消费域。 |
| 网络半行 | 两块像素 RAM 交替交付。32 位元数据保持到发送应答，读侧按令牌选择半行。自检覆盖拥塞后恢复和发送中复位。 |

PDS 异步时钟组优先级高于跨组数据例外。工程保留 `set_max_delay -datapath_only` 及 `set_max_skew`，另外从**同一布线数据库**为慢、快角导出原生网表和 SDF，逐位追踪发射 FF 的 CK→Q、互连至首级同步 D，在两个数据沿分别验证。像素 FIFO 限值为延迟 8 ns / 束内偏斜 4 ns，命令 FIFO 为 16/8 ns。整板最坏延迟/束内偏斜为慢角 1.472/0.831 ns、快角 0.939/0.542 ns，全核心为慢角 1.435/0.875 ns、快角 0.928/0.578 ns。每角实查 94/94 位。用相同入口复跑的原版五 PLL 对照也通过 94 位检查，慢角延迟/束内偏斜为 1.311/0.748 ns，快角为 0.853/0.500 ns。[CDC 约束](../pds_prj/constraints/mes50hp_cdc.fdc) · [整板慢角逐位](../pds_prj/reports/board/gray_slow.csv) · [整板快角逐位](../pds_prj/reports/board/gray_fast.csv) · [全核心两角记录](../pds_prj/reports/core_pnr/gray_summary.json) · [五 PLL 对照两角](../pds_prj/reports/board/oem_5pll/gray_summary.json)

原厂五 PLL 对照恢复板厂例程 10 的四个公开 DDR 源文件，其中 `DDR3_50H.v` 的 SHA-256 为 `ae813469959c26acc528a7348dc6da3df55cecf892182c9cb4bbabc8301ef6f3`，`DDR3_50H_ddrphy_top.v` 为 `d1f0d0a75419fa4c6386aad3f8cf063c9f39bbf863b35e91b298a4ebda3bbd1f`。该对照与四 PLL 工程使用相同的 DDR 速率、球位和五个时钟组。板厂例程 07 和 10 的 `ddr_test.fdc` 第 21–26 行把多个 PHY 时钟列入独立异步组。生产工程持续检查这些时钟之间的复位恢复与移除。[五 PLL 布线](../pds_prj/reports/board/oem_5pll/pds_reports.zip) · [两组输入指纹与实际命令](../pds_prj/reports/pds_runs.zip)

**DDR3 原厂模型。** 板厂例程 10 使用 AXI BIST、两颗 x16 存储器、原厂器件原语及保护模型。标称验证保留清单的 `SIMULATION` 宏，将测试副本中的等待恢复为综合分支的 20,000/50,000 个 100 MHz 周期，对应 200/500 µs。原版双 PLL 在 1.512853750 ms 发出 `dfi_init_complete`，接受 69 个写地址，返回 34 拍已知读数据，厂商比较器通过。此次原版对照使用 ModelSim 的 `-voptargs=+acc`。当前共享 PLL 的标称结果见下文的物理复位引脚检查。[原厂 BIST 入口](../pds_prj/diagnostics/run_vendor_ddr_sim.py) · [首轮模型对照](../pds_prj/reports/board/ddr_model/model_results.json)

首轮两次标称启动各记录 **92 条校准前写入调平时序告警**（72 条 tWLH、20 条 tWLS）。初始化后的内存模型告警数和 ERROR/FATAL 数均为 0。修复前，共享配置的第三方模型展开有 18 条告警，其中 17 条为保护控制器的端口宽度，另 1 条为原厂 `DDR3_50H_ddrphy_top.v` 中 `u_dll_freeze_sync.rst_n` 所接的 `ddrphy_dll_rst_n` 没有驱动。修正冻结同步器后，共享配置的展开告警为 17 条。原版对照有 24 条展开告警。原厂加速配置把等待改为 2/5 µs，能完成读写，但多出 8 条 200/500 µs 等待告警。删除整套仿真模型宏后，共享以及原版双 PLL 两项对照均在 5 ms 超时。原版双 PLL 在默认可见性下还可复现 `GTP_PLL_E3` 在 5.25 µs 的模型算术错误。两份标称运行中，`ddrphy_dqs_rst` 的三次释放均发生在 `gate=1、ioclk=000` 时，`ddrphy_dqs_training_rstn` 的释放发生在 `gate=0、ioclk=111` 时。整板 STA 保留这两类复位检查。[原生日志（含对照失败）](../pds_prj/reports/board/ddr_model/native_logs.zip)

**DDR 复位沿对照。** 以下对照采用 DLL 接线修复前的四 PLL 整板、同一组引脚 FDC 和全部原有时钟关系下，仅在临时工程的 PHY 数据分片入口加入两级寄存器，异步断言、按表中边沿释放。控制器和时钟除法器继续使用原始复位。下表为 PDS 实际布线后的全局最差 recovery/removal。括号内是对应的失败端点数，按时钟对累加。[各时钟对原始数值](../pds_prj/reports/board/ddr_reset/clock_pairs.csv) · [完整 PDS 日志、原生 STA 和 RTL 差异](../pds_prj/reports/board/ddr_reset/native.zip)

| 数据分片收到的释放沿 | 慢角 recovery / removal，ns | 快角 recovery / removal，ns | 板厂两颗 x16 模型 |
|---|---:|---:|---|
| 原始控制器 | −4.804 (16) / −4.246 (25) | −3.167 (16) / −2.540 (8) | 加速和标称均通过 |
| 两路各取 100 MHz 门控控制时钟上升沿 | −4.609 (16) / −1.363 (14) | −2.661 (16) / −0.851 (8) | 加速通过 |
| 两路各取 100 MHz 门控控制时钟下降沿 | −3.967 (16) / −0.147 (2) | −2.252 (10) / +0.168 (0) | 加速和标称均通过 |
| DQS 同上一行，训练复位取 100 MHz DDR UI 下降沿 | −5.233 (16) / −0.102 (2) | −2.449 (16) / +0.277 (0) | 标称通过 |
| 两路取门控后的 400 MHz I/O 时钟下降沿 | 布局报 Place-0089 | 无布线后 STA | 5 ms 超时，初始化、读、写计数均为 0 |

两种通过标称模型的下降沿方案均于 1.515149454 ms 完成初始化，接受 69 个写地址并返回 34 拍已知读数据。各有 92 条初始化前调平告警，初始化后为 0。100 MHz 门控控制时钟下降沿方案首次解除分片 DQS 复位时，三个物理 I/O 时钟已开启，原始控制器在时钟关闭时解除。本表记录 DLL 接线修正前的对照。随后的一版工程以全局缓冲传递原始 DQS 电平，仅对分片的训练复位按 100 MHz 门控控制时钟下降沿做两拍释放。其生产输入与完整布线报告已单独归档。[改动前工程与布线报告](../pds_prj/reports/board/ddr_reset/local_release/previous_production.zip) · [模型结果和数据库指纹](../pds_prj/reports/board/ddr_reset/summary.json) · [实验复跑入口](../pds_prj/diagnostics/probe_ddr_reset.py)

加速模型逐次记录了三区 400 MHz I/O 时钟和 100 MHz UI 时钟。原始控制器第 2、3 次解除 DQS 复位时，距最近的前一 I/O 上升沿 188.190–189.478 ns，距下一上升沿 173.312–174.600 ns。首次数值单列，因为当时还没有前一有效边沿。38 次解除训练复位均与三区 I/O 上升沿同一仿真时刻，距前后下降沿各 1.251 ns。改到 100 MHz 门控控制时钟下降沿后，距 UI 上升沿变为 5.004 ns，仍与 400 MHz 上升沿重合。UG020007 PDF 第 222 页说明 `RST_TRAINING_N` 控制 DGTS、读写指针和 READ_VALID。物理 STA 对这些端点继续检查恢复与移除时间。[逐次复位与边沿记录，ps](../pds_prj/reports/board/ddr_reset/release_edges.csv)

**DLL 冻结复位与训练释放。** 板厂的 `GTP_DLL.RST` 使用高有效 `ddrphy_dll_rst`，同一封装内两级冻结同步器的低有效 `rst_n` 原接到未驱动的隐式网。标称负向试验在 10.001 ns 观测到 DLL_RST=1、同步器 rst_n=Z 并触发 `DDR_VENDOR_FAIL`。工程将其接到 `~ddrphy_dll_rst`。在原始 BIST 的冻结请求始终为 0，另在数据比较通过后主动置高冻结请求，经过两个 UI 上升沿观察到冻结输出为 1，在两拍之间断言 DLL 复位后观察到输出立即清零。[DLL 接线](../pds_prj/ip/DDR3_50H/DDR3_50H_ddrphy_top.v) · [原始故障、标称与加速校准、受控冻结脉冲](../pds_prj/reports/board/ddr_model/dll_freeze.zip)

每次正式整板布线完成后，从同一个 ADF 对 8 个 DDC 的 `RST`、`RST_TRAINING_N` 展开 **160 项**两角 recovery/removal，再对 32 个数据 ISERDES 的 `RESET` 展开 **128 项**。原生报告分别列出物理起点、末级网的扇出与布线延时、接收硬单元和捕获沿。漏掉一项 CA2 的慢角 UI 上升沿检查或重复同一路径，审计程序都会拒绝该报告。[生产 DDC 逐项表](../pds_prj/reports/board/phy_resets/ddc.csv) · [生产 ISERDES 逐位表](../pds_prj/reports/board/phy_resets/iserdes.csv) · [直接从布线库复算](../pds_prj/diagnostics/audit_ddr_endpoints.py)

分区布线试验解释了失败端点的来源。早期布线中，原始 DQS 复位的扇出为 74，到 CA1 的末级网慢角延时达 6.910 ns。把两个原始寄存器移到指定位置后，整板慢角 recovery/removal 为 −5.084/−4.473 ns。用 HDL 描述 16 个重复叶寄存器时，布线结果只保留两个发射源。改用硬触发器并将两种复位放在不同 CLM 后，原生路径证实存在 16 个不同的物理起点，训练网末级扇出均为 1，DQS 末级扇出为 2–11。这个配置的慢角为 −4.892/−0.245 ns，快角为 −3.185/+0.117 ns。分组透明 LUT 缓冲的慢角为 −5.544/−0.228 ns，两个全局缓冲的慢角为 −6.307/−0.151 ns。[各配置完整布线、失败放置和 RTL 差异](../pds_prj/reports/board/ddr_reset/physical_trials/native.zip) · [各物理路径及单位 ps 的延时](../pds_prj/reports/board/ddr_reset/physical_trials/paths.csv)

上一版四 PLL 布线中，分片复位的 `GTP_CLKBUFG` 在布线报告中落到 `USCM_84_117`，驱动 73 个负载。按 200/500 µs 真实等待时间运行时，DQS 的三次释放在原始信号和分片输入处时间相同，三组 I/O 时钟均处于关闭状态。训练复位的 38 次释放各比原信号晚 15.012 ns，150,871 次相位检查通过。将临时副本改接到第一级触发器，检查器在 **22.125991 µs** 报 `DDR_VENDOR_FAIL training reset phase`。标称 BIST 在 1.515149454 ms 完成校准，接收 69 次写地址、返回 34 拍已知读数据，校准后存储器模型告警为 0。[上一版与故障注入原生日志](../pds_prj/reports/board/ddr_model/dll_freeze.zip) · [条件、计数和时间戳](../pds_prj/reports/board/ddr_model/dll_freeze.json)

控制器的 `ddrphy_rst_n_rg` 在初次分片调整后对两级 `u_ddrphy_rstn_sync` 有 −0.092 ns 慢角 removal。只定位驱动能把这两个端点提高到 +0.246 ns，同时引入另一路 −2.003 ns 慢角 hold。将驱动定位在 `CLMS_78_165:FF2`，两个接收触发器定位在 `CLMS_78_193:FF0/FF2` 后，从布线库定向抽取的八项检查齐全。两个端点各自的 removal 为慢角 **+0.994 ns**、快角 **+0.891 ns**，该配置的内部 setup/hold 均通过。慢角余下的两项 removal 位于另一对 `u_dll_rst_sync` 触发器，各为 −0.035 ns。再定位这一组的三个寄存器后，慢角变为 −0.687 ns，快角从通过变为 −0.097 ns。第一组的三条定位约束保留在生产 FDC。原厂对照、时钟、全核心和两种 I/O 工程仍各有五组时钟，均已从其实际 FDC 核对。[五份布线、56 条定向时序和 FDC 差异](../pds_prj/reports/board/ddr_reset/controller_placement.zip)

上一版生产布线的最差 DQS recovery 在 CA1 的 `DQSL_6_348`，慢/快角为 −4.842/−2.869 ns。训练复位的最差 recovery 在 CA0 的 `DQSL_6_28`，为 −1.901/−0.409 ns。32 个数据 ISERDES 的复位全部通过。此版每角核查 15,179 个最小脉宽端点。归档含当时的五个输入、DDC 与 ISERDES 逐项表、两角 STA、位流指纹和命令日志。[上一版生产记录](../pds_prj/reports/board/ddr_reset/local_release/previous_production.zip)

原生整板 `report_timing` 报 **99 个唯一端口**缺外部延时，其中 52 个缺输入延时、90 个缺输出延时，43 个双向端口在两项均出现。逐脚表保留每个方向对应的 `Timing-4086/4087`。71 个端口属于 DDR 地址、控制、DQS 和 DQ，28 个属于低速和异步控制（8 个按键含复位、8 个 LED、2 个 UART、6 个摄像头复位/SCCB、3 个 HDMI 复位/I²C、1 个 PHY 复位）。52 位 DVP、HDMI、RGMII 缺外部延时的数目为 0。整板时钟表命中 15 个声明，另报一条 `STA-3009`，指向兼容配置保留的 `clk_eth_tx90`。MES50HP 使用同沿发送，实际六颗以太网 ODDR 全部由 `clk_eth_tx` 驱动，90° 分支没有时序端点。DDR 的板级拓扑、负载、训练和实物读写仍待验收。[99 个端口及两个方向的明细](../pds_prj/reports/board/unconstrained_ports.csv) · [整板时钟与未约束统计](../pds_prj/reports/board/summary.json)

### 八组 DDC 的训练复位与 DQS 门控对照

按器件时钟区域表定位全部八个 DDC，在与各 DDC 同一行的 `CLMA_10_*` 放置训练释放的第二级触发器。每个硬触发器只驱动一个 `RST_TRAINING_N`。第一组整板布线的末级网延时为 0.417–0.568 ns，八个训练端口的两个捕获时钟、两种检查、两个角共 **64/64 项通过**。原先最差的 CA0 在慢角从 −1.901 ns 提升到 +0.334 ns。32 个 ISERDES 的 128 项检查也全部通过。表内使用相同的 800 Mbit/s DDR、四个 PLL 和 156 个球位。[四次布线的 640 项 DDC 检查](../pds_prj/reports/board/ddr_reset/local_release/ddc.csv) · [512 项 ISERDES 检查](../pds_prj/reports/board/ddr_reset/local_release/iserdes.csv)

| 方案 | LUT / FF | DDC 训练慢角 recovery / removal，ns | DDC 训练快角 recovery / removal，ns | 整板慢角 recovery / removal，ns | 整板快角 recovery / removal，ns |
|---|---:|---:|---:|---:|---:|
| 八个本地训练触发器 | 16,296 / 15,311 | +0.194 / +1.176 | +1.110 / +0.576 | −4.867 / −0.267 | −2.555 / +0.159 |
| 另加本地 DQS 释放和启动互锁 | 16,281 / 15,322 | +0.332 / +1.176 | +1.189 / +0.577 | −1.680 / −0.111 | −0.581 / +0.113 |
| 用第一级同步输出驱动训练触发器的清零端 | 16,303 / 15,311 | +0.056 / +1.176 | +1.020 / +0.577 | −5.102 / −4.656 | −3.080 / −2.782 |
| DQS 互锁与分级清零同时使用 | 16,295 / 15,322 | +0.312 / +1.177 | +1.192 / +0.576 | −1.817 / −0.088 | −0.669 / +0.109 |

启动互锁在本地 DQS 复位释放后继续关断三个 400 MHz I/O 时钟一个 100 MHz 周期。原厂标称模型中，三次释放均发生在门控有效且三区时钟为 0 时。四组均核对 38 次训练释放、69 个接受的写地址和 34 拍已知读数据。对 CA1 单独提前一拍解除训练复位，检查器在 **22.120987 µs** 发现只有第 5 位提前置位。上电检查按 `GTP_DFF_C` 的 `INIT=0` 和 GRS 建模，报告同时保存了修正初值前在 1 ps 出现的检查器失败。[实际输入、逐拍检查器、故障注入与原生日志](../pds_prj/reports/board/ddr_reset/local_release/native.zip)

第一、二组在部分本地触发器的异步清零输入仍有 recovery 违例。分级清零将第三、四组的负 recovery 缩小到八个 DDC 的 `RST`。第二组引入一条 `clk_50m → ddr_gate_clk` 的 −0.034 ns 内部 hold，第四组有一条 `clk_50m → clk_ddr_ui` 的 −0.112 ns 内部 hold。四次真实布线的状态均为 `Some Constraints Violated.`。生产位流和 99 个缺外部延时端口的判定见本报告的生产结果。[各组资源、负裕量时钟对和布线库 SHA-256](../pds_prj/reports/board/ddr_reset/local_release/summary.json)

从工程根目录执行以下命令可分别重放训练复位的标称模型与带互锁的整板 PNR。`probe_ddr_reset.py` 将归档的 HDL、放置约束和自检器展开到独立临时目录。其余两组可将方案名换成 `conditioned_training` 或 `conditioned_dqs`。[复跑入口](../pds_prj/diagnostics/probe_ddr_reset.py)

```powershell
python -B pds_prj/diagnostics/probe_ddr_reset.py local_training sim --timing nominal
python -B pds_prj/diagnostics/probe_ddr_reset.py interlocked_dqs pnr
```

独立复跑得到同样的 69 写、34 拍已知读数据，互锁版两次布局的 120 行时钟对摘要逐项相同。将 DLL 复位寄存器放到两组同型 CLMS 后，整板慢角 removal 分别为 −1.070 和 −0.964 ns。另试从原有 100 MHz PLL 输出向第 1、3、5 区驱动 `GTP_CLKBUFR`，完整版布局在固定的 `PLL_158_199` 报 `Place-0084`，没有生成候选布线库。原项目六个 ModelSim 测试台和四个 Python 工具重跑返回 0，两项故障注入分别返回 1。[两组放置和区域时钟日志、独立复跑与项目回归](../pds_prj/reports/board/ddr_reset/local_release/supporting_runs.zip)

### 控制器和分片逻辑复位的下降沿释放

板级 DDR 包中有六处 `ipsxb_rst_sync_v1_1`。对 `u_dll_rst_sync`、`u_ddrphy_rstn_sync` 和板级分片的 `u_logic_rstn_sync`，原始低有效复位仍可异步断言，解除要先经过 UI 下降沿，然后才允许原有两级寄存器在 UI 上升沿采样。另三处同步器显式使用直接释放。八个 DDC 的训练和 DQS 复位分别由各自邻近的硬触发器驱动。更改均在公开封装内完成，板厂的 57 个保护源与下载包逐字节一致。[复位同步器](../pds_prj/ip/DDR3_50H/rtl/ipsxb_rst_sync_v1_1.v) · [分片实现](../pds_prj/ip/DDR3_50H/rtl/ddrphy/ipsxb_ddrphy_slice_top_v1_4.v)

最初用层次 `defparam` 修改保护控制器内部的两个实例，ModelSim 能展开，PDS 在编译时报 `Verilog-4123`。随后通过公开同步器参数选择释放方式。只改变两个控制器同步器时，慢角 removal 为 −0.146 ns。与本地分片互锁组合的一次独立布线得到 +0.062 ns；将分片合并为同一份 RTL 后重新布局，分片逻辑复位的两个接收端变为 −0.064 ns。单独锁定这两个接收端时出现一条内部 hold，连同源寄存器一起锁定时出现一条内部 setup。三条链都用下降沿释放的独立试跑清除了内部 setup/hold 和全部 removal 违例。[八组输入差异、原生布线和定向时序](../pds_prj/reports/board/ddr_reset/local_release/half_cycle.zip) · [逐方案时钟对与数据库指纹](../pds_prj/reports/board/ddr_reset/local_release/half_cycle.json)

正式整板布线中，八个训练引脚的 64 项检查全部通过，慢、快角最差 recovery/removal 分别为 +0.333 / +1.175 ns 和 +1.194 / +0.576 ns。32 位 ISERDES 的 128 项检查全部通过，对应值为 +5.679 / +2.986 ns 和 +5.318 / +3.765 ns。DQS 的 96 项详细检查中，慢角有 11 项负 recovery，快角有 8 项，均涉及八个物理 DDC。最差慢角为 DQ3（`DQSL_6_276`）−1.727 ns，最差快角为 DQ3（`DQSL_6_276`）−0.639 ns。最小脉宽每角检查 15,200 个端点，慢/快角裕量为 +0.397 / +0.568 ns。[正式 DDC 逐项表](../pds_prj/reports/board/phy_resets/ddc.csv) · [ISERDES 逐项表](../pds_prj/reports/board/phy_resets/iserdes.csv) · [三条复位链逐项表](../pds_prj/reports/board/phy_resets/controller.csv) · [定向原生 STA 和查询命令](../pds_prj/reports/board/phy_resets/controller.zip)

三条复位链共 9 个物理异步引脚。定向查询得到 36 项双角 recovery/removal，均有独立起点、终点和捕获沿。DLL、PHY 和分片逻辑三条链的最差 removal（慢 / 快，ns）分别为 +0.010 / +2.011、+0.454 / +2.316、+1.485 / +2.997。独立试跑与正式布线的 124 行时钟对统计完全相同，这 36 项的起点、终点和时序值也逐项相同。从报告副本删除或重复一项时，覆盖检查均报错。[实跑输入与复现记录](../pds_prj/reports/pds_runs.zip) · [控制器复位统计](../pds_prj/reports/board/phy_resets/controller.json)

原厂标称模型在 **1.515159462 ms** 完成校准，接受 69 个写地址，34 拍读数据均已知且通过 BIST 比较。复位检查器直接采样八个 DDC 的 16 个端口，共观察 150,910 次、38 次训练释放和 3 次 DQS 释放。DLL、PHY 和分片逻辑同步器各检查 150,796、150,797、150,796 次。三个时钟区的每次 DQS 释放均测到下一实际 I/O 跳变，三次间隔依次为 **20.016、162.630、152.622 ns**。首次释放前没有有效 I/O 跳变。其余两次距上一跳变 198.909、208.917 ns。标称与 BIST 后强制冻结两次均通过，校准后存储器告警为 0。每次有 92 条校准前调平告警和 17 条保护模型展开告警。从同一入口恢复无故障的 2/5 µs 加速配置后，BIST 退出 0，初始化前告警为 100 条、初始化后为 0。生产 STA 仍按两沿检查 DQS recovery。[原厂模型、故障对照与检查器](../pds_prj/reports/board/ddr_model/local_release.zip) · [逐时钟区时间戳](../pds_prj/reports/board/ddr_model/local_release.json)

单独修改临时副本后，提前一拍释放 CA1 在 22.120987 µs 触发 `DDR_VENDOR_FAIL DDC pin disagreement`，实际训练向量为 `00100000`。另在第 1 时钟区的本地 DQS 释放后 1.000 ns 注入上升沿，触发 `DDR_VENDOR_FAIL early I/O edge bank=1 gap_ps=1000`。两次运行的进程退出码均为 1。[物理引脚与停钟窗口检查器](../pds_prj/diagnostics/mes50hp_phy_reset_monitor.vh)

**DQS 从 50 MHz 参考时钟释放的实跑结果。** 两个临时整板沿用相同的 156 个球位、800 Mbit/s 配置和生产 FDC，分别将八个本地 DQS 触发器与启动互锁接到参考时钟的上升沿或下降沿。每种布线均逐项核对 160 项 DDC 时序。上升沿方案慢角 recovery/removal 为 −4.951 / −4.878 ns，新增 25 个慢角 removal 失败端点。标称模型在 10 ns 检出 DQS 已释放而停钟条件尚未成立。下降沿方案完成 69 写、34 拍已知读，慢角仍为 −4.967 / −4.715 ns，新增 21 个慢角 removal 失败端点。正式位流采用 100 MHz 下降沿互锁。[两次整板布线、HDL 差异及原厂仿真](../pds_prj/reports/board/ddr_reset/ref50/native.zip) · [320 项 DDC 路径](../pds_prj/reports/board/ddr_reset/ref50/ddc.csv)

**正式布线的 DQS 释放至首次时钟恢复。** 从位流对应的网表追踪八个本地触发器、三级启动互锁、两个硬 PLL 的 CLKOUT0 门控输入和三个 I/O 时钟区。启动互锁的末级在本地复位释放后的下一个 100 MHz 下降沿才可能放行。以慢角最紧的 DQ3 为例，RST 最晚到达时间为 14.718 ns，末级互锁的时钟最早到达为 23.055 ns。两者相差 8.337 ns。计入 0.362 ns recovery 和 0.150 ns 时钟不确定度后，对已停时钟的首次重启仍有 **+7.825 ns** 裕量。快角对应的最短间隔为 8.913 ns，最小裕量为 **+8.484 ns**。计算取门控触发器之后的传播延时为零。共核对 32 项重启间隔，并从双角 SDF 核对 64 项 RST 双极性恢复/移除弧。连续时钟 STA 仍报告八个负 recovery 端点。[32 项重启间隔](../pds_prj/reports/board/phy_resets/restart.csv) · [原生时钟查询、物理连线和 SDF 摘录](../pds_prj/reports/board/phy_resets/restart.zip)

在板厂 200/500 µs 标称模型中，同时记录八个 DDC 的 RST 变化和三区的前后时钟沿。48 个置位观测距上个时钟沿 8.227 或 12.539 ns，距下个时钟沿 349.000 或 353.312 ns。72 个释放观测中，首次启动之前没有时钟沿，三次释放到下个时钟沿分别为 20.016、162.630、152.622 ns。120 个观测点的门控均有效，三个区域时钟在观测时均为低电平。该运行再次通过 69 写和 34 拍已知读，校准前有 92 条调平告警，校准后告警为零。实物上电、复位重入和训练仍待板测。[逐次时间戳](../pds_prj/reports/board/phy_resets/pin_transitions.csv) · [原厂 ModelSim 日志和复跑脚本](../pds_prj/reports/board/phy_resets/pin_transitions.zip)

在内存中的报告或网表副本分别制造五种错误，审计器逐项报错。五项分别为工艺角标题冲突、缺失 F17 快角、旁路 PLL 启动互锁、缺失互锁快角捕获以及删除一条 DDC 复位极性弧。[五项检查器故障记录](../pds_prj/reports/io/full_2021/checker_faults.json)

### 同一物理布局上的 DDR 复位布线对照

为定位 50 MHz 下降沿释放方案的负裕量，用完整版 PDS 读取同一份映射库和同一份布局库，两次只重跑路由。两次均对完整布线执行 setup、hold、recovery、removal 和脉宽检查，并另查八个 DDC 的 160 项复位路径。DQ3 的发射寄存器均在 `CLMS_10_277`，接收硬单元均在 `DQSL_6_276`。[原生布线、STA 和端点查询](../pds_prj/reports/board/ddr_reset/clock_trials/native.zip)

| 50 MHz 下降沿释放，固定布局 | DQ3 末段布线，ns | DQ3 慢角下降沿 recovery，ns | 整板慢角最差 hold / recovery / removal，ns | 整板快角最差 hold / recovery / removal，ns |
|---|---:|---:|---:|---:|
| 默认路由 | 6.200 | −4.257 | −0.405 / −4.967 / −4.715 | −0.232 / −3.239 / −2.795 |
| 关闭路由阶段的保持优化 | 0.571 | +1.341 | −5.088 / +0.168 / −5.032 | −3.103 / +1.120 / −3.012 |

默认路由复现了此前独立整板运行的八项双角最差值。关闭保持优化后，每个角的 recovery 失败端点降至零，hold 各有 11 个失败端点，removal 各有 82 个。慢角最差 hold 和 removal 都从 50 MHz 参考时钟发射，到 100 MHz DDR UI 捕获。该结果解释了 6.200 ns 支路的来源，两种 50 MHz 方案均未通过整板验收。[逐端点数据与工艺角汇总](../pds_prj/reports/board/ddr_reset/clock_trials/summary.json)

### DDR PLL 相位与原厂模型波形

以正式工程的 100 MHz 释放电路为基线，将 PLL 的 CLKOUT1 相位码从 16 改为 32。原厂原语在相同的六个 50 MHz 参考沿上均量到 +1.667 ns，原生 STA 列出的门控时钟为 `{1.666 6.666}` ns。慢角最差 recovery 降至 −1.837 ns，快角降至 −0.802 ns，两角各有 16 个失败端点。另试相位码 108，原语测得 −0.424 ns。PDS 对跨周期波形报 `Timing-0065`，对负起始沿报 `Timing-0086`。用相位码 60 和实际 HDL 反相实现相应波形后，正相时钟缓冲的原生波形为 `{4.583 9.583}` ns，慢角与快角 recovery 分别为 −2.169 和 −1.203 ns。[时钟定义、布线及失败原始记录](../pds_prj/reports/board/ddr_reset/clock_trials/native.zip)

在 50 MHz 下降沿释放方案中，将两颗物理 DDR PLL 的 400 MHz 输出及门控时钟一起延迟 0.625 ns。对三区 I/O、100 MHz UI 和门控时钟分别在三次重启后测量，15 组与零相位对照的实际差值均为 +625 ps。两个角的连续时钟 recovery 全部通过，最差分别为 +0.187 和 +0.245 ns。慢角仍有 13 个 UI 到参考时钟的 setup 失败端点、9 个 removal 失败端点，最差分别为 −0.523 和 −0.424 ns。慢角 9 个 removal 中，7 个落在 DDC 的 RST，另外 2 个落在 PHY 控制复位和 DLL 复位的下降沿同步器。快角 DDR 内部 setup、hold、recovery、removal 全部通过。[原生端点及整板时钟对摘要](../pds_prj/reports/board/ddr_reset/clock_trials/summary.json)

下表比较同一 50 MHz 释放拓扑的三个实际整板布局。相位列取 STA 在全局缓冲端报告的上升沿。setup 只计 DDR UI 到参考时钟的失败端点，recovery 和 removal 均取整板最差值。三个布局的快角 DDR 内部四项均通过。[各时钟对及失败端点数](../pds_prj/reports/board/ddr_reset/clock_trials/summary.json)

| 相位码 / STA 相位 | 慢角 UI→参考 setup，ns（失败端点） | 慢角 recovery / removal，ns | 慢角 removal 失败端点 | 快角 recovery / removal，ns |
|---|---:|---:|---:|---:|
| 19 / 0.312 ns | −0.309（5） | +0.045 / −0.370 | 9 | +0.274 / +0.120 |
| 20 / 0.417 ns | −0.416（7） | +0.227 / −0.420 | 8 | +0.200 / +0.118 |
| 22 / 0.625 ns | −0.523（13） | +0.187 / −0.424 | 9 | +0.245 / +0.135 |

三个档位的原厂模型实测相移分别为 313、417、625 ps，每档各有 15 组独立时钟读数，均完成 69 次写地址和 34 拍已知读。保留相位码 22 的同一物理布局，再把路由器的 `-fix_hold_violation_threshold` 分别设为 150 和 250 ps，两次完整重布线的八项全局最差裕量均与该档原始结果相同。两次各 160 项 DDC 查询的到达时间、要求时间及裕量也逐项相同。[原生路由选项与路径](../pds_prj/reports/board/ddr_reset/clock_trials/native.zip) · [原厂模型测量](../pds_prj/reports/board/ddr_reset/clock_trials/model_summary.json)

### 已校准 DDR 在读写中再次复位

在同一颗控制器和同一对 x16 存储模型上完成第一轮校准及 BIST，距 50 MHz 参考上升沿 1.733 ns 时拉低板级复位，保持 2 µs 后释放。每次初始化都使用实际的 200/500 µs 等待。共享四 PLL 工程和板厂双 PHY PLL 原版各完成两轮，每轮接受 69 次写地址、返回 34 拍已知读数据。两种工程的两颗存储模型在第二次初始化中各报一次 `tRFC maximum violation during No Op`，严格检查返回 1。[两轮读写、原厂模型报错和进程判定](../pds_prj/reports/board/ddr_reset/clock_trials/model_summary.json)

生产配置中，8 个 DDC 的复位置位都发生在三区时钟为高时。对 8×3 组信号观测，前一个上升沿距置位均为 0.997 ns，下一个下降沿和置位落在同一仿真皮秒。布线 SDF 对 RST 上升到 CLKA 下降的 recovery 要求为慢角 0.362 ns、快角 0.279 ns。功能模型的时间戳与布线 STA 分别保留。另在隔离工程中由始终运行的 50 MHz 参考时钟先关三区时钟，再断言 PHY 复位。相同激励下，24 组置位距前沿均为 53.009 ns，距后沿均为 7.315028 µs。该候选的整板慢角新增一处 −0.013 ns removal，位于 DLL 复位同步器。[逐引脚时间戳和复跑脚本](../pds_prj/reports/board/ddr_reset/clock_trials/modelsim.zip) · [候选的原始 STA](../pds_prj/reports/board/ddr_reset/clock_trials/native.zip)

只读监视器记录了两颗存储模型的内部状态。再次训练期间，两颗芯片同步出现两段 RESET 低电平，分别持续 224.264281 和 200.751710 µs。第一段释放后，芯片 0 在 250 ps、芯片 1 在 300 ps 时报错，此时 CKE=0、模型 `init_done=0`。两颗模型距各自在首次运行期间的最后一次刷新均为 232.041244 µs，阈值为 70.200 µs。随板 `bench/mem/ddr3.v` 的 `reset_task` 重置了初始化状态，`cmd_task` 第 1052–1056 行在 CKE 判断前读取 `tm_refresh`，两颗模型都保留了复位前的该值。板上复位脉冲、CKE、刷新和重新训练仍须用实物核验。[双芯片状态、原生日志和模型 SHA-256](../pds_prj/reports/board/ddr_reset/clock_trials/modelsim.zip)

板厂包中的 07 DDR 专项及 10 HDMI/DDR/摄像头例程使用相同的存储模型和参数，两份 `ddr3.v` 及两份 `ddr3_parameters.vh` 分别逐字节一致。最初把额外的参考 PLL 原语并接到测试台，模型在 5.250 µs 报除零 Fatal。表中相位来自分别完成校准和 BIST 的原厂测试台，对齐了相同的外部参考时钟沿。[两份原厂文件的指纹及测量日志](../pds_prj/reports/board/ddr_reset/clock_trials/modelsim.zip)

在工程根目录执行以下 PowerShell 命令可重建时钟对照。恢复脚本验证历史输入的 SHA-256，`--with-model` 将本机板厂 RAR 复制到临时目录供 ModelSim 使用。PDS 驱动调用完整版 `pds_shell.exe -project mes50hp_stitch.pds -run report_timing` 并查询实际布线库。相位 22 工程的严格返回码为 2，两个二次复位命令因原厂模型刷新错误返回 1。[基线恢复包](../pds_prj/reports/board/ddr_reset/placement_trials/previous_source.zip) · [PDS 复跑包](../pds_prj/reports/board/ddr_reset/clock_trials/native.zip) · [ModelSim 复跑包](../pds_prj/reports/board/ddr_reset/clock_trials/modelsim.zip)

```powershell
$python = Join-Path $env:LOCALAPPDATA 'Python/pythoncore-3.14-64/python.exe'
$evidence = '.\pds_prj\reports\board\ddr_reset\clock_trials'
$replay = Join-Path $env:TEMP ('mes50hp_replay_' + [Guid]::NewGuid().ToString('N'))
& $python -m zipfile -e "$evidence/native.zip" "$replay/pds"
& $python -m zipfile -e "$evidence/modelsim.zip" "$replay/sim"
& $python -m zipfile -e '.\pds_prj\reports\board\ddr_reset\placement_trials\previous_source.zip' "$replay/base"
$previous = & $python -B "$replay/base/prepare_previous.py" --with-model
Push-Location -LiteralPath $previous
& $python -B "$replay/pds/replay/replay_pds.py" common_625ps
& $python -B "$replay/sim/replay/warm_pins.py"
& $python -B "$replay/sim/replay/warm_oem.py"
Pop-Location
.\sim\run_all_tests.ps1 -Python $python -Test tb_warp_bilinear -Fault warp
.\sim\run_all_tests.ps1 -Python $python -Test tb_dp_color_blend -Fault blend
.\sim\run_all_tests.ps1 -Python $python
```

从交付包解出 `replay_pds.py` 后，独立重建相位码 22 的整板并重新执行 STA，严格入口实测返回 2。两份布线库的 132 行时钟对摘要和 160 条 DDC 详细路径逐字段一致。另查到 32 个 ISERDES 复位脚的 128 条双角 recovery/removal 路径，最差 +2.585 ns，零负裕量。归档内列出两份不同布线库的 SHA-256。[独立复跑、原生路径和指纹](../pds_prj/reports/board/ddr_reset/clock_trials/portable_replay.zip)

本轮正式源码依次得到退出码 1、1、0。warp 故障在首像素检出 8 LSB 偏差，融合故障检出宽 36 像素的鬼影。恢复正常输入后，六个测试台和四个 Python 工具全部通过。warp 逐像素比较 24,192 次，最大 RGB 误差 0 LSB。融合最差灰阶跳变为 0，DP 鬼影像素为 0，alpha 对照为 1,536。端到端运行 13 帧，严格编译为 0 errors、0 warnings。[实跑日志，包内 project_regression](../pds_prj/reports/board/ddr_reset/clock_trials/modelsim.zip)

### DDR 校准错误路径与逐支路布线

四个字节组的 `gate_check_error` 从 100 MHz UI 时钟送入 50 MHz 复位状态机。在相位码 22、DQS 使用参考时钟下降沿的整板上，将四个原有状态寄存器定位在 `CLMS_94_193`、`CLMS_98_193`、`CLMS_98_197`、`CLMS_102_193` 的 FF2，保留原有组合归约和控制器采样沿。分别对每个源寄存器查询两角 setup/hold，两份布局共得到 448 条原生路径。慢角最差 setup 按字节组如下。[布线库指纹、映射约束、定向查询与逐路径 CSV](../pds_prj/reports/board/ddr_reset/placement_trials/native.zip)

| 整板布局 | DQ0，ns | DQ1，ns | DQ2，ns | DQ3，ns |
|---|---:|---:|---:|---:|
| 只定位复位寄存器，`loc14` | −1.099 | −0.850 | −0.530 | −0.927 |
| 集中四个错误寄存器并调整三条 DQS 支路，`group22` | +0.733 | +0.609 | +0.748 | +0.630 |

`group22` 除 RGMII 外，慢角最差 setup / hold / recovery / removal 为 **+0.609 / +0.137 / +0.100 / −0.107 ns**，快角为 **+1.388 / +0.106 / +0.160 / +0.133 ns**。慢角五个剩余 removal 均落在 DDC 的 RST 对 I/O 时钟下降沿，分别为 CA1 −101 ps、CA2 −107 ps、CA3 −79 ps、DQ0 −1 ps、DQ2 −61 ps。这次原生门禁仍返回 `Some Constraints Violated.`。[九份布线的全局和逐角结果](../pds_prj/reports/board/ddr_reset/placement_trials/summary.json)

另一路尝试在 100 MHz 门控时钟下降沿增加一级错误寄存器。沿用原厂 200/500 µs 等待，两个模型均完成 69 次写地址和 34 拍已知读数据。先在冷启动的 76,614 个有效参考沿上核对控制器输入，再从校准与 BIST 完成的同一 ModelSim 检查点分别恢复 32 次。每次在一个真实字节组的错误线上施加 1 至 4 个 UI 周期的脉冲，覆盖两个发射位置，UI 实测周期为 10.008 ns。直接连接在 360 个注入期间的有效采样上均一致。加寄存器时，上电阶段有 258 次不一致，另有 12 个注入用例共出现 120 次不一致，严格检查返回 1。最初连续注入的两份模拟均在首个真实错误触发停钟后于 5 ms 超时，独立恢复检查点后两份模型均完成全部 32 个用例。[逐用例结果和 ModelSim 原始日志](../pds_prj/reports/board/ddr_reset/placement_trials/modelsim.zip) · [采样计数](../pds_prj/reports/board/ddr_reset/placement_trials/sampling.json)

在工程根目录运行以下命令可重建集中布局，并分别重放原始连接和增加寄存器的模型。布线驱动保留原生 STA 的失败退出码。两个 ModelSim 命令各自从原厂包编译并运行到 BIST 检查点。

```powershell
$evidence = '.\pds_prj\reports\board\ddr_reset\placement_trials'
$replay = Join-Path $env:TEMP ('mes50hp_placement_' + [guid]::NewGuid().ToString('N'))
Expand-Archive -LiteralPath (Join-Path $evidence 'native.zip') -DestinationPath $replay
Expand-Archive -LiteralPath (Join-Path $evidence 'modelsim.zip') -DestinationPath (Join-Path $replay 'model')
Expand-Archive -LiteralPath (Join-Path $evidence 'previous_source.zip') -DestinationPath (Join-Path $replay 'base')
$previous = python -B (Join-Path $replay 'base\prepare_previous.py') --with-model
Push-Location -LiteralPath $previous
python -B (Join-Path $replay 'replay\replay_pds.py') group22
foreach ($variant in @('control625','sample')) {
    $prepared = python -B (Join-Path $replay 'replay\replay_pds.py') $variant --prepare-only
    $stage = ($prepared | Select-String '^STAGE ').Line.Substring(6)
    python -B (Join-Path $replay 'model\replay\replay_gate_errors.py') $stage
}
Pop-Location
```

### 板级引脚与上电检查

官包 `MES50HP_v2.rar` 的 SHA-256 为 `0d4dbec5da3a40d0cf1c4aea4e0516f9b052d3e65d3244f5003efbdd55a35a91`。核对使用 `3_Hardware/原理图` 的底板 V1.0 和核心板原理图。板级布局锁定 156 个不同球位。84 条外设连线从底板外设页经底板 J1–J4、核心板 J2–J5 追到 FPGA Bank 和球位。其中 28 条摄像头信号另以 `DOUBLE-DVP-OV5640-1113.pdf` 的 J17 实际网名、奇偶针号和底板 J16 逐线交叉核对，结果见 `camera_net` 列。反向试验保持右目 PCLK 的针号和底板走线，仅把网名改为 CAM1_PCLK，脚本在 J17.32 报错并返回 1。另核实核心板第 5 页与第 6 页相连的 71 个 DDR 球位，以及第 4、7 页 50 MHz 晶振到 P20 的连线。[原理图逐脚链表](../pds_prj/reports/schematic_pins.csv) · [156 球布局结果](../pds_prj/reports/pins/mes50hp_pad_probe_prr.prt) · [原理图复核脚本](../pds_prj/diagnostics/audit_schematic.py) · [网名错接对照](../pds_prj/reports/schematic_check.log)

| 实板验收顺序 | 观测处和判据 |
|---|---|
| 电源、复位和人机输入 | KEY4 低有效复位。KEY1 切视图，KEY2 切融合，KEY3 清告警。KEY5–8 翻转均衡、动态接缝、OSD 和网络。上电进入全景窄带 DP，四个使能位清零。8 颗 LED 显示诊断，数码管保留核心接口。 |
| 双摄像头和 DDR | 读回两只 OV5640 配置，在两路 DVP 的 FPGA 端量到达时间。用真实 DRAM 反复冷启动、校准并对地址/数据做压力读写，覆盖训练和重新复位。 |
| HDMI | 观测 MS7210 I²C 应答和 `hdmi_configured`，测 PCLK、DE、HS、VS 与 RGB，核对 HS 低有效、VS 高有效以及四视图/三种融合实屏。 |
| 网口 1 | 复位时核 R78 和 PHY strap，读回实际工作模式，在 FPGA 与 PHY 两端同时测 TXC/TXD/CTL 两沿偏斜。按 UDP 6102 接收半行包，长时间统计 FCS 与重组缺包。 |
| PDS 时序验收 | 保留 RTL8211E 源端 ±0.500 ns 和现有五个时钟组。待核对 PGL50H 的输出单元间偏差模型，以及 DDC 在停钟启动和有钟训练时的复位捕获条件。验收依据为生产 FDC 的两角原生 STA、逐位覆盖表与对应实板测量。 |

### ModelSim 离线回归和故障注入

`SIM` 和非 `SIM` 两套工程库均通过 `vlog -vlog01compat -pedanticerrors -lint`，0 Errors、0 Warnings。静态门禁报告 `rtl=21`、`runtime_divmod=0`、`artifacts=0`。六个自检均通过，四个 Python 工具完成语法检查和离线合成图试跑。ModelSim 在全系统测试中按转发 HDMI 时钟重建 13 帧并导出 5 张 PNG。[完整实跑日志](../pds_prj/reports/modelsim/regression.log) · [全景](../sim/out/view0.png) · [带 OSD 的全景](../sim/out/view0_osd.png)

| 检查 | 实跑结果 |
|---|---|
| DVP 同步 | 每路跳过 8 帧，验证双方向 0/1/2 行偏、丢帧锁存与清除、超时恢复。 |
| 透视、双线性和原图 | 比对 24,192 像素，21,843 次有效单目样本，RGB 最大误差 0 LSB。 |
| 均衡、DP 与融合 | 正、负两个 2 EV 场景，原始亮差最高 82 灰阶，残差和最大接缝跳变均为 0。移动目标 DP 重影像素 0，固定 alpha 对照 1,536。 |
| 以太网 | 6 个 UDP 包全部通过长度与 FCS 校验，负载均为 1,032 B。输入连续 7,168 像素，覆盖溢出恢复，实际 FPGA 同沿 TXC 和 PHY 内部延迟 2 ns 模型均通过。 |
| 全机与负向检查 | 13 帧、4 视图、3 融合，检查银行交换、UART 提交、HDMI 采样与 UDP。单独注入 warp 色差引发 `FAIL … error=8`。blend 轮廓故障引发 `FAIL ghost silhouette … width=36`。两次入口退出 1，恢复后全量退出 0。 |

以下命令从工程根目录运行。PDS 的单项 `report_timing` 即使存在负 slack 也会结束，工程入口将该条件转换成退出码 2。时钟、行窗、DP、锁脚四项退出 0，两个 I/O 配置、全核心、共享四 PLL 整板及原厂五 PLL 对照均退出 2。ModelSim 全量退出 0，两项指定故障注入各退出 1。相位码 16 的历史基线工程位流为 2,101,696 字节，SHA-256 为 `ec7c860af5e495c5d478f6a2cc045887d1bc17f25741f751bbc542e4e9b411a2`。生成它的布线库 SHA-256 为 `33358692f9724787c721d7e51e45daa35154fdf03d54ea1aaad1aade3af437de`，元数据标记 `timing_met=false`。[命令、退出码和入口日志](../pds_prj/reports/pds_runs.zip) · [warp 注入](../pds_prj/reports/modelsim/fault-warp.log) · [blend 注入](../pds_prj/reports/modelsim/fault-blend.log) · [工程位流](../pds_prj/reports/board/engineering/mes50hp_board_top.sbit)

Windows PowerShell 5.1 的重定向用 UTF-16 写入原生日志。早期入口把已完成的编译误报为缺失，当前读入器按 BOM 识别编码，仍逐项检查五个 PDS 动作。本机 5.1 环境在生成位流后还曾因缺少 `Get-FileHash` 中断。板级入口现用 .NET 对 ADF 和位流按流计算 SHA-256。PowerShell 5.1.26100.9818 和 7.6.9 对同一布线库及位流算得的指纹均与 Python 独立结果一致，五 PLL 对照涉及的四个原厂文件也通过了 5.1 指纹核验。[原生日志读入器](../pds_prj/diagnostics/pds_timing_paths.py) · [板级入口](../pds_prj/run_implementation.ps1)

在独立源码副本中复跑，94 个生产设计输入的 SHA-256 均与正式版相同。两套完整版 I/O 专项、Lite 完整核心和完整版整板的 PowerShell 入口均以 **2** 退出。四次布线的 912 项 I/O 结果逐项复现。完整核心的 64 行、整板的 124 行 setup/hold/recovery/removal 时钟对统计逐行相同，两个顶层的快慢角 Gray 指针结果也逐位相同。重建整板位流长 2,101,696 字节，SHA-256 为 `e44d9cc80fbb55d4dc41c14be82880914e6415abcdcb0218a7189efa41bbc7f1`。与正式工程位流逐字节比较，仅文件头的生成时间字段有 5 个字节不同。两份位流的 `timing_met` 均为 `false`。同轮 ModelSim 两项故障注入退出 1，恢复后全量退出 0。[四个 PDS 入口的实际命令、原生报告、位流比较与三次 ModelSim 日志](../pds_prj/reports/multicorner_replay.zip)

```powershell
pwsh -NoProfile -File ./sim/run_all_tests.ps1 -Test tb_warp_bilinear -Fault warp
pwsh -NoProfile -File ./sim/run_all_tests.ps1 -Test tb_dp_color_blend -Fault blend
pwsh -NoProfile -File ./sim/run_all_tests.ps1
pwsh -NoProfile -File ./pds_prj/run_implementation.ps1 -Scope strip
pwsh -NoProfile -File ./pds_prj/run_implementation.ps1 -Scope dp
pwsh -NoProfile -File ./pds_prj/run_implementation.ps1 -Scope pins
pwsh -NoProfile -File ./pds_prj/run_implementation.ps1 -Scope clocks
pwsh -NoProfile -File ./pds_prj/run_implementation.ps1 -Scope io
pwsh -NoProfile -File ./pds_prj/run_implementation.ps1 -Scope io -IoZeroReference
pwsh -NoProfile -File ./pds_prj/run_implementation.ps1 -Scope core_pnr
pwsh -NoProfile -File ./pds_prj/run_implementation.ps1 -Scope board -PdsBin 'C:/Library/PDS_2021.4-SP1.2-win64/PDS_2021.4-SP1.2-win64/PDS_2021.4-SP1.2/bin'
pwsh -NoProfile -File ./pds_prj/run_implementation.ps1 -Scope board -OemDdrReference
py -3 -B ./pds_prj/diagnostics/audit_schematic.py --kit MES50HP_v2.rar --pnr ./pds_prj/reports/board/pds_reports.zip ./pds_prj/reports/board_pin_audit.csv ./pds_prj/reports/schematic_pins.csv
py -3 -B ./pds_prj/diagnostics/run_vendor_ddr_sim.py --timing nominal
py -3 -B ./pds_prj/diagnostics/run_vendor_ddr_sim.py --timing nominal --exercise-dll-freeze
py -3 -B ./pds_prj/diagnostics/run_vendor_ddr_sim.py --timing nominal --fault early-ca1
py -3 -B ./pds_prj/diagnostics/run_vendor_ddr_sim.py --timing nominal --fault early-ioclk
py -3 -B ./pds_prj/diagnostics/run_vendor_ddr_sim.py --timing nominal --oem --preserve-signals
py -3 -B ./pds_prj/diagnostics/run_vendor_ddr_sim.py --timing accelerated
py -3 -B ./pds_prj/diagnostics/run_vendor_ddr_sim.py --timing accelerated --exercise-dll-freeze
py -3 -B ./pds_prj/diagnostics/probe_ddr_reset.py baseline sim --timing nominal
py -3 -B ./pds_prj/diagnostics/audit_rgmii_electrical.py ./pds_prj/reports/io/electrical/native.zip ./pds_prj/reports/io/electrical
py -3 -B ./pds_prj/diagnostics/probe_ddr_reset.py gate_neg sim --timing nominal
py -3 -B ./pds_prj/diagnostics/probe_ddr_reset.py split_ui sim --timing nominal
$resetEvidence = Join-Path $env:TEMP ("mes50hp_reset_" + [guid]::NewGuid().ToString("N"))
Expand-Archive ./pds_prj/reports/board/ddr_reset/native.zip -DestinationPath $resetEvidence
foreach ($profile in 'baseline','gate_pos','gate_neg','split_ui','io_neg') {
    py -3 -B ./pds_prj/diagnostics/probe_ddr_reset.py $profile pnr --supplier-phy --pins (Join-Path $resetEvidence 'study_pins.fdc') --timing-fdc (Join-Path $resetEvidence 'study_timing.fdc')
}
py -3 -B ./pds_prj/diagnostics/probe_ddr_reset.py io_neg sim --timing accelerated
```

## 2026-11-21 首轮离线结果

以下为 11 月 21 日当时的试验记录。该日使用 Lite 版和待核实的 TXDLY=0 前提。上方 11 月 22 日结果已按本板原理图更新。复用路径的回归日志、行窗、DP、时钟及管脚报告指向最新运行。

2026-11-21，MES50HP / PGL50H-6IFBG484。PDS 高速 I/O 专项在 52 个端口上命中 228 项边沿和工艺角检查。DVP 与 HDMI 满足所列预算，RGMII 五位存在违例，最差 setup/hold 为 −0.116/−0.462 ns。整板流程停在原厂 DDR3 保护源展开。还原故障注入后，ModelSim 于北京时间 22:04:20 至 22:04:51 完成六个自检，硬件及仿真库均为 **0 Errors, 0 Warnings**，整机连续验证 13 帧。[板级工程](../pds_prj/mes50hp_stitch.pds) · [I/O 汇总](../pds_prj/reports/io/20261121/production/summary.json) · [最终回归日志](../pds_prj/reports/modelsim/regression.log)

## 2026-11-21 PDS 实现记录

21:20 首次板级 PDS 实跑前的工程已还原至私有 GitHub 标签 `archive/pre-pds-20261121-2120`。归档含 118 个文件，92 个 RTL 与 PDS 输入与首次运行副本逐字节一致，六个 ModelSim 自检在还原副本中复跑通过。原始 OV5640 资料包留在本机，SHA-256 记录于标签注释。[归档提交 379efcd](https://github.com/1HFGL/pango-fpga-stitching/commit/379efcddf00d86bb9b8bf99dde8caabc95a8e8c8)

2026-11-21 在本机运行 PDS 2022.2-SP1-Lite build 132640，目标为 Logos PGL50H、速度级 −6、FBG484。各次运行均在独立的 ASCII 临时目录从源码建库。报告中的核心、单模块、时钟和管脚数据各自对应独立顶层，包含关系见下表。

| 实测范围 | 最后完成阶段 | LUT | FF | DRM18K 等效 | APM 等效 | PLL | 最差 setup / hold |
|---|---|---:|---:|---:|---:|---:|---|
| 整板 `mes50hp_board_top`，含原生 DDR3 PHY | Compile 在 IP 展开时中止 | — | — | — | — | — | 无整板布线网表 |
| `top_dual_stitch` 生产尺寸，含双目、帧存仲裁及 64↔256 位桥 | ADS 综合 | 11,297 | 10,766 | 59.5 / 134 | 43.5 / 84 | 3 | 仅综合 |
| `strip_cache_4b` 单目，已包含在核心中 | 布线后多角 STA | 614 | 279 | 20 | 0 | 0 | **+13.589 / +0.241 ns** |
| `dp_seam_finder`，已包含在核心中 | 布线后多角 STA | 1,160 | 403 | 6.5 | 0 | 0 | **+7.151 / +0.147 ns** |
| 四颗 PLL 与三区 DDR I/O 时钟专项 | 布线后多角 STA | 8 | 20 | 0 | 0 | 4 | **+6.520 / +0.271 ns** |
| 52 位高速 I/O 专项，生产延时预算 | 布线后多角 STA | 767 | 470 | 1 | 0 | 3 | **−7.638 / −0.462 ns**。仅统计外部 I/O 为 **−0.116 / −0.462 ns** |
| 全部板级管脚专项 | 映射及布局布线 | — | — | — | — | — | 156 个球位全部锁定 |

核心综合使用器件 LUT 的 26.39%、FF 的 16.77%、DRM 的 44.40%、APM 的 51.79%，锁存器 0。ADS 报告 53 个 DRM18K 和 13 个 DRM9K，36 个完整 APM 和 15 个 SIMD 半块。独立核心把 AXI 和板级接口暴露为 722 个逻辑 I/O，故该顶层只用于面积测量。整板还包含 DDR PHY、控制器、板侧按键和 MS7210 初始化逻辑。资源表各行不可相加。[核心综合日志](../pds_prj/reports/core/synthesize.log) · [核心 RAM 映射](../pds_prj/reports/core/memory.log)

### 整板运行停在 DDR3 IP 展开

`pds_shell.exe -project mes50hp_stitch.pds -run report_timing` 启动 Compile 后，在 `DDR3_50H.v` 第 356 行报 `Verilog-4072`，无法展开 `ipsxb_mcdq_wrapper_v1_2a`。预解析诊断涉及 HMIC_S v1.4 的 57 个保护源文件，出现 `Verilog-4005/4163` 等错误。将板顶移除，只编译用户归档的原版 DDR3 封装，也在原版第 361 行报同一错误。显式导入保护文件、仅在临时副本中规范化文本换行，均复现失败。原厂示例的既有综合网表已经按其 AXI 使用情形优化，其接口无法复用作本工程的通用控制器。[整板编译日志](../pds_prj/reports/board/compile.log) · [IP 预解析诊断](../pds_prj/reports/board/ip-errors.txt) · [原版封装对照日志](../pds_prj/reports/board/vendor-control.log)

**整板实际资源、最差 setup、最差 hold 及未约束路径总数均未取得。** 交付入口检查 PDS 日志和阶段产物，整板退出码为 1。原厂工具在部分失败运行中返回进程码 0。Lite 发行说明列出独立 Timing Analyzer 功能限制，本机批处理 `report_timing` 已在窗口、DP、时钟及高速 I/O 专项导出 Production 多角报告。[PDS 入口](../pds_prj/run_implementation.ps1) · [紫光同创 Lite 发布页](https://www.pangomicro.com/resources/software/pdslite/)

### 共享 DDR PLL、专用布线和 FDC 命中

时钟专项使用生产版 `sys_clk_rst`、原生 PLL0 封装，以及从生产 `DDR3_50H.v` 逐次提取的 PLL 连接、三区 IOCLKBUF 和 IOCLKDIV。三个 OSER8 负载分别锁到 DDR Bank 3 的 F3、K4、N6，各区域一个。专项用一个复位/门控激励代替真实训练状态机。布局布线最终未布通网络数为 0。[专项顶层](../pds_prj/diagnostics/mes50hp_clock_probe.v) · [布线报告](../pds_prj/reports/clocks/mes50hp_clock_probe.prr)

| 源及输出 | 物理 PLL | 专用区域缓冲 | 专项负载 |
|---|---|---|---|
| 原生 PHY PLL0 `CLKOUT0_WL` | `PLL_158_199` | `IOCKGATE_6_312` → `I_GTP_IOCLKBUF_0` | F3 |
| 原生 PHY PLL0 `CLKOUT0_WL` | `PLL_158_199` | `IOCKGATE_6_188` → `I_GTP_IOCLKBUF_1` | K4 |
| 共享 `master_pll.pll/CLKOUT0_WL` | **`PLL_158_179`** | **`IOCKGATE_6_64` → `I_GTP_IOCLKBUF_2`** | N6 |

两颗 DDR PLL 共用 P20 和原生全局参考缓冲。PDS 在原生 IOCLKDIV 前自动插入一只 IOCLKBUF，记录为 `DeviceMap-4006`。DDR 分支保留专用布线检查。转接板右目 PCLK 位于 W6 普通 I/O，FDC 的唯一普通布线例外仅作用于该输入。实际训练寄存器 `phy.u_ddrphy_top.ddrphy_reset_ctrl.ddrphy_ioclk_gate` 的 `CLMA_150_192:FF3` 绑定仍须在整板展开成功后核验。[物理时钟资源报告](../pds_prj/reports/clocks/clock_utilization.txt) · [生产时钟约束](../pds_prj/constraints/mes50hp_timing_template.fdc)

时钟专项 STA 的 Clock Summary 命中 **15/15** 项。三个主时钟为 20 ns 的板载和左右 PCLK 约束。十二个生成时钟涵盖 50 MHz 控制、24 MHz 视频参考、49.20 MHz 视频及 HDMI 转发、100 MHz UI 与训练门控、三个 400 MHz I/O 区和三路 RGMII 相关时钟。TX 数据时钟波形为 `{0 4}` ns，TX90 和转发 TXC 均为 `{2 6}` ns，周期 8 ns。Clock Groups 包含共同振荡器派生的 13 项和两组独立 PCLK。[专项 STA](../pds_prj/reports/clocks/mes50hp_clock_probe.rtr)

### BRAM 推断和修复对照

单目窗口的四个 5120×16 逻辑 Bank 在首次综合时被 ADS 扩为 8192×16，占 32 块 DRM18K。按原读写节拍分成每 Bank 五个 1024×16 页后，每目 **4×5=20 块**。核心映射表中左右两目一共 40 块。窄深度标签映射为分布式 RAM。DP 回溯表保留 128×240×2 有效位，物理映射为 4 个 16K×1 DRM18K，另有 5 个 DRM9K 用于代价、能量和接缝表。[修复前 RAM 报告](../pds_prj/reports/baseline/strip-memory.log) · [窗口最终映射](../pds_prj/reports/strip/memory.log) · [DP 最终映射](../pds_prj/reports/dp/memory.log)

DP 首次慢角最差 setup 为 **−3.014 ns**，路径从单元能量 BRAM 输出穿过串接的最大值比较器。改用平衡比较树，在已有 NEIGHBORS 拍锁存峰值，保持每个降采样单元的处理拍数与回溯结果。相同器件、频率和默认 PNR 设置复跑后，慢角 setup 为 **+7.151 ns**，快角 hold 为 **+0.147 ns**。窗口和 DP 在慢、快角的 setup/hold 失败端点均为 0，窗口时钟组统计 623 个端点，DP 统计 1,446 个端点。[初次 DP STA](../pds_prj/reports/baseline/dp-before.rtr) · [最终 DP STA](../pds_prj/reports/dp/dp_seam_finder.rtr) · [窗口 STA](../pds_prj/reports/strip/strip_cache_4b.rtr)

### 未约束路径与外部接口

下表按 PDS 日志中 `Timing-4086` 和 `Timing-4087` 的端口位名称去重。每个 I/O 位可以连接多条内部路径。完整板顶的未约束路径总数仍需等 DDR3 IP 成功展开、布线后统计。

| 运行 | 缺输入时序约束的端口位 | 缺输出时序约束的端口位 | 范围 |
|---|---:|---:|---|
| 整板 | 未取得 | 未取得 | DDR3 IP 展开中止 |
| 窗口 | 123 | 133 | 独立模块的内部流接口被提升为顶层测试端口 |
| DP | 106 | 12 | 同上 |
| 时钟专项 | 1 | 12 | 系统复位输入，8 位诊断 LED、3 个区域负载输出和 TX_CTL |
| 52 位高速 I/O 专项 | 1 | 2 | `sys_rst_n`、诊断输出 `led[0]` 和 `led[1]`。52 位数据和控制、4 个接口时钟均命中 |

专项把左右 PCLK 和板载振荡器派生时钟划为三个异步组。PDS 分别对各 DVP 接口使用其随路 PCLK，周期取 20 ns，高电平取 10 ns。锁定的四个参考时钟球位为左 PCLK T12、右 PCLK W6、HDMI PCLK M22 和 RGMII TXC G16。时钟组豁免涉及的跨域传递须另验 CDC。

### 52 位高速 I/O 布线后时序

本机 PDS 2022.2-SP1-Lite build 132640 在 PGL50H-6FBG484 上对两组输入预算分别完成综合、映射、布局布线及 Production 慢角和快角 STA。专项实例化工程中的 `sys_clk_rst`、两路 `dvp_rx_channel`、`hdmi_tx_packer` 和 `eth_udp_tx`，用视频域图样寄存器激励输出。PRT 锁定 52 位数据和控制及 4 个接口时钟，PCF 中的球位、I/O 电平和标准均与板级核对表一致。每块布线网表另做 20 次逐输入查询及 1 次逐输出端点查询。核对器在原始 RTR 中逐条读取引脚、发射沿、采样沿、快慢角、外延时的符号和 slack。生产预算共命中 **228/228** 项，即 47 个单沿位和 5 个双沿位各查 setup、hold 及两个角。[52 位明细](../pds_prj/reports/io/20261121/production/io_bits.csv) · [228 项路径](../pds_prj/reports/io/20261121/production/io_paths.csv) · [原生布线与 STA 报告包](../pds_prj/reports/io/20261121/production/pds_reports.zip)

| 接口与采样沿 | 位数 | 最差 setup，ns | 最差 hold，ns |
|---|---:|---|---|
| 左 DVP，上升沿采样 | 10 | +1.044，快角，`cam_l_href` | +0.985，慢角，`cam_l_data[7]` |
| 右 DVP，上升沿采样 | 10 | +1.634，快角，`cam_r_vsync` | +0.306，慢角，`cam_r_data[0]` |
| MS7210，PCLK 上升沿 | 27 | +15.006，慢角，`hdmi_rgb[6]` | +0.172，快角，`hdmi_rgb[22]` |
| RTL8211E，TXC 上升沿 | 5 | **−0.116**，慢角，`eth_txd[1]`、`[2]` | **−0.328**，慢角，`eth_txd[0]` |
| RTL8211E，TXC 下降沿 | 同 5 位 | **−0.043**，慢角，`eth_txd[1]`、`[2]` | **−0.462**，慢角，`eth_txd[0]` |

**OV5640。** SCCB 表写入 `0x4740=0x23`。随板原厂《自动对焦摄像模组应用指南》v2.13 第 27 页给出 bit 5 置位时数据在下降沿输出，RTL 在上升沿采样。产品规格表 6-7 给出行帧时序，表 8-5 给出像素时钟范围。核到的资料没有规定 D[7:0]、HREF、VSYNC 相对 PCLK 的最小和最大引脚延时。原厂硬件说明 §6.1 将 FPGA 端相对到达时间写为传感器输出延时加上数据与时钟的走线延时差。随板原厂资料见本地 `OV5640资料.rar` · [OmniVision 产品规格](https://device.report/m/8b7ccce47be09c6f3f605ac0d928684a5aa6f0c733eb35742e7bc40c367e6662) · [OmniVision 硬件应用说明 §6](https://device.report/m/b2f85b8385c9b7b7ef7e1996a9ed254ea3a4ece082a3373e2c056d448aa7297c)

以各自 PCLK 下降沿为零点，输入延时取零的参考布线给出 20 位公共可接受窗口 **[−5.257, +9.391] ns**。向内取整后的 **[−5.000, +9.000] ns** 是对摄像头和 PCB 提出的验收预算。带此预算独立重跑后，左、右 10 位公共窗口分别为 **[−5.985, +10.044]** 和 **[−5.306, +10.634] ns**。窗口下限等于 FDC min 减去最差 hold，上限等于 FDC max 加上最差 setup。HREF、VSYNC 使用同一外部验收窗口，其实际跳变相位须分别实测。[生产 DVP 预算](../pds_prj/constraints/mes50hp_dvp_budget.fdc) · [零参考逐位结果](../pds_prj/reports/io/20261121/reference/io_bits.csv) · [零参考原生报告](../pds_prj/reports/io/20261121/reference/pds_reports.zip)

**MS7210。** 宏晶 HJ-BMJL-PD-002 B/0 表 11.1 与图四规定 SDR 上升沿采样，最小建立 **0.879 ns**、最小保持 **0.220 ns**。手册注明数值来自原厂仿真。生产 FDC 以实际转发的 `hdmi_pclk` 为基准设置 max **+0.879**、min **−0.220 ns**。表中的裕量按板外数据与时钟等延时计算。最紧的 `hdmi_rgb[22]` 只容许数据相对 PCLK 再提前 **0.172 ns**。[宏晶手册，第 13–14 页](https://datasheet.lcsc.com/datasheet/pdf/e4439f1d9c6dbcdd582eb2467d0e45cf.pdf?productCode=C2914249) · [生产输出 FDC](../pds_prj/constraints/mes50hp_io.fdc)

**RTL8211E。** Realtek Rev. 1.8 图 32、表 67 给出无 PHY 附加延时模式的接收端时钟相对数据偏斜 `TskewR` 为 **1.0–2.6 ns**。按 FPGA 已转发延后 2 ns 的 TXC、千兆 8 ns 周期、标称 50% 占空比和 `TXDLY=0` 建模。每个采样沿前至少留 1.0 ns，至下一次数据跳变至少留 4.0−2.6 = 1.4 ns，所以上下沿均设置 max **+1.000**、min **−1.400 ns**。手册另列集成延时模式的接收建立/保持各 1.0 ns，且 `TXDLY=1` 会额外延迟 TXC 约 2 ns。板厂手册表 3-1 确认所用网口 1 的连接，现有资料未给出本板 `TXDLY` 实装或寄存器读回值。[Realtek 原厂手册，图 32、表 67](https://file.hstatic.net/1000180878/file/rtl8211e_g_-vb_vl_-cg_datasheet_1_8.pdf) · [MES50HP 硬件手册，网口 1](https://www.meyesemi.com/upload/202506161412338.pdf)

RGMII 五位均有 setup 和 hold 违例。上升沿两项各有 5 位失败，下降沿 setup 有 4 位、hold 有 5 位失败。以 Δ = 数据 PCB 延时 − 时钟 PCB 延时表示板外偏斜，在本次模型下所有端点同时满足 setup 需要 Δ ≤ −0.116 ns，同时满足 hold 需要 Δ ≥ +0.462 ns。单独平移转发时钟不能同时消除两端违例。整个专项的最差 setup **−7.638 ns** 来自视频域 `ethernet/meta[1][21]` 到发送域 `ip_check[15]`。该跨时钟路径保留计时，最差 hold **−0.462 ns** 落在 RGMII 引脚。快角全专项最差 setup/hold 为 **−5.156 / −0.126 ns**。[两角摘要与全部未约束端口](../pds_prj/reports/io/20261121/production/summary.json)

约束检查记录 0 个错误、19 条复用球位提示 `ConstraintEditor-2002` 和 60 条端口方向取自 HDL 的提示 `ConstraintEditor-2005`。右目 PCLK 的 W6 普通时钟路由仍报告 `Place-2028`、`Route-2036`。在临时 RTR 副本中删去 TXD[0] 下降沿路径，核对器检出缺项。反转 HDMI hold 外延时符号，核对器检出符号错误。两组交付结果均从完整原始 RTR 提取。[检查程序](../pds_prj/diagnostics/audit_io_timing.py) · [各专项原有未约束端口](../pds_prj/reports/unconstrained-ports.csv)

更新 FDC 后于北京时间 23:39:38 至 23:40:04 在当前工作树重跑 `sim/run_all_tests.ps1`。六个自检通过，八条编译与仿真统计均为 0 Errors、0 Warnings，临时仿真库和 transcript 已清理。另从同一入口复跑 `-Scope clocks`，15 个时钟和共享 PLL 到 DDR 区域 2 的专用路由全部命中，跨角最差 setup/hold 仍为 +6.520/+0.271 ns。[本次 ModelSim 原始日志](../pds_prj/reports/modelsim/io-regression.log)

#### 板上待测项

| 项目 | 板上须补的证据 |
|---|---|
| 双路 DVP | 在 FPGA 引脚处相对各自 PCLK 下降沿测量 8 根数据及 HREF、VSYNC 的最早、最晚跳变，计入转接板、连接器与底板上各线相对时钟的走线延时差。左右目分别与 −5/+9 ns 预算对照，并记录 PCLK 频率及高低脉宽。 |
| HDMI 并行输入 | 获取 27 条线相对 PCLK 的 PCB 延时上下限，核对 MS7210 工作模式及实际采样沿，在接收引脚测最紧 RGB[22] 的保持窗口。 |
| RGMII 发送 | 核对所装 PHY 型号、TXDLY 电阻与复位锁存或 MDIO 读回，在 PHY 引脚上下沿测 TXC/TXD/TX_CTL 偏斜与高低脉宽。按确认的模式、每位走线延时和占空比重新计算 min/max，并复跑多角 STA 关闭五位违例。 |

### MES50HP 管脚与电气设置

按底板手册连接表、双目转接板 `DOUBLE-DVP-OV5640-1113.pdf` 的 J17 原理图及 PGL50H FBG484 封装核对。156 个信号逐位比对，板级管脚专项使用生产顶层的同一份端口声明和完整引脚 FDC。实际 PRR/PRT 中 **156/156** 个网络名称和球位一致，全部标记 `YES`，重复球位 0。Bank 0、1、2、3 分别为 **15、40、30、71** 位。板厂用户手册的局部原理图和用户归档的转接板图纸是本次核对依据，实际板号、装配电阻和走线偏斜尚待实物核对。[逐针核对表](../pds_prj/reports/board_pin_audit.csv) · [PDS 锁脚报告](../pds_prj/reports/pins/mes50hp_pad_probe_prr.prt) · [MES50HP 原厂手册](https://www.meyesemi.com/upload/202506161412338.pdf)

| 接口 | 核对结果 |
|---|---|
| DDR3 | Bank 3 使用 1.5 V。DQ、地址、控制使用 SSTL15_I，CK、DQS 差分对使用 SSTL15D_I。按原厂 PHY 电气模板选 7.5 mA，32 位 DQ 及四对 DQS 的接收端接为 60 Ω。IP 模板示例的 DQ 片内参考系数为 0.45。本工程按手册标称 0.75 V，选择 0.5×VCCIO，已在 32 位 DQ 的 PCF 中逐位核实。映射生成的 PCF 可逐位复核。 |
| 参考资料差异 | 整机例程 FDC 使用 HSTL，原厂 IP 的 `pnr/ddr_test.fdc` 使用 SSTL，且部分 DQ、DM 的示例球位及第 4 对 DQS 极性与 MES50HP 手册不同。板级 LOC 取 MES50HP 手册，电气制式取手册与 IP 模板共同支持的 SSTL。第 4 对 DQS 为 E3/E1。板卡额外列有 A15/R7，本设计的 PHY 接口为 A[14:0]。 |
| 双目转接板 | 28 位 DVP/SCCB/复位逐一从转接板 J17 对到底板 40 针口及 FPGA 球位。U27 向两个传感器提供同源 24 MHz，两个复位分别为 W10、AB4，PCLK 分别为 T12、W6。PWDN 由转接板电路处理。 |
| HDMI、串口、网口 | MS7210 的 RGB[0:23] 对应 HD_TX_D0..23，PCLK M22，SCL/SDA P17/P18，共享硬件复位 R17。CP2102 的 FPGA TX/RX 为 R9/R8。网口 1 的 TXC G16、TX_CTL B18、TXD[0..3] F17/D17/C18/A18、复位 B20。 |
| 八键与 LED | KEY1/2/3 为视图、融合、清错，KEY4 为系统复位。KEY5..8 依次切换颜色补偿、DP、OSD 和以太网，复位后四位全零。核心保留数码管接口。整机 TB 经外部按键引脚验证抖动、长按单次翻转及释放保持。 |

Bank 0/1/2 使用手册默认的 3.3 V 装配，Bank 3 使用固定 1.5 V。芯片 I/O 手册说明了 SSTL15 输入参考、电流和终端选项。管脚专项只执行到 PNR。板上 DDR 读写训练和实测眼图仍是独立验收项。[实际电气 PCF](../pds_prj/reports/pins/mes50hp_pad_probe.pcf) · [生产引脚约束](../pds_prj/constraints/mes50hp_pins.fdc) · [紫光同创 Logos I/O 手册](https://pangomicro.com/en/uploads/73694820_1711095889.pdf) · 用户提供的转接板资料及例程见本地 `OV5640资料.rar`

### PDS 复现命令

在工程目录运行以下入口。六次运行的预期退出码依次为 1、0、0、0、0、0。本机 PDS 实际调用为 `pds_shell.exe -project <临时工程>/mes50hp_stitch.pds -run <action>`。board、strip、dp、clocks 的 action 为 `report_timing`，core 为 `synthesize`，pins 为 `pnr`。脚本打印独立工作目录，保留原始阶段报告。[运行入口](../pds_prj/run_implementation.ps1)

```powershell
Set-Location -LiteralPath 'D:\Project\fpga_contest\紫光同创'
.\pds_prj\run_implementation.ps1 -Scope board
.\pds_prj\run_implementation.ps1 -Scope core
.\pds_prj\run_implementation.ps1 -Scope strip
.\pds_prj\run_implementation.ps1 -Scope dp
.\pds_prj\run_implementation.ps1 -Scope clocks
.\pds_prj\run_implementation.ps1 -Scope pins
```

以下两条命令分别复现零参考与生产预算结果。每次均从源码运行 `pds_shell.exe -project mes50hp_stitch.pds -run report_timing`，再为 21 个查询分别进入独立目录运行 `pds_shell.exe -file report_io_paths.tcl`，读取同一份 `mes50hp_io_probe_pnr.adf`。从空目录复跑后，两组逐位结果均与首次导出一致。实测两个 PowerShell 入口进程均在生成报告后以 **2** 退出，标记已发现的时序违例。归档的生产与参考布线数据库 SHA-256 分别以 `d39a760f3b0d`、`b65f226c06db` 开头，完整摘要见对应 JSON。报告包内保存实际执行的 21 份 Tcl、原始 RTR、锁脚表、FDC、约束检查与原生日志。[生产报告包](../pds_prj/reports/io/20261121/production/pds_reports.zip) · [零参考报告包](../pds_prj/reports/io/20261121/reference/pds_reports.zip)

```powershell
Set-Location -LiteralPath 'D:\Project\fpga_contest\紫光同创'
$ioPython = 'C:/Users/YUAN/AppData/Local/Python/pythoncore-3.14-64/python.exe'
pwsh -NoProfile -File ./pds_prj/run_implementation.ps1 -Scope io -IoZeroReference -Python $ioPython -EvidenceDir ./pds_prj/reports/io/reference
pwsh -NoProfile -File ./pds_prj/run_implementation.ps1 -Scope io -Python $ioPython -EvidenceDir ./pds_prj/reports/io/production
```

## ModelSim 实跑命令和日志

环境为 Windows、PowerShell、ModelSim SE-64 10.6e、Python 3.14.5、NumPy 2.4.5、OpenCV 4.13.0、Pillow 12.2.0。在工程目录分别运行以下命令，退出码依次为 **1、1、0、0**。前两项均由指定的像素断言触发。

```powershell
Set-Location -LiteralPath 'D:\Project\fpga_contest\紫光同创'
.\sim\run_all_tests.ps1 -Test tb_warp_bilinear -Fault warp
.\sim\run_all_tests.ps1 -Test tb_dp_color_blend -Fault blend
.\sim\run_compile_check.ps1
.\sim\run_all_tests.ps1
```

统一入口在 `%TEMP%\pango_<GUID>` 内通过 `mklink /J` 联接 `rtl`、`sim` 和 DDR IP 源码目录 `ddrip`。实际编译包括 21 个项目 RTL、硬件库中的两份公开厂商封装、仿真库中的六个测试台。器件原语及加密 DDR 控制器留给 PDS 绑定。以下为从临时工作目录展开的命令。[回归入口](../sim/run_all_tests.ps1) · [静态检查](../sim/check_rtl.py) · [源文件顺序](../sim/filelist.f)

```powershell
$bin = 'C:/Library/modelsim/win64'
$project = 'D:/Project/fpga_contest/紫光同创'
$python = "$env:LOCALAPPDATA/Python/pythoncore-3.14-64/python.exe"
$scripts = Join-Path $project 'scripts'
$rtl = @(Get-Content sim/filelist.f | Where-Object { $_ -match '^\.\./rtl/.*\.v$' } | ForEach-Object { $_.Substring(3) })
$benches = @('tb_top_skeleton','tb_dvp_sync_mon','tb_warp_bilinear','tb_dp_color_blend','tb_eth_udp_tx','tb_full_system')
$tbFiles = @($benches | ForEach-Object { "sim/$_.v" })
& $python -B "$project/sim/check_rtl.py"
& "$bin/vlib.exe" hardware
& "$bin/vlog.exe" -work hardware -vlog01compat -pedanticerrors -lint '+incdir+rtl/include' @rtl ddrip/rtl/pll/ipsxb_ddrphy_pll_v1_0.v ddrip/DDR3_50H.v
& "$bin/vlib.exe" work
& "$bin/vlog.exe" -work work -vlog01compat -pedanticerrors -lint '+incdir+rtl/include' '+define+SIM' @rtl @tbFiles
$pyFiles = @(Get-ChildItem -LiteralPath $scripts -Filter '*.py' | ForEach-Object { $_.FullName })
& $python -X pycache_prefix=cache -m py_compile @pyFiles
& $python -B "$scripts/calib_stereo_h.py" --self-test
& $python -B "$scripts/uart_push_params.py" --self-test
& $python -B "$scripts/pc_host_terminal.py" --self-test
& $python -B "$scripts/fixed_golden_model.py" --params calibration.json --left checker_left.png --right checker_right.png --out checker_panorama.png
& $python -B "$scripts/fixed_golden_model.py" --vectors .
foreach ($name in $benches) {
    & "$bin/vsim.exe" -c -t 1ps -onfinish stop "work.$name" -do run.do
}
& $python -B "$scripts/pc_host_terminal.py" --check-wire wire.hex
& $python -B "$scripts/fixed_golden_model.py" --frames . --out "$project/sim/out"
```

`run.do` 依次执行 `onerror {quit -code 1 -f}`、`run -all`、`quit -f`。入口核对每个测试台的通过标记、全部编译/仿真汇总及错误文本。成功与故障注入均经过 `finally`，逐个用 `cmd.exe /d /c rmdir` 拆除联接，再检查临时目录的绝对路径和重解析点并清理。最终运行摘要如下。

```text
hardware vlog  Errors: 0, Warnings: 0    Top level modules: mes50hp_board_top
work vlog      Errors: 0, Warnings: 0
Clock tree: PLL=4 cascade_hops=1 PFD_MHz=50,50,24,25 VCO_MHz=1200,1200,984,1000
STATIC PASS rtl=21 runtime_divmod=0 ddr_ref=clk_50m ddr_pads=15 root=mes50hp_board_top artifacts=0
SKELETON_COMPILE_AND_ELAB_PASS
tb_dvp_sync_mon PASS skipped=8 each_pixels=35 tested_offsets=0,1,2 both_leads=1 drop_latch_clear=2 zero_line_skew_cycles=5 glitches=0 timeout_recovered=1
tb_warp_bilinear PASS pixels=24192 valid_eye_samples=21843 max_rgb_lsb=0 tilt_span=27 tilt_samples=1669 black_holes=0
tb_dp_color_blend PASS signs=2 raw_luma_delta=82 residual=0 max_gray_jump=0 DP_ghost=0 alpha_ghost=1536 disparity_samples=1536 rows=64 seam_range=126..130 fallback=15749 wide_span=260 exact_pixels=261 q8_holds=4
tb_eth_udp_tx PASS packets=6 payload=1032 FCS_ok=6 input_pixels=7168 overflow_recovered=1 reset_ticks=1500000 reset_ms=12 txc_delay_ns=2
tb_full_system PASS frames=13 views=4 blends=3 pano_pixels=216320 bar_pixels=432640 glyph_pixels=21294 distinct_changes=13 bank_changes=17 bursts64=3747 bursts4=3746 UDP_packets=720 dp_pixels=4953 UART_crc_commit=1 queued_commits=2 rejected_bad_pair=1 midframe_switches=11 default_raster_clocks=818688 MS7210_writes=49 burst_lengths=64 BCD_values=256 SCCB_kHz=200 diag_snapshots=20 osd_green=188 osd_yellow=224 osd_red=262 blind_box=272 balanced_pixels=15219
host wire oracle: 2 IPv4 checksums, 2 Ethernet FCS, 1024 ordered RGB565 pixels
PASS 6 testbench(es). Temporary library and transcript removed.
```

## 已离线验证项

### 硬件分支、板级时钟和静态门禁

`mes50hp_board_top` 真实例化 `core`、`phy` 和 `hdmi_init`。15 组 DDR 物理端口覆盖 `mem_dq[31:0]`、两组 4 位 DQS、地址、Bank、DM、差分时钟、命令、复位和终端控制。MS7210 的 SCL/SDA 直接连到板级引脚。扩展板 U27 同时驱动两目的 XCLK，两路硬件复位分别从板顶引出。五条视频/预取流的语义及各级相对延迟见接口契约。[板级顶层](../rtl/board/mes50hp_board_top.v) · [接口契约](INTERFACE_CONTRACT.md)

| 实例和输入 | PFD / MHz | VCO / MHz | 输出及用途 | 上游 PLL 跳数 |
|---|---:|---:|---|---:|
| `phy.u_ipsxb_ddrphy_pll_0`，板载 50 MHz | 50 | 1200 | /3 得 400 MHz 至 DDR I/O 区域 0、1，再经原生 IOCLKDIV /4 得 UI 100 MHz。/12 得训练门控参考 100 MHz | 0 |
| `core.u_sys_clk_rst.master_pll`，同一缓冲后的板载 50 MHz | 50 | 1200 | /3 得 400 MHz 至 DDR 区域 2，保留原生训练门控。另两路独立 /24 得控制 50 MHz、/50 得内部视频参考 24 MHz | 0 |
| `video_pll`，24 MHz 经 `GTP_CLKBUFG` | 24 | 984 | /20 得 49.20 MHz | 1 |
| `ethernet_pll`，板载 50 MHz /2 | 25 | 1000 | 两路 /8 得 125 MHz，TXC 对应边沿落在数据时钟沿后 2 ns | 0 |

原厂例程的 `place_route/clock_utilization.txt` 列出两颗 DDR PHY PLL 和一颗例程像素 PLL。同一例程 `synthesize/run.log` 记录了 0 个 APM，可用作 DDR IP 的乘法器预算依据。当前工程保留 DDR 的两个物理时钟源，将第二颗的备用输出用于系统时钟。两颗 PHY PLL 共用振荡器缓冲、训练复位和 400 MHz 输出门控，原有三个区域的 IOCLKBUF 连接保留。工程有 67 个 IP 输入。逐文件比较用户归档的 SHA-256，66 个一致。唯一适配文件 `DDR3_50H.v` 的原版摘要为 `ae813469959c26acc528a7348dc6da3df55cecf892182c9cb4bbabc8301ef6f3`，板级版为 `885f15e2facc6f7dc82469e1116380ea69fd38df029e7cfdf48e6d5d241a3cd8`。再生成 IP 后需要重施这份接口与分频适配，统一入口会检出原版覆盖。[DDR 开放封装](../pds_prj/ip/DDR3_50H/DDR3_50H.v) · [参考 PLL 封装](../pds_prj/ip/DDR3_50H/rtl/pll/ipsxb_ddrphy_pll_v1_0.v) · 原始资料见本地 `OV5640资料.rar`

4/5 颗 PLL、最大一级级联，最低 PFD 24 MHz，高于本工程的 10 MHz 门限。VCO 按 DS02001 表 4-9 的 600–1250 MHz 核对。`CLKIN_SEL_EN` 接低，`LOOP_MAPPING_EN` 关闭，静态零相位采用原厂编码 16 对应的粗调 0、细调 0，以太网第二输出增加两个 VCO 周期。FDC 定义主时钟、UI、三个 DDR I/O 区、控制、摄像头参考、视频、RGMII 两相和转发时钟，两个独立摄像头 PCLK 分别成组。[Pango 数据手册](https://www.pangomicro.com/en/uploads/43087615_1711095655.pdf) · [GTP 原语手册](https://pangomicro.com/en/uploads/41390768_1711095922.pdf) · [FDC](../pds_prj/constraints/mes50hp_timing_template.fdc)

静态检查遍历全部 `rtl/**/*.v`，处理注释、字符串、`timescale` 和编译期 `localparam` 后，运行时 `/` 和 `%` 均为 0。预生成常量查表、串行恢复除法和 Double-Dabble 均保留。PDS、ModelSim 与磁盘的 21 项清单逐项一致。板级参考直连、原生 UI 时钟、DDR 物理端口和源码 PLL 树通过检查，hardware 库编译只报告一个顶层。工作区扫描覆盖临时库、transcript、缓存、PPM、HEX 与 WLF，结果为 0。原厂 2022.1 工程示例使用工程工作目录，样例没有可核对的全局 incdir 配置。保留只含一条 include 的转发文件，所有宏仍取自冻结头文件。[PDS 头文件转发](../pds_prj/stitch_params.vh)

### 模块、激励和测量结果

| 模块 | 检查方法 | 结果 |
|---|---|---|
| `sys_clk_rst`、`sccb_dual_master`、MS7210 | 独立时钟、双传感器总线解码及首笔 NACK。另用真实 50 MHz 参数测 SCCB 边沿 | 默认 SCL 周期 5000 ns，START 后先落 SCL，再保持一个 1240–1260 ns 子相位才切首个 SDA。双 OV5640 经 90 项表完成 VGA RGB565、HTS 1600、VTS 500 配置。`3503=07`、`3406=01` 关闭独立自动曝光与白平衡。板级 HDMI 从机解码 49 笔、196 字节，CRC32 为 `C92F08FA` |
| `dvp_rx_channel` ×2、`cam_sync_mon` | 跳帧、分别删去左右各一像素，注入双向 VSYNC 偏移和同侧重复 | 两路各跳 8 帧，各验 35 个 RGB565 像素，两个告警均置位及清零。0/1 行通过、2 行拒绝。两路相隔 5 个控制时钟且行差为 0 的整个等待区间低脉冲数为 0。缺对端超时及后续恢复通过 |
| `ddr3_frame_hub`、64→256 位桥 | 独立扫 1–64 个 64 位拍，原生地址与首数据同拍、读写停顿、逐字节选通和尾拍补齐。整机逐拍监测读写 bank | 64 种长度、每方向 2080 个主口数据拍全部匹配。整机 17 次读 bank 切换均在场消隐内。3747 次 64 拍、3746 次 4 拍写突发。显示中 bank 收到 0 笔写入。右目损坏的帧标记 17 未发布 |
| `calib_param_reg`、`board_hmi_ctrl` | 坏 XOR 后发送正确参数，在同一帧内连续排队两次不同提交 | 坏帧被拒，后两次分别在相邻 SOF 生效，活动矩阵和编辑矩阵共两组。11 次画面中途按键在下一帧边界生效，板级清错通过。另验证 3 拍抖动被滤除、4 个选项键各锁存一次、长按 65 拍与释放均保持。8 位 BCD 输入 0..255 全部逐位匹配 |
| `warp_coord_gen`、`strip_cache_4b` ×2、`bilinear_interp` ×2 | 7 组 Python 整数参考，包括非平凡分母、变号、极点、原图、左右相反倾角与跨 32 行缓存回绕 | 24,192 个输出位置，21,843 个有效单目样本。坐标、有效位及边带一致，RGB 通道最大 **0 LSB**。单行有效源行跨度 **27 行**，倾角统计 **1669** 个有效左目坐标，**0 个有效像素黑洞** |
| `color_equalizer` | 互换左右两种 ±2 EV 曝光关系并叠加通道色差，48 帧预热。从原始像素另算 Q3.9 目标增益 | 压力用例原始亮差 **82 灰阶**，补偿后最大背景亮差 **0**。整机独立整数参考在第 13 帧检验全部色彩，包括饱和和舍入 |
| `dp_seam_finder`、`alpha_blender` | 两目运动目标相差 12 px、宽 24 px。DP ±16 px 羽化与全重叠羽化平行比较，核对实际接缝与轮廓段数 | 共 64 条测量行，缝位置 126..130。1536 个显著视差样本中，全宽羽化鬼影 **1536**、DP 鬼影 **0**。最大接缝亮跳 **0 灰阶**。15,749 个降级输出与全宽基准相同 |
| 宽羽化保护 | `end-start=260`，DP 降级。对 261 个位置逐点检查权重和像素 | 261 个内部 Q0.12 权重严格递增，0 回绕。输出按约定量化为 0..256，共 257 个 Q0.8 值，实测相邻持平 **4 次**、逆向 **0 次** |
| `vout_timing_gen`、`hdmi_tx_packer` | 并行运行生产默认一整帧，逐拍对坐标、消隐和极性。板顶 HDMI 引脚作像素采样 | 818,688 拍、614,400 个有效像素、491,520 个全景像素。HS 低有效、VS 高有效。按 49.20 MHz 计算 60.09615 Hz |
| `osd_overlay`、诊断 CDC | 17 位诊断邮箱锁存/应答。独立整数几何计算缩小帧两条导引、三根横线和双盲区框 | 场消隐完整采纳 20 个诊断快照。13 帧共检查 432,640 个三路栏区像素，含 21,294 个字形像素。216,320 个全景像素。OSD 帧绿/黄/红导引像素 188/224/262，另有红框 272 个。15,219 个无遮挡像素的颜色因均衡发生可验证变化 |
| `eth_udp_tx` | 从物理 RGMII 上升、下降沿采字节，检查 IFG、全载荷和 FCS。加速输入造成旁路缓存满，另运行默认复位计数 | 6/6 个包 CRC32 正确，7168 个输入像素保持原节拍，过载后恢复。默认复位从发送域同步释放计 **1,500,000 拍 / 12 ms**。TXC 两个边沿均落在数据时钟对应沿后 **2 ns** |
| 四个 Python 工具 | 四脚本 py_compile。合成棋盘标定、定点渲染、168 字节 UART 生成、乱序/丢片/重复及 65535→0 帧号回绕验证。主机 U 键注入串口 OSError | 原棋盘 35 个内点，最大纵向残差 **0.02150 px**。更宽棋盘原始重叠 320..639，居中 DP 为 352..607。分别运行两个 CLI 分支并解码 UART 文件，寄存器 0x20/0x21 均与对应边界相符。串口异常被报告，接收循环可继续。真实主机解码器核对线上两包 IPv4 校验和及 FCS，重组 1024 个有序像素 |

固定模型与浮点参考在同一棋盘共同有效区的左/右最大纵向差为 0 / 0.273923 px，最大 RGB 单通道差为 0 / 28。定点合成棋盘中央接缝最大跳变 4 灰阶、平均 0.00833。上表 0 LSB 以规定的定点模型为参考。鬼影统计的视差阈值为 12 灰阶，混合结果离两侧原像素均超过 2 灰阶时计入。同时检查轮廓为 1 段且宽 24 px。

生产配置下每行两个 UDP 6102 片段，应用载荷 1032 B、UDP 长度 1040 B、IP 总长 1060 B，含前导码和 FCS 的线上长度 1086 B。8 字节应用头为四个大端 16 位字段，RowIdx[15] 表示后半行，[14:0] 为行号，RGB565 高字节先发。默认隔帧上传的含最小 IFG 线速预算约 253.38 Mbit/s。

整机加速帧为双目 272×40、全景 416×40、HDMI 416×120。前 12 帧覆盖四种视图与三种融合的全部组合，第 13 帧 `sw=1111`。可见画面帧内撕裂 0 次，受检驱动输出 X 为 0。五张 PNG 均由 HDMI 采样生成。重新读取 OSD PNG，中央画面恰有 534 个红色、224 个黄色、188 个绿色标记像素。[全景](../sim/out/view0.png) · [左原图](../sim/out/view1.png) · [右原图](../sim/out/view2.png) · [调试视图](../sim/out/view3.png) · [均衡与 OSD 同开](../sim/out/view0_osd.png)

### 故障注入与恢复

| 故障 | 首个失败断言 | 仿真时刻 | 入口退出码 |
|---|---|---:|---:|
| 临时将双线性通道结果异或 `08` | `FAIL rgb scene=0 x=0 y=0 channel=3 error=8` | 48,500 ns | 1 |
| 临时将 DP 就绪时的窄带羽化强制改为全宽 | `FAIL ghost silhouette y=0 runs=1 width=36`，期望宽度为 24 | 947,440 ns | 1 |

本次故障注入均返回 1，原始变异日志已归档。[warp 断言](../pds_prj/reports/modelsim/fault-warp.log) · [融合断言](../pds_prj/reports/modelsim/fault-blend.log)

两个变异只编译临时副本。还原后从工程原文件重建两个库并全量通过。双线性和融合源文件最终 SHA-256 分别为 `773fb3b6e6cec3439be79269388cbd57eea8bff6da0108fea7687017d18d2466`、`eb49d2181c48f829501aad47052b110ec702903643256ba645e2706f94a018c2`。开发时还复现过零行偏同步毛刺和倾角首个边带丢失，修复后分别由连续采样断言和 Python 逐像素参考覆盖。

## 含原生 DDR3 的整板早期资源预算

本表保留首次整板实现前的设计预算，用于与后续完整板顶综合对照。上文给出本次实际取得的核心和专项数据。LUT4 是逻辑等效预算，FF 是流水寄存器及状态的预算范围，DRM 按 18 Kb 物理拼接粒度估算，DSP 按独立 18×18 APM 拆分。器件选型表列出 51,360 个逻辑单元、42,800 个 LUT 位点、64,200 个 FF、134 块 DRM、84 个 APM、5 个 PLL。归档示例的 PDS 汇总也以 42,800 个 LUT 位点计量。[紫光同创 Logos 器件资源表](https://www.pangomicro.com/product/logos_family/1797.html)

| 实例组 | LUT4 等效 | FF | 18 Kb DRM | DSP 预算 | PLL 实例 |
|---|---:|---:|---:|---:|---:|
| 系统时钟、SCCB、MS7210、两个 DVP 和同步监测 | 1100–2100 | 800–1600 | 0–2 | 0 | 3 |
| 原生 DDR IP、绑定三缓冲仲裁、四个 AFIFO、64↔256 位桥 | 4000–7500 | 4200–8000 | 26–30 | 0 | 1 |
| UART 命令 FIFO、编辑和活动参数组 | 500–1000 | 1100–1500 | 1–2 | 0 | 0 |
| 双目 3×3 映射和共享倒数 | 3300–6500 | 3600–6200 | 0–1 | 21 | 0 |
| 两个 32 行四 Bank 窗口 | 1600–3200 | 800–1600 | 40 | 0 | 0 |
| 两个三通道双线性插值器 | 600–1500 | 500–1200 | 0 | 18 | 0 |
| 六通道颜色均衡、统计及消隐除法 | 1100–2200 | 850–1600 | 0 | 6 | 0 |
| 2×2 降采样 DP、代价、回溯、接缝表 | 1750–3200 | 550–1200 | 5–8 | 0 | 0 |
| 全宽/窄带羽化、OSD、扫描、HDMI 和 HMI | 2500–4800 | 1500–2800 | 0–2 | 6 | 0 |
| UDP、CRC32 和 RGMII | 900–1800 | 400–850 | 1–2 | 0 | 0 |
| **合计** | **17,350–33,800** | **14,300–26,550** | **73–87** | **51** | **4** |

- **乘法器。** 映射的两眼共享倒数共 5 个 18×18，四个分子乘积共 4 个，四个 15×40 精确残差各预算 3 个，共 21 个。行首增量消去系数乘行号，优先编码和可变移位各占一拍。双线性按两目 × 三色 ×（两次水平、一次垂直）计 18，均衡 6。羽化含 11×25 的两块、一次门限修正、三次通道差值混合，共 6。图像链计 51 个，给实现映射额外预留 8 个，总预算 **59/84**。
- **图像存储。** 每目每个奇偶 Bank 为 5120×16，按 1024×18 组织需 5 块，两目共 40 块。ADS 将坐标标记映射为 32×1 分布式 RAM。每帧首窗口填充后，预取受到上一行实际最小源行和次行邻点保护。DP 的 30,720×2 回溯需约 4 块，另有同步读出的上一行能量、单行代价、行能量和接缝表。
- **帧存与控制。** 帧槽位于外部 DDR3，内部 2×512×82 写 FIFO、2×512×64 读 FIFO 约 10 块。桥的 8704 个数据/掩码位按 4 个 16×72 写通道、1 个 16×256 读表组织。全宽同步读可能占约 16 块窄深度 DRM，已计入预算。每个读口先取下一条已发布数据。仅控制位需要复位。UART 从四组 20×28 缩为两组，按声明移除 1120 个参数位，另计 33×64 命令队列及指针。LUTRAM 选择、BRAM 装箱、IP 优化与寄存器裁剪会改变器件报告。

## 2026-11-21 时的未结项

| 验收项 | 需要留存的证据 |
|---|---|
| PDS 综合和布局布线 | 使用能展开 HMIC_S v1.4 的工具或与本机兼容的原厂实现，复跑 board。留存整板资源、完整 PHY 的区域与训练门控位置、全负载布线、所有 FDC 集合、跨角 setup/hold、未约束路径、CDC 与 Gray 总线偏斜 |
| DDR3 | 核对实板版本和 VADJ，复验全 x32 PHY 的 DQS 分组、内部参考和终端在装板条件下的读写裕量。验证共用系统 PLL 的 PHY 区域在复位、门控、训练后的相对相位，记录冷启动校准、逐字节读写、持续双目并发带宽与错误计数 |
| 摄像头与现场算法 | 实测共网 XCLK 24 MHz、PCLK、VSYNC、HREF、两目 60 fps、行差与曝光。用实拍棋盘和横穿接缝目标复测纵向误差、接缝亮跳、鬼影、连续帧率和端到端延时 |
| HDMI / CLB7INH | 确认板卡引脚、供电及 MS7210 应答，测 49.20 MHz 像素时钟、HS/VS/DE 极性和 1024×600 锁屏。保存三路状态栏、盲区框与导引线实屏照片 |
| RGMII、UART 和上位机 | 结合实际 PHY strap/内部延时及 PCB 走线设置 I/O 约束，示波测复位和 TXC 相位，记录协商速率、持续收包率及实物 UART 更新耗时。`eth_link_up` 表示本地 TX 就绪 |

本次证据包括严格 ModelSim 回归、生产核心 ADS 综合、窗口与 DP 的多角 STA、DDR 三区时钟专项布线、156 个板级管脚及 52 位高速 I/O 的逐位时序核验。整板 STA、DDR 训练、RGMII 时序收敛及实板显示和网络测量仍待完成。
