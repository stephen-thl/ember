`timescale 1ns/1ps

// -----------------------------------------------------------------------------
// Transformation_Block_v6_Fold32_Overlap: fold 32, overlapped dot products
// -----------------------------------------------------------------------------
//  Same arithmetic as v4 (32 multipliers, circular weight ring, 2-stage pipe
//  32->8 | 8->1+acc), but the schedule no longer stops between dot products.
//
//  Why v4/v5 need 135 cycles: every dot product spends 1 read cycle, 3 feed
//  cycles, 2 drain cycles and 1 write cycle; only 3 of those 7 cycles use
//  the multipliers.
//
//  v6 schedule (one memory read per cycle, as the interface allows):
//    - The next feature row is read and loaded into feat_sr in the SAME cycle
//      as the last fold of the current row (the last fold reads the SR heads,
//      the load happens at the clock edge) -> no READ_FEATURE bubble.
//    - At the end of a weight column, the next weight column is loaded into
//      the ring during the last fold instead (the ring would only rotate back
//      to its start); one feature-load cycle follows.
//    - Draining overlaps the next dot product: stage 1 finishes row n while
//      stage 0 already processes row n+1. Each pipeline entry carries tags
//      (first / last fold, row, column); the accumulator restarts on "first"
//      and fw_mem is written on "last".
//    -> 3 cycles per dot product, ~61 cycles for the whole transformation.
//
//  Control: the state register IS the current operation (Moore style). Every
//  datapath strobe is a decode of the state alone; counter comparisons only
//  feed the next-state logic, and the memory address / read enable are
//  registered. This keeps the SR load/shift enables (960-FF fan-out) off the
//  deep FSM-decode path seen in v3-v5.
//
//  Requirement: FOLD_STEPS = FEATURE_COLS / FOLD_FACTOR >= 2.
// -----------------------------------------------------------------------------

module Transformation_Block_v6_Fold32_Overlap #(
    parameter int FEATURE_ROWS          = 6,
    parameter int FEATURE_COLS          = 96,
    parameter int WEIGHT_ROWS           = 96,
    parameter int WEIGHT_COLS           = 3,
    parameter int FEATURE_WIDTH         = 5,
    parameter int WEIGHT_WIDTH          = 5,
    parameter int DOT_PROD_WIDTH        = 17,
    parameter int ADDRESS_WIDTH         = 13,
    parameter int COUNTER_WEIGHT_WIDTH  = $clog2(WEIGHT_COLS),
    parameter int COUNTER_FEATURE_WIDTH = $clog2(FEATURE_ROWS)
) (
    input  logic                             clk,
    input  logic                             reset,
    input  logic                             start,
    input  logic [WEIGHT_WIDTH-1:0]          f_w_mem_data_in [0:WEIGHT_ROWS-1],
    input  logic [COUNTER_FEATURE_WIDTH-1:0] comb_fw_mem_row_read,

    output logic [DOT_PROD_WIDTH-1:0]        trans_fw_mem_row_val [0:WEIGHT_COLS-1],
    output logic [ADDRESS_WIDTH-1:0]         trans_f_w_mem_addr_read,
    output logic                             trans_f_w_mem_read_en,
    output logic                             trans_done
);

    // -------------------------------------------------------------------------
    // Local parameters
    // -------------------------------------------------------------------------
    localparam logic [ADDRESS_WIDTH-1:0]         FM_BASE_ADDR     = ADDRESS_WIDTH'(12'h200);
    localparam logic [COUNTER_WEIGHT_WIDTH-1:0]  LAST_WEIGHT_IDX  = COUNTER_WEIGHT_WIDTH'(WEIGHT_COLS  - 1);
    localparam logic [COUNTER_FEATURE_WIDTH-1:0] LAST_FEATURE_IDX = COUNTER_FEATURE_WIDTH'(FEATURE_ROWS - 1);

    localparam int FOLD_FACTOR = 32;                          // multipliers per cycle
    localparam int FOLD_STEPS  = FEATURE_COLS / FOLD_FACTOR;  // 3
    localparam int FOLD_CNT_W  = $clog2(FOLD_STEPS);          // 2
    localparam int S0_OUTS     = 8;                           // stage-0 partial sums
    localparam int S0_GROUP    = FOLD_FACTOR / S0_OUTS;       // 4 products per partial sum

    localparam logic [FOLD_CNT_W-1:0] LAST_FOLD    = FOLD_CNT_W'(FOLD_STEPS - 1);
    localparam logic [FOLD_CNT_W-1:0] PRELAST_FOLD = FOLD_CNT_W'(FOLD_STEPS - 2);

    // -------------------------------------------------------------------------
    // Operation / state encoding (one operation per cycle)
    // -------------------------------------------------------------------------
    typedef enum logic [2:0] {
        OP_IDLE,       // wait for start
        OP_LD_W,       // weight column -> weig_sr (first column only)
        OP_LD_F,       // feature row   -> feat_sr (first row of each column)
        OP_FEED,       // feed one fold; shift feat_sr, rotate weig_sr
        OP_FEED_LD_F,  // feed last fold; next feature row -> feat_sr, rotate weig_sr
        OP_FEED_LD_W,  // feed last fold; next weight column -> weig_sr
        OP_FLUSH,      // last result leaves stage 1 -> fw_mem
        OP_DONE        // hold done
    } op_t;

    op_t op, op_nxt;

    // -------------------------------------------------------------------------
    // Counters and registered memory interface
    // -------------------------------------------------------------------------
    logic [COUNTER_WEIGHT_WIDTH-1:0]  cnt_weight;
    logic [COUNTER_FEATURE_WIDTH-1:0] cnt_feature;
    logic [FOLD_CNT_W-1:0]            cnt_fold;

    logic                             rd_en_q,  rd_en_nxt;
    logic [ADDRESS_WIDTH-1:0]         addr_q,   addr_nxt;

    // -------------------------------------------------------------------------
    // Datapath strobes (pure decodes of op)
    // -------------------------------------------------------------------------
    logic feed;          // a fold enters stage 0 this cycle
    logic feat_load;     // feat_sr <= memory
    logic feat_shift;    // feat_sr shifts by FOLD_FACTOR
    logic weig_load;     // weig_sr <= memory
    logic weig_rotate;   // weig_sr rotates by FOLD_FACTOR

    assign feed        = (op == OP_FEED) || (op == OP_FEED_LD_F) || (op == OP_FEED_LD_W);
    assign feat_load   = (op == OP_LD_F) || (op == OP_FEED_LD_F);
    assign feat_shift  = (op == OP_FEED);
    assign weig_load   = (op == OP_LD_W) || (op == OP_FEED_LD_W);
    assign weig_rotate = (op == OP_FEED) || (op == OP_FEED_LD_F);

    // -------------------------------------------------------------------------
    // Storage
    // -------------------------------------------------------------------------
    logic [WEIGHT_WIDTH-1:0]   weig_sr [0:WEIGHT_ROWS-1];   // ring
    logic [FEATURE_WIDTH-1:0]  feat_sr [0:FEATURE_COLS-1];

    logic [DOT_PROD_WIDTH-1:0] fw_mem [0:FEATURE_ROWS-1][0:WEIGHT_COLS-1];

    // Stage 0 register + tags
    logic [DOT_PROD_WIDTH-1:0]        s0_next [0:S0_OUTS-1];
    logic [DOT_PROD_WIDTH-1:0]        s0_sum  [0:S0_OUTS-1];
    logic                             s0_valid, s0_first, s0_last;
    logic [COUNTER_FEATURE_WIDTH-1:0] s0_row;
    logic [COUNTER_WEIGHT_WIDTH-1:0]  s0_col;

    // Stage 1
    logic [DOT_PROD_WIDTH-1:0] s1_partial;   // 8 -> 1 (comb)
    logic [DOT_PROD_WIDTH-1:0] s1_acc_nxt;   // restart or accumulate (comb)
    logic [DOT_PROD_WIDTH-1:0] s1_acc;

    // -------------------------------------------------------------------------
    // Next-operation logic (also prepares next cycle's memory request)
    // -------------------------------------------------------------------------
    always_comb begin
        op_nxt    = op;
        rd_en_nxt = 1'b0;
        addr_nxt  = addr_q;

        case (op)
            OP_IDLE: begin
                if (start) begin
                    op_nxt    = OP_LD_W;
                    rd_en_nxt = 1'b1;
                    addr_nxt  = ADDRESS_WIDTH'(cnt_weight);
                end
            end

            OP_LD_W: begin
                op_nxt    = OP_LD_F;
                rd_en_nxt = 1'b1;
                addr_nxt  = FM_BASE_ADDR + ADDRESS_WIDTH'(cnt_feature);
            end

            OP_LD_F: op_nxt = OP_FEED;               // fold 0 of the new row

            OP_FEED: begin
                if (cnt_fold == PRELAST_FOLD) begin
                    // choose how the last fold of this row overlaps the next load
                    if (cnt_feature != LAST_FEATURE_IDX) begin
                        op_nxt    = OP_FEED_LD_F;
                        rd_en_nxt = 1'b1;
                        addr_nxt  = FM_BASE_ADDR + ADDRESS_WIDTH'(cnt_feature) + ADDRESS_WIDTH'(1);
                    end
                    else if (cnt_weight != LAST_WEIGHT_IDX) begin
                        op_nxt    = OP_FEED_LD_W;
                        rd_en_nxt = 1'b1;
                        addr_nxt  = ADDRESS_WIDTH'(cnt_weight) + ADDRESS_WIDTH'(1);
                    end
                    else begin
                        op_nxt    = OP_FEED;               // very last fold, nothing to load
                    end
                end
                else if (cnt_fold == LAST_FOLD) begin
                    op_nxt = OP_FLUSH;                   // only reached by the very last fold
                end
                else begin
                    op_nxt = OP_FEED;
                end
            end

            OP_FEED_LD_F: op_nxt = OP_FEED;          // fold 0 of the next row

            OP_FEED_LD_W: begin
                op_nxt    = OP_LD_F;                   // row 0 of the next column
                rd_en_nxt = 1'b1;
                addr_nxt  = FM_BASE_ADDR;
            end

            OP_FLUSH: op_nxt = OP_DONE;

            OP_DONE:  op_nxt = OP_DONE;

            default:  op_nxt = OP_IDLE;
        endcase
    end

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            op      <= OP_IDLE;
            rd_en_q <= 1'b0;
            addr_q  <= '0;
        end
        else begin
            op      <= op_nxt;
            rd_en_q <= rd_en_nxt;
            addr_q  <= addr_nxt;
        end
    end

    // -------------------------------------------------------------------------
    // Counters
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            cnt_fold    <= '0;
            cnt_feature <= '0;
            cnt_weight  <= '0;
        end
        else begin
            if (feed) begin
                cnt_fold <= (cnt_fold == LAST_FOLD) ? '0 : cnt_fold + 1'b1;
            end

            if (op == OP_FEED_LD_F) begin
                cnt_feature <= cnt_feature + 1'b1;
            end
            else if (op == OP_FEED_LD_W) begin
                cnt_feature <= '0;
            end

            if (op == OP_FEED_LD_W) begin
                cnt_weight <= cnt_weight + 1'b1;
            end
        end
    end

    // -------------------------------------------------------------------------
    // weig_sr - load / rotate by FOLD_FACTOR (ring)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            for (int i = 0; i < WEIGHT_ROWS; i++) begin
                weig_sr[i] <= '0;
            end
        end
        else if (weig_load) begin
            for (int i = 0; i < WEIGHT_ROWS; i++) begin
                weig_sr[i] <= f_w_mem_data_in[i];
            end
        end
        else if (weig_rotate) begin
            for (int i = 0; i < WEIGHT_ROWS - FOLD_FACTOR; i++) begin
                weig_sr[i] <= weig_sr[i + FOLD_FACTOR];
            end
            for (int i = 0; i < FOLD_FACTOR; i++) begin
                weig_sr[WEIGHT_ROWS - FOLD_FACTOR + i] <= weig_sr[i];
            end
        end
    end

    // -------------------------------------------------------------------------
    // feat_sr - load / shift by FOLD_FACTOR
    //   The tail is not cleared: it is never read before the next load.
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            for (int i = 0; i < FEATURE_COLS; i++) begin
                feat_sr[i] <= '0;
            end
        end
        else if (feat_load) begin
            for (int i = 0; i < FEATURE_COLS; i++) begin
                feat_sr[i] <= FEATURE_WIDTH'(f_w_mem_data_in[i]);
            end
        end
        else if (feat_shift) begin
            for (int i = 0; i < FEATURE_COLS - FOLD_FACTOR; i++) begin
                feat_sr[i] <= feat_sr[i + FOLD_FACTOR];
            end
        end
    end

    // -------------------------------------------------------------------------
    // Stage 0: 32 multipliers + 32 -> 8 reduction, registered with tags
    // -------------------------------------------------------------------------
    always_comb begin
        for (int i = 0; i < S0_OUTS; i++) begin
            s0_next[i] = '0;
            for (int j = 0; j < S0_GROUP; j++) begin
                s0_next[i] = s0_next[i] + DOT_PROD_WIDTH'(feat_sr[S0_GROUP*i + j]) *
                                          DOT_PROD_WIDTH'(weig_sr[S0_GROUP*i + j]);
            end
        end
    end

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            for (int i = 0; i < S0_OUTS; i++) begin
                s0_sum[i] <= '0;
            end
            s0_valid <= 1'b0;
            s0_first <= 1'b0;
            s0_last  <= 1'b0;
            s0_row   <= '0;
            s0_col   <= '0;
        end
        else begin
            s0_valid <= feed;
            if (feed) begin
                for (int i = 0; i < S0_OUTS; i++) begin
                    s0_sum[i] <= s0_next[i];
                end
                s0_first <= (cnt_fold == '0);
                s0_last  <= (cnt_fold == LAST_FOLD);
                s0_row   <= cnt_feature;
                s0_col   <= cnt_weight;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Stage 1: 8 -> 1 reduction + accumulate; write fw_mem on the last fold
    // -------------------------------------------------------------------------
    always_comb begin
        s1_partial = '0;
        for (int i = 0; i < S0_OUTS; i++) begin
            s1_partial = s1_partial + s0_sum[i];
        end
        s1_acc_nxt = s0_first ? s1_partial : s1_acc + s1_partial;
    end

    always_ff @(posedge clk or posedge reset) begin
        if (reset)         s1_acc <= '0;
        else if (s0_valid) s1_acc <= s1_acc_nxt;
    end

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            for (int r = 0; r < FEATURE_ROWS; r++) begin
                for (int c = 0; c < WEIGHT_COLS; c++) begin
                    fw_mem[r][c] <= '0;
                end
            end
        end
        else if (s0_valid && s0_last) begin
            fw_mem[s0_row][s0_col] <= s1_acc_nxt;
        end
    end

    always_comb begin
        for (int c = 0; c < WEIGHT_COLS; c++) begin
            trans_fw_mem_row_val[c] = fw_mem[comb_fw_mem_row_read][c];
        end
    end

    // -------------------------------------------------------------------------
    // Output assignments
    // -------------------------------------------------------------------------
    assign trans_f_w_mem_addr_read = addr_q;
    assign trans_f_w_mem_read_en   = rd_en_q;
    assign trans_done              = (op == OP_DONE);

endmodule
