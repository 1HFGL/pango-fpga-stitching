# 纯 FPGA 双目实时拼接与融合系统 · 实现与交付指南（astra6.2 / 三人开发版 · 方案 2 定稿）

本文档是交给 **astra6.2 与三人开发团队** 的完整工程实现规范。当前工程已完成 **17 类纯 Verilog-2001 空壳模块 + 冻结顶层互连**，并已通过 ModelSim 严格编译与端口零警告检查。

---

## 1. 项目定位、硬件基线与不可改动清单

### 1.1 方案 2 总体定位（盘古50 + 7寸 1024×600 HDMI屏 + 千兆网 UDP 上传）
- **核心开发板**：紫光同创 盘古50（MES50HP，`PGL50H-6FBG484`，51,200 LUT4 / 134×18Kb DRM(BRAM) / 84 DSP / 双片 32-bit DDR3 / RGMII 千兆网 / HDMI TX）。
- **直连显示器**：用户现有 **CLB7INH Rev2.0（7 寸 1024×600 HDMI 横屏）**——通过 HDMI 接入 HD IN，独立 5V 供电（**方案 2 不接 USB 触摸主机**，交互由板载按键/拨码与 PC 上位机完成，彻底避开 `CTOUCH` 反供电隔离风险并节省 6~8K LUT）。
- **视频规格（真 60fps 拿满提高 4）**：
  - 双目输入：OV5640 `640×480@60fps (RGB565)`，硬件共源 24MHz XCLK + 同复位；
  - 全景幅面：`1024×480@60fps`，**1:1 满宽零缩放**嵌在 `1024×600` 屏幕中央（`y = 48..527`）；
  - **CLB7INH 实屏时序契约**：`1312 × 624 @ 49.20 MHz = 60.096 Hz`（`H_SYNC=104, H_BP=144, H_ACT=1024, H_FP=40`; `V_SYNC=7, V_BP=14, V_ACT=600, V_FP=3`；**HS 低有效、VS 高有效**）。选用 `49.20 MHz` 可确保实测稳定 `>= 60.0 fps`（若实屏严锁 `49.00 MHz`，可将 `H_FP` 微调至 `36 / H_TOTAL=1308` 得 `60.034 Hz` 并实屏复测）。

### 1.2 编码红线与冻结文件
1. **严格 Verilog-2001 (`.v`)**：`rtl/` 下所有可综合源码禁止使用 SystemVerilog 语法（`logic`, `always_ff`, `enum`, `struct`）。
2. **严禁私改冻结文件**：`rtl/include/stitch_params.vh`、`rtl/top_dual_stitch.v`、`docs/INTERFACE_CONTRACT.md`。
3. **随路同步原则（Sideband Propagation）**：`clk_vout` 域所有模块必须随像素同步打拍传递 `vsync/hsync/de/x/y/in_pano/pano_x/pano_y`。
4. **CDC 隔离边界**：仅允许出现在 `ddr3_frame_hub`（写/读 AFIFO）、`eth_udp_tx`（旁路 AFIFO）、`cam_sync_mon`（2-FF）、`calib_param_reg`（`scan_frame_sof` 影子锁存）和 `board_hmi_ctrl`（2-FF）。

---

## 2. PGL50H 片上资源与 DDR3 带宽硬预算

方案 2 在不背负纯 FPGA USB Host 后，50K 芯片资源极度健康，**LUT 与 BRAM 均稳在 ~50% 附近**，非常利于 PDS 时序收敛并留出 ILA 抓波空间：

| 所属模块 | 18Kb BRAM | LUT4 | DSP | 关键架构控制点 |
|---|---|---|---|---|
| HMSS DDR3 IP + `ddr3_frame_hub`（4路 AFIFO） | 14~16 块 | ~6,500 | 0 | 64-bit 写/读 AFIFO 深度 512 |
| `eth_udp_tx`（旁路千兆网 UDP 上传） | **~6 块** | ~3,000 | 0 | 仅 1 行缓存 AFIFO (`1024×24b`)，满则丢帧不反压 |
| `strip_cache_4b` × 2（32 行 4-Bank 滑动窗） | **~40 块** | ~3,200 | 0 | 双路 32 行×640×16bit；4 奇偶 Bank 单周期读 2×2 |
| `warp_coord_gen` + `bilinear_interp` × 2 | 0~2 块 | ~3,800 | ~18 | 增量累加消去乘法；共享牛顿倒数 1 块 LUT；原图旁路复用 |
| `color_equalizer`（提高 2） | 0 块 | ~1,400 | ~6 | 重叠区均值累加 + VBLANK 除法 + IIR 平滑 |
| `dp_seam_finder`（提高 3，**2×2 降采样**） | **~6 块** | ~2,600 | ~4 | `128×240×2bit` 回溯表 + 1 行累计代价 RAM |
| `alpha_blender` + `osd_overlay` + HDMI/HMI/I2C | 2~4 块 | ~4,200 | ~2 | 仅用 8×16 ASCII 字模与矢量标尺，不放超大字库 |
| **整机合计（占 PGL50H 百分比）** | **~70 块 (52%)** | **~24,700 (48%)** | **~30 (36%)** | **49.20 MHz 下 PDS 一次过约束、零压力** |

**DDR3 带宽**：双路写入 `73.7 MB/s` + 顺序预取读 `84.8 MB/s` = **158.5 MB/s**（仅占盘古50 双片 DDR3 安全可用 `~2,100 MB/s` 的 **7.5%**），端到端延迟 **~27 ms（最坏 ~35 ms）**，稳过 `<= 100 ms` 红线。

---

## 3. 成员 A 实现规格（采集、帧存与千兆网上传：`rtl/clk_rst/`、`capture/`、`ddr3_hub/`、`net/`、`pds_prj/`）

1. **`sys_clk_rst.v`**：例化 `GTP_PLL` 输出 `50.00MHz (ctrl)`、`49.20MHz (vout)`、`24.00MHz (xclk)`；用两路 `ODDR` 原语同相输出 `cam_l_xclk` / `cam_r_xclk`。**硬件注意**：务必拆掉两片 OV5640 模组上的板载晶振并飞线接入 FPGA 共源 XCLK。
2. **`sccb_dual_master.v`**：两路独立并行 I2C 状态机（400kHz）同时向左右 OV5640 写入 `640×480@60fps RGB565` 配置表，**务必关闭独立 AEC/AGC 与 AWB**（锁定统一曝光基准），最后一步流控启动位双路同拍发出；并纳入板载 HDMI 发送芯片（MS7210 / Sil9134）I2C 初始化。
3. **`dvp_rx_channel.v`**：跳过前 8 帧不稳定图；每 2 拍 8-bit 拼 1 个 RGB565；帧尾核对 `pix_cnt == 640×480`，不符置位并展宽 `rx_drop_err` 脉冲。
4. **`cam_sync_mon.v`**：2-FF 同步左右 `vsync/href/drop`；统计两路 VSYNC 间 `href` 行数作为 `cam_sync_line_err`；空闲期核对 `frame_cnt_l == frame_cnt_r` 与行偏 `<= 1` 得 `cam_sync_ok`；1s 窗口输出 `cam_fps_val`。
5. **`ddr3_frame_hub.v`**：6 帧槽 × 4MB（行移位 `<<11` 零乘法寻址）；左右写共享 `wr_bank`，双路 EOF 到齐才原子推进 `latest_bank`，读端仅在 `scan_frame_sof` 切 `rd_bank`；4-Port AXI 写优先，Burst=64 响应 `pf_*_req` 整行吐出 RGB565。
6. **`eth_udp_tx.v`**（见第 6 节详述）：严格旁路只读 `osd_de / osd_rgb`，不反压主画面；把 `1024×480` 全景区（或完整 `1024×600`）按行分包经 RGMII 发往上位机。

---

## 4. 成员 B 实现规格（标定、真原图切换、映射与行缓存：`rtl/stitch/`、`scripts/`）

1. **`calib_param_reg.v`**：上电加载 ROM 默认 Q12.16 矩阵；`115200bps` UART 8 字节热刷 `[AA][55][ID][D3..D0][XOR]`；`0xFF` 提交脉冲仅在 `scan_frame_sof` 边界切入。
2. **`warp_coord_gen.v`（含真原图旁路）**：
   - 当 `view_mode == VIEW_LEFT` 或 `VIEW_RIGHT` 时，**直接绕过单应矩阵 $H^{-1}$**，输出恒等居中坐标 `u = (scan_pano_x - 192) << 4, v = scan_pano_y << 4`（仅对应侧有效，对侧 `valid=0`），实现演示视频所需的**真原生无畸变左右原图对照**；
   - 当 `view_mode == VIEW_PANO / VIEW_DEBUG` 时，行首计算 `h01*y + h02`，行内每拍增量累加 `+h00/+h10/+h20`，配 1 路共享流水线牛顿倒数器求 `1/w`，输出 Q12.4 并按 `[0, CAM_W-2] × [0, CAM_H-2]` 判界。
3. **`strip_cache_4b.v`**：在 `scan_frame_sof` 后的 69 行顶部空闲期内预先填充首段行缓存；按 `{row[0], col[0]}` 切分 4 奇偶双口 BRAM，1 拍并发读出 4 邻域，Stage 2 交叉重排为标准 `P00/P10/P01/P11`。
4. **`bilinear_interp.v`**：RGB565 高位复制扩至 RGB888；3 级流水加权求和（`+128` 舍入，右移 8 位饱和截断）。
5. **`scripts/` Python 工具链**：
   - `calib_stereo_h.py`：棋盘格算 $H_L^{-1}, H_R^{-1}$ 导出 Q12.16 系数；
   - `fixed_golden_model.py`：位精确定点参考，输出行对齐误差（目标 `<= 2px`）与接缝灰阶差报告；
   - `uart_push_params.py`：赛场 1 秒串口更新矩阵；
   - `pc_host_terminal.py`：配合提高 5 与答辩的 UDP 上位机（见第 6 节）。

---

## 5. 成员 C 实现规格（亮色补偿、DP 缝合、OSD 与 HMI：`rtl/blend/`、`rtl/display/`）

1. **`vout_timing_gen.v`**：按 `stitch_params.vh` 生成 `1312×624` 时序，划分顶栏 `y=0..47`、全景区 `y=48..527`、底栏 `y=528..599`。
2. **`color_equalizer.v`（提高 2）**：在 `warp_in_ov` 内剔除 `>245` / `<10` 像素求左右 RGB 均值；VBLANK 算 Q3.9 增益（限幅 `[128, 2048]` 覆盖 ±2EV）并做 `alpha=1/8` IIR 平滑防闪屏；输出实时 `stat_luma_diff`。
3. **`dp_seam_finder.v`（提高 3）**：在 2×2 降采样网格（`128×240`）算能量 `E = |Y_L-Y_R| + |dY_L-dY_R|`，前向 DP 只存 1 行 `18-bit` 代价与 `2-bit` 三向回溯指针，VBLANK 回溯得 480 行 `seam_lut[y]` 并做帧间滞回平滑。
4. **`alpha_blender.v`**：三模式切换：`0-硬拼`、`1-全重叠羽化`、`2-DP缝合线±16px窄带羽化`；无效区填 `` `BG_FILL_RGB `` 并输出 `blend_valid_mask`。
5. **`osd_overlay.v` + `hdmi_tx_packer.v` + `board_hmi_ctrl.v`**：
   - `osd_overlay` 顶栏绘 FPS/行差/亮差/ETH 状态，底栏绘 6 项模式徽章，全景区叠加车载宽幅倒车/盲区标尺（提高 5）；**需将顶栏（y=0..47）与底栏（y=528..599）同步叠加到 `osd_rgb`、`osd_l_rgb`、`osd_r_rgb` 三路输出**（仅全景区各自保留拼接/左原图/右原图），确保切换原图对照时状态条始终可见；
   - `hdmi_tx_packer` 按 `view_mode` 直接切路（无需额外坐标输入），输出级统一适配 CLB7INH **HS 低有效 (`~osd_hsync`)、VS 高有效 (`osd_vsync`)**；
   - `board_hmi_ctrl` 负责按键 20ms 消抖、拨码切换（`sw[3]` 控 UDP 上传）、LED 指示与数码管扫描。

---

## 6. 提高任务 5（场景化应用）满分系统级落地方案

纯 FPGA 画一根 OSD 标尺容易被评委认为偏单薄；结合方案 2 省下的充裕资源和盘古50板载千兆网口，**把作品封装为“智能车载宽幅电子后视镜 / A 柱盲区全景监测终端（支持本地 60fps 直显 + 车联网上位机诊断）”**是最容易拿满提高 5（5分）且顺手拔高答辩质感（10分）的路线：

### 6.1 软硬协同整机形态（三段落地）
1. **现场硬件装置（加分直观感受）**：
   - 使用 3D 打印或亚克力双目刚性小基线支架（光心距 `<= 40mm`，选无畸变 60°~70° 镜头），把 CLB7INH 7 寸横屏直接作为“流媒体电子内后视镜/中控监控屏”固定在展示架上，彻底摆脱大台式显示器拖累现场观感。
2. **FPGA 端车载场景 OSD（`osd_overlay.v`）**：
   - **全景区**：叠加红/黄/绿三段式车载距离倒车辅助梯形标尺 + 左右 A 柱盲区警示框（可随 `en_osd` 一键开关）；
   - **顶栏 & 底栏**：实时刷新 `60 FPS`、`SYNC:0L`、`DIFF:2`、`ETH:UP` 及当前融合模式，现场拨码切换极其直观。
3. **千兆网 UDP 推流 + Python/Web 上位机终端（`eth_udp_tx.v` + `scripts/pc_host_terminal.py`）**：
   - **满足赛题“显示与上传”与“上位机代码”提交要求**；
   - **UDP 协议建议**（定长行分片，每行 1 个 UDP 包，零粘包烦恼）：
     - 目的端口固定（如 `UDP 6102`），每包载荷：`[Magic 2B: 0xAA55][FrameID 2B][RowIdx 2B (0..479)][PixCount 2B (1024)][RGB565 Payload 2048B]`，单包总载荷 `2056B`（若避免 IP 分片，也可每行拆上下半行各 512 像素 = `1032B` UDP 载荷，完全小于 MTU 1500B！推荐**每行拆 2 个 UDP 包**）；
     - 隔帧抽取发送（如 60fps 本地屏直显，UDP 以 20~30fps 上传），千兆线速仅占 ~120Mbps 带宽，Python socket 轻松零丢包接收；
   - **上位机三大神级答辩功能**：
     1. **实时宽屏监控视图 + 轻量行人/车辆盲区框预警**（上位机展示端对端系统应用）；
     2. **一键“接缝局部放大镜 + 横截面 RGB 灰阶跳变曲线”**：答辩时现场冻帧截取重叠区，当场画出亮度跳变 `<= 5 灰阶` 与行对齐误差 `<= 1~2px` 的量化实测图！
     3. **一键串口标定下发**：调用 `calib_stereo_h.py` 算好矩阵后直接刷入 FPGA。

*(备选场景：若想偏视频会议/安防，仅需把上位机显示加 `pyvirtualcam` 注册为电脑虚拟摄像头，在腾讯会议/OBS 中当场演示 1024×480 超宽幅免畸变画面即可。)*

---

## 7. 四阶段 Bring-up 与交付验收清单

| 阶段 | 验证重点 | 推荐新增 Testbench (`sim/`) | 验收门槛 |
|---|---|---|---|
| **S0（当前）** | 空壳骨架联编 | `tb_top_skeleton.v`（已通过） | `vlog -lint` 0 Error 0 Warning |
| **S1（直显与传输）** | 双目共源同步 + DDR3 + 1024×600 点亮 + UDP 收包 | `tb_dvp_sync_mon.sv`、`tb_ddr3_hub.sv`、`tb_eth_udp_tx.sv` | CLB7INH 实屏 `60fps` 点亮无撕裂，`cam_sync_line_err <= 1`，Python 收到完整 UDP 帧 |
| **S2（基础拼接）** | 反向映射 + 4-Bank 行缓存 + 双线性插值 + 真原图切换 | `tb_warp_bilinear.sv` | 对比 `fixed_golden_model.py` 误差 `<= 1 LSB`，`VIEW_LEFT/RIGHT` 见完整未畸变原图 |
| **S3（冲分提高）** | 亮色均衡 + 2×2 降采样 DP + 车载 OSD | `tb_dp_color_blend.sv` | 手电照射单侧 `stat_luma_diff <= 5`；运动物体穿越接缝无鬼影 |
| **S4（赛场验收）** | 盘古50 PDS 综合布局布线 + 实拍误差测量 | `calib_stereo_h.py` + `pc_host_terminal.py` | 49.20MHz 时序 Slack > 0，BRAM ~52%，实测端到端延迟 `<= 40ms` |

### 当前工程空壳检查命令
```powershell
cd sim
.\run_compile_check.ps1
```
