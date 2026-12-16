`timescale 1ns/1ps

// -----------------------------------------------------------------------------
// Transformation_Block_v2_FoldSR: fold 8, shift registers (no operand MUX)
// -----------------------------------------------------------------------------
//  Fixes the v1 MUX problem: the whole weight column is loaded into weig_sr
//  and the whole feature row into feat_sr. Every feed cycle both shift forward
//  by FOLD_FACTOR, and the multipliers always read the heads [0..7]:
//
//      assign s0_prod[gi] = feat_sr[gi] * weig_sr[gi];   // gi is a constant
//
//  The indices are elaboration-time constants -> direct wiring, no MUX.
//
//  Pipeline (same as v1): S0 MUL | S1 8->4 | S2 4->2 | S3 2->1 | S4 ACC
//  One dot product = 12 feed + 4 drain cycles.
//
//  Weight reuse - weig_backup
//    The FSM goes READ_WEIGHT -> READ_FEATURE -> DOT_PRODUCT -> INC_FEATURE_CNT
//    -> READ_FEATURE (it does not re-read the weight column for the next row).
//    Shifting zeros into weig_sr therefore empties it after the first dot
//    product: without a reload, every row after the first in each weight
//    column evaluates to 0. weig_backup holds an unshifted copy of the column
//    and is copied back into weig_sr in every READ_FEATURE.
//    Cost: WEIGHT_ROWS x WEIGHT_WIDTH = 96 x 5 = 480 extra flip-flops
//    -> removed in v3 with a circular shift register.
//
//  Transformation latency: 333 cycles
// -----------------------------------------------------------------------------

module Transformation_Block_v2_FoldSR #(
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
        S_READ_WEIGHT,      // read weight column -> weig_sr and weig_backup
        S_INC_WEIGHT_CNT,   // advance weight counter
        S_READ_FEATURE,     // read feature row -> feat_sr, reload weig_sr
        S_DOT_PRODUCT,      // 12 feed + 4 drain cycles
        S_INC_FEATURE_CNT,  // write result, advance feature counter
        S_DONE              // hold done
    } state_t;

    state_t cur_state, nxt_state;

    // -------------------------------------------------------------------------
    // FSM output strobes
    // -------------------------------------------------------------------------
    logic fsm_read_en;            // enable external memory read
    logic fsm_sel_feature;        // 0 = weight address, 1 = feature address
    logic fsm_weig_sr_load;       // load weight column into weig_sr / weig_backup
    logic fsm_weig_sr_reload;     // copy weig_backup back into weig_sr
    logic fsm_feat_sr_load;       // load feature row into feat_sr
    logic fsm_pipe_en;            // shift both SRs, feed one fold
    logic fsm_acc_clear;          // clear accumulator (first fold)
    logic fsm_weight_cnt_en;      // increment weight counter
    logic fsm_feature_cnt_en;     // increment feature counter
    logic fsm_fold_cnt_en;        // increment fold counter
    logic fsm_drain_cnt_en;       // increment drain counter
    logic fsm_fw_result_wr_en;    // write dot product to fw_mem
    logic fsm_done;               // module done

    // -------------------------------------------------------------------------
    // Counters, shift registers, result memory
    // -------------------------------------------------------------------------
    logic [COUNTER_WEIGHT_WIDTH-1:0]  cnt_weight;
    logic [COUNTER_FEATURE_WIDTH-1:0] cnt_feature;
    logic [FOLD_CNT_W-1:0]            cnt_fold;
    logic [DRAIN_CNT_W-1:0]           cnt_drain;

    logic [WEIGHT_WIDTH-1:0]   weig_backup [0:WEIGHT_ROWS-1];  // load only, never shifts
    logic [WEIGHT_WIDTH-1:0]   weig_sr     [0:WEIGHT_ROWS-1];
    logic [FEATURE_WIDTH-1:0]  feat_sr     [0:FEATURE_COLS-1];

    logic [DOT_PROD_WIDTH-1:0] fw_mem [0:FEATURE_ROWS-1][0:WEIGHT_COLS-1];

    // -------------------------------------------------------------------------
    // Pipeline datapath
    // -------------------------------------------------------------------------
    logic [DOT_PROD_WIDTH-1:0] s0_prod [0:FOLD_FACTOR-1];     // S0: products (comb)
    logic [DOT_PROD_WIDTH-1:0] s1_sum  [0:FOLD_FACTOR/2-1];   // S1: 8 -> 4
    logic [DOT_PROD_WIDTH-1:0] s2_sum  [0:FOLD_FACTOR/4-1];   // S2: 4 -> 2
    logic [DOT_PROD_WIDTH-1:0] s3_partial;                    // S3: 2 -> 1
    logic [DOT_PROD_WIDTH-1:0] s4_acc;                        // S4: accumulator

    // valid_sr[0]: S1 output valid, [1]: S2 output valid, [2]: S3 output valid
    logic [VALID_W-1:0] valid_sr;

    // -------------------------------------------------------------------------
    // weig_backup - loaded once per weight column, reused by all rows
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            for (int i = 0; i < WEIGHT_ROWS; i++) begin
                weig_backup[i] <= '0;
            end
        end
        else if (fsm_weig_sr_load) begin
            for (int i = 0; i < WEIGHT_ROWS; i++) begin
                weig_backup[i] <= f_w_mem_data_in[i];
            end
        end
    end

    // -------------------------------------------------------------------------
    // weig_sr - load from memory / reload from backup / shift (zero fill)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            for (int i = 0; i < WEIGHT_ROWS; i++) begin
                weig_sr[i] <= '0;
            end
        end
        else if (fsm_weig_sr_load || fsm_weig_sr_reload) begin
            for (int i = 0; i < WEIGHT_ROWS; i++) begin
                weig_sr[i] <= fsm_weig_sr_load ? f_w_mem_data_in[i] : weig_backup[i];
            end
        end
        else if (fsm_pipe_en) begin
            for (int i = 0; i < WEIGHT_ROWS - FOLD_FACTOR; i++) begin
                weig_sr[i] <= weig_sr[i + FOLD_FACTOR];
            end
            for (int i = WEIGHT_ROWS - FOLD_FACTOR; i < WEIGHT_ROWS; i++) begin
                weig_sr[i] <= '0;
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
                feat_sr[i] <= FEATURE_WIDTH'(f_w_mem_data_in[i]);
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
    // Valid shift register
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) valid_sr <= '0;
        else       valid_sr <= VALID_W'({valid_sr, fsm_pipe_en});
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
            trans_fw_mem_row_val[c] = fw_mem[comb_fw_mem_row_read][c];
        end
    end

    // -------------------------------------------------------------------------
    // FSM - state register
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) cur_state <= S_IDLE;
        else       cur_state <= nxt_state;
    end

    // -------------------------------------------------------------------------
    // FSM - next-state & output logic
    // -------------------------------------------------------------------------
    always_comb begin
        fsm_read_en         = 1'b0;
        fsm_weig_sr_load    = 1'b0;
        fsm_weig_sr_reload  = 1'b0;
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

            // Feature row -> feat_sr; restore weig_sr from weig_backup.
            // cnt_fold / cnt_drain are cleared this cycle.
            S_READ_FEATURE: begin
                fsm_read_en        = 1'b1;
                fsm_sel_feature    = 1'b1;
                fsm_feat_sr_load   = 1'b1;
                fsm_weig_sr_reload = 1'b1;
                nxt_state          = S_DOT_PRODUCT;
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
            trans_f_w_mem_addr_read = ADDRESS_WIDTH'(cnt_weight);
        end
        else begin
            trans_f_w_mem_addr_read = FM_BASE_ADDR + ADDRESS_WIDTH'(cnt_feature);
        end
    end

    // -------------------------------------------------------------------------
    // Output assignments
    // -------------------------------------------------------------------------
    assign trans_f_w_mem_read_en = fsm_read_en;
    assign trans_done            = fsm_done;

endmodule
