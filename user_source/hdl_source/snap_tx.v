// ============================================================================
//  snap_tx.v --- 抓拍缩略图（160×120 **RGB565 彩色**）打包 + 串口发送
// ----------------------------------------------------------------------------
//  UART 921600 = 92 KB/s：160×120 RGB565 = 38,400 B ≈ 0.45 s/张。
//  UART 3000000 = 300 KB/s：同图 ≈ 0.22 s/张（需桥片支持 3 Mbaud）。
//  （115200 也能跑，只是要 3.6 s；波特率由 BAUD 参数决定，默认已提到 921600）
//
//  数据来源：DDR 读出的显示视频流（I_vdata/I_vde/I_vvsync，HDMI 像素域）
//  降采样  ：水平 8 抽 1、垂直 6 抽 1 → 160×120
//  色彩    ：RGB565 = {R[7:3], G[7:2], B[7:3]}，每像素 2 字节（低字节先发）
//  存储    ：19,200 × 16 bit，**同步读**（地址/数据都寄存）⇒ 约 16 块 ERAM
//  打包    ：AA 55 | LEN(2,LE) | PAYLOAD | CRC16(2,LE)
//            PAYLOAD = TLM 头 16 B + 图像头 12 B + 数据块（≤512 B）
//            format = 0 (RGB565)
// ============================================================================
`timescale 1ns / 1ps

module snap_tx #(
    parameter integer CLK_HZ = 75002000,
    parameter integer BAUD   = 3000000,
    parameter integer W      = 160,
    parameter integer H      = 120,
    parameter integer CHUNK  = 512
)(
    input  wire        I_clk,
    input  wire        I_rst_n,
    input  wire        I_cap_req,
    input  wire [23:0] I_vdata,
    input  wire        I_vde,
    input  wire        I_vvsync,
    output reg         O_busy,
    output reg         O_done,
    output reg         O_txd
);

    localparam integer CLK_DIV = (CLK_HZ + BAUD / 2) / BAUD;
    localparam integer NPIX    = W * H;
    localparam integer TOTAL   = NPIX * 2;
    localparam integer NCHUNK  = (TOTAL + CHUNK - 1) / CHUNK;

    localparam [2:0] S_IDLE = 3'd0, S_WAIT = 3'd1, S_CAP = 3'd2, S_GAP = 3'd3,
                     S_PKT  = 3'd4, S_TAIL = 3'd5;

    reg [2:0]  S_st;
    reg        S_sending;
    reg [19:0] G_cnt;

    reg [10:0] C_x;
    reg [2:0]  C_mod6;
    reg [6:0]  C_row;
    reg        C_vde_d, C_vs_d;

    reg [15:0] M_mem [0:NPIX-1];
    reg [14:0] M_wa;
    reg [15:0] M_wd;
    reg        M_we;
    reg [14:0] M_ra;
    reg [15:0] M_q;
    always @(posedge I_clk) M_q <= M_mem[M_ra];

    reg [15:0] P_seq, P_chunk;
    reg [9:0]  P_len;
    reg [15:0] P_pkt_base;   // 字节偏移最大 38400，必须 16 位（15 位会在 32 KB 处回绕）
    reg [9:0]  P_idx;
    reg [7:0]  Hb [0:27];
    reg [7:0]  D_hold;
    reg [1:0]  F_ph;

    reg [15:0] C_crc;
    reg [3:0]  C_crc_cnt;
    reg [7:0]  C_crc_byte;

    reg [15:0] U_baud;
    reg [3:0]  U_bit;
    reg [9:0]  U_shift;
    reg        U_busy;

    wire [9:0]  nxt_len  = (P_pkt_base + CHUNK <= TOTAL) ? CHUNK[9:0] : (TOTAL - P_pkt_base);
    wire [9:0]  nxt_plen = 10'd28 + nxt_len;
    wire [9:0]  pkt_len  = 10'd28 + P_len;
    wire [9:0]  last_idx = 10'd33 + P_len;
    wire        is_data  = (P_idx >= 10'd32) && (P_idx < (10'd32 + P_len));
    wire [9:0]  data_i   = P_idx - 10'd32;
    wire [4:0]  hidx     = P_idx[4:0] - 5'd4;
    wire [14:0] addr_now = P_pkt_base[15:1] + {5'd0, data_i[9:1]};

    wire [7:0]  meta_byte =
        (P_idx == 10'd0) ? 8'hAA :
        (P_idx == 10'd1) ? 8'h55 :
        (P_idx == 10'd2) ? pkt_len[7:0] :
        (P_idx == 10'd3) ? {6'd0, pkt_len[9:8]} :
        (P_idx <  10'd32) ? Hb[hidx] :
        (data_i == P_len) ? C_crc[7:0] : C_crc[15:8];

    wire [7:0]  D_data   = data_i[0] ? M_q[15:8] : M_q[7:0];
    wire [15:0] cap_px   = {I_vdata[23:19], I_vdata[15:10], I_vdata[7:3]};

    integer i;

    always @(posedge I_clk or negedge I_rst_n) begin
        if (!I_rst_n) begin
            S_st <= S_IDLE; S_sending <= 1'b0; G_cnt <= 20'd0;
            C_x <= 11'd0; C_mod6 <= 3'd0; C_row <= 7'd0;
            C_vde_d <= 1'b0; C_vs_d <= 1'b0;
            M_wa <= 15'd0; M_wd <= 16'd0; M_we <= 1'b0; M_ra <= 15'd0;
            O_busy <= 1'b0; O_done <= 1'b0; O_txd <= 1'b1;
            P_seq <= 16'd0; P_chunk <= 16'd0; P_len <= 10'd0; P_pkt_base <= 16'd0;
            P_idx <= 10'd0; D_hold <= 8'd0; F_ph <= 2'd0;
            C_crc <= 16'hFFFF; C_crc_cnt <= 4'd0; C_crc_byte <= 8'd0;
            U_baud <= 16'd0; U_bit <= 4'd0; U_shift <= 10'h3FF; U_busy <= 1'b0;
            for (i = 0; i < 28; i = i + 1) Hb[i] <= 8'd0;
        end else begin
            O_done  <= 1'b0;
            C_vde_d <= I_vde;
            C_vs_d  <= I_vvsync;

            if (M_we) M_mem[M_wa] <= M_wd;

            if (U_busy) begin
                if (U_baud == CLK_DIV - 1) begin
                    U_baud <= 16'd0;
                    if (U_bit == 4'd9) begin
                        U_busy <= 1'b0;
                        O_txd  <= 1'b1;
                    end else begin
                        U_bit   <= U_bit + 4'd1;
                        U_shift <= {1'b1, U_shift[9:1]};
                        O_txd   <= U_shift[1];
                    end
                end else U_baud <= U_baud + 16'd1;
            end

            if (C_crc_cnt != 4'd0) begin
                C_crc <= (C_crc[15] ^ C_crc_byte[7]) ? ({C_crc[14:0], 1'b0} ^ 16'h1021)
                                                     :  {C_crc[14:0], 1'b0};
                C_crc_byte <= {C_crc_byte[6:0], 1'b0};
                C_crc_cnt  <= C_crc_cnt - 4'd1;
            end

            if (S_sending) begin
                case (F_ph)
                2'd0: if (!U_busy) begin
                          M_ra <= is_data ? addr_now : P_pkt_base[15:1];
                          F_ph <= 2'd1;
                      end
                2'd1: F_ph <= 2'd2;
                2'd2: begin
                          D_hold <= is_data ? D_data : meta_byte;
                          F_ph   <= 2'd3;
                      end
                2'd3: begin
                          U_shift <= {1'b1, D_hold, 1'b0};
                          U_bit   <= 4'd0;
                          U_baud  <= 16'd0;
                          U_busy  <= 1'b1;
                          O_txd   <= 1'b0;
                          F_ph    <= 2'd0;

                          if (P_idx >= 10'd4 && P_idx < (10'd4 + pkt_len)) begin
                              C_crc_byte <= D_hold;
                              C_crc_cnt  <= 4'd8;
                          end

                          if (P_idx >= last_idx) begin
                              S_sending <= 1'b0;
                              if (P_chunk + 16'd1 >= NCHUNK) begin
                                  P_seq   <= P_seq + 16'd1;
                                  P_chunk <= 16'd0;
                                  O_done  <= 1'b1;
                                  G_cnt   <= 20'd0;
                                  S_st    <= S_TAIL;
                              end else begin
                                  P_chunk    <= P_chunk + 16'd1;
                                  P_pkt_base <= P_pkt_base + CHUNK;
                                  S_st       <= S_PKT;
                              end
                          end else P_idx <= P_idx + 10'd1;
                      end
                default: F_ph <= 2'd0;
                endcase
            end

            case (S_st)
            S_IDLE: begin
                M_we <= 1'b0;
                if (I_cap_req && !S_sending) begin
                    O_busy <= 1'b1;
                    C_x <= 11'd0; C_mod6 <= 3'd0; C_row <= 7'd0;
                    S_st <= S_WAIT;
                end
            end

            S_WAIT: begin
                if (I_vvsync & ~C_vs_d) begin
                    C_x <= 11'd0; C_mod6 <= 3'd0; C_row <= 7'd0;
                    S_st <= S_CAP;
                end
            end

            S_CAP: begin
                if (I_vde) begin
                    C_x <= C_x + 11'd1;
                    if ((C_x[2:0] == 3'd0) && (C_mod6 == 3'd0) && (C_row < H)) begin
                        M_wa <= {8'd0, C_row} * W + {6'd0, C_x[10:3]};
                        M_wd <= cap_px;
                        M_we <= 1'b1;
                    end else M_we <= 1'b0;
                end else begin
                    M_we <= 1'b0;
                    C_x  <= 11'd0;
                    if (C_vde_d) begin
                        if (C_mod6 == 3'd5) begin
                            C_mod6 <= 3'd0;
                            if (C_row == H - 1) begin
                                P_chunk    <= 16'd0;
                                P_pkt_base <= 16'd0;
                                P_idx      <= 10'd0;
                                F_ph       <= 2'd0;
                                G_cnt      <= 20'd0;
                                S_st       <= S_GAP;
                            end else C_row <= C_row + 7'd1;
                        end else C_mod6 <= C_mod6 + 3'd1;
                    end
                end
            end

            S_GAP: begin
                M_we <= 1'b0;
                if (G_cnt == 20'd50000) S_st <= S_PKT;
                else                     G_cnt <= G_cnt + 20'd1;
            end

            S_PKT: begin
                M_we <= 1'b0;
                if (!S_sending) begin
                    P_len <= nxt_len;
                    Hb[0]  <= 8'h44; Hb[1] <= 8'h4D;
                    Hb[2]  <= 8'h01; Hb[3] <= 8'h05;
                    Hb[4]  <= P_seq[7:0];   Hb[5] <= P_seq[15:8];
                    Hb[6]  <= 8'h00; Hb[7] <= 8'h00; Hb[8] <= 8'h00; Hb[9] <= 8'h00;
                    Hb[10] <= 8'h00; Hb[11] <= 8'h00;
                    Hb[12] <= 8'h00; Hb[13] <= 8'h00;
                    Hb[14] <= nxt_plen[7:0];
                    Hb[15] <= {6'd0, nxt_plen[9:8]};
                    Hb[16] <= P_seq[7:0];    Hb[17] <= P_seq[15:8];
                    Hb[18] <= P_chunk[7:0];  Hb[19] <= P_chunk[15:8];
                    Hb[20] <= NCHUNK[7:0];   Hb[21] <= NCHUNK[15:8];
                    Hb[22] <= W[7:0];        Hb[23] <= W[15:8];
                    Hb[24] <= H[7:0];        Hb[25] <= H[15:8];
                    Hb[26] <= 8'd0;
                    Hb[27] <= 8'h00;

                    P_idx     <= 10'd0;
                    C_crc     <= 16'hFFFF;
                    C_crc_cnt <= 4'd0;
                    F_ph      <= 2'd0;
                    S_sending <= 1'b1;
                end
            end

            S_TAIL: begin
                M_we <= 1'b0;
                if (G_cnt == 20'd4000) begin
                    O_busy <= 1'b0;
                    S_st   <= S_IDLE;
                end else G_cnt <= G_cnt + 20'd1;
            end

            default: S_st <= S_IDLE;
            endcase
        end
    end

endmodule
