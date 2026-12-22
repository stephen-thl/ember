`timescale 1ns/1ps

// -----------------------------------------------------------------------------
// Transformation_Block_v8_ParallelStream: v0 datapath, 1 cycle per dot product
// -----------------------------------------------------------------------------
//  Last step of the exploration: the best folded design (v7) only matches
//  v0 / v1 on latency and needs 2-3x the energy, so v8 goes back to the
//  parallel datapath and removes its idle cycle instead.
//
//  Same fully parallel datapath as v0 / v1 (96 multipliers + one adder tree,
//  weight-stationary scratch pad), but the dot product is written straight
//  into fw_mem in the cycle its feature row is on the bus:
//    S_READ_WEIGHT  : weight column on the bus -> scratch pad
//    S_READ_FEATURE : feature row on the bus   -> fw_mem[row][col] <= sum feature x scratch
//                     (row counter advances in the same cycle; after the last
//                     row the weight counter advances too)
//  dp_reg and the two counter-increment states of v0 are gone, so the bus
//  streams one feature row per cycle.
//
//  Cycles: 3 weight reads + 18 feature reads = 21 bus reads, one per cycle.
//  That is the minimum for this interface (one 96-element read per cycle).
//  Transformation latency: 25 cycles (v0: 45)
//
//  Costs (confirmed by synthesis, see README): closes at 950 ps vs. 850 ps
//  for v0 / v1, still -40 % Transformation latency.
//    - the critical path becomes scratch_reg -> fw_mem (was -> dp_reg), and
//      each dp_comb bit now drives the D inputs of all 18 fw_mem entries
//      instead of one dp_reg flip-flop: more load, buffering on the path;
//    - the fw_mem write enable is a decode of both counters;
//    - like v0, it relies on the memory returning data in the same cycle as
//      the address (zero-latency read).
//
//  The shared memory bus is WEIGHT_WIDTH bits wide (fixed interface); the
//  feature operand is taken from its low FEATURE_WIDTH bits.
// -----------------------------------------------------------------------------

module Transformation_Block_v8_ParallelStream #(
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
    typedef enum logic [1:0] {
        S_IDLE,                 // wait for start
        S_READ_WEIGHT,          // read weight column, latch into scratch pad
        S_READ_FEATURE,         // read feature row, write dot product to fw_mem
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

            S_READ_FEATURE: begin
                fsm_read_en         = 1'b1;
                fsm_sel_feature     = 1'b1;
                fsm_fw_result_wr_en = 1'b1;
                fsm_feature_cnt_en  = 1'b1;

                if (cnt_feature == LAST_FEATURE_IDX) begin
                    if (cnt_weight == LAST_WEIGHT_IDX) begin
                        nxt_state = S_DONE;
                    end
                    else begin
                        fsm_weight_cnt_en = 1'b1;
                        nxt_state         = S_READ_WEIGHT;
                    end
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

    // -------------------------------------------------------------------------
    // FMxWM result memory - written straight from dp_comb (read port driven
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
            fw_mem[cnt_feature][cnt_weight] <= dp_comb;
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
