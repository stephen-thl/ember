`timescale 1ns/1ps

// -----------------------------------------------------------------------------
// Transformation_Block_v4_FoldCircSR: fold 8, circular weight shift register
// -----------------------------------------------------------------------------
//  Same datapath as v3 (shift registers, no operand MUX, 4-stage pipeline),
//  but weig_sr is a ring instead of a zero-filled shift register:
//
//      weig_sr[i]                          <= weig_sr[i + FOLD_FACTOR];
//      weig_sr[WEIGHT_ROWS-FOLD_FACTOR+i]  <= weig_sr[i];          // wrap
//
//  After FOLD_STEPS = 96 / 8 = 12 shifts the ring is back in its original
//  order, and it holds still during the 4 drain cycles. The next dot product
//  therefore starts with the correct weights, with no weig_backup and no
//  reload strobe (saves the 480 flip-flops added in v3).
//  Requirement: FOLD_FACTOR must divide FEATURE_COLS.
//
//  feat_sr stays linear: every feature row is used once and is reloaded from
//  memory in the next S_READ_FEATURE.
//
//  Observed after synthesis: with the arithmetic path shortened, the critical
//  path moves to cur_state_reg -> FSM decode -> weig_sr / feat_sr enables, which
//  fan out to 2 x 96 x 5 = 960 flip-flops (~11 logic levels).
//
//  Transformation latency: 333 cycles
// -----------------------------------------------------------------------------

module Transformation_Block_v4_FoldCircSR #(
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
    output logic                             done,

    output logic [ADDRESS_WIDTH-1:0]         addr,
    output logic                             read_en,
    input  logic [WEIGHT_WIDTH-1:0]          data_in [0:WEIGHT_ROWS-1],

    input  logic [COUNTER_FEATURE_WIDTH-1:0] row_sel,
    output logic [DOT_PROD_WIDTH-1:0]        row_val [0:WEIGHT_COLS-1]
);

    // -------------------------------------------------------------------------
    // Local parameters
    // -------------------------------------------------------------------------
    localparam logic [ADDRESS_WIDTH-1:0]         FM_BASE_ADDR     = ADDRESS_WIDTH'(12'h200);
    localparam logic [COUNTER_WEIGHT_WIDTH-1:0]  LAST_WEIGHT_IDX  = COUNTER_WEIGHT_WIDTH'(WEIGHT_COLS  - 1);
    localparam logic [COUNTER_FEATURE_WIDTH-1:0] LAST_FEATURE_IDX = COUNTER_FEATURE_WIDTH'(FEATURE_ROWS - 1);

    localparam int FOLD_FACTOR  = 8;                           // multipliers per cycle (must divide FEATURE_COLS)
    localparam int FOLD_STEPS   = FEATURE_COLS / FOLD_FACTOR;  // 12
    localparam int FOLD_CNT_W   = $clog2(FOLD_STEPS);          // 4
    localparam int DRAIN_CYCLES = 4;                           // pipeline depth
    localparam int DRAIN_CNT_W  = $clog2(DRAIN_CYCLES + 1);    // 3
    localparam int VALID_W      = DRAIN_CYCLES - 1;            // valid bits for S2..S4

    // -------------------------------------------------------------------------
    // FSM encoding
    // -------------------------------------------------------------------------
    typedef enum logic [2:0] {
        S_IDLE,             // wait for start
        S_READ_WEIGHT,      // read weight column -> weig_sr
        S_INC_WEIGHT_CNT,   // advance weight counter
        S_READ_FEATURE,     // read feature row -> feat_sr
        S_DOT_PRODUCT,      // 12 feed + 4 drain cycles
        S_INC_FEATURE_CNT,  // write result, advance feature counter
        S_DONE              // hold done
    } state_t;

    state_t cur_state, nxt_state;

    // -------------------------------------------------------------------------
    // Signal declarations
    // -------------------------------------------------------------------------
    // FSM output strobes
    logic fsm_read_en;            // enable external memory read
    logic fsm_sel_feature;        // 0 = weight address, 1 = feature address
    logic fsm_weig_sr_load;       // load weight column into weig_sr
    logic fsm_feat_sr_load;       // load feature row into feat_sr
    logic fsm_pipe_en;            // shift both SRs, feed one fold
    logic fsm_acc_clear;          // clear accumulator (first fold)
    logic fsm_weight_cnt_en;      // increment weight counter
    logic fsm_feature_cnt_en;     // increment feature counter
    logic fsm_fold_cnt_en;        // increment fold counter
    logic fsm_drain_cnt_en;       // increment drain counter
    logic fsm_fw_result_wr_en;    // write dot product to fw_mem
    logic fsm_done;               // module done

    // Counters, shift registers, result memory
    logic [COUNTER_WEIGHT_WIDTH-1:0]  cnt_weight;
    logic [COUNTER_FEATURE_WIDTH-1:0] cnt_feature;
    logic [FOLD_CNT_W-1:0]            cnt_fold;
    logic [DRAIN_CNT_W-1:0]           cnt_drain;

    logic [WEIGHT_WIDTH-1:0]   weig_sr     [0:WEIGHT_ROWS-1];   // ring
    logic [FEATURE_WIDTH-1:0]  feat_sr     [0:FEATURE_COLS-1];

    logic [DOT_PROD_WIDTH-1:0] fw_mem [0:FEATURE_ROWS-1][0:WEIGHT_COLS-1];

    // Pipeline datapath
    logic [DOT_PROD_WIDTH-1:0] s0_prod [0:FOLD_FACTOR-1];     // S0: products (comb)
    logic [DOT_PROD_WIDTH-1:0] s1_sum  [0:FOLD_FACTOR/2-1];   // S1: 8 -> 4
    logic [DOT_PROD_WIDTH-1:0] s2_sum  [0:FOLD_FACTOR/4-1];   // S2: 4 -> 2
    logic [DOT_PROD_WIDTH-1:0] s3_partial;                    // S3: 2 -> 1
    logic [DOT_PROD_WIDTH-1:0] s4_acc;                        // S4: accumulator

    // valid_sr[0]: S1 output valid, [1]: S2 output valid, [2]: S3 output valid
    logic [VALID_W-1:0] valid_sr;

    // =========================================================================
    // Control path: FSM, counters, address generation, pipeline control
    // =========================================================================

    // -------------------------------------------------------------------------
    // FSM - next-state & output logic
    // -------------------------------------------------------------------------
    always_comb begin
        fsm_read_en         = 1'b0;
        fsm_weig_sr_load    = 1'b0;
        fsm_feat_sr_load    = 1'b0;
        fsm_sel_feature     = 1'b0;
        fsm_weight_cnt_en   = 1'b0;
        fsm_feature_cnt_en  = 1'b0;
        fsm_pipe_en         = 1'b0;
        fsm_fold_cnt_en     = 1'b0;
        fsm_drain_cnt_en    = 1'b0;
        fsm_acc_clear       = 1'b0;
        fsm_fw_result_wr_en = 1'b0;
        fsm_done            = 1'b0;
        nxt_state           = cur_state;

        case (cur_state)
            S_IDLE: begin
                if (start) nxt_state = S_READ_WEIGHT;
            end

            S_READ_WEIGHT: begin
                fsm_read_en      = 1'b1;
                fsm_weig_sr_load = 1'b1;
                fsm_sel_feature  = 1'b0;
                nxt_state        = S_READ_FEATURE;
            end

            S_INC_WEIGHT_CNT: begin
                fsm_weight_cnt_en = 1'b1;
                nxt_state         = S_READ_WEIGHT;
            end

            // Feature row -> feat_sr. weig_sr needs nothing: the ring is already
            // back in its original order. cnt_fold / cnt_drain are cleared here.
            S_READ_FEATURE: begin
                fsm_read_en      = 1'b1;
                fsm_sel_feature  = 1'b1;
                fsm_feat_sr_load = 1'b1;
                nxt_state        = S_DOT_PRODUCT;
            end

            // cnt_drain == 0            : feed phase, FOLD_STEPS cycles
            // cnt_drain 1..DRAIN_CYCLES : drain phase (SRs hold, pipeline drains)
            // cnt_drain == DRAIN_CYCLES : accumulator complete -> write result
            S_DOT_PRODUCT: begin
                if (cnt_drain == '0) begin
                    if (cnt_fold == '0) begin
                        fsm_acc_clear = 1'b1;
                    end

                    fsm_pipe_en     = 1'b1;
                    fsm_fold_cnt_en = 1'b1;

                    if (cnt_fold == FOLD_CNT_W'(FOLD_STEPS - 1)) begin
                        fsm_drain_cnt_en = 1'b1;
                    end

                    nxt_state = S_DOT_PRODUCT;
                end
                else if (cnt_drain < DRAIN_CNT_W'(DRAIN_CYCLES)) begin
                    fsm_drain_cnt_en = 1'b1;
                    nxt_state        = S_DOT_PRODUCT;
                end
                else begin
                    nxt_state = S_INC_FEATURE_CNT;
                end
            end

            S_INC_FEATURE_CNT: begin
                fsm_fw_result_wr_en = 1'b1;
                fsm_feature_cnt_en  = 1'b1;
                fsm_sel_feature     = 1'b1;

                if ((cnt_weight  == LAST_WEIGHT_IDX) &&
                    (cnt_feature == LAST_FEATURE_IDX))
                    nxt_state = S_DONE;
                else if (cnt_feature == LAST_FEATURE_IDX) begin
                    nxt_state = S_INC_WEIGHT_CNT;
                end
                else begin
                    nxt_state = S_READ_FEATURE;
                end
            end

            S_DONE: begin
                fsm_done  = 1'b1;
                nxt_state = S_DONE;
            end

            default: nxt_state = S_IDLE;
        endcase
    end

    // -------------------------------------------------------------------------
    // FSM - state register
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) cur_state <= S_IDLE;
        else       cur_state <= nxt_state;
    end

    // -------------------------------------------------------------------------
    // Counters
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            cnt_weight <= '0;
        end
        else if (fsm_weight_cnt_en) begin
            cnt_weight <= (cnt_weight == LAST_WEIGHT_IDX) ? '0 : cnt_weight + 1'b1;
        end
    end

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            cnt_feature <= '0;
        end
        else if (fsm_feature_cnt_en) begin
            cnt_feature <= (cnt_feature == LAST_FEATURE_IDX) ? '0 : cnt_feature + 1'b1;
        end
    end

    // Fold counter (0..FOLD_STEPS-1), cleared in S_READ_FEATURE
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            cnt_fold <= '0;
        end
        else if (cur_state == S_READ_FEATURE) begin
            cnt_fold <= '0;
        end
        else if (fsm_fold_cnt_en) begin
            cnt_fold <= (cnt_fold == FOLD_CNT_W'(FOLD_STEPS - 1)) ? '0 : cnt_fold + 1'b1;
        end
    end

    // Drain counter (0..DRAIN_CYCLES), cleared in S_READ_FEATURE
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            cnt_drain <= '0;
        end
        else if (cur_state == S_READ_FEATURE) begin
            cnt_drain <= '0;
        end
        else if (fsm_drain_cnt_en) begin
            cnt_drain <= cnt_drain + 1'b1;
        end
    end

    // -------------------------------------------------------------------------
    // Address generation
    // -------------------------------------------------------------------------
    always_comb begin
        if (!fsm_sel_feature) begin
            addr = ADDRESS_WIDTH'(cnt_weight);
        end
        else begin
            addr = FM_BASE_ADDR + ADDRESS_WIDTH'(cnt_feature);
        end
    end

    // -------------------------------------------------------------------------
    // Pipeline control - valid shift register
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) valid_sr <= '0;
        else       valid_sr <= VALID_W'({valid_sr, fsm_pipe_en});
    end

    // =========================================================================
    // Data path: operand registers, multiply-add, result memory
    // =========================================================================

    // -------------------------------------------------------------------------
    // weig_sr - load from memory / rotate by FOLD_FACTOR (ring)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            for (int i = 0; i < WEIGHT_ROWS; i++) begin
                weig_sr[i] <= '0;
            end
        end
        else if (fsm_weig_sr_load) begin
            for (int i = 0; i < WEIGHT_ROWS; i++) begin
                weig_sr[i] <= data_in[i];
            end
        end
        else if (fsm_pipe_en) begin
            for (int i = 0; i < WEIGHT_ROWS - FOLD_FACTOR; i++) begin
                weig_sr[i] <= weig_sr[i + FOLD_FACTOR];
            end
            for (int i = 0; i < FOLD_FACTOR; i++) begin
                weig_sr[WEIGHT_ROWS - FOLD_FACTOR + i] <= weig_sr[i];
            end
        end
    end

    // -------------------------------------------------------------------------
    // feat_sr - load / shift (zero fill)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            for (int i = 0; i < FEATURE_COLS; i++) begin
                feat_sr[i] <= '0;
            end
        end
        else if (fsm_feat_sr_load) begin
            for (int i = 0; i < FEATURE_COLS; i++) begin
                feat_sr[i] <= FEATURE_WIDTH'(data_in[i]);
            end
        end
        else if (fsm_pipe_en) begin
            for (int i = 0; i < FEATURE_COLS - FOLD_FACTOR; i++) begin
                feat_sr[i] <= feat_sr[i + FOLD_FACTOR];
            end
            for (int i = FEATURE_COLS - FOLD_FACTOR; i < FEATURE_COLS; i++) begin
                feat_sr[i] <= '0;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Stage 0: 8 multipliers on the SR heads (constant indices, no MUX)
    // -------------------------------------------------------------------------
    genvar gi;
    generate
        for (gi = 0; gi < FOLD_FACTOR; gi++) begin : gen_mul
            assign s0_prod[gi] = DOT_PROD_WIDTH'(feat_sr[gi]) * DOT_PROD_WIDTH'(weig_sr[gi]);
        end
    endgenerate

    // -------------------------------------------------------------------------
    // Stage 1: 8 -> 4
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            for (int j = 0; j < FOLD_FACTOR/2; j++) begin
                s1_sum[j] <= '0;
            end
        end
        else if (fsm_pipe_en) begin
            for (int j = 0; j < FOLD_FACTOR/2; j++) begin
                s1_sum[j] <= s0_prod[2*j] + s0_prod[2*j+1];
            end
        end
    end

    // -------------------------------------------------------------------------
    // Stage 2: 4 -> 2
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            for (int j = 0; j < FOLD_FACTOR/4; j++) begin
                s2_sum[j] <= '0;
            end
        end
        else if (valid_sr[0]) begin
            for (int j = 0; j < FOLD_FACTOR/4; j++) begin
                s2_sum[j] <= s1_sum[2*j] + s1_sum[2*j+1];
            end
        end
    end

    // -------------------------------------------------------------------------
    // Stage 3: 2 -> 1
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset)            s3_partial <= '0;
        else if (valid_sr[1]) s3_partial <= s2_sum[0] + s2_sum[1];
    end

    // -------------------------------------------------------------------------
    // Stage 4: accumulator (clear has priority)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset)              s4_acc <= '0;
        else if (fsm_acc_clear) s4_acc <= '0;
        else if (valid_sr[2])   s4_acc <= s4_acc + s3_partial;
    end

    // -------------------------------------------------------------------------
    // FMxWM result memory - write / read
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            for (int r = 0; r < FEATURE_ROWS; r++) begin
                for (int c = 0; c < WEIGHT_COLS; c++) begin
                    fw_mem[r][c] <= '0;
                end
            end
        end
        else if (fsm_fw_result_wr_en) begin
            fw_mem[cnt_feature][cnt_weight] <= s4_acc;
        end
    end

    always_comb begin
        for (int c = 0; c < WEIGHT_COLS; c++) begin
            row_val[c] = fw_mem[row_sel][c];
        end
    end

    // -------------------------------------------------------------------------
    // Output assignments
    // -------------------------------------------------------------------------
    assign read_en = fsm_read_en;
    assign done    = fsm_done;

endmodule
