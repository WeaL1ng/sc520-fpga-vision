// ============================================================================
//  mdlink_tx.v --- 网络/遥测链路的 FPGA 侧发送器（与 tools/mdlink.py 完全兼容）
// ----------------------------------------------------------------------------
//  物理帧（PC 端 UartFramer 逐字节对齐，见 tools/mdlink.py）：
//      AA 55 | LEN(2, LE) | PAYLOAD | CRC16(2, LE)
//      CRC  = CRC16-CCITT，poly 0x1021，init 0xFFFF，只覆盖 PAYLOAD
//  本模块只发 TYPE_STATUS（0x01）：PAYLOAD = 16 B 头 + 16 B 体
//
//      TLM 头（16 B，小端）                        体（16 B）
//        [0..1]  magic 0x4D44 ('M','D')             [0..1]  luma_mean
//        [2]     version 1                          [2..3]  clip_permille
//        [3]     type 1 (STATUS)                    [4..5]  ae
//        [4..5]  frame_id                           [6..7]  ag
//        [6..9]  ts_ms (上电毫秒，低 16 位有效)       [8..9]  fps_x10
//        [10..11] latency_ms (0)                    [10]    status_bits
//        [12]    mode                               [11]    reserved
//        [13]    flags                              [12..15] drop_cnt (0)
//        [14..15] body_len (16)
//
//  发送节奏：每 0.5 s 一包（38 B → @921600 约 0.41 ms）。
//  时钟域：24 MHz（与 I2C/AE 同域），输入全部是该域已有寄存器。
// ============================================================================
`timescale 1ns / 1ps

module mdlink_tx #(
    parameter integer CLK_HZ  = 23810000,
    parameter integer BAUD    = 3000000,
    parameter integer SEND_MS = 500
)(
    input  wire        I_clk,
    input  wire        I_rst_n,
    input  wire        I_frame_tog,   // 每采集帧翻转一次（AE 已用它做帧同步）
    input  wire [7:0]  I_luma,
    input  wire [19:0] I_clip,
    input  wire [15:0] I_ae,
    input  wire [7:0]  I_ag,
    input  wire [2:0]  I_mode,
    input  wire [7:0]  I_flags,
    input  wire [7:0]  I_rx_ok,       // ★ 收到的合法下行帧数（低 8 位，写进 reserved）
    input  wire [7:0]  I_rx_err,      // ★ 下行 CRC/格式错误数（低 8 位，写进 drop_cnt[7:0]）
    input  wire        I_hold,         // ★ 抓拍期间挂起状态帧（1=暂停）
    input  wire        I_send_now,    // ★ 2026-10-31：单拍脉冲 ⇒ 立刻补发一帧（命令 ACK）
    output reg         O_uart_txd
);

    localparam integer CLK_DIV  = (CLK_HZ + BAUD / 2) / BAUD;      // 921600 → 26
    localparam integer MS_CNT   = (CLK_HZ + 500) / 1000;           // ≈23810
    localparam integer SEND_CNT = (CLK_HZ / 1000) * SEND_MS;       // 0.5 s
    localparam [5:0]   LAST_IDX = 6'd37;
    localparam [1:0]   PH_IDLE  = 2'd0, PH_LOAD = 2'd1,
                       PH_CRC   = 2'd2, PH_SEND = 2'd3;

    // ---------------------------------------------------------------- 时基
    reg [15:0] ms_div;
    reg [31:0] ts_ms;
    reg [31:0] send_tmr;
    reg [15:0] fps_win;
    reg [15:0] fps_x10;
    reg [15:0] frame_id;
    reg        tog_d;

    // 触发瞬间锁存的遥测值
    reg [15:0] t_ms, t_fid, t_fps;
    reg [7:0]  t_luma;
    reg [15:0] t_clip, t_ae, t_ag;
    reg [2:0]  t_mode;
    reg [7:0]  t_flags;

    // FSM / 串行发送
    reg [1:0]  S_PH;
    reg [5:0]  S_IDX;
    reg [7:0]  S_BYTE;
    reg [15:0] S_CRC;
    reg [3:0]  S_CRC_CNT;
    reg [7:0]  S_CRC_BYTE;
    reg [15:0] S_BAUD_CNT;
    reg [3:0]  S_BIT_IDX;
    reg [9:0]  S_SHIFT;
    reg        S_BUSY;

    reg  S_force;                     // 收到 I_send_now 后挂起一次立刻发
    wire trig      = (send_tmr == 32'd0);
    wire baud_tick = (S_BAUD_CNT == CLK_DIV - 1);
    wire S_FORCE_CLR = (S_PH == PH_IDLE) && (trig || S_force);   // 本拍开始发 ⇒ 清挂起

    // ------------------------------------------------------------ 时基/计数
    always @(posedge I_clk or negedge I_rst_n) begin
        if (!I_rst_n) begin
            ms_div   <= 16'd0;
            ts_ms    <= 32'd0;
            send_tmr <= 32'd0;
            fps_win  <= 16'd0;
            fps_x10  <= 16'd0;
            frame_id <= 16'd0;
            tog_d    <= 1'b0;
        end else begin
            if (ms_div == MS_CNT - 1) begin
                ms_div <= 16'd0;
                ts_ms  <= ts_ms + 32'd1;
                if (ts_ms[9:0] == 10'd0) begin          // 每 1024 ms 结算帧率
                    fps_x10 <= (fps_win > 16'd400) ? 16'd4000 : (fps_win * 16'd10);
                    fps_win <= 16'd0;
                end
            end else begin
                ms_div <= ms_div + 16'd1;
            end

            tog_d <= I_frame_tog;
            if (I_frame_tog ^ tog_d) begin
                frame_id <= frame_id + 16'd1;
                if (fps_win != 16'hFFFF) fps_win <= fps_win + 16'd1;
            end

            if (send_tmr >= SEND_CNT - 1) send_tmr <= 32'd0;
            else                          send_tmr <= send_tmr + 32'd1;
        end
    end

    // ------------------------------------------------------ 触发时锁存字段
    always @(posedge I_clk or negedge I_rst_n) begin
        if (!I_rst_n) begin
            t_ms <= 16'd0; t_fid <= 16'd0; t_fps <= 16'd0;
            t_luma <= 8'd0; t_clip <= 16'd0; t_ae <= 16'd0; t_ag <= 16'd0;
            t_mode <= 3'd0; t_flags <= 8'd0;
        end else if (trig || S_force) begin
            t_ms    <= ts_ms[15:0];
            t_fid   <= frame_id;
            t_fps   <= fps_x10;
            t_luma  <= I_luma;
            // ★ v3 修正（2026-11-01）：真正换算成千分比。
            //   过曝像素满幅 = 1280*720 = 921600 ⇒ permille = clip*1000/921600 = clip*1137.78/2^20
            //   ⇒ 常数 **1138**，不是 1422。
            //   ⚠ 上一版这一行同时有两个错：
            //     ① 常数 1422 = 1000*2^20/737280，等于把满幅当成 1024×720 ⇒ 整体偏高 25%
            //        （100% 过曝会报成 1249‰）；
            //     ② `I_clip * 20'd1422` 两个操作数都是 20 位 ⇒ Verilog 按 20 位做乘法，
            //        乘积被截到 20 位，再 `>> 20` **恒等于 0** —— 921600*1422 要 31 位。
            //        ⇒ 该字段永远读 0，比修之前的"恒 1023"更难用。
            //   范围：1 048 575 × 1138 = 1.19e9 < 2^31 不溢出；满幅过曝正好 1000‰。
            //   ⚠ 副作用：32 位常数乘法让 TD 多用 1 个 DSP（10 → 11 / 40，27.5%）。
            //     可接受 —— 它每 0.5 s 才算一次，不在像素通路上。若将来 DSP 紧张，
            //     改写成移位加：1138 = 1024+64+32+16+2。
            t_clip  <= (I_clip * 32'd1138) >> 20;
            t_ae    <= I_ae;
            t_ag    <= {8'd0, I_ag};
            t_mode  <= I_mode;
            t_flags <= I_flags;
        end
    end

    // ------------------------------------------------------ 当前索引 → 字节
    reg [7:0] cur_byte;
    reg       cur_is_payload;
    always @(*) begin
        cur_is_payload = (S_IDX >= 6'd4) && (S_IDX <= 6'd35);
        case (S_IDX)
            6'd0:  cur_byte = 8'hAA;
            6'd1:  cur_byte = 8'h55;
            6'd2:  cur_byte = 8'd32;                 // LEN = 32
            6'd3:  cur_byte = 8'd0;
            // ---------- TLM 头 16 B ----------
            6'd4:  cur_byte = 8'h44;                 // 'D'
            6'd5:  cur_byte = 8'h4D;                 // 'M'  → 0x4D44 LE
            6'd6:  cur_byte = 8'h01;                 // version
            6'd7:  cur_byte = 8'h01;                 // type = STATUS
            6'd8:  cur_byte = t_fid[7:0];
            6'd9:  cur_byte = t_fid[15:8];
            6'd10: cur_byte = t_ms[7:0];             // ts_ms 低 16 位
            6'd11: cur_byte = t_ms[15:8];
            6'd12: cur_byte = 8'd0;
            6'd13: cur_byte = 8'd0;
            6'd14: cur_byte = 8'd0;                  // latency_ms = 0
            6'd15: cur_byte = 8'd0;
            6'd16: cur_byte = {5'd0, t_mode};        // mode
            6'd17: cur_byte = t_flags;               // flags
            6'd18: cur_byte = 8'd16;                 // body_len = 16
            6'd19: cur_byte = 8'd0;
            // ---------- body 16 B ----------
            6'd20: cur_byte = t_luma;                // luma_mean 低
            6'd21: cur_byte = 8'd0;                  // luma_mean 高
            6'd22: cur_byte = t_clip[7:0];           // clip_permille 低
            6'd23: cur_byte = {6'd0, t_clip[9:8]};
            6'd24: cur_byte = t_ae[7:0];
            6'd25: cur_byte = t_ae[15:8];
            6'd26: cur_byte = t_ag[7:0];
            6'd27: cur_byte = t_ag[15:8];
            6'd28: cur_byte = t_fps[7:0];            // fps_x10
            6'd29: cur_byte = t_fps[15:8];
            6'd30: cur_byte = t_flags;               // status_bits
            6'd31: cur_byte = I_rx_ok;               // reserved → 下行接收 OK 计数（自检用）
            6'd32: cur_byte = I_rx_err;              // drop_cnt 低字节 → 下行错误计数
            6'd33: cur_byte = 8'd0;
            6'd34: cur_byte = 8'd0;
            6'd35: cur_byte = 8'd0;
            6'd36: cur_byte = S_CRC[7:0];            // CRC 低
            6'd37: cur_byte = S_CRC[15:8];           // CRC 高
            default: cur_byte = 8'h00;
        endcase
    end

    // ---------------------------------------------------------------- CRC16
    wire        crc_bit_in = S_CRC_BYTE[7] ^ S_CRC[15];
    wire [15:0] crc_shift  = {S_CRC[14:0], 1'b0} ^ (crc_bit_in ? 16'h1021 : 16'h0000);

    // ------------------------------------------------------------ 主状态机
    always @(posedge I_clk or negedge I_rst_n) begin
        if (!I_rst_n) begin
            S_PH       <= PH_IDLE;
            S_IDX      <= 6'd0;
            S_BYTE     <= 8'd0;
            S_CRC      <= 16'hFFFF;
            S_CRC_CNT  <= 4'd0;
            S_CRC_BYTE <= 8'd0;
            S_BAUD_CNT <= 16'd0;
            S_BIT_IDX  <= 4'd0;
            S_SHIFT    <= 10'h3FF;
            S_BUSY     <= 1'b0;
            S_force    <= 1'b0;
            O_uart_txd <= 1'b1;
        end else begin
            // 波特率计数（只在发送时跑）
            S_BAUD_CNT <= S_BUSY ? (baud_tick ? 16'd0 : (S_BAUD_CNT + 16'd1)) : 16'd0;

            // CRC 字节移位（与发送并行，8 拍完成）
            if (S_CRC_CNT != 4'd0) begin
                S_CRC      <= crc_shift;
                S_CRC_BYTE <= {S_CRC_BYTE[6:0], 1'b0};
                S_CRC_CNT  <= S_CRC_CNT - 4'd1;
            end

            // S_force 只在这个 always 块里驱动（单驱动）
            if (I_send_now && !I_hold) S_force <= 1'b1;
            else if (S_FORCE_CLR || I_hold) S_force <= 1'b0;

            case (S_PH)
            PH_IDLE: begin
                O_uart_txd <= 1'b1;
                S_IDX      <= 6'd0;
                if ((trig || S_force) && !I_hold) begin
                    S_CRC   <= 16'hFFFF;
                    S_PH    <= PH_LOAD;
                end
            end

            PH_LOAD: begin
                S_BYTE <= cur_byte;
                if (cur_is_payload) begin
                    S_CRC_BYTE <= cur_byte;
                    S_CRC_CNT  <= 4'd8;
                    S_PH       <= PH_CRC;
                end else begin
                    S_PH       <= PH_SEND;
                end
            end

            PH_CRC: begin
                if (S_CRC_CNT == 4'd0) S_PH <= PH_SEND;
            end

            PH_SEND: begin
                if (!S_BUSY) begin
                    S_SHIFT    <= {1'b1, S_BYTE, 1'b0};   // stop | d7..d0 | start
                    S_BIT_IDX  <= 4'd0;
                    S_BAUD_CNT <= 16'd0;
                    S_BUSY     <= 1'b1;
                    O_uart_txd <= 1'b0;                   // start bit
                end else if (baud_tick) begin
                    if (S_BIT_IDX == 4'd9) begin
                        S_BUSY     <= 1'b0;
                        O_uart_txd <= 1'b1;               // stop / idle
                        S_PH       <= (S_IDX == LAST_IDX) ? PH_IDLE : PH_LOAD;
                        S_IDX      <= (S_IDX == LAST_IDX) ? 6'd0 : (S_IDX + 6'd1);
                    end else begin
                        S_SHIFT    <= {1'b1, S_SHIFT[9:1]};
                        S_BIT_IDX  <= S_BIT_IDX + 4'd1;
                        O_uart_txd <= S_SHIFT[1];
                    end
                end
            end

            default: S_PH <= PH_IDLE;
            endcase
        end
    end

endmodule
