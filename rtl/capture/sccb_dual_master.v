//==============================================================================
// Module     : sccb_dual_master
// Owner      : Member A (Capture & Memory Subsystem)
// Status     : SKELETON (纯空壳框架 - 端口已冻结)
// Clock      : clk_ctrl (50MHz)
// Description: 双路并行 I2C/SCCB 配置主机，同步初始化两颗 OV5640 (640x480@60fps
//              RGB565，关闭独立 AEC/AWB，同拍释放流控位) 以及板载 HDMI TX 芯片。
// TODO [Member A]:
//   1. 实现两路并行 SCCB 状态机 (100~400kHz)，严禁单路串行配完左再配右
//   2. 填入 OV5640 VGA@60fps RGB565 初始化表，关闭独立 AEC/AWB 锁定统一曝光基准
//   3. 最后一条寄存器双路同拍写入启动流控，置位 cam_init_done
//   4. 可选：在此处或独立子模块加入盘古50板载 MS7210/Sil9134 HDMI TX I2C 配置
//==============================================================================
`timescale 1ns / 1ps
`include "stitch_params.vh"

module sccb_dual_master (
    input  wire clk_ctrl,
    input  wire rst_ctrl_n,
    input  wire cam_rst_n_sync,

    output wire cam_l_scl,
    inout  wire cam_l_sda,
    output wire cam_r_scl,
    inout  wire cam_r_sda,

    output wire cam_init_done
);

    // TODO: 实现双路并行 SCCB 配置逻辑
    assign cam_l_scl     = 1'b1;
    assign cam_l_sda     = 1'bz;
    assign cam_r_scl     = 1'b1;
    assign cam_r_sda     = 1'bz;
    assign cam_init_done = rst_ctrl_n & cam_rst_n_sync;

endmodule
