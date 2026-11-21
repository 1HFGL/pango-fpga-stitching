# 三人并行开发接口契约与冻结命名字典（盘古50 · 路线 A · 方案 2 定稿）

> **目标平台**：紫光同创 盘古50（MES50HP / `PGL50H-6FBG484`，51K LUT4 / 134×18Kb BRAM / 84 DSP / 双片 32-bit DDR3）  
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

> **冻结文件**（更改必须三人共同确认）：`rtl/include/stitch_params.vh`、`rtl/top_dual_stitch.v`、本文档 `docs/INTERFACE_CONTRACT.md`。

---

## 2. 全局时钟与复位命名（成员 A 产生，禁止自建时钟）

| 信号名 | 频率 | 驱动模块 | 对应同步释放低有效复位 | 说明 |
|---|---|---|---|---|
| `clk_50m` | 50.00 MHz | 板载晶振 | `sys_rst_n`（异步按键） | 顶层原始输入 |
| `clk_ctrl` | 50.00 MHz | `sys_clk_rst` | `rst_ctrl_n` | I2C、UART、同步监测、HMI |
| `cam_l/r_xclk` | 24.00 MHz | `sys_clk_rst` | — | **ODDR 同源双路输出**，消去双目晶振频偏 |
| `cam_l_pclk` | ~48 MHz | 左 OV5640 | `rst_caml_n` | 仅左目 `dvp_rx_channel` 与左写 AFIFO 使用 |
| `cam_r_pclk` | ~48 MHz | 右 OV5640 | `rst_camr_n` | 仅右目 `dvp_rx_channel` 与右写 AFIFO 使用 |
| `clk_ddr_ui` | 100.00 MHz | HMSS DDR3 IP | `rst_ddr_n` | DDR3 仲裁与三缓冲管理（全封装在成员 A 内部） |
| `clk_vout` | 49.20 MHz | `sys_clk_rst` | `rst_vout_n` | **成员 B、C 核心流水线单一主时钟（1024×600@60.096Hz）** |

### CDC 隔离纪律（零违规）
1. **所有摄像头到帧存、帧存到视频流的异步 FIFO 均封装在成员 A 的 `ddr3_frame_hub` 内部**，成员 B/C 的行预取、映射、插值、融合、显示全部工作在单一 `clk_vout` 域。
2. **`eth_udp_tx` 内部自带 `clk_vout -> RGMII 125MHz` 只读旁路 AFIFO**，只抓帧不反压，绝不允许影响主视频显示通路。
3. `calib_param_reg` 接收 `clk_ctrl` 的 UART 标定参数，**仅在 `scan_frame_sof`（`clk_vout` 场消隐脉冲）处一次性切入影子寄存器组**。
4. `board_hmi_ctrl` 输出的控制开关在模块出口经 **2-FF 同步器** 同步到 `clk_vout` 域。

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
| `cam_sync_ok` | 1 | 左右行同步偏差 `<= 1` 行且帧号一致时为 `1` |
| `cam_sync_line_err` | 8 | 实时测量的左右 VSYNC 行差（像素行数） |
| `cam_fps_val` | 8 | 实时采集帧率（整数 FPS，送数码管和 OSD） |
| `cam_drop_err_l` / `cam_drop_err_r` | 1 / 1 | 左/右丢帧或像素数不完整锁存告警（`key_n[2]` 清零） |

---

### 边界 5：成员 C (`osd_overlay`) → 成员 A (`eth_udp_tx`) — 旁路只读千兆网 UDP 推流接口

| 信号名 | 方向（对 A） | 位宽 | 语义说明 |
|---|---|---|---|
| `en_eth_tx_vout` | Input | 1 | 来自 `board_hmi_ctrl` (`sw[3]`) 的上传使能 |
| `osd_vsync` / `osd_hsync` / `osd_de` | Input | 1 / 1 / 1 | 经过 OSD 叠加后的视频同步信号（仅采样不反压） |
| `osd_rgb` | Input | 24 | 经过 OSD 叠加后的 RGB888 像素流 |
| `eth_link_up` | Output | 1 | 链路就绪状态，回送 `osd_overlay` 与 `board_hmi_ctrl` 指示灯 |

---

## 4. UART 参数热更新帧格式（成员 B `calib_param_reg` & Python 脚本）

- 波特率：`115200 bps, 8N1`
- 帧格式：`[0xAA][0x55][REG_ID (1B)][DATA_3 (MSB)][DATA_2][DATA_1][DATA_0 (LSB)][XOR_CRC (1B)]`（共 8 字节）
- 寄存器地址表：
  - `0x00 ~ 0x08`：左目 $H_L^{-1}$ 9 个 `signed Q12.16` 系数（低 28 位有效）
  - `0x10 ~ 0x18`：右目 $H_R^{-1}$ 9 个 `signed Q12.16` 系数（低 28 位有效）
  - `0x20` / `0x21`：`ov_x_start[10:0]` / `ov_x_end[10:0]`
  - `0xFF`：写任意值触发 `param_commit_req`（于下一帧 `scan_frame_sof` 原子切入生效）
