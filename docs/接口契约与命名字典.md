# 三人并行开发接口契约与冻结命名字典（盘古50 · 路线 A · 方案 2 定稿）

> **目标平台**：紫光同创 盘古50（MES50HP / `PGL50H-6FBG484`，51,360 个逻辑单元 / 42,800 个 LUT 位点 / 134×18Kb BRAM / 84 DSP / 双片 32-bit DDR3）
>
> **显示与上传**：7 寸 **CLB7INH Rev2.0** 屏（`1024×600@60.096Hz` 1:1 满宽 HDMI 显示，`clk_vout = 49.20 MHz`）+ 板载 **RGMII 千兆网 UDP** 上位机实时推流  
> **HDL 规范**：所有可综合 RTL 严格使用 **Verilog-2001 (`.v`)**，确保紫光同创 PDS 与 ModelSim 零兼容问题。

---

## 1. 三人分工与文件所有权（共 17 类子模块）

为了彻底避免 Git 合并冲突，除顶层与公共头文件外，各成员**只修改自己负责目录下的文件**：

| 成员 | 目录所有权 | 负责模块 | 对应赛题分值 |
|---|---|---|---|
| **成员 A（采集、帧存与上传组）** | `rtl/clk_rst/`<br>`rtl/capture/`<br>`rtl/ddr3_hub/`<br>`rtl/net/`<br>`pds_prj/` | `sys_clk_rst`<br>`sccb_dual_master`<br>`dvp_rx_channel` (×2)<br>`cam_sync_mon`<br>`ddr3_frame_hub`<br>`eth_udp_tx` | 基础：双路同步采集（10分）<br>性能：真 60fps/延迟底座（12分）<br>提高4：DDR3 带宽与时序分析<br>提高5：千兆网图像上传通路 |
| **成员 B（标定与映射组）** | `rtl/stitch/`<br>`scripts/` | `calib_param_reg`<br>`warp_coord_gen`<br>`strip_cache_4b` (×2)<br>`bilinear_interp` (×2)<br>Python 标定/定点/上位机脚本 | 基础：固定姿态几何拼接（12分）<br>性能：行对齐误差 <=2px（8分）<br>文档：标定与定点化误差分析 |
| **成员 C（融合与显示组）** | `rtl/blend/`<br>`rtl/display/` | `vout_timing_gen`<br>`color_equalizer`<br>`dp_seam_finder`<br>`alpha_blender`<br>`osd_overlay`<br>`hdmi_tx_packer`<br>`board_hmi_ctrl` | 基础：重叠区融合（13分）+ 显示状态指示（10分）<br>性能：接缝亮差 <=5阶（5分）<br>提高2（5分）+ 提高3（5分）+ 提高5（5分） |

板级综合顶层为 `mes50hp_board_top`。核心 `top_dual_stitch` 连接 17 类处理模块。`rtl/include/stitch_params.vh` 提供唯一的分辨率、定点格式与模式定义。成员间的 `pf_*`、`scan_*`、`warp_*`、`eq_*`、`osd_*` 流保持帧、行、坐标、有效位和像素同拍。`rtl/common` 存放共享原语、延迟线、控制同步及串行 BCD，`rtl/board` 存放板级顶层和 MS7210 配置器。

---

## 2. 全局时钟与复位命名（成员 A 产生，禁止自建时钟）

| 信号名 | 频率 | 驱动模块 | 对应同步释放低有效复位 | 说明 |
|---|---|---|---|---|
| `clk_50m` | 50.00 MHz | 板载晶振 | `sys_rst_n`（异步按键） | 顶层原始输入 |
| `clk_ctrl` | 50.00 MHz | `sys_clk_rst` | `rst_ctrl_n` | I2C、UART、同步监测、HMI |
| `cam_l/r_xclk` | 24.00 MHz | `sys_clk_rst` | — | 核心保留两路同源 ODDR。DOUBLE-DVP-OV5640 上的 U27 独立向两目供应 24 MHz，J17 上两路复位分别接 FPGA 的 W10、AB4 |
| `cam_l_pclk` | ~48 MHz | 左 OV5640 | `rst_caml_n` | 仅左目 `dvp_rx_channel` 与左写 AFIFO 使用 |
| `cam_r_pclk` | ~48 MHz | 右 OV5640 | `rst_camr_n` | 仅右目 `dvp_rx_channel` 与右写 AFIFO 使用 |
| `clk_ddr_ui` | 100.00 MHz | HMSS DDR3 IP | `rst_ddr_n` | `phy.ddrphy_clkin` 经 `clk_ddr_ui_in` 直通至帧存仲裁及突发桥 |
| `clk_vout` | 49.20 MHz | `sys_clk_rst` | `rst_vout_n` | **成员 B、C 核心流水线单一主时钟（1024×600@60.096Hz）** |
| `clk_eth_tx` / `clk_eth_tx90` | 125 MHz / 125 MHz | `sys_clk_rst.ethernet_pll` | 发送域同步释放 | MES50HP 网口 1 的数据、控制及 TXC 共用 0° 时钟。U134 的 TXDLY 由 R78 上拉，PHY 内部将采样延后 2 ns。+90° 端口保留给外部延时模式。 |

### 板级时钟连接

MES50HP 的 KEY1、KEY2、KEY3 依次切换视图、融合方式和清错，KEY4 为低有效系统复位。KEY5 至 KEY8 按位切换颜色补偿、DP、OSD、以太网上传。四位上电清零，按下和释放均需连续稳定 20 ms。核心保留六位数码管信号，板面显示使用八个高有效 LED 和视频 OSD。RGMII 连接网口 1，CP2102 的 FPGA RX/TX 分别接 R8/R9。MS7200 和 MS7210 共用 R17，控制时钟就绪后保持复位 1 ms 再释放。双目 PWDN 在转接板上连接。[板级引脚核对表](../pds_prj/reports/board_pin_audit.csv)

板载 50 MHz 直接进入 `DDR3_50H.ref_clk`。IP 入口全局缓冲后的同一根线送至原生 PHY PLL0 和核心的 `clk_50m`。PHY PLL0 与 `master_pll` 均取 `50×24=1200 MHz`，各取 /3 驱动原有 400 MHz DDR 区域。两颗使用同一训练复位和门控，`master_pll` 的 /24 和 /50 输出独立产生控制 50 MHz 和摄像头 24 MHz。原生 IOCLKDIV 从 PHY PLL0 /4 产生 UI 100 MHz。24 MHz 经 `GTP_CLKBUFG` 接视频 PLL（×41 /20）。以太网 PLL 从板载参考 /2 ×40 /8，并联产生 125 MHz。上电复位按各时钟域同步释放。

`mes50hp_board_top` 连接控制器原生 28 位地址、256 位数据、32 位字节使能及 4 位突发长度；DDR3 的 15 组物理端口均引出。原生写通道用 WREADY/WLAST 推进，原生读通道按 RVALID/RLAST 收集。64 位内部主口通过同步 RAM 预读实现拆包和聚包，首个数据拍可以与地址握手同拍。读应答被主口暂停时保持数据和末拍标志。

### CDC 与帧边界

1. **所有摄像头到帧存、帧存到视频流的异步 FIFO 均封装在成员 A 的 `ddr3_frame_hub` 内部**，成员 B/C 的行预取、映射、插值、融合、显示全部工作在单一 `clk_vout` 域。
2. `eth_udp_tx` 以两个半行缓冲和跨域发布/释放标志从视频域送到 RGMII 域。缓冲满时放弃本帧余量，主视频流持续前进。
3. `calib_param_reg` 接收 `clk_ctrl` 的 UART 标定参数，**仅在 `scan_frame_sof`（`clk_vout` 场消隐脉冲）处一次性切入影子寄存器组**。
4. HMI 请求经双触发器同步及稳定样本校验，再在各流水级对应的 VS 消隐采纳。控制域把 OUT、PAIR、CAP、行差与同步状态同时锁入 33 位邮箱，视频域同步收到应答后在消隐采样。左目同帧内两次 HREF 上升沿校准行周期。首个 VSYNC 锁存该周期，在另一个 VSYNC 到达前按最近整行计差；首帧校准前采用 HREF 边沿。超限、同侧重复、配对完成或等待超时更新同步结论。
5. 以 `scan_*` 为第 0 拍，坐标、邻域、`warp_*`、`eq_*`、融合、`osd_*` 和 HDMI 分别在第 13、15、18、19、22、23、24 拍到达。DP 接缝存储在输出行地址给出后 1 拍返回；Alpha 同步延迟像素、有效位、坐标及模式。标称重叠宽度超过 256 像素时启用全宽羽化。其内部 Q0.12 权重按 11 位横坐标计算，再量化到约定的 0..256 混色权重。

---

## 3. 三方冻结边界接口详单

### 边界 1：成员 A (`ddr3_frame_hub`) ↔ 成员 B (`strip_cache_4b`) — 顺序行预取接口
> **时钟域**：`clk_vout`（49.20 MHz）。  
> **事务语义**：成员 B 拉高 `pf_*_req` 并给出 `pf_*_row_idx`，成员 A 拉高 `pf_*_ack` 接受后，连续突发吐出该行全部 `CAM_W`（640）个 RGB565 像素，最后一拍同步拉高 `pf_*_row_done`。

| 信号名（左目 `_l_`，右目对称 `_r_`） | 方向（对 A） | 位宽 | 语义说明 |
|---|---|---|---|
| `pf_l_req` / `pf_r_req` | Input | 1 | 请求预取指定行；保持高直到收到 `pf_*_ack` |
| `pf_l_row_idx` / `pf_r_row_idx` | Input | 10 | 请求的源图像行号 `0 .. CAM_H-1` |
| `pf_l_ack` / `pf_r_ack` | Output | 1 | 1 拍应答脉冲，表示已接收该行预取任务 |
| `pf_l_pix_valid` / `pf_r_pix_valid` | Output | 1 | 返回像素有效（允许背靠背连续输出或含空拍） |
| `pf_l_pix_rgb565` / `pf_r_pix_rgb565` | Output | 16 | RGB565 像素数据 `[15:11]=R5, [10:5]=G6, [4:0]=B5` |
| `pf_l_pix_col` / `pf_r_pix_col` | Output | 10 | 当前返回像素列号 `0 .. CAM_W-1` |
| `pf_l_pix_row` / `pf_r_pix_row` | Output | 10 | 当前返回像素所属行号 `0 .. CAM_H-1` |
| `pf_l_row_done` / `pf_r_row_done` | Output | 1 | 该行最后一个像素同拍拉高 1 拍 |
| `scan_frame_sof` | Input | 1 | 来自成员 C 的场起始脉冲，触发 A 原子锁存最新三缓冲读 Bank |

---

### 边界 2：成员 C (`vout_timing_gen`) → 成员 B (`warp_coord_gen`) — 扫描坐标基准与原图切换
> **时钟域**：`clk_vout`（49.20 MHz）。  
> **布局**：1024×600 分三区——顶栏状态 `y=0..47`、全景区 `y=48..527`（1024×480 满宽 1:1 零缩放）、底栏状态徽章 `y=528..599`。

| 信号名 | 位宽 | 语义说明 |
|---|---|---|
| `scan_frame_sof` | 1 | 每帧 VSYNC 起始 1 拍脉冲（距全景首行提前 `7+14+48 = 69` 行，供预取填满 32 行缓存） |
| `scan_vsync` / `scan_hsync` / `scan_de` | 1 / 1 / 1 | CLB7INH 1024×600 CVT 时序（内部高有效，`hdmi_tx_packer` 统一转 HS低/VS高） |
| `scan_x` / `scan_y` | 12 / 12 | 屏幕有效区坐标：`0..1023` / `0..599` |
| `scan_in_pano` | 1 | 位于 `x=0..1023, y=48..527` 全景有效框内时为 `1` |
| `scan_pano_x` / `scan_pano_y` | 11 / 10 | 全景相对坐标：`0..1023` / `0..479` |
| `view_mode_vout` | 2 | 送入 `warp_coord_gen`：切至 `VIEW_LEFT`/`VIEW_RIGHT` 时绕过 $H^{-1}$ 居中输出原生未畸变 `640×480` 原图 |

---

### 边界 3：成员 B (`bilinear_interp`) → 成员 C (`color_equalizer` / `dp_seam_finder` / `alpha_blender`) — 对齐像素对流

| 信号名 | 位宽 | 语义说明 |
|---|---|---|
| `warp_vsync` / `warp_hsync` / `warp_de` | 1 / 1 / 1 | 随像素严格对齐的时序信号 |
| `warp_x` / `warp_y` | 12 / 12 | 随像素对齐的屏幕坐标 |
| `warp_in_pano` | 1 | 随像素对齐的全景窗口标志 |
| `warp_pano_x` / `warp_pano_y` | 11 / 10 | 随像素对齐的全景坐标 |
| `warp_l_rgb` / `warp_r_rgb` | 24 / 24 | 双线性插值后的左/右 RGB888 像素（`[23:16]=R, [15:8]=G, [7:0]=B`） |
| `warp_valid_l` / `warp_valid_r` | 1 / 1 | 左/右映射坐标落在源图有效范围内时为 `1`，越界为 `0` |
| `warp_in_ov` | 1 | 重叠区标志，恒等于 `warp_in_pano & warp_valid_l & warp_valid_r` |
| `ov_x_start` / `ov_x_end` | 11 / 11 | 来自 `calib_param_reg` 的重叠区标称左右边界 |

---

### 边界 4：成员 A → 成员 C — 系统健康与同步诊断总线

| 信号名 | 位宽 | 语义说明 |
|---|---|---|
| `ddr_init_done` | 1 | DDR3 初始化校准完成（高有效） |
| `cam_init_done` | 1 | 双路 OV5640 并行 I2C 配置完成（高有效） |
| `cam_sync_ok` | 1 | 初始化后的双目帧起点相差 `<= 1` 行且相对计数一致时为 `1`。KEY3 短按后从下一对合格帧重建基准 |
| `cam_sync_line_err` | 8 | 在各自 PCLK 域按 HREF 识别 VSYNC 空闲极性，再在控制域测量两个帧起点的行差 |
| `cam_fps_val` | 8 | 每秒左目 VSYNC 数，送核心数码管接口和顶栏 CAP |
| `pair_commit` / `disp_new_frame` | 1 / 1 | 控制域单拍脉冲，分别对应成功发布到 latest_bank 的帧对、显示页实际采纳的新提交代次 |
| `pair_fps_val` / `out_fps_val` | 8 / 8 | 每 ONE_SEC_CYC 个控制时钟发布前一窗口的 PAIR / OUT，终拍事件计入本窗口，各计数饱和于 255 |
| `cam_drop_err_l` / `cam_drop_err_r` | 1 / 1 | 左/右丢帧或像素数不完整锁存告警。KEY3 经消抖后短按释放清零，长按查看诊断 |

板顶的 `hdmi_configured` 在 49 笔 MS7210 配置写全部获 ACK 后置位，控制域诊断页通过 LED8 输出。底栏 DP 接收与融合像素同拍的实际窄带选择，其显示值记录当前有效全景区内是否使用过 DP。

帧存 UI 域为两种事件各翻转一位，每位分别经控制域两级寄存器同步并与本地前值比较。源事件间隔至少一个实际采集帧或显示周期，远大于两个控制时钟。写入快于显示时，多个提交可以合并为一次显示更新；同一代次重复扫描保持 OUT 计数。两个时钟域由同一系统复位异步置位、分别同步释放。

---

### 边界 5：成员 C (`osd_overlay`) → 成员 A (`eth_udp_tx`) — 旁路只读千兆网 UDP 推流接口

| 信号名 | 方向（对 A） | 位宽 | 语义说明 |
|---|---|---|---|
| `en_eth_tx_vout` | Input | 1 | 来自 `board_hmi_ctrl` (`sw[3]`) 的上传使能 |
| `osd_vsync` / `osd_hsync` / `osd_de` | Input | 1 / 1 / 1 | 经过 OSD 叠加后的视频同步信号（仅采样不反压） |
| `osd_rgb` | Input | 24 | 与扫描时序同拍的 RGB888。左右原图模式在全景区输出对应眼图，前后栏保留状态文字；全景与调试模式按 KEY7 叠加导引图形。UDP 只取中间 480 行 |
| `eth_link_up` | Output | 1 | 本地发送器完成 PHY 复位的就绪状态，回送 OSD 和 LED。物理协商状态需通过 PHY 或接收机确认 |

---

## 4. UART 参数热更新帧格式（成员 B `calib_param_reg` & Python 脚本）

- 波特率：`115200 bps, 8N1`
- 帧格式：`[0xAA][0x55][REG_ID (1B)][DATA_3 (MSB)][DATA_2][DATA_1][DATA_0 (LSB)][XOR_CRC (1B)]`（共 8 字节）
- 寄存器地址表：
  - `0x00 ~ 0x08`：左目 $H_L^{-1}$ 9 个 `signed Q12.16` 系数（低 28 位有效）
  - `0x10 ~ 0x18`：右目 $H_R^{-1}$ 9 个 `signed Q12.16` 系数（低 28 位有效）
  - `0x20` / `0x21`：`ov_x_start[10:0]` / `ov_x_end[10:0]`
  - `0xFF`：写任意值触发 一次提交。33×64 的命令 FIFO 保留写入与提交的先后顺序。视频域保有编辑、活动两组寄存器，每个 SOF 最多执行一次提交，控制域收到翻转应答后点亮参数更新指示灯

## 5. 板级控制与 UDP 格式

双 OV5640 通过 200 kHz SCCB 并行配置。START 拉低 SDA 后先拉低 SCL 并保持一个子相位，再移出第一数据位。板载 MS7210 使用独立的 `hdmi_i2c_scl/sda`。RGMII 默认复位持续 1,500,000 个 125 MHz 周期。

UDP 源端口和目的端口均为 6102。每包为四个 16 位大端字段和 512 个大端 RGB565 像素。字段依次为 `0xAA55`、帧号、行标记、像素数。行标记的位 15 为前/后半行选择（0/1），位 14..0 为行号。默认 1024×480 全景每帧 960 个 1032 B 载荷，帧号按 16 位回绕。
