// ============================================================================
//  mdlink_rx.v --- 网络/遥测链路的 FPGA 侧接收器（PC → FPGA 控制命令）
// ----------------------------------------------------------------------------
//  与 mdlink_tx / tools/mdlink.py 使用同一套物理帧：
//      AA 55 | LEN(2, LE) | PAYLOAD | CRC16(2, LE)
//      CRC16-CCITT(poly 0x1021, init 0xFFFF)，覆盖 PAYLOAD
//
//  控制命令 PAYLOAD（4 字节）：
//      [0] 'M' (0x4D)   [1] 'C' (0x43)   [2] cmd   [3] arg
//
//      cmd = 0x10  AE 自动/手动      arg: 0=手动 1=自动
//      cmd = 0x11  OSD 文字开关      arg: 0=关   1=开
//      cmd = 0x12  动作(运动)识别    arg: 0=关   1=开
//      cmd = 0x13  图像模式          arg: 0..4
//      cmd = 0x20  立即回一帧状态    arg: 忽略
//
//  输出：o_cmd(4 bit 索引) + o_arg 同时有效一拍；另外打一个 o_send_now 脉冲，
//        让 mdlink_tx 立刻发一包状态（相当于 ACK）。
// ============================================================================
`timescale 1ns / 1ps

module mdlink_rx #(
    parameter integer CLK_HZ = 23810000,
    parameter integer BAUD   = 3000000
)(
    input  wire       I_clk,
    input  wire       I_rst_n,
    input  wire       I_uart_rxd,

    output reg        O_cmd_valid,     // 单拍：收到一条合法命令
    output reg [7:0]  O_cmd,
    output reg [7:0]  O_arg,
    output reg        O_send_now,      // 让 tx 立刻回一帧（ACK）
    output reg [15:0] O_ok_cnt,        // 收到并 CRC 正确的帧数
    output reg [15:0] O_err_cnt        // CRC / 格式错误计数
);

    localparam integer CLK_DIV = (CLK_HZ + BAUD / 2) / BAUD;

    // ---------------------------------------------------------------- UART 收
    reg [2:0]  S_rx_sync;          // 2-FF 同步 + 1 拍延迟
    reg [15:0] S_baud;
    reg [3:0]  S_bit;
    reg [9:0]  S_shift;            // {stop, d7..d0, start}
    reg        S_busy;
    reg [7:0]  S_byte;
    reg        S_byte_v;

    wire rx_d = S_rx_sync[2];
    wire baud_tick = (S_baud == CLK_DIV - 1);

    always @(posedge I_clk or negedge I_rst_n) begin
        if (!I_rst_n) begin
            S_rx_sync <= 3'b111;
            S_baud <= 16'd0;
            S_bit  <= 4'd0;
            S_shift<= 10'h3FF;
            S_busy <= 1'b0;
            S_byte <= 8'd0;
            S_byte_v <= 1'b0;
        end else begin
            S_rx_sync <= {S_rx_sync[1:0], I_uart_rxd};
            S_byte_v  <= 1'b0;

            if (!S_busy) begin
                S_baud <= 16'd0;
                if (!rx_d) begin               // 检测到起始位下降沿
                    S_busy  <= 1'b1;
                    S_bit   <= 4'd0;
                    S_shift <= 10'h3FF;
                    // ★ 预置半位：第一个 tick 正好落在起始位中点（否则会直接
                    //   跳到 d0，若 d0=1 会被误判成假起始而丢字节）
                    S_baud  <= CLK_DIV[15:0] >> 1;
                end
            end else begin
                if (baud_tick) begin
                    S_baud <= 16'd0;
                    if (S_bit == 4'd0) begin
                        // 起点中点：确认仍是低电平（去毛刺）
                        if (rx_d) S_busy <= 1'b0;
                        else      S_bit  <= 4'd1;
                    end else if (S_bit <= 4'd8) begin
                        S_shift <= {rx_d, S_shift[9:1]};
                        S_bit   <= S_bit + 4'd1;
                    end else begin             // stop 位
                        S_busy   <= 1'b0;
                        S_byte   <= S_shift[9:2];   // 8 次移位后 d7..d0 落在 [9:2]
                        S_byte_v <= 1'b1;
                    end
                end else begin
                    S_baud <= S_baud + 16'd1;
                end
            end
        end
    end

    // ---------------------------------------------------------------- 组帧
    localparam [2:0] ST_SYNC0 = 3'd0, ST_SYNC1 = 3'd1, ST_LEN0 = 3'd2,
                     ST_LEN1  = 3'd3, ST_BODY  = 3'd4, ST_CRCL = 3'd5,
                     ST_CRCH  = 3'd6;

    reg [2:0]  S_st;
    reg [7:0]  S_len_lo;
    reg [15:0] S_len;
    reg [15:0] S_idx;
    reg [7:0]  S_body [0:7];
    reg [15:0] S_crc, S_crc_rx;

    wire [7:0] cur = S_byte;

    // CRC16：**每字节 8 拍流水**（不在一个周期里串 8 级 XOR）
    //   原先用组合函数一次算完 8 位，逻辑级数 ~16 级，反而成了整个设计里
    //   最长的一条组合路径（24 MHz 域 -0.109 ns）。字节间隔约 2080 拍，
    //   8 拍走完一个字节完全来得及。
    reg  [3:0] S_crc_cnt;
    reg  [7:0] S_crc_byte;
    wire crc_step = (S_crc_cnt != 4'd0);

    always @(posedge I_clk or negedge I_rst_n) begin
        if (!I_rst_n) begin
            S_st <= ST_SYNC0;
            S_len_lo <= 8'd0;
            S_len <= 16'd0;
            S_idx <= 16'd0;
            S_crc <= 16'hFFFF;
            S_crc_rx <= 16'd0;
            S_crc_cnt  <= 4'd0;
            S_crc_byte <= 8'd0;
            O_cmd_valid <= 1'b0;
            O_cmd <= 8'd0;
            O_arg <= 8'd0;
            O_send_now <= 1'b0;
            O_ok_cnt <= 16'd0;
            O_err_cnt <= 16'd0;
        end else begin
            O_cmd_valid <= 1'b0;
            O_send_now  <= 1'b0;

            // ---- CRC 流水（与组帧并行推进；一个字节 8 拍走完）----
            if (crc_step) begin
                S_crc      <= (S_crc[15] ^ S_crc_byte[7]) ? ({S_crc[14:0], 1'b0} ^ 16'h1021)
                                                          :  {S_crc[14:0], 1'b0};
                S_crc_byte <= {S_crc_byte[6:0], 1'b0};
                S_crc_cnt  <= S_crc_cnt - 4'd1;
            end

            if (S_byte_v) begin
                case (S_st)
                ST_SYNC0: S_st <= (cur == 8'hAA) ? ST_SYNC1 : ST_SYNC0;
                ST_SYNC1: S_st <= (cur == 8'h55) ? ST_LEN0  : ST_SYNC0;
                ST_LEN0:  begin S_len_lo <= cur; S_st <= ST_LEN1; end
                ST_LEN1:  begin
                              S_len  <= {cur, S_len_lo};
                              S_idx  <= 16'd0;
                              S_crc  <= 16'hFFFF;
                              S_st   <= ({cur, S_len_lo} <= 16'd8) ? ST_BODY : ST_SYNC0;
                          end
                ST_BODY:  begin
                              if (S_idx < 8) S_body[S_idx[2:0]] <= cur;
                              S_crc_byte <= cur;          // 启动本字节的 8 拍 CRC
                              S_crc_cnt  <= 4'd8;
                              S_idx <= S_idx + 16'd1;
                              if (S_idx == S_len - 1) S_st <= ST_CRCL;
                          end
                ST_CRCL:  begin S_crc_rx[7:0]  <= cur; S_st <= ST_CRCH; end
                ST_CRCH:  begin
                              S_crc_rx[15:8] <= cur;
                              S_st <= ST_SYNC0;
                              if ({cur, S_crc_rx[7:0]} == S_crc) begin
                                  O_ok_cnt <= O_ok_cnt + 16'd1;
                                  // 控制命令：'M','C',cmd,arg（长度 4）
                                  if (S_len == 16'd4 &&
                                      S_body[0] == 8'h4D && S_body[1] == 8'h43) begin
                                      O_cmd       <= S_body[2];
                                      O_arg       <= S_body[3];
                                      O_cmd_valid <= 1'b1;
                                      O_send_now  <= 1'b1;      // ACK：立刻回一帧状态
                                  end
                              end else begin
                                  O_err_cnt <= O_err_cnt + 16'd1;
                              end
                          end
                default:  S_st <= ST_SYNC0;
                endcase
            end
        end
    end

endmodule
