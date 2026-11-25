# v0.1.1 双目上板前五项核查

核查对象为 MES50HP 正式 v0.1.1。ModelSim SE-64 10.6e 运行发布 RTL，Python 运行同一版标定与预览脚本。正式位流 SHA-256 为 `D465C15CE1864E003207C500BF9DC258E0494E0045B8B4BE1DFB1DD7C795B780`。本次交付为独立核查记录。实际摄像头的极性、PLL 锁定及实屏表现仍须上板测量。[复现脚本、原始引脚采样和日志](v011_five_findings.zip)

## P0　OV5640 极性和 PLL

- 在仿真板顶的两路 SCCB 引脚上均解码到已应答的 `0x4740=0x23`、`0x3036=0x3C`、`0x3037=0x13`。24 MHz 参考时钟、预分频 3、倍频 60，对应名义 VCO 为 **480 MHz**。随板数据手册 v2.01 第 2.5 节列出 800 MHz 上限。Linux 驱动注释另外列出 500–1000 MHz 参考范围，480 MHz 低于其下界。本轮没有测量传感器内部 PLL 锁定。[OmniVision OV5640 数据手册](https://files.waveshare.com/upload/d/da/OV5640_DataSheet.pdf#page=25) · [Linux 驱动的时钟说明](https://code.googlesource.com/linux/torvalds/linux/+/826c484166f0f74bd8fc09220f99dc937c9297cf/drivers/media/i2c/ov5640.c#1326)
- 随板手册表 7-18 把 bit 0 的 1 定义为 VSYNC 高有效。Linux 驱动记录了相反的实物行为，以 bit 0 的 1 配置低有效 VSYNC。核查夹具解码实际 SCCB 写入，分别按这两种定义驱动摄像头引脚。原有整机测试台固定在消隐时输出高脉冲，没有根据 `0x4740` 改极性。[OmniVision 寄存器表](https://files.waveshare.com/upload/d/da/OV5640_DataSheet.pdf#page=133) · [Linux DVP 极性实现](https://code.googlesource.com/linux/torvalds/linux/+/826c484166f0f74bd8fc09220f99dc937c9297cf/drivers/media/i2c/ov5640.c#2646)
- 在生产 DVP 尺寸下使用默认跳过 8 帧、每行 1,600 个字节时钟、每帧 500 行、其中 480 行有效。观察同一帧的 614,400 个 HREF 有效字节。高有效接收 307,200 个逐坐标、逐内容正确的 RGB565 像素及 1 个完整 EOF。反向极性接收 0 像素、0 个完整 EOF。
- 在缩尺板顶对照中，每眼观察 4 帧，均输入 87,040 个有效字节。两种极性每眼分别收到 43,520 和 0 像素。反向极性下，DDR 提交为 0，`have_latest=0`，HDMI 一帧全景区的 16,640 个像素全部为背景色 `0x182028`，而同步指示仍为 1。蓝灰底的实测范围是全景区，顶底栏有自己的像素通路。具体双目模组采用哪种极性仍须在 HREF 有效时观察 VSYNC 电平。

## P0　初始化前多一个 VSYNC 后的同步指示

对左、右目分别在 `cam_init_done=0` 时注入一个能通过同步器的单边边沿，然后持续送入成对的零行差帧。在仿真板顶短按并释放 KEY3 后均产生了 1 个清错脉冲。

| 多出边沿的一侧 | 初始化前计数 L/R | KEY3 后 8 对仍报不同步 | 8 对结束时计数 L/R | 行差 | 截至此时的 DDR 提交 |
|---|---:|---:|---:|---:|---:|
| 左 | 1 / 0 | 8 / 8 | 19 / 18 | 0 | 15 |
| 右 | 0 / 1 | 8 / 8 | 18 / 19 | 0 | 15 |

原因是 KEY3 清除丢帧锁存，而同步判定仍比较两个绝对帧计数。随后两侧同时增加时，差值会一直保留，16 位计数共同回绕也保留差值。向先前少计的一侧额外补一个边沿后，两组均恢复 `cam_sync_ok=1`。本例中的 DDR 仍在提交，因为接收器已屏蔽初始化前的脉冲，DDR 检查的是接收器交来的帧对。[帧计数与比较](../../../rtl/capture/cam_sync_mon.v) · [板顶接线](../../../rtl/top_dual_stitch.v)

## P1　底栏 DP 与原图 UDP

直接解码 HDMI 底栏第 37 字符格的 8×14 个像素，与字符 0、1 的字形逐位对照。全景模式、融合请求为 2 时结果如下。

| KEY6 | 检查的全景活动像素 | `seam_ready=1` 采样 | 窄带 DP 选择采样 | HDMI 字形 |
|---|---:|---:|---:|---|
| 关 | 16,640 | 0 | 0 | 1 |
| 开，待路径生成后 | 16,640 | 16,640 | 16,640 | 1 |

底栏 DP 反映融合请求。KEY6 关闭时融合器已经降级，底栏仍为 1。[OSD 选择](../../../rtl/display/osd_overlay.v) · [实际融合条件](../../../rtl/blend/alpha_blender.v)

VIEW 1 和 VIEW 2 分别在 KEY7 关、开时复跑。缩尺全景为 416×40，居中原图为 272×40，每帧 10,880 个原图像素。每个工况从 RGMII 引脚的双边沿采样中重组 2 幅完整视频帧，对 160 个半行以太网包逐一验证 FCS，再按帧戳重建对应传感器图样。

| 视图 | KEY7 | HDMI 原图单帧差异 | UDP 居中原图每帧差异 |
|---|---|---:|---:|
| 左 | 关 | 0 | 0 / 0 |
| 左 | 开 | 0 | 674 / 674 |
| 右 | 关 | 0 | 0 / 0 |
| 右 | 开 | 0 | 674 / 674 |

改色像素的位置与 RGB565 值均符合导引线、横线和盲区框公式。HDMI 单眼模式选择专用眼图通路，UDP 则固定取叠加后的 `osd_rgb`。674 是此缩尺工况的计数。[HDMI 选择](../../../rtl/display/hdmi_tx_packer.v) · [网口输入连线](../../../rtl/top_dual_stitch.v)

## P2　MS7210 诊断指示

在同一次冷启动中维持摄像头、DDR 和按键状态，按住 KEY3 进入诊断页。模拟 MS7210 在总线上持续 NACK 时，取样点已观察到 386 次完整尝试，`hdmi_configured=0`，八灯为 `0x8F`。随后允许 ACK，49 笔有效写完成，`hdmi_configured=1`，同一诊断页仍为 `0x8F`。板顶已产生配置完成信号，但 LED 映射未使用它。ACK 只证明控制总线写入被应答，实屏是否显示另需验证。[MS7210 配置器](../../../rtl/board/mes50hp_ms7210_init.v) · [诊断灯映射](../../../rtl/display/board_hmi_ctrl.v)

## P2　上位机和标定

1. **预览按键及存图。** 向本机 UDP 6102 发送 960 个半行包并验证一幅 1024×480 彩色图的 491,520 个像素。在已显示完整帧后，向生产预览循环依次注入 `Z`、`S`、`s`、`z`、`q`。仅小写 `z` 使程序请求打开 480×400 的接缝窗口，工作目录新增文件数为 0。源码中也没有 PNG 导出入口。所需居中 640×480 图像对应第 192 至 831 列。此项使用真实 UDP 重组及 BGR 转换，以测试回调记录窗口与按键，不需要在用户桌面打开窗口。[预览循环](../../../scripts/pc_host_terminal.py)
2. **滑窗告警。** 用两对 640×480 合成棋盘运行发布版 CLI。恒等对照有 35 个内点，最大垂直残差 0，一条输出扫描线双线性采样最多需用 2 个源行。对右图加入 `y′=y+0.09x−28.8` 后仍有 35 个内点，最大残差仅 **0.1113 px**，CLI 返回 0 并导出 JSON 和 VH。按导出的 Q12.16 系数逐像素计算，右目同一输出行的 `floor(v)` 最大跨度为 **57**，计入双线性相邻行需要 **59 个源行**；480 个输出行中有 **474 行**超过 32 行容量。程序只提示了水平重叠宽度，没有纵向跨度字段或越界告警。该数字是矩阵的行需求，没有把它换算为实机缺行或黑洞像素数。[标定 CLI](../../../scripts/calib_stereo_h.py) · [32 行缓存](../../../rtl/stitch/strip_cache_4b.v)

## 版本与复跑

对照 v0.1.0 标签、v0.1.1 发布包和工作区，`sccb_dual_master.v`、`dvp_rx_channel.v`、`mes50hp_board_top.v` 三份文件逐字节一致。`cam_sync_mon.v`、`osd_overlay.v`、两个 Python 脚本相对 v0.1.0 均有其他改动，表列的行为仍可复现。全部 97 个 PDS 输入及证据索引内的 23 份验证源码在运行前按 SHA-256 核对。原 v0.1.1 的位流、工程包与回归包保留在各自正式路径。[v0.1.1 证据索引](../v0.1.1/index.json)

将同目录的 `v011_five_findings.zip` 解压，在解压目录运行下列 PowerShell 命令。`results` 可选用新目录。ModelSim 入口在 ASCII TEMP 建库，通过 Junction 读取 RTL，结束时使用 `cmd /c rmdir` 拆除联接。所有断言描述的是 v0.1.1 已观察到的行为。本包的通过标志用于复现缺陷。

```powershell
$project = 'D:\Project\fpga_contest\紫光同创'
$py = "$env:LOCALAPPDATA\MES50HP-Stitch\venv\Scripts\python.exe"
& $py -B .\run_audit.py --project $project --out .\results\raw
& $py -B .\audit_pixels.py .\results\raw
& $py -B .\audit_host.py --project $project --out .\results\host
```

工况 0、1 对照两种 VSYNC 极性，2、3 分别注入左右目启动边沿，4 观察 HDMI 诊断灯。5–8 对照左右原图与 KEY7，9、10 对照全景 DP 字形与窄带选择，11 复核 640×480 全帧接收。

`raw/case0.log` 至 `raw/case11.log` 保存各工况 ModelSim 原始输出，`raw/*_screen.hex` 与 `raw/*_wire.hex` 是 HDMI 和 RGMII 的引脚采样。`host/` 内含合成输入、标定结果、CLI 输出和按键事件。`provenance.json` 记录版本、来源和文件指纹。
