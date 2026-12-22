`timescale 1ns/1ps

// -----------------------------------------------------------------------------
// Transformation_Block_v0_Parallel: fully parallel dot product (baseline)
// -----------------------------------------------------------------------------
//  FM (6x96) x WM (96x3) = 18 dot products of length 96.
//  Weight-stationary: each weight column is latched into a scratch pad once
//  and reused for all FEATURE_ROWS feature rows.
//
//  All 96 products and their sum are one combinational cloud; DC maps it to a
//  carry-save (Wallace-tree) DP_OP. 2 cycles per dot product:
//    S_READ_FEATURE    : feature row on the bus -> dp_reg <= sum feature x scratch
//    S_INC_FEATURE_CNT : fw_mem[row][col] <= dp_reg
//
//  dp_reg has no load enable: it loads dp_comb every cycle. That is correct,
//  because dp_reg is only read in S_INC_FEATURE_CNT, one cycle after
//  S_READ_FEATURE loaded the wanted product. (The scratch pad, fw_mem and the
//  counters keep their enables: they must hold values for many cycles.)
//  v1 adds the dp_reg enable.
//
//  Transformation latency: 45 cycles
//
//  The shared memory bus is WEIGHT_WIDTH bits wide (fixed interface); the
//  feature operand is taken from its low FEATURE_WIDTH bits.
// -----------------------------------------------------------------------------

module Transformation_Block_v0_Parallel #(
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

    // -------------------------------------------------------------------------
    // FSM encoding
    // -------------------------------------------------------------------------
    typedef enum logic [2:0] {
        S_IDLE,                 // wait for start
        S_READ_WEIGHT,          // read weight column, latch into scratch pad
        S_INC_WEIGHT_CNT,       // advance weight-column counter
        S_READ_FEATURE,         // read feature row, compute dot product -> dp_reg
        S_INC_FEATURE_CNT,      // write dp_reg to fw_mem, advance feature counter
        S_DONE                  // hold done
    } state_t;

    state_t cur_state, nxt_state;

    // -------------------------------------------------------------------------
    // Signal declarations
    // -------------------------------------------------------------------------
    // FSM output strobes
    logic fsm_read_en;            // enable external memory read
    logic fsm_scratch_wr_en;      // latch weight column into scratch pad
    logic fsm_weight_cnt_en;      // increment weight counter
    logic fsm_feature_cnt_en;     // increment feature counter
    logic fsm_fw_result_wr_en;    // write dot product to fw_mem
    logic fsm_sel_feature;        // 0 = weight address, 1 = feature address
    logic fsm_done;               // module done

    // Counters, scratch pad, datapath, result memory
    logic [COUNTER_WEIGHT_WIDTH-1:0]  cnt_weight;
    logic [COUNTER_FEATURE_WIDTH-1:0] cnt_feature;

    logic [WEIGHT_WIDTH-1:0]   scratch [0:WEIGHT_ROWS-1];

    logic [DOT_PROD_WIDTH-1:0] dp_comb;     // combinational dot product
    logic [DOT_PROD_WIDTH-1:0] dp_reg;      // registered dot product

    logic [DOT_PROD_WIDTH-1:0] fw_mem [0:FEATURE_ROWS-1][0:WEIGHT_COLS-1];

    // =========================================================================
    // Control path: FSM, counters, address generation, pipeline control
    // =========================================================================

    // -------------------------------------------------------------------------
    // FSM - next-state & output logic
    // -------------------------------------------------------------------------
    always_comb begin
        fsm_read_en         = 1'b0;
        fsm_scratch_wr_en   = 1'b0;
        fsm_weight_cnt_en   = 1'b0;
        fsm_feature_cnt_en  = 1'b0;
        fsm_fw_result_wr_en = 1'b0;
        fsm_sel_feature     = 1'b0;
        fsm_done            = 1'b0;
        nxt_state           = cur_state;

        case (cur_state)
            S_IDLE: begin
                if (start) nxt_state = S_READ_WEIGHT;
            end

            S_READ_WEIGHT: begin
                fsm_read_en       = 1'b1;
                fsm_scratch_wr_en = 1'b1;
                fsm_sel_feature   = 1'b0;
                nxt_state         = S_READ_FEATURE;
            end

            S_INC_WEIGHT_CNT: begin
                fsm_weight_cnt_en = 1'b1;
                nxt_state         = S_READ_WEIGHT;
            end

            S_READ_FEATURE: begin
                fsm_read_en     = 1'b1;
                fsm_sel_feature = 1'b1;
                nxt_state       = S_INC_FEATURE_CNT;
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

    // =========================================================================
    // Data path: operand registers, multiply-add, result memory
    // =========================================================================

    // -------------------------------------------------------------------------
    // Scratch pad - latch weight column
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            for (int i = 0; i < WEIGHT_ROWS; i++) begin
                scratch[i] <= '0;
            end
        end
        else if (fsm_scratch_wr_en) begin
            for (int i = 0; i < WEIGHT_ROWS; i++) begin
                scratch[i] <= data_in[i];
            end
        end
    end

    // -------------------------------------------------------------------------
    // Dot product - 96 multiplies + sum in one combinational cloud
    // -------------------------------------------------------------------------
    always_comb begin
        dp_comb = '0;
        for (int k = 0; k < FEATURE_COLS; k++) begin
            dp_comb = dp_comb + DOT_PROD_WIDTH'(FEATURE_WIDTH'(data_in[k])) *
                                DOT_PROD_WIDTH'(scratch[k]);
        end
    end

    // no load enable: dp_reg is only read in S_INC_FEATURE_CNT (see header)
    always_ff @(posedge clk or posedge reset) begin
        if (reset) dp_reg <= '0;
        else       dp_reg <= dp_comb;
    end

    // -------------------------------------------------------------------------
    // FMxWM result memory - write / read (read port driven by Combination)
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
            fw_mem[cnt_feature][cnt_weight] <= dp_reg;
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
