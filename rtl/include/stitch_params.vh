//==============================================================================
// File       : stitch_params.vh
// Project    : 2026 SCUT Pango Cup - Dual-Camera Real-Time Stitching (Pure FPGA)
// Target     : Pango Logos PGL50H-6FBG484 (MES50HP / 盘古50) - Route A (VGA@60fps)
// Display    : CLB7INH Rev2.0 (7寸 1024x600@60.1Hz HDMI 横屏, clk_vout = 49.20MHz)
// Description: 全局冻结参数、位宽、模式枚举与 DDR3 帧槽常量。
//              三人并行开发期间严禁私自修改本文件，变更须三方评审同步。
//==============================================================================

`ifndef STITCH_PARAMS_VH
`define STITCH_PARAMS_VH

//------------------------------------------------------------------------------
// 1. 路线 A 默认分辨率与 CLB7INH 1024x600 CVT 时序 (clk_vout = 49.20 MHz)
//    49.20MHz / (1312 * 624) = 60.096 Hz (>= 60.0fps 满足提高4); HS低/VS高
//    (注: 若实屏锁死 49.00MHz 时钟，可改 H_FP=36 / H_TOTAL=1308 得 60.034 Hz)
//------------------------------------------------------------------------------
// 单目 OV5640 输入 (VGA@60fps, RGB565)
`define DEF_CAM_W          10'd640
`define DEF_CAM_H          10'd480

// 1024x600 全屏 3 分区 1:1 满宽布局 (顶栏 y=0..47, 全景 y=48..527, 底栏 y=528..599)
`define UI_TOP_H           12'd48
`define DEF_PANO_W         11'd1024
`define DEF_PANO_H         10'd480
`define DEF_PANO_X0        12'd0       // 1:1 满宽零缩放
`define DEF_PANO_Y0        12'd48      // 顶栏 48px + 消隐 21 行 = 69 行前置预取窗口
`define UI_BOT_Y0          12'd528
`define UI_BOT_H           12'd72

// CLB7INH 1024x600@60.096Hz CVT 时序参数 (总计 1312 x 624 @ 49.20MHz)
`define DEF_H_SYNC         12'd104
`define DEF_H_BP           12'd144
`define DEF_H_ACT          12'd1024
`define DEF_H_FP           12'd40
`define DEF_H_TOTAL        12'd1312

`define DEF_V_SYNC         12'd7
`define DEF_V_BP           12'd14
`define DEF_V_ACT          12'd600
`define DEF_V_FP           12'd3
`define DEF_V_TOTAL        12'd624

//------------------------------------------------------------------------------
// 2. 滑动行缓存与重叠区缓存规格 (针对 PGL50H 134 块 18Kb BRAM 优化)
//------------------------------------------------------------------------------
`define STRIP_WIN_ROWS     32          // 32行 4-Bank 滑动行缓存 (双路共 ~40 块 BRAM)
`define STRIP_ROW_AW       5           // log2(32)
`define OV_MAX_W           256         // 重叠区最大支持宽度 (像素, >= 15% 视场)
`define DP_DS_SHIFT        1           // DP 2x2 降采样移位 (256x480 -> 128x240, 仅 ~6 块 BRAM)

//------------------------------------------------------------------------------
// 3. 定点运算位宽契约 (严格有符号/无符号定义)
//------------------------------------------------------------------------------
`define H_COEFF_W          28          // signed 28-bit Q12.16 (-2048..+2047, 精度 1/65536)
`define H_FRAC_BITS        16

`define COORD_W            16          // signed 16-bit Q12.4 (12 位整数 + 4 位小数)
`define COORD_FRAC_BITS    4

`define GAIN_W             12          // unsigned 12-bit Q3.9 (限幅 [0.25, 4.0] 覆盖 +-2EV)
`define GAIN_FRAC_BITS     9
`define GAIN_UNITY         12'd512     // 1.0 in Q3.9
`define GAIN_MIN           12'd128     // 0.25 (-2EV)
`define GAIN_MAX           12'd2048    // 4.00 (+2EV)

`define ALPHA_W            9           // unsigned 9-bit (0..256 表示 0.0~1.0, 右移 8 位归一)
`define ALPHA_ONE          9'd256

//------------------------------------------------------------------------------
// 4. 工作模式与视图枚举 (成员 C 产生, 全局遵循)
//------------------------------------------------------------------------------
`define VIEW_PANO          2'd0        // 全景拼接结果 (默认)
`define VIEW_LEFT          2'd1        // 左目原生未畸变对照图 (绕过 H^-1 居中)
`define VIEW_RIGHT         2'd2        // 右目原生未畸变对照图 (绕过 H^-1 居中)
`define VIEW_DEBUG         2'd3        // 全景 + 有效区掩码边界 + 缝合线高亮

`define BLEND_HARD         2'd0        // 直接硬拼接 (对照组)
`define BLEND_ALPHA        2'd1        // 全重叠区 Alpha 渐变羽化 (基础必做)
`define BLEND_DP_NARROW    2'd2        // DP 最优缝合线 + +-16px 窄带羽化 (提高3)
`define BLEND_TWO_BAND     2'd3        // 流式双频段融合: 低频沿DP窄带羽化(DP未就绪时宽羽化) + 高频沿缝硬切与防振铃钳位

`define BG_FILL_RGB        24'h182028  // 无效黑边填充背景色 (RGB888 深灰蓝)

//------------------------------------------------------------------------------
// 5. DDR3 物理帧槽地址规划 (盘古50 双片 DDR3, 6 帧槽 x 4MB 对齐)
//------------------------------------------------------------------------------
`define DDR_ADDR_W         28
`define DDR_SLOT_STRIDE    28'h0040_0000  // 4MB / 帧槽
`define DDR_BASE_L0        28'h0000_0000
`define DDR_BASE_L1        28'h0040_0000
`define DDR_BASE_L2        28'h0080_0000
`define DDR_BASE_R0        28'h00C0_0000
`define DDR_BASE_R1        28'h0100_0000
`define DDR_BASE_R2        28'h0140_0000

`define DDR_LINE_SHIFT     11          // 640px * 2B = 1280B -> 对齐 2048B (零乘法寻址)

//------------------------------------------------------------------------------
// 6. 同步诊断阈值
//------------------------------------------------------------------------------
`define SYNC_MAX_LINE_ERR  8'd1        // 赛题硬指标: 左右帧同步偏差 <= 1 行

`endif // STITCH_PARAMS_VH
