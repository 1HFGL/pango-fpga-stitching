# 离线标定、定点仿真、刷参与千兆网监控脚本目录（成员 B 主导 / 对接全系统）

建议按以下 4 个独立 Python 脚本开发，直接对接 `docs/INTERFACE_CONTRACT.md` 与 `docs/IMPLEMENTATION_GUIDE.md` 冻结的定点格式、UART 热刷与 UDP 推流协议：

1. **`calib_stereo_h.py`**（成员 B）
   - 读取双目同步拍摄的棋盘格/测试墙图像，用 OpenCV `findHomography(RANSAC)` 计算左/右图到统一全景投影面（`1024×480`）的逆矩阵 $H_L^{-1}, H_R^{-1}$ 与重叠区边界 `[ov_x_start, ov_x_end]`。
   - 按 `signed 28-bit Q12.16`（乘以 `65536` 四舍五入取整）导出 Verilog 默认参数片段与 JSON 标定文件。重叠超过 256 像素时默认保留全宽羽化，`--clamp-dp-window` 将 DP 窗口居中裁为 256 像素，JSON 的 `footprint_overlap` 保留测量边界。
2. **`fixed_golden_model.py`**（成员 B）
   - 严格复现 `warp_coord_gen`（Q12.4）+ `bilinear_interp`（4-bit 小数）+ `color_equalizer`（Q3.9）+ `alpha_blender`（Q0.8）的位精确定点运算。
   - 输出浮点 vs 定点最大像素误差、行对齐误差（目标 `<= 2px`）与接缝灰阶跳变统计（目标 `<= 5 灰阶`），直接供设计文档与 ModelSim Testbench 逐像素比对。
3. **`uart_push_params.py`**（成员 B）
   - 按 `INTERFACE_CONTRACT.md` 第 4 节的 8 字节协议（`[0xAA][0x55][REG_ID][DATA_3..0][XOR_CRC]`，115200bps）向盘古50 `calib_param_reg` 一键热更新 18 个系数与重叠边界，并写 `0xFF` 触发场消隐原子切换（赛场 1 秒免重编译改参）。
4. **`pc_host_terminal.py`**（配合提高 5 与现场验收）
   - 监听千兆网 `UDP 6102` 端口，重组 `eth_udp_tx.v` 发来的半行分片图像（每包 512px = `1032B` 载荷），实现车载/安防全景宽屏实时预览与轻量目标盲区警示。
   - 内置答辩质检面板：一键冻帧放大接缝局部、绘制横截面 RGB 灰阶跳变曲线（实证 `<= 5 灰阶`）并联动调用 `uart_push_params.py` 刷参。

在 MES50HP 网口 1 已连续上传后，可运行 `python scripts/pc_host_terminal.py --stats-only --seconds 600` 记录十分钟的接收统计。终端每秒输出一次，结束时结算最后的乱序窗口。默认相邻发送帧号相差 2，每帧应收 960 个半行包。如果发送器配置为每帧上传，使用 `--frame-step 1`。按 KEY4 复位或人为停发后重新开始测量。预览窗口可按 R 开始新的计数区间。

`missing_frames` 统计连续开流期间、两个已观察帧号之间整帧缺失的次数，`partial_frames` 统计收过部分半行的残帧。`missing_halves` 包含两类缺失，`edge_missing_halves` 单列起止时可能被截断的残帧缺片。验收时同时记录 `complete_frames`、`interior_missing_halves`、`duplicates` 和 `late_halves`。乱序窗口保留最近两个帧号单位，逾期到达的包单列。收端只能观察交付给应用的报文，定位网线、网卡、系统缓冲或 FPGA 端的丢失还需发送端或抓包证据。
