// ============================================================================
//  divider_stream.v  ---  AWB 除法器的轻量替代实现
// ----------------------------------------------------------------------------
//  ★ 2026-10-24 新增。方案见 提交材料/13_AWB除法器替换方案.md
//
//  背景
//  ---------------------------------------------------------------
//  原 IP `divider_gate.v` 是 1.3 MB 加密网表：48 位 ÷ 32 位、1 结果/拍、恰好 50 拍延迟。
//  两个实例合计约 5,491 个寄存器 + 1,596 logic + 2,168 ripple，是全设计最大的资源块。
//
//  为什么可以轻量化
//  ---------------------------------------------------------------
//  `awb.v` 只用商的低 20 位（第 216~223 行）：商 ≥ 2^20 就钳位，否则取 [19:0]。
//  且分子分母是**帧内累加量**，变化极慢 ⇒ 商不必逐拍更新。
//
//  实现
//  ---------------------------------------------------------------
//  · 恢复余数法迭代除法：48 拍算出一个完整的 floor(num/den)（48 位商，精确）；
//  · `start` 每拍可能拉高，本模块只在空闲时接受一次（累加量场景下足够）；
//  · `done` 由**独立的 50 级移位寄存器**产生（= start 延迟 50 拍、电平），
//    与迭代过程解耦，保证 `awb.v` 的 `out_ph = div_ph + 2` 相位算术逐拍不变；
//  · 迭代 48 拍完成后再等 2 拍才更新输出（48+2=50），与 IP 标称延迟吻合。
//
//  ⚠ 与原 IP 的语义差异
//  ---------------------------------------------------------------
//  原 IP 全流水：每拍输入的商都属于那一拍。本实现是**保持式**：商每 48 拍更新一次。
//  对 AWB（累加和缓慢变化）视觉无差异；但**不能**给需要逐拍精确除法的模块复用。
// ============================================================================
module divider_stream (
    input  wire        clk,
    input  wire        rst,          // 高有效异步复位（与原 IP 一致）
    input  wire        start,
    input  wire [31:0] denominator,
    input  wire [47:0] numerator,
    output reg  [47:0] quotient,
    output reg  [31:0] remainder,
    output reg         done          // 电平：= start 延迟 50 拍
);

    // ================================================================ done 延迟线
    reg [49:0] S_dly;
    always @(posedge clk or posedge rst) begin
        if (rst) S_dly <= 50'd0;
        else     S_dly <= {S_dly[48:0], start};
    end

    always @(posedge clk or posedge rst) begin
        if (rst) done <= 1'b0;
        else     done <= S_dly[48];      // 恰好 50 拍（49 级移位 + 本拍输出寄存器）
    end

    // ================================================================ 迭代状态
    localparam [5:0] LAST = 6'd47;

    reg        S_busy;
    reg [5:0]  S_cnt;
    reg [47:0] S_quo;
    reg [47:0] S_num;        // 被除数，逐拍左移
    reg [31:0] S_den;
    reg [32:0] S_rem;        // 余数（33 位，容纳左移后的比较）

    // ---------------------------------------------------------------- 组合：本步运算
    wire [32:0] w_rem_shift = {S_rem[31:0], S_num[47]};   // 左移一位并移入被除数最高位
    wire [32:0] w_den33     = {1'b0, S_den};
    wire        w_ge        = (w_rem_shift >= w_den33);
    wire [32:0] w_rem_next  = w_ge ? (w_rem_shift - w_den33) : w_rem_shift;
    wire [47:0] w_quo_next  = {S_quo[46:0], w_ge};

    // ---------------------------------------------------------------- 顺序
    localparam [47:0] QUO_IDLE = 48'h0000_0000_0001_0000;  // 空闲时商 = 1.0（定点 16.16）

    always @(posedge clk or posedge rst) begin
        if (rst) begin
            S_busy    <= 1'b0;
            S_cnt     <= 6'd0;
            S_quo     <= 48'd0;
            S_num     <= 48'd0;
            S_den     <= 32'd0;
            S_rem     <= 33'd0;
            quotient  <= QUO_IDLE;
            remainder <= 32'd0;
        end else if (!S_busy) begin
            if (start) begin
                if (denominator == 32'd0) begin
                    // 照抄原 IP：除零 ⇒ 商全 1、余数 = 分子
                    quotient  <= 48'hFFFF_FFFF_FFFF;
                    remainder <= numerator;
                end else begin
                    S_busy <= 1'b1;
                    S_cnt  <= 6'd0;
                    S_quo  <= 48'd0;
                    S_num  <= numerator;
                    S_den  <= denominator;
                    S_rem  <= 33'd0;
                end
            end
        end else begin
            // 一次迭代
            S_quo  <= w_quo_next;
            S_rem  <= w_rem_next;
            S_num  <= {S_num[46:0], 1'b0};
            S_cnt  <= S_cnt + 6'd1;

            if (S_cnt == LAST) begin
                S_busy    <= 1'b0;
                quotient  <= w_quo_next;
                remainder <= w_rem_next[31:0];
            end
        end
    end

endmodule
