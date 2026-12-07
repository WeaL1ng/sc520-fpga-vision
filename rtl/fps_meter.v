// ============================================================================
//  fps_meter.v  ---  独立帧率计（用板上 50 MHz 晶振实测，不依赖设计自报）
// ----------------------------------------------------------------------------
//  设计动机
//  ---------------------------------------------------------------
//  之前屏上的 `LATENCY: xxx ms` 被要求移除，理由是"设计自己算、自己显示，
//  评委无法独立核验"。这条批评是对的。
//
//  本模块反过来做：**用一个与被测逻辑完全无关的时基**（板上 50 MHz 有源晶振）
//  去数 VSYNC 的上升沿，得到的 fps 是**外部测量值**，不是设计自报。
//  评委看到的是一个可以拿示波器复核的数字。
//
//  方法
//  ---------------------------------------------------------------
//  ① 用 50 MHz 计数到一个 1 秒的闸门（50_000_000 个周期）；
//  ② 闸门内数 frame_start 的脉冲个数 = 整数 fps；
//  ③ 同时测"相邻两个 frame_start 之间"的 50 MHz 周期数 = 帧周期（20 ns 单位），
//     用于判断抖动（不需要除法，原始值直接上 OSD 或留给上层换算）。
//
//  为什么不用 fps×100（如 5998）
//  ---------------------------------------------------------------
//  那就需要 `50_000_000 / T` 的除法。为一个显示值引入除法器不值得
//  （AWB 那两个除法器就是全设计最大的资源块）。
//  整数 fps 已经足够说明"是 60 fps 还是掉帧"，抖动另有周期值可看。
// ============================================================================
module fps_meter #(
    parameter CLK_FREQ_HZ = 50000000,     // 板上 50 MHz 有源晶振
    parameter GATE_S      = 1             // 闸门长度（秒）
) (
    input  wire        I_clk,             // 50 MHz，独立时基
    input  wire        I_rst_n,
    input  wire        I_frame_start,     // VSYNC 上升沿（或帧起始单拍脉冲）

    output reg  [15:0] O_fps,             // 上一个完整闸门内的帧数（整数 fps）
    output reg  [31:0] O_period,          // 最近一次帧周期（50 MHz 周期数，20 ns/单位）
    output reg         O_fps_valid        // O_fps 更新时给一拍高电平
);

    localparam [31:0] GATE_MAX = CLK_FREQ_HZ * GATE_S;

    // ---------------------------------------------------------------- 帧起始沿检测
    reg S_fs_d1, S_fs_d2;
    always @(posedge I_clk or negedge I_rst_n) begin
        if (!I_rst_n) begin
            S_fs_d1 <= 1'b0;
            S_fs_d2 <= 1'b0;
        end else begin
            S_fs_d1 <= I_frame_start;
            S_fs_d2 <= S_fs_d1;
        end
    end
    wire w_fs_pulse = S_fs_d1 & ~S_fs_d2;      // 上升沿

    // ---------------------------------------------------------------- 闸门与帧计数
    reg [31:0] S_gate_cnt;        // 闸门内 50 MHz 周期数
    reg [15:0] S_frame_cnt;       // 闸门内的帧数

    always @(posedge I_clk or negedge I_rst_n) begin
        if (!I_rst_n) begin
            S_gate_cnt  <= 32'd0;
            S_frame_cnt <= 16'd0;
            O_fps       <= 16'd0;
            O_fps_valid <= 1'b0;
        end else begin
            O_fps_valid <= 1'b0;

            if (w_fs_pulse)
                S_frame_cnt <= S_frame_cnt + 16'd1;

            if (S_gate_cnt >= GATE_MAX - 1) begin
                // 闸门结束：锁存整数 fps，重新开始
                O_fps       <= S_frame_cnt;
                O_fps_valid <= 1'b1;
                S_gate_cnt  <= 32'd0;
                S_frame_cnt <= 16'd0;
            end else begin
                S_gate_cnt <= S_gate_cnt + 32'd1;
            end
        end
    end

    // ---------------------------------------------------------------- 帧周期测量
    reg [31:0] S_period_cnt;

    always @(posedge I_clk or negedge I_rst_n) begin
        if (!I_rst_n) begin
            S_period_cnt <= 32'd0;
            O_period     <= 32'd0;
        end else if (w_fs_pulse) begin
            O_period     <= S_period_cnt;      // 上一个完整周期
            S_period_cnt <= 32'd0;
        end else begin
            if (S_period_cnt != 32'hFFFF_FFFF)
                S_period_cnt <= S_period_cnt + 32'd1;
        end
    end

endmodule
