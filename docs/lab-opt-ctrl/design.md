# MES50HP 联调专用光学与 HDMI_IN1 闭环控制与遥测系统设计文档

- **日期**：2026-12-18（2026-12-19 扩展 MS7200 `HDMI_IN1` 数字接收与上位机闭环）
- **目标平台**：紫光同创 MES50HP V1.0（`PGL50H-6FBG484`）+ `MES-HDMI-BASE V1.1` 视频底板 + 双目 `OV5640` + `MS7210`（联调可选 `MS7200` `HDMI_IN1`）
- **基线参考**：正式核心模块 `OPT_CTRL_EN = 0`、`OPT_HDMI_RX = 0` 时与参赛基线行为零差异（最近公开正式签收位流为 `2026-12-14` 的 `7D71F186`）
- **使用范围**：**仅限桌面/实验台联调阶段（`-DevFast -LabOptCtrl`）**，不进入最终参赛签收位流

---

## 1. 意图与背景（Why）

当前项目运行的 `MES-HDMI-BASE V1.1` 视频底板为借用硬件，存在两项硬约束：
1. 底板无 RGMII 千兆网口；
2. `J16` 排针被双目 OV5640 子板完全占用，不可焊线/飞线引出 `uart_rx/tx`。

因此，系统目前只具备**单向上行链路**（`FPGA HDMI → USB 采集卡 → 上位机 → AI`），缺少运行时**下行控制链路**（`AI → FPGA`）。每次调参（切视图、写单应矩阵、改 OV5640 曝光/白平衡/色彩寄存器、调整 `ExG` 阈值、触发片上自标定或基线建档）要么需要人工按物理按键 `KEY0..KEY7`，要么需要改 RTL 重新综合布线并烧录 SRAM。

桌面联调时双目模组本就正对副屏/显示器（`35–60 cm`，微倾 `5°–10°` 防反光）。本设计引入一条**纯光学下行链路**（AI/上位机在副屏显示专用黑白编码图 → 左目 OV5640 采集 → FPGA 纯 Verilog 实时解码写寄存器或触发动作），并在 HDMI 底栏空闲区加入**机器可读黑白回执与遥测条**，打通完整的 **AI ↔ FPGA 全自动闭环联调链路**。

---

## 2. 目标、非目标与反目标

### 2.1 目标（Goals）
1. **零飞线双向闭环**：仅靠现有双目 OV5640 + 副屏 + USB HDMI 采集卡实现“发指令 → 片上执行 → HDMI 回执确认 → 读回状态与抓图”。
2. **全控制面覆盖**：运行时无需重综合即可完成以下联调操作：
   - 几何拼接参数热更新（$H_L^{-1}$、$H_R^{-1}$ 18 个 `Q12.16` 系数、`ov_x_start/end`、`COMMIT/ABORT`）；
   - 板上 HMI 虚拟接管与一键动作（`VIEW 0..3`、`BLEND 0..3`、`COLOR`、`DP`、`OSD`、清错、MS7210 重初始化、触发/取消片上自标定、切预设、植被基线建档确认、一键释放接管）；
   - OV5640 底层任意 SCCB 寄存器热写（支持左目/右目/双目独立写任意 `16-bit reg + 8-bit val`，以及快速手动 WB 设置）；
   - 算法联调阈值热覆盖（`veg_monitor` 的 `ExG`/亮度门限、`color_equalizer` 通道增益测试覆盖）；
   - 片上实时遥测与寄存器回读（当前生效矩阵、`auto_calib` 搜索结果、WB 增益、亮差、植被计数、SCCB 状态等）。
3. **永不变砖**：光学解码器挂接在左目原始 DVP 接收出口（`u_dvp_l`，`cam_l_pclk` 域），位于 DDR3 与单应变换之前；即使联调把矩阵写坏或切换单眼视图，光学接收仍保持在线并可立即恢复。
4. **正式参赛位流零污染**：全部逻辑受顶层参数 `OPT_CTRL_EN`（默认 `0`）隔离。`OPT_CTRL_EN = 0` 时综合零开销、不改变任何既有 CDC 路径数与名称、`verify_and_rebuild_video_base.ps1` 与 `audit_gray_paths.py` 100% 不受影响。
5. **抗误触与鲁棒性**：在距离 `25–80 cm`、偏斜/滚转 `±8°`、俯仰梯形畸变 `±10°`、屏幕亮度不均与桌面杂景条件下稳定解码；对黑白标定棋盘格与自然实景零误触发。

### 2.2 非目标（Non-Goals）
- 不支持标准 QR Code / DataMatrix 通用二维码解码。
- 不支持超高速视频流或固件镜像通过光学通道灌入（仅面向寄存器与控制指令，单条指令 ~50 ms，整套 21 条几何矩阵 ~2–3 s）。
- 不将光学接收功能放入最终参赛签收位流（正式发布永远保持 `OPT_CTRL_EN = 0`）。
- 不改动任何物理引脚约束（`mes50hp_pins.fdc`）与高速 I/O 时序约束（`mes50hp_io.fdc` / `mes50hp_dvp_budget.fdc`）。

### 2.3 反目标（Anti-Goals）
- **绝不破坏 `hdmi_capture.py` 的自动视口检测**：底栏新增的文字与黑白遥测条严禁覆盖 `y_probe ∈ {534, 537, 586, 593}` 检测行。
- **绝不增加无约束跨时钟域路径**：联调构建引入的 CDC 路径必须有显式 `set_max_delay -datapath_only` 与 `set_max_skew` 约束。
- **绝不在同一张图停留期间重复触发非幂等操作**（如连续 60 fps 反复翻转预设或反复写 SCCB）：必须基于 6-bit 序号 `seq` 严格去重。
- **绝不因光学编码全黑/全白导致 OV5640 AEC/AGC 剧烈震荡**：编码必须保持近似 50% 黑白直流平衡。

---

## 3. 硬件与工程约束

| 维度 | 现状与约束 | 来源 |
|---|---|---|
| 芯片资源 | `PGL50H` 已用 LUT 25,347 / 42,800（59.2%），DRM 80.5 / 134（60.1%），APM 66 / 84 | `pds_prj/reports/board/ddr_routed/production/summary.json` |
| 时序余量 | `cam_l_pclk` +4.117 ns，`clk_ctrl` +10.914 ns，`clk_vout` +3.401 ns，全局 Slow Setup +0.480 ns（在 DDR→50M） | 同上 |
| HDL 语言 | 全部可综合 RTL 严格使用 **Verilog-2001 (`.v`)**，兼容 PDS `2022.2-SP6.7.1` 与 ModelSim | `docs/接口契约与命名字典.md` |
| 官方签收门禁 | `audit_gray_paths.py` 硬断言正式位流 Gray=94 bit / 10 bundles 且 CDC=7 组；`video_bitstream_guard.py` 对 `rtl/`、`pds_prj/constraints/`、`pds_prj/mes50hp_stitch.pds` 计算指纹 | `pds_prj/diagnostics/audit_gray_paths.py`、`video_bitstream_guard.py` |
| HDMI 视口检测 | `hdmi_capture.py` 采样底栏 `y ∈ {534, 537, 586, 593}` 识别 OSD 背景色 `(72, 57, 32)`（BGR），现有底栏文字占 `y = 544..557, cell 2..80` | `scripts/hdmi_capture.py`、`rtl/display/osd_overlay.v` |
| 上位机环境 | Windows Python 3.14 虚拟环境 `%LOCALAPPDATA%\MES50HP-Stitch\venv`，已含 `opencv-python`、`numpy`、`Pillow`、`tkinter` | `scripts/README.md` |

---

## 4. 方案对比与选型（Approaches）

| 方案 | 编码形态 | 片上代价 | 权衡结论 |
|---|---|---|---|
| **方案 A（已选）：多行自同步横向条码卡（Stacked 1D BMC）** | 1 张静态黑白图含 4 条粗横向条码带，每条带前置定标黑条 + 白静区 + `4B:1W:2B:1W` 同步头 + 22 bit 双相标志码（BMC）+ 停止头 | ~800–1,100 LUT4、**0 DRM18K**、0 APM | 单张静态图即携完整 64-bit 指令；逐行流式解码无需帧存；每行由同步头实时量出 `u` 宽并逐位跟踪，天然免疫远近缩放、俯仰梯形畸变与 `±8°` 滚转；与 `1:1` 棋盘格完全正交；整套 21 条矩阵靠 HDMI 回执自动步进仅 ~2–3 s |
| 方案 B：2D 四角定位粗网格（类 AprilTag） | 四周白边 + 粗黑框 + 角标 + `12×8` 方块 | ~1,500–2,500 LUT4、1–2 DRM18K | 可抗 `30°+` 旋转，但纯 Verilog 在桌面杂景/反光下做鲁棒角点检测与透视插值复杂度高，调试风险远大于收益 |
| 方案 C：大块时域闪烁序列码 | 副屏 2×2 / 4×4 大块按固定帧率翻页 | ~300 LUT4、0 DRM18K | 无法单张静态图生效，强依赖 Windows 定时不丢帧，画面闪烁伤眼，相机视野偏离中心即错位 |

**选型理由**：方案 A 以零 BRAM、极简流式逻辑兼顾“单张图即用”“全自动快速批量灌参数”“抗桌面杂景与畸变”“零棋盘格误触发”，与本工程的纯 Verilog-2001 风格和 DVP 逐行光栅流完全契合。

---

## 5. 光学物理层与编码协议规范

### 5.1 单张黑白指令卡版面布局
上位机生成纯黑白图（默认 `1920×1080` 或适配目标副屏分辨率，白=`245`，黑=`10`，居中有效区占画幅 `88% × 92%`）：
- **背景与外静区**：全图底色为纯白，四周留 `≥ 4%` 白色外静区。
- **4 条水平条码带（`strip_id = 0, 1, 2, 3` 从上到下）**：
  - 每条带高度占有效高度的 `22%`，带间留 `4%` 纯白水平隔离缝（在 `640×480` 相机画幅中，每条带实占约 `60–95 px` 高；即使 `±8°` 滚转跨度 `400 px` 产生 `56 px` 垂直落差，每条带仍至少有 `10–35` 条完整水平扫描线无交叉穿过全部条纹）。
- **每条带的水平结构（从左到右，单位 `u`）**：
  ```text
  [2u 黑定标条] [4u 白静区] [Start Sync: 4B : 1W : 2B : 1W] [22-bit BMC 载荷 (44u)] [Stop Sync: 3u反色 + 1u同色] [4u 白尾静区]
  ```
  - **总有效宽度**：`2 + 4 + 8 + 44 + 4 + 4 = 66u`（纯 `2u` 前静区 + Start→Stop 最小可解码宽为 `57u + 1 px`）。
  - **分辨率安全裕度（严格匹配 `CAM_W = 640`）**：当指令卡占左目 `640 px` 宽度的 `50%–92%`（`320–590 px`）时，`1u = 4.8–8.9 px`（推荐工作区间 `5.0–8.5 px`）；解码器限定 Start Sync 总宽 `S ∈ [24, 88] px`（即 `u ∈ [3.0, 11.0] px`，`57 × 11 = 627 px < 640 px`）。对于 `20–30 cm` 极近距满屏场景，上位机通过 `--card-scale`（默认 `0.88`，可下调至 `0.50`）在白底居中缩小卡面占比，保证全卡留在 `640 px` 视场内。
  - **前置 `[2u 黑定标条][4u 白静区]` 作用**：在进入 Start Sync 之前，强制把逐行包络跟随器的 `env_lo` 和 `env_hi` 预先锁到当前屏幕局部的真实黑/白亮度，彻底消除“屏幕左侧全是亮白桌面导致首个黑沿阈值滞后”的边界问题。

### 5.2 双相标志码（BMC / Biphase-Mark Code）编码规则
- 初始颜色状态：Start Sync 末段 `r3` 恒为 **White (`1u`)**。
- **位边界规则**：每 1 bit（总宽 `2u`）的起始处**必然发生一次黑白跳变**。因此 Bit 0 必以 **Black** 开始，永不与 `r3` 合并。
- **位值规则**（MSB 先行，从 `bit[21]` 发送到 `bit[0]`）：
  - 发送 **`0`**：位内**无**中点跳变 → 产生 1 段 **`2u`** 游程；
  - 发送 **`1`**：位内**有** 1 次中点跳变 → 产生连续 2 段 **`1u` + `1u`** 游程。
- **停止同步头（Stop Sync）**：22 bit 结束后按位边界规则强制反色输出 **`3u`**（该长度在 BMC 载荷中永不出现），再翻回原色输出 **`1u`**（保证显式结束沿），随后接 `≥ 4u` 白色尾静区。
- **直流平衡**：每个 `0` 交替黑白，每个 `1` 内含等宽 `1u` 黑 + `1u` 白，全局黑白比恒近 `50:50`，避免 OV5640 AEC/AGC 闪烁。

### 5.3 条带帧与 64-bit 指令包格式
- **单条带 22-bit 载荷**（MSB → LSB）：
  - `[21:20]`：`strip_id[1:0]`（`0..3`）
  - `[19:4]`：`slice[15:0]`（该条带承载的 16-bit 数据切片）
  - `[3:0]`：`crc4[3:0]`（多项式 `x^4 + x + 1 = 0x3`，初值 `4'hF`，对 `[21:4]` 共 18 bit MSB-first 计算）
- **4 条带拼装 64-bit 完整指令包** `{slice[0], slice[1], slice[2], slice[3]}`：
  - `[63:62]`：`flags[1:0]`
    - `flags[1]`：保留，须为 `0`（协议版本检查，非 0 丢弃）
    - `flags[0]`：`force_exec`（`0`=常规 `seq` 去重执行；`1`=**仅在 `op_addr == 8'h0F` (`NOP_PING`) 时生效**，允许同 `seq` 在经过空白隔离帧后再次触发并同步 `last_seq`，RTL 与主机双侧均对非 `0x0F` 指令忽略/拒绝 `force_exec`，不绕过单次卡片驻留边沿锁）
  - `[61:56]`：`seq[5:0]`（指令序号 `1..63` 循环；上电 `last_seq = 0`，避免首条 `seq=1` 被跳过）
  - `[55:48]`：`op_addr[7:0]`（寄存器/命令地址）
  - `[47:16]`：`data[31:0]`（32-bit 参数载荷）
  - `[15:0]`：`crc16[15:0]`（`CRC-16/CCITT-FALSE`：多项式 `0x1021`，初值 `0xFFFF`，无反转无终异或，对 `[63:16]` 共 48 bit MSB-first 计算）

### 5.4 片上流式解码与防误触规则（`rtl/lab/opt_ctrl_rx.v`，`cam_l_pclk` 域）
1. **亮度提取与 3 点平滑**：
   - `r8 = {r5, r5[4:2]}`、`g8 = {g6, g6[5:4]}`、`b8 = {b5, b5[4:2]}`，`y8 = (r8 + (g8 << 1) + b8) >> 2`（高位复制扩展 + 零乘法）。
   - 3 点水平滤波 `yf = (y_d2 + (y_d1 << 1) + y8) >> 2`，滤除单像素椒盐噪点。
2. **逐行自适应包络二值化**（每行 `col == 0` 复位 `env_hi <= yf, env_lo <= yf`）：
   - `yf > env_hi` 时立即跟上 `env_hi <= yf`；否则每 8 像素（`col[2:0] == 3'd7`）若 `env_hi > env_lo + 32` 则 `env_hi <= env_hi - 1`。
   - `yf < env_lo` 时立即跟下 `env_lo <= yf`；否则每 8 像素若 `env_hi > env_lo + 32` 则 `env_lo <= env_lo + 1`。
   - `thr = (env_hi + env_lo) >> 1`，`span = env_hi - env_lo`，迟滞 `hyst = (span >> 4) < 6 ? 6 : (span >> 4)`。
   - 仅当 `span >= 48` 且超过迟滞带时翻转二值输出 `bin`。
3. **游程（RLE）与 `4:1:2:1` 同步头检测**：
   - 缓存最近 5 段游程 `(r_prev_w, r0_b, r1_w, r2_b, r3_w)`；当 `r3_w` 结束（发生 `W → B` 跳变）时检查：
     - 令 `S = r0 + r1 + r2 + r3`（等于 `8u`，零除法！），要求 `24 <= S <= 88`（对应 `u ∈ [3.0, 11.0] px`）；
     - `4 * r_prev_w >= S`（前白静区 `≥ 2u`）；
     - `32 * r0 >= 13 * S && 32 * r0 <= 19 * S`（`r0 ∈ [3.25u, 4.75u]`）；
     - `16 * r1 >= S && 16 * r1 <= 3 * S`（`r1 ∈ [0.5u, 1.5u]`）；
     - `16 * r2 >= 3 * S && 16 * r2 <= 5 * S`（`r2 ∈ [1.5u, 2.5u]`）；
     - `16 * r3 >= S && 16 * r3 <= 3 * S`（`r3 ∈ [0.5u, 1.5u]`）。
   - 命中后令 `u_q3 <= S`（Q8.3 精确单宽），进入 BMC 收位状态机。
4. **自适应单宽跟踪 BMC 解码**：
   - 令 `r_q3 = {run_len, 3'b000}`：
     - `1u` 区间：`[0.5u, 1.5u)` → `u_q3 >> 1 <= r_q3 < u_q3 + (u_q3 >> 1)`；更新 `u_q3 <= u_q3 - (u_q3 >> 3) + (r_q3 >> 3)`；半位标志 `half_one` 为 0 时置 1，为 1 时移入 bit `1` 并清零 `half_one`。
     - `2u` 区间：`[1.5u, 2.625u]` → `u_q3 + (u_q3 >> 1) <= r_q3 <= (u_q3 << 1) + (u_q3 >> 1) + (u_q3 >> 3)`；仅当 `half_one == 0` 合法，更新 `u_q3 <= u_q3 - (u_q3 >> 3) + (r_q3 >> 4)`，移入 bit `0`。
     - 落出区间或 `half_one == 1` 遇 `2u`：立即中止本行重回搜索态。
   - 收满 22 bit 后下一游程须落在 Stop Sync 区间 `[2.25u, 4.0u]` 且校验 `crc4` 通过。
5. **五重防误触与单次边沿去重**：
   - **行内表决**：同一帧内每个 `strip_id` 须至少 **3 条扫描线**解出完全一致的 `slice[15:0]` 才置位 `strip_locked[id]`；
   - **整包 CRC-16**：`rx_l_frame_eof` 后 4 条带全部锁定即启动 48 拍串行 `CRC-16/CCITT-FALSE` 校验（消隐期内 < 1 µs 完成）并检查 `flags[1] == 0`；
   - **跨帧一致**：连续 **2 帧**解出完全相同的 48-bit `{flags, seq, op_addr, data}` 才判为有效卡片；
   - **单次卡片驻留边沿锁（`card_consumed`，设计拍板）**：任一卡片触发执行后立刻置位 `card_consumed <= 1` 并锁存 `last_exec_pkt`；只要后续帧解出相同卡片，**即使 `flags[0] == 1` 也绝不再触发**（彻底消除 60 Hz 连续重触发风险）。仅当出现**不同卡片**或连续 **≥ 4 帧（~67 ms）**未解出任何有效卡片（`blank_frames == 4`）时清零 `card_consumed` 重新武装；
   - **序号去重**：在 `!card_consumed`（或新卡片到达）前提下，仅当 `(seq != last_exec_seq) || flags[0]` 时执行并更新 `last_exec_seq <= seq`。

---

## 6. 寄存器与命令映射表（`op_addr[7:0]`）

完全兼容现有 `calib_param_reg.v` 的 `AA55` 地址表，并扩展联调控制面：

| `op_addr` | 符号名 | `data[31:0]` 位域定义 | 目标模块与行为 |
|---|---|---|---|
| `0x00..0x08` | `H_L_00..H_L_22` | `[27:0]` `signed Q12.16` | 直通 `calib_param_reg` 命令 FIFO，写入左目 staging 矩阵 |
| `0x10..0x18` | `H_R_00..H_R_22` | `[27:0]` `signed Q12.16` | 直通 `calib_param_reg` 命令 FIFO，写入右目 staging 矩阵 |
| `0x20` | `OV_X_START` | `[10:0]` 全景 X 左边界 | 直通 `calib_param_reg` |
| `0x21` | `OV_X_END` | `[10:0]` 全景 X 右边界 | 直通 `calib_param_reg` |
| `0xFE` | `CALIB_ABORT` | 任意值 | 回滚 `calib_param_reg` 未提交的 staging 参数 |
| `0xFF` | `CALIB_COMMIT` | 任意值 | 在下一 `scan_frame_sof` 原子切入活动参数（触发 `geometry_changed`） |
| `0x0F` | `NOP_PING` | `[31:0]` 任意回显魔数 | 将 `data` 锁入 `ping_data` 并把遥测回读槽临时切至 `0xFF`（回显 `ping_data`），用于一键验通链路 |
| `0x30` | `HMI_OVERRIDE` | `[0]` `ovr_en`（1=光学接管，0=归还物理按键）<br>`[2:1]` `view_mode`（`0..3`）<br>`[4:3]` `blend_mode`（`0..3`）<br>`[5]` `en_color`<br>`[6]` `en_dp`<br>`[7]` `en_osd` | 接管 `board_hmi_ctrl` 对应模式输出；`ovr_en=0` 立即归还物理按键 |
| `0x31` | `HMI_ACTION` | `[7:0]` 动作枚举：<br>`0x01` 清错 (`clr_err_pulse_ctrl`)<br>`0x02` MS7210 硬复位重初始化 (`hdmi_reinit_pulse`)<br>`0x03` 触发片上自标定 (`auto_start_vout`)<br>`0x04` 取消片上自标定 (`auto_cancel_vout`)<br>`0x05` 切换内置预设 (`preset_toggle`)<br>`0x06` 植被基线建档确认 (`veg_base_confirm_vout`)<br>`0x07` 释放全部覆盖（HMI / VEG / COLOR 归零） | 单次脉冲动作，不改变其他未涉及状态 |
| `0x40` | `SCCB_RAW_WR` | `[25:24]` 目标眼（`2'b01`=左，`2'b10`=右，`2'b11`=双目；`2'b00` 判 `BAD_ARG`）<br>`[23:8]` `reg_addr[15:0]`<br>`[7:0]` `reg_val[7:0]` | 通过 `sccb_dual_master` 运行时直接写 OV5640 寄存器（最多重试 3 次），`cam_init_done==0` 时拒绝回 `SCCB_ERR`；采用延迟提交回执（见 §6.1） |
| `0x41` | `WB_MANUAL_SET` | `[23:12]` `wb_r_gain[11:0]`（合法范围 `[0x100, 0xFFF]`）<br>`[10:0]` `wb_b_gain[10:0]`（合法范围 `[0x100, 0x7FF]`）<br>（`G` 固定 `0x400`，允许低于自动 AWB 下限如中性 `0x400` 以便联调；低于 `0x100` 判 `BAD_ARG`） | 通过 `sccb_dual_master` 执行双目 7 寄存器手动 WB 更新，**完成后同时经 `vout_mbox` 同步更新 `color_equalizer` 内部 `wb_r_gain/wb_b_gain` 影子值（不二次触发 `wb_req_toggle`）**，保证 `0x03` 遥测、后续片上 AWB 基准与 `preset_toggle` 恢复出厂 WB 三者一致（设计拍板） |
| `0x50` | `VEG_THRESH_CFG` | `[0]` `ovr_en`<br>`[15:8]` `exg_thr[7:0]`（默认 `36`）<br>`[23:16]` `luma_min[7:0]`（默认 `28`）<br>`[31:24]` `luma_max[7:0]`（默认 `235`） | 覆盖 `veg_monitor` 像素有效亮度窗与 `ExG` 判定门限（`ovr_en=1` 时要求 `luma_min < luma_max`，否则回 `BAD_ARG`；`ovr_en=0` 时跳过范围检查直接恢复默认） |
| `0x51` | `COLOR_GAIN_OVR` | `[0]` `ovr_en`<br>`[1]` `eye`（`0`=左，`1`=右）<br>`[3:2]` `ch`（`0`=R,`1`=G,`2`=B,`3`=该眼三通道）<br>`[15:4]` `gain_q3_9[11:0]`（`ovr_en=1` 时合法范围 `[128, 2048]`，越界严格拒绝报 `BAD_ARG`、不静默钳位）<br>`[16]` `clear_single`（`ovr_en=0` 时置 `1` 表示仅清指定 `(eye, ch)`，避免 `l:r:off` 与全清 `0x00000000` 冲突） | **按 6 通道独立掩码 `ovr_mask[5:0]` 管理（设计拍板）**：`ovr_en=1` 置位对应通道掩码与增益（其余未置位通道继续原逻辑）；`ovr_en=0` 且 `data[31:1]==0` 时清空全部 6 通道，否则（例如 `data[16]=1`）仅清指定 `(eye, ch)` 掩码并跳过增益范围校验。`ovr_mask[c]=1` 时**旁路 `frame_comp` 门控**直接乘覆写增益（即使 `COLOR 0` 或 `VIEW 1/2` 单眼模式亦生效，便于隔离诊断） |
| `0x60` | `TELEM_SELECT` | `[7:0]` 遥测槽号（见第 7.2 节） | 切换 HDMI 底栏 32-bit 回读字段内容 |

### 6.1 同步指令与异步 SCCB 指令的回执提交契约（设计拍板）
- **非法地址/非法参数**：未定义 `op_addr` 或参数越界时不修改任何硬件状态，立即更新 `last_seq <= seq` 且 `last_status <= 2'b10`（`BAD_ARG`），便于上位机立即获知被拒而非超时重试。
- **异步 SCCB 指令（`0x40` / `0x41`）采用“完成后原子提交 `last_seq`”机制**：
  1. 若 `!cam_init_done`，立即拒绝并提交 `last_seq <= seq`、`last_status <= 2'b11`（`SCCB_ERR`）；
  2. 参数合法且 `cam_init_done == 1` 时进入 `sccb_in_flight = 1`（等待可能正在进行的片上 AWB 结束后立即发射 SCCB，总耗时通常 `0.2–5 ms`）；在 `sccb_in_flight == 1` 期间，**机器遥测条保持上一次已完成的 `last_seq`**（使上位机自然继续等待），文字栏临时显示 `OPT xx BS`（其中 `xx` 为执行中的 `pending_seq`）；
  3. `sccb_dual_master` 拉高 `opt_sccb_done_pulse` 后，原子提交 `last_seq <= pending_seq`、`last_status <= (目标眼均 ACK ? 2'b01 : 2'b11)` 并清零 `sccb_in_flight`（若为 `0x41` 且成功，同拍经 `vout_mbox` 同步 `color_equalizer` 的 `wb_r_gain/wb_b_gain`）；
  4. `sccb_in_flight == 1` 期间若收到重叠新包，保持 `pkt_ready` 待当前 SCCB 完成后顺序派发；若期间 `cam_init_done` 因摄像头复位跌落，立即中止在途事务并提交 `SCCB_ERR`，杜绝死锁。
  5. **上位机收益**：`opt_ctrl_bridge.py` 对所有指令（含 `0x40/0x41`）采用统一判定——只需等待 `ack_seq == seq` 即可一次读出最终确定性的 `OK / BAD_ARG / SCCB_ERR`，无需额外轮询 `TELEM_SELECT 0x30`。

---

## 7. RTL 架构、时钟域与 HDMI 回执条设计

### 7.1 模块拆分与时钟域边界
共 **5 个联调专用模块**置于 `rtl/lab/`（严格 Verilog-2001），并由顶层参数 `OPT_CTRL_EN`（默认 `0`）与 `OPT_HDMI_RX`（默认 `0`）通过 `generate` 条件例化。当 `OPT_HDMI_RX = 0` 时使用左目 DVP 光学解码（`opt_ctrl_rx.v`）；当 `OPT_HDMI_RX = 1` 时切换为板载 MS7200 `HDMI_IN1` 数字像素接收（`opt_hdmi_rx.v` + `opt_ms7200_init.v`）：

```text
cam_l_pclk (48MHz) /           clk_ctrl (50MHz)                   clk_vout (49.2MHz)
hdmi_rx_pclk (≤150MHz)         ┌────────────────────┐             ┌──────────────────────┐
┌─────────────────────┐        │ u_opt_ctrl_hub     │             │ u_opt_vout_bridge    │
│ u_opt_rx:           │(CDC#1) │  ├─► calib_param_reg (复用FIFO)  │ ◄──(CDC #2: 297b+tog)│
│  opt_ctrl_rx (DVP)  ├───────►│  ├─► board_hmi_ctrl (clk_ctrl)   │  ├─► board_hmi_ctrl  │
│  或 opt_hdmi_rx     │46b+tog │  ├─► sccb_dual_master (同域直连) │  │    (模式覆写+动作)│
│  (+ opt_ms7200_init)│        │  └─► 汇总状态/配置至 CDC #2      │  ├─► veg_monitor     │
└─────────────────────┘        └────────────────────┘             │  ├─► color_equalizer │
                                                                  │  └─► osd_overlay     │
                                                                  │      (底栏回执与遥测)│
                                                                  └──────────────────────┘
```

1. **`rtl/lab/opt_ctrl_rx.v`（`cam_l_pclk` 域，光学通道）**：逐行自适应包络二值化、RLE、`4:1:2:1` 同步头、自适应 `u_q3` BMC 解码、CRC-4 行表决、帧末串行 CRC-16、2 帧一致与 `seq` 去重，向 `clk_ctrl` 输出交错翻转握手 `tx_pkt[45:0]`（`{seq[5:0], op_addr[7:0], data[31:0]}`）+ `tx_toggle`（`tx_pkt` 锁存后延迟 2 拍再翻转 `tx_toggle`）。
2. **`rtl/lab/opt_hdmi_rx.v`（`hdmi_rx_pclk` 域，高达 `150 MHz`，`OPT_HDMI_RX = 1` 数字通道）**：直接对 MS7200 `HDMI_IN1` 输出的数字像素（`hdmi_rx_de`、`hdmi_rx_g[7:0]`）执行无 BRAM 流水化 4 条带 BMC 解码，适配 `640×480 .. 2560×1600` 分辨率（`u ∈ [3..48] px`）与极性无关 `VBLANK` 帧末检测，同样输出 4 拍交错 CDC #1 握手及 `rx_eof_toggle` / `rx_hact_width[11:0]` 诊断信号。
3. **`rtl/lab/opt_ms7200_init.v`（`clk_ctrl` 域，`OPT_HDMI_RX = 1`）**：通过 `100 kHz` 开漏 I2C（地址 `0xB2`，与 MS7210 总线物理分离）完成 `0x0003=0x5A` 探测、厂商 PHY/DVO 初始化、256 字节 `720p60/1080p60` RGB444 EDID（最高 TMDS `150 MHz`）写入、HPD 拉高及 `0x209C..0x209F` RXPLL 锁相轮询，输出 `ms7200_connected`、`ms7200_edid_done`、`ms7200_rx_locked` 与 `ms7200_clk_sts[1:0]`。
4. **`rtl/lab/opt_ctrl_hub.v`（`clk_ctrl` 域）**：接收 `tx_pkt`（`OPT_HDMI_RX == 0` 且 `!cam_init_done` 期间仅同步跟踪 `rx_toggle` 而不派发，防止 `rst_caml_n` 异步复位注入虚假零包；`OPT_HDMI_RX != 0` 时直接放行）并解码 `op_addr`：
   - 几何命令（`0x00..0x21`, `0xFE`, `0xFF`）驱动 `calib_param_reg` 新增的光学命令口（复用其现有 `stitch_afifo`，无新增跨时钟域，且 `OPT_CTRL_EN != 0` 时光学写优先于 UART/rollback）；
   - SCCB 命令（`0x40`, `0x41`）在同域驱动 `sccb_dual_master`（附 1 级 pending 缓冲，确保即便与片上 AWB 撞拍也不丢指令）；
   - `clk_ctrl` 侧清错与 MS7210 重初始化单拍脉冲直接送给 `board_hmi_ctrl`；
   - HMI 模式覆写位（`view/blend/color/dp/osd`）、其余面向 `clk_vout` 的配置、一次性动作码、SCCB 完成状态、回执元数据及 32-bit `hdmi_rx_diag`（`[296:265]`）打包为单一保持型 **297-bit** 总线 `vout_mbox_data[296:0]` + 延迟 2 拍翻转、翻转后保持 8 拍（160 ns）冷却期的 `vout_mbox_toggle` 跨入 `clk_vout`。
5. **`rtl/lab/opt_vout_bridge.v`（`clk_vout` 域）**：同步 `vout_mbox_toggle` 锁存配置，产生 `clk_vout` 侧单拍动作脉冲，按 `telem_sel` 实时多路选择 `clk_vout` 域内已有的只读信号（`h_l/h_r`、`ov_x`、`auto_*`、`wb_*`、`veg_*`、`stat_luma_diff`、`sccb_status`、`hdmi_rx_diag`、`ping_data`），拼装 64-bit 遥测帧（含 `CRC-8`）并在每帧 `blend_vsync` 原子锁存送入 `osd_overlay`。

**CDC 与联调引脚约束隔离**：
- `pds_prj/diagnostics/mes50hp_lab_opt_cdc.fdc`：声明上述 **2 条**交错握手 CDC（含 `rx_hact_width` / `rx_eof_toggle` 诊断同步）的 `set_max_delay -datapath_only 16.000` 与 `set_max_skew 8.000`（以及 1 条仅用于联调位流的 DDR PHY 布局锚定约束）。
- `pds_prj/diagnostics/mes50hp_lab_hdmi_in.fdc`：声明 `MS7200 HDMI_IN1` 的 **13 个 Bank 1/2 3.3V LVCMOS33 联调引脚**（`hdmi_rx_rst_n=P21`、`hdmi_rx_scl=V19`、`hdmi_rx_sda=V20`、`hdmi_rx_pclk=AA12`、`hdmi_rx_de=U13` 与 `hdmi_rx_g[7:0]`），与生产 149 路锁脚零冲突。
- 官方签收构建（`OPT_CTRL_EN = 0`、`OPT_HDMI_RX = 0`）不加载上述两份 FDC，且 `rtl/lab/` 全部 5 个模块均不被综合例化，保证正式构建保持 149 路物理锁脚与 `audit_gray_paths.py` 的 94-bit Gray / 7 组 CDC 审计原样通过。

### 7.2 遥测回读槽位定义（`TELEM_SELECT 0x60`）
| `telem_sel` | `telem_data[31:0]` 含义 |
|---|---|
| `0x00`（默认） | `{auto_status[1:0], view[1:0], blend[1:0], en_color, en_dp, en_osd, hmi_ovr, cam_sync_ok, cam_drop_l, cam_drop_r, sccb_err, ms7200_edid_done, ms7200_rx_locked, stat_luma_diff[7:0], cam_sync_line_err[7:0]}`（注：位 `[17:16]` 在 `OPT_HDMI_RX = 1` 时反馈 MS7200 EDID 与 RXPLL 锁定状态） |
| `0x01` | `{3'b0, auto_dx[12:0], 5'b0, auto_dy[10:0]}` |
| `0x02` | `{auto_tilt[15:0], auto_shear[15:0]}` |
| `0x03` | `{4'b0, wb_r_gain[11:0], 5'b0, wb_b_gain[10:0]}` |
| `0x04` | `{veg_phase[1:0], veg_paused, veg_period[6:0], veg_red_cnt[4:0], veg_yel_cnt[4:0], veg_gry_cnt[4:0], 7'b0}` |
| `0x05` | `{out_fps_val[7:0], pair_fps_val[7:0], cam_fps_val[7:0], opt_rx_cnt[7:0]}` |
| `0x10..0x18` | `{4'b0, h_l_00..h_l_22[27:0]}`（左目当前活动矩阵 9 系数） |
| `0x19..0x21` | `{4'b0, h_r_00..h_r_22[27:0]}`（右目当前活动矩阵 9 系数） |
| `0x22` | `{5'b0, ov_x_end[10:0], 5'b0, ov_x_start[10:0]}` |
| `0x30` | `{sccb_busy, sccb_l_ok, sccb_r_ok, 5'b0, sccb_last_word[23:0]}` |
| `0x31` | `{ms7200_connected, ms7200_edid_done, ms7200_rx_locked, ms7200_clk_sts[1:0], 3'b0, hdmi_rx_frames[7:0], 4'b0, rx_hact_width[11:0]}`（MS7200 / `HDMI_IN1` 链路与接收帧诊断） |
| `0xFF` | `ping_data[31:0]`（由 `NOP_PING` 自动选择） |

### 7.3 HDMI 底栏回执与机器遥测条（`osd_overlay.v`，仅 `OPT_CTRL_EN != 0` 生效）
严格避开 `hdmi_capture.py` 的视口检测行 `y_probe = {534, 537, 586, 593}`：
1. **人眼可读状态文字**：复用原底栏文字行 `y = 544..557`，使用右侧当前完全空白的字符格 **`cell 84..95`**（`x = 672..767`）：
   - 显示格式：`OPT xx OK` / `OPT xx ER` / `OPT xx BS`（平时 `xx` 为两位数十进制 `last_seq`，`OK`=成功，`ER`=参数错或 SCCB NACK；SCCB 在途执行期间文字栏临时显示 `pending_seq` 与 `BS`，完成后原子更新 `last_seq` 与 `OK/ER`；上电未收到指令时显示 `OPT 00 --`）。
2. **机器可读 64-bit 黑白遥测条**：位于 **`y = 564..579`**（高 `16 px`，距 `y=537` 留 `27 px`，距 `y=586` 留 `7 px`），水平位置 **`x = 128..895`**（共 `768 px` = **64 块 × `12 px` 宽**），左右各加 1 块 `12 px` 定标块（左 `x=116..127` 纯白，右 `x=896..907` 纯黑）：
   - Bit 颜色：`1` = `24'hFFFFFF`，`0` = `24'h080C10`（纯黑白高对比，抗 `YUY2`/`MJPG` 色度抽样与压缩振铃）。
   - 64-bit 帧定义（`bit[63]` 在最左 `x=128..139`，`bit[0]` 在最右 `x=884..895`）：
     - `[63:56]`：`8'hA5` 同步魔数
     - `[55:50]`：`last_seq[5:0]`
     - `[49:48]`：`last_status[1:0]`（`00`=IDLE，`01`=OK，`10`=BAD_ARG，`11`=SCCB_ERR）
     - `[47:40]`：`telem_sel[7:0]`
     - `[39:8]`：`telem_data[31:0]`
     - `[7:0]`：`crc8[7:0]`（多项式 `0x07`，初值 `0x00`，对 `[63:8]` 计算）
   - 在每帧 `blend_vsync` 上升沿原子锁存整条 64-bit，保证单帧内不会半途撕裂。

---

## 8. 联调构建流与上位机闭环工具

### 8.1 构建与烧录隔离（`dev_fast_flow.ps1` & `pds_prj/run_implementation.ps1`）
- 新增 `-LabOptCtrl` 开关，**强制限定只能与 `-DevFast` 联用**（与现有 `-Compress` 限制一致，官方签收命令拒绝 `-LabOptCtrl`）：
  - 独立暂存目录 `%TEMP%\mes50hp_devfast_lab`（不覆盖常规 `mes50hp_devfast` 缓存）；
  - 仅在暂存目录内将 `mes50hp_board_top.v` 默认参数 `OPT_CTRL_EN`（及 `OPT_HDMI_RX`）置为 `1`、填入 `HDMI_IN1` 端口占位符，并在暂存 `mes50hp_stitch.pds` 中加入 `mes50hp_lab_opt_cdc.fdc` 与 `mes50hp_lab_hdmi_in.fdc`；默认 `-LabOptCtrl` PnR 种子为 **`19`**（可通过 `-PnRSeed` 覆盖）；
  - 仓库工作区源码中 `OPT_CTRL_EN` 默认值永远保持 `0`；
  - 烧录命令：`.\dev_fast_flow.ps1 -Action build-flash -LabOptCtrl`（先 `-DryRun` 核对后确认烧录 SRAM）。
- **指纹与旧签收说明**：向 `rtl/` 添加文件及向既有模块增加 `OPT_CTRL_EN` 参数接口后，仓库当前 `build_inputs_sha256` 会变化（原有 `7D71F186` 签收状态会标记为 stale）；联调全部收尾后只需运行一次常规 `scripts\verify_and_rebuild_video_base.ps1`（默认 `OPT_CTRL_EN = 0`），即可产出新的正式无光学联调逻辑的参赛签收位流。

### 8.2 上位机光学闭环桥接工具（`scripts/opt_ctrl_bridge.py`）
复用 `scripts/hdmi_capture.py` 与 `scripts/uart_push_params.py` 的安全门禁逻辑，提供面向 AI 与开发者的统一 CLI：
1. **编解码核心**：
   - `encode_packet(seq, op_addr, data, force=False) -> int`（64-bit 无符号整型包）+ `render_optical_card(pkt, width=1920, height=1080) -> np.ndarray`（输出 4 条带 BMC 黑白图）。
   - `decode_hdmi_telemetry(full_1024x600_bgr) -> dict | None`：从完整 `1024×600` 采集帧裁出 `y=564..579`，校验左右定标块、提取 64 格中心区域亮度均值、验 `magic==0xA5` 与 `CRC-8`。
   - **重要兼容性**：调用 `hdmi_capture.CaptureViewport` 锁定物理视口后，保留完整 `1024×600` 画面解码遥测条，同时切出 `y=48..527` 的 `1024×480` 作为有效画面存盘或送验收评分。
2. **显示后端（3 种模式）**：
   - `--display monitor --monitor <idx>`：利用 `ctypes` 枚举 Windows 显示器并在指定副屏弹出无边框置顶 `tkinter` 窗口，实时切换黑白指令卡与测试场景图（如 `docs/veg-monitor/test_scenes/*.png` 或标定板）；
   - `--display file --card-out <png>`：仅输出 PNG 文件（方便手动展示或推送到其他设备）；
   - `--display cmd --display-cmd "<cmd {path}>"`：外部钩子（例如通过 SSH/副屏工具推图到笔记本屏幕）。
3. **闭环原子子命令（供 AI 直接单步或批量调用）**：
   - `ping`：发送随机 32-bit `NOP_PING`，校验 HDMI 回执精确一致并回报往返延迟（ms）；
   - `cmd`：发送单条寄存器写/动作指令，先读当前 HDMI 遥测条 `last_seq` 取 `seq = (last_seq % 63) + 1` 发送，自动轮询采集卡直至 `ack_seq == seq` 并返回最终 `status`（`OK/BAD_ARG/SCCB_ERR`）；若单卡超时（如反光或遮挡），先重读当前 `last_seq` 确认未执行后再重试，避免对非幂等动作误用 `force_exec`（`force_exec` 仅用于 `ping` 且重发前自动插入 ≥100 ms 空白隔离帧）。支持 `--restore-scene <png> --snap <out.png>` 在执行完毕后恢复场景并回传实拍图；
   - `read`：按槽位列表依次查询 `TELEM_SELECT`，输出全量片上寄存器/遥测 JSON；
   - `push-calib <calib.json>`：先过 `uart_push_params.py` 32 行滑窗门禁，再先发 `0xFE` 清空残留 staging，按回执步进下发 20 个几何词 + `COMMIT`，最后完整回读 `0x10..0x22` 校验 live 寄存器与目标一致（中途任一步失败/超时均先 `PING` 重同步序号再发并验证 `0xFE` 回滚）；
   - `capture-pair`：自动光学切 `VIEW 1` 抓 `640×480` 左原图 → 切 `VIEW 2` 抓 `640×480` 右原图 → 切回 `VIEW 0` 抓全景图，一键形成“抓原图 → 离线算标定/分析 → 光学回写 FPGA → 复拍验效”全自动闭环。
4. **桌面上位机 GUI 集成（`scripts/pc_host_gui.py`，`0026831`）**：
   - 新增 **“光学闭环”** 主页签（实时遥测与 Ping、HMI 接管 `0x30`、一键板载动作 `0x31`、WB/SCCB/VEG 联调与全槽位回读），与“接缝质检 / 标定 & 刷参 / 诊断日志”并列；
   - 支持 `--opt-monitor -1`（自动优先选择外接 `HDMI_IN1` 副屏弹出编码卡）、`--opt-scale`、`--show-osd`（默认显示 `1024×600` 含 OSD 全画面）；
   - 默认开启 **18 格植被状态变化自动事件抓拍**（可通过 `--no-auto-event-shot` 关闭）；
   - 提供 **无感取帧 IPC**（默认轮询 `<capture-dir>/_snap_req.json`，可通过 `--snap-req-path` 自定义），在不关闭 GUI 且不中断采集流的情况下导出最新 `1024×600` PNG 与 `.meta.json`；另提供 `--run-opt-test` / `--screenshot-path` 用于自动化实机自测与窗口截图。

---

## 9. 验证与核验计划

1. **ModelSim 光学闭环专用仿真（`sim/tb_opt_ctrl.v`，`OPT_CTRL_EN = 1`）**：
   - 正向鲁棒测试：在 `640×480` 完整帧内遍历缩放（`u = 4, 6, 8, 9 px`，对应 `66u = 264..594 px < 640 px`）、梯形缩放（上条 `7.0 px` 下条 `8.5 px`）、滚转倾斜（`±6°`）、亮度斜坡反光与外围杂景，覆盖几何写入+COMMIT、HMI 接管+释放、OV5640 单目/双目 SCCB 写入、`0x41` WB 同步 `color_equalizer`、`0x51` 单/全通道增益覆盖与 `frame_comp` 旁路、`veg_monitor` 阈值覆盖与 `TELEM_SELECT` 全槽位回读，并直接从 `hdmi_rgb` 的 `y=564..579` 像素流解码验证 64-bit 遥测条 `magic/seq/status/data/crc8` 全匹配；
   - 负向防误触测试：输入 `11×8` / `12×8` 黑白棋盘格与随机高频纹理连续 10 帧，断言 0 次误触发；
   - 去重与并发测试：同卡（含 `flags[0]=0` 与 `flags[0]=1` 两种情况）静态停留 5 帧均严格只执行 1 次；插 4 帧空白后 `flags[0]=1` 可重新触发；SCCB 写与片上自动 AWB 撞拍时延迟提交且无丢失；坏 `H_L^-1` 导致全景黑屏时依然能解码恢复指令。
2. **既有回归零破坏（`OPT_CTRL_EN = 0`）**：
   - 运行 `sim/run_all_tests.ps1 -NoCache` 全部 12 个既有测试台 PASS；
   - 运行既有 25 项 Python 核验脚本 PASS（含 `check_cdc_paths.py`、`check_hdmi_capture_geometry.py`）。
3. **Python 编解码与抗压缩核验（`sim/check_opt_ctrl.py`）**：
   - 验证编码器与 RTL 位精确一致（CRC-4/8/16、BMC 游程序列）；
   - 对合成 `1024×600` HDMI 帧施加 `MJPG Q=70`、`YUY2`、`1920×1080` pillarbox 缩放，验证 `decode_hdmi_telemetry()` 与 `hdmi_capture.CaptureViewport` 100% 识别无冲突。
4. **PDS 联调构建与时序审计**：
   - 运行 `dev_fast_flow.ps1 -Action build -LabOptCtrl` 检查资源增量与 Slow/Fast 8 角 STA 余量；
   - 烧录 SRAM 后执行 `opt_ctrl_bridge.py ping` 与 `capture-pair` 实板联调闭环验证（未上板前不声称实板通过）。

---

## 10. 留给实现阶段决定的细节（Left to the Builder）

- `rtl/lab/opt_ctrl_rx.v` 内部寄存器位宽的具体打包方式与流水打拍级数（只要满足 `cam_l_pclk` ≥ 50 MHz 时序余量且通过 `tb_opt_ctrl`）。
- `opt_ctrl_bridge.py` 中 `tkinter` 副屏窗口的事件循环细节、重试间隔默认值（建议每卡超时 `600 ms`、最多重试 `3` 次）以及日志输出格式。
- `dev_fast_flow.ps1` / `run_implementation.ps1` 在暂存目录内开启 `OPT_CTRL_EN=1` 的具体实现方式（推荐在暂存目录覆写 `rtl/lab/opt_ctrl_build_cfg.vh` 宏文件或顶层参数，避免改写工作区文件）。
- `tb_opt_ctrl.v` 是否作为独立选项加入 `sim/run_all_tests.ps1` 的 `-Test` 枚举（同时保持 `HDL_BENCH_COUNT = 12` 兼容官方签收脚本 `video_bitstream_guard.py`）。
