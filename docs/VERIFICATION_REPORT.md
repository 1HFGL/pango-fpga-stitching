# 盘古50双目拼接系统离线验证报告

2026-11-21，MES50HP / PGL50H-6FBG484。还原两处注入故障后的全量回归于北京时间 **20:49:47 至 20:50:11** 完成。硬件库和仿真库严格编译各为 **0 Errors, 0 Warnings**。六个测试台通过，独立编译入口返回 0。整机检查连续 13 帧，第 13 帧同时开启颜色补偿和车载 OSD。[板级 PDS 工程](../pds_prj/mes50hp_stitch.pds) · [带标线的 HDMI 采样](../sim/out/view0_osd.png)

## 实跑命令和日志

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
tb_full_system PASS frames=13 views=4 blends=3 pano_pixels=216320 bar_pixels=432640 glyph_pixels=21294 distinct_changes=13 bank_changes=17 bursts64=3747 bursts4=3746 UDP_packets=800 dp_pixels=4953 UART_crc_commit=1 queued_commits=2 rejected_bad_pair=1 midframe_switches=11 default_raster_clocks=818688 MS7210_writes=49 burst_lengths=64 BCD_values=256 SCCB_kHz=200 diag_snapshots=20 osd_green=188 osd_yellow=224 osd_red=262 blind_box=272 balanced_pixels=15219
host wire oracle: 2 IPv4 checksums, 2 Ethernet FCS, 1024 ordered RGB565 pixels
PASS 6 testbench(es). Temporary library and transcript removed.
```

## 已离线验证项

### 硬件分支、板级时钟和静态门禁

`mes50hp_board_top` 真实例化 `core`、`phy` 和 `hdmi_init`。15 组 DDR 物理端口覆盖 `mem_dq[31:0]`、两组 4 位 DQS、地址、Bank、DM、差分时钟、命令、复位和终端控制。MS7210 的 SCL/SDA 直接连到板级引脚。摄像头扩展板图上的 XCLK 为双目共网，板顶引出单个 `cam_xclk`。五条视频/预取流的语义及各级相对延迟见接口契约。[板级顶层](../rtl/board/mes50hp_board_top.v) · [接口契约](INTERFACE_CONTRACT.md)

| 实例和输入 | PFD / MHz | VCO / MHz | 输出及用途 | 上游 PLL 跳数 |
|---|---:|---:|---|---:|
| `phy.u_ipsxb_ddrphy_pll_0`，板载 50 MHz | 50 | 1200 | /3 得 400 MHz 至 DDR I/O 区域 0、1，再经原生 IOCLKDIV /4 得 UI 100 MHz。/12 得训练门控参考 100 MHz | 0 |
| `core.u_sys_clk_rst.master_pll`，同一缓冲后的板载 50 MHz | 50 | 1200 | /3 得 400 MHz 至 DDR 区域 2，保留原生训练门控。另两路独立 /24 得控制 50 MHz、/50 得摄像头 24 MHz | 0 |
| `video_pll`，24 MHz 经 `GTP_CLKBUFG` | 24 | 984 | /20 得 49.20 MHz | 1 |
| `ethernet_pll`，板载 50 MHz /2 | 25 | 1000 | 两路 /8 得 125 MHz，TXC 对应边沿落在数据时钟沿后 2 ns | 0 |

原厂例程的 `place_route/clock_utilization.txt` 列出两颗 DDR PHY PLL 和一颗例程像素 PLL。同一例程 `synthesize/run.log` 记录了 0 个 APM，可用作 DDR IP 的乘法器预算依据。当前工程保留 DDR 的两个物理时钟源，将第二颗的备用输出用于系统时钟。两颗 PHY PLL 共用振荡器缓冲、训练复位和 400 MHz 输出门控，原有三个区域的 IOCLKBUF 连接保留。工程有 67 个 IP 输入。逐文件比较用户归档的 SHA-256，66 个一致。唯一适配文件 `DDR3_50H.v` 的原版摘要为 `ae813469959c26acc528a7348dc6da3df55cecf892182c9cb4bbabc8301ef6f3`，板级版为 `885f15e2facc6f7dc82469e1116380ea69fd38df029e7cfdf48e6d5d241a3cd8`。再生成 IP 后需要重施这份接口与分频适配，统一入口会检出原版覆盖。[DDR 开放封装](../pds_prj/ip/DDR3_50H/DDR3_50H.v) · [参考 PLL 封装](../pds_prj/ip/DDR3_50H/rtl/pll/ipsxb_ddrphy_pll_v1_0.v) · [原始资料](../OV5640资料.rar)

4/5 颗 PLL、最大一级级联，最低 PFD 24 MHz，高于本工程的 10 MHz 门限。VCO 按 DS02001 表 4-9 的 600–1250 MHz 核对。`CLKIN_SEL_EN` 接低，`LOOP_MAPPING_EN` 关闭，静态零相位采用原厂编码 16 对应的粗调 0、细调 0，以太网第二输出增加两个 VCO 周期。FDC 定义主时钟、UI、三个 DDR I/O 区、控制、摄像头参考、视频、RGMII 两相和转发时钟，两个独立摄像头 PCLK 分别成组。[Pango 数据手册](https://www.pangomicro.com/en/uploads/43087615_1711095655.pdf) · [GTP 原语手册](https://pangomicro.com/en/uploads/41390768_1711095922.pdf) · [FDC](../pds_prj/constraints/mes50hp_timing_template.fdc)

静态检查遍历全部 `rtl/**/*.v`，处理注释、字符串、`timescale` 和编译期 `localparam` 后，运行时 `/` 和 `%` 均为 0。预生成常量查表、串行恢复除法和 Double-Dabble 均保留。PDS、ModelSim 与磁盘的 21 项清单逐项一致。板级参考直连、原生 UI 时钟、DDR 物理端口和源码 PLL 树通过检查，hardware 库编译只报告一个顶层。工作区扫描覆盖临时库、transcript、缓存、PPM、HEX 与 WLF，结果为 0。原厂 2022.1 工程示例使用工程工作目录，样例没有可核对的全局 incdir 配置。保留只含一条 include 的转发文件，所有宏仍取自冻结头文件。[PDS 头文件转发](../pds_prj/stitch_params.vh)

### 模块、激励和测量结果

| 模块 | 检查方法 | 结果 |
|---|---|---|
| `sys_clk_rst`、`sccb_dual_master`、MS7210 | 独立时钟、双传感器总线解码及首笔 NACK。另用真实 50 MHz 参数测 SCCB 边沿 | 默认 SCL 周期 5000 ns，START 后先落 SCL，再保持一个 1240–1260 ns 子相位才切首个 SDA。双 OV5640 经 90 项表完成 VGA RGB565、HTS 1600、VTS 500 配置。`3503=07`、`3406=01` 关闭独立自动曝光与白平衡。板级 HDMI 从机解码 49 笔、196 字节，CRC32 为 `C92F08FA` |
| `dvp_rx_channel` ×2、`cam_sync_mon` | 跳帧、分别删去左右各一像素，注入双向 VSYNC 偏移和同侧重复 | 两路各跳 8 帧，各验 35 个 RGB565 像素，两个告警均置位及清零。0/1 行通过、2 行拒绝。两路相隔 5 个控制时钟且行差为 0 的整个等待区间低脉冲数为 0。缺对端超时及后续恢复通过 |
| `ddr3_frame_hub`、64→256 位桥 | 独立扫 1–64 个 64 位拍，原生地址与首数据同拍、读写停顿、逐字节选通和尾拍补齐。整机逐拍监测读写 bank | 64 种长度、每方向 2080 个主口数据拍全部匹配。整机 17 次读 bank 切换均在场消隐内。3747 次 64 拍、3746 次 4 拍写突发。显示中 bank 收到 0 笔写入。右目损坏的帧标记 17 未发布 |
| `calib_param_reg`、`board_hmi_ctrl` | 坏 XOR 后发送正确参数，在同一帧内连续排队两次不同提交 | 坏帧被拒，后两次分别在相邻 SOF 生效，活动矩阵和编辑矩阵共两组。11 次画面中途按键在下一帧边界生效，板级清错通过。8 位 BCD 输入 0..255 全部逐位匹配 |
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

两个变异只编译临时副本。还原后从工程原文件重建两个库并全量通过。双线性和融合源文件最终 SHA-256 分别为 `773fb3b6e6cec3439be79269388cbd57eea8bff6da0108fea7687017d18d2466`、`eb49d2181c48f829501aad47052b110ec702903643256ba645e2706f94a018c2`。开发时还复现过零行偏同步毛刺和倾角首个边带丢失，修复后分别由连续采样断言和 Python 逐像素参考覆盖。

## PGL50H 资源估算

以下预算按生产默认尺寸计数。LUT4 是逻辑等效预算，FF 是流水寄存器及状态的预算范围，DRM 按 18 Kb 物理拼接粒度估算，DSP 按独立 18×18 APM 拆分。器件选型表列出 51,360 个逻辑单元、42,800 个 LUT 位点、64,200 个 FF、134 块 DRM、84 个 APM、5 个 PLL。归档示例的 PDS 汇总也以 42,800 个 LUT 位点计量。[紫光同创 Logos 器件资源表](https://www.pangomicro.com/product/logos_family/1797.html)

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
- **图像存储。** 每目每个奇偶 Bank 为 5120×16，按 1024×18 组织需 5 块，两目共 40 块。坐标标记用小寄存器阵列。每帧首窗口填充后，预取受到上一行实际最小源行和次行邻点保护。DP 的 30,720×2 回溯需约 4 块，另有同步读出的上一行能量、单行代价、行能量和接缝表。
- **帧存与控制。** 帧槽位于外部 DDR3，内部 2×512×82 写 FIFO、2×512×64 读 FIFO 约 10 块。桥的 8704 个数据/掩码位按 4 个 16×72 写通道、1 个 16×256 读表组织。全宽同步读可能占约 16 块窄深度 DRM，已计入预算。每个读口先取下一条已发布数据。仅控制位需要复位。UART 从四组 20×28 缩为两组，按声明移除 1120 个参数位，另计 33×64 命令队列及指针。LUTRAM 选择、BRAM 装箱、IP 优化与寄存器裁剪会改变器件报告。

## 待盘古50 PDS 综合、管脚、实物和实屏验收项

| 验收项 | 需要留存的证据 |
|---|---|
| PDS 综合和布局布线 | 在兼容 2022.1 的 PDS 打开板级工程，核对开放封装和加密 IP 的绑定、唯一顶层、所有 FDC 集合命中及 PLL 所在区域，确认 125 MHz TXC 边沿出现在 2、6、10 ns。记录实际 LUT/FF/DRM/DSP/PLL、RAM 推断、锁存器数量、setup/hold 最坏裕量、未约束端点，以及 CDC 同步器布局和 Gray 总线偏斜 |
| DDR3 | 按板号核对 32 位双片 DDR 的 LOC、电压、DQS 分组、IOCLK 专用布线及终端。验证共用系统 PLL 的 PHY 区域在复位、门控、训练后的相对相位，记录冷启动校准、逐字节读写、持续双目并发带宽与错误计数 |
| 摄像头与现场算法 | 实测共网 XCLK 24 MHz、PCLK、VSYNC、HREF、两目 60 fps、行差与曝光。用实拍棋盘和横穿接缝目标复测纵向误差、接缝亮跳、鬼影、连续帧率和端到端延时 |
| HDMI / CLB7INH | 确认板卡引脚、供电及 MS7210 应答，测 49.20 MHz 像素时钟、HS/VS/DE 极性和 1024×600 锁屏。保存三路状态栏、盲区框与导引线实屏照片 |
| RGMII、UART 和上位机 | 结合实际 PHY strap/内部延时及 PCB 走线设置 I/O 约束，示波测复位和 TXC 相位，记录协商速率、持续收包率及实物 UART 更新耗时。`eth_link_up` 表示本地 TX 就绪 |

本机完成了源码拓扑检查、ModelSim 编译与行为仿真。PDS 映射、布局布线、位流及实物测量待在对应工具和板卡上完成。
