`timescale 1ns/1ps

// -----------------------------------------------------------------------------
// tb_transformation: directed self-checking testbench for the
//                    Transformation block (FM 6x96 x WM 96x3)
// -----------------------------------------------------------------------------
//  One testbench for every micro-architecture: all nine variants have the
//  same parameters and ports, and VARIANT selects which one is elaborated.
//
//    VARIANT  module
//      0      Transformation_Block_v0_Parallel
//      1      Transformation_Block_v1_ParallelEn
//      2      Transformation_Block_v2_FoldMux
//      3      Transformation_Block_v3_FoldSR
//      4      Transformation_Block_v4_FoldCircSR
//      5      Transformation_Block_v5_Fold32_8
//      6      Transformation_Block_v6_Fold32_4
//      7      Transformation_Block_v7_Fold32_Overlap
//      8      Transformation_Block_v8_ParallelStream
//
//  Directed tests (run in this order, reset before each one)
//    zeros    every operand 0                       -> every result 0
//    ones     every operand 1                       -> every result 96
//    max      every operand 31                      -> 92256 (full 17-bit width)
//    onehot   feature row r has a single 1 at k = 16r+5,
//             weight[k][c] = (k + c) % 32           -> (16r+5+c) % 32, so a
//             swapped row / column / index shows up as a wrong value
//    ramp     feature[r][k] = (r + k) % 32, weight[k][c] = (3k + 7c + 1) % 32
//    random   every operand random in 0..31, from a hash of (row, column,
//             +SEED), so VCS and Verilator see the same data for a seed
//
//  Memory model: weight column c is at address c, feature
//  row r at 0x200 + r. While read_en = 1 the data bus follows
//  the address in the same cycle; otherwise it holds its last value.
//
//  Checks
//    - FM x WM: all 18 results, read back through the row_sel / row_val
//      port (no hierarchical references)
//    - every read address is a valid weight column or feature row
//    - done within TIMEOUT_CYCLES
//
//  Plusargs
//    +SEED=<n>          random-test seed      (default 1)
//    +HALF_CLK=<ns>     half clock period     (default 0.5 -> 1 GHz)
//    +NO_WAVE           no waveform
//    +WAVEFILE=<file>   waveform file: FSDB with +define+FSDB, VCD with
//                       +define+VCD
//    +VERBOSE           print every result table
//
//  Output
//    RESULT variant=<v> test=<name> cycles=<n> PASS|FAIL   (one per test)
//    TEST PASSED | TEST FAILED                              (last line)
//  cycles = rising edges from the first edge with start = 1 to done.
// -----------------------------------------------------------------------------

module tb_transformation #(
    parameter int VARIANT        = 0,
    parameter int TIMEOUT_CYCLES = 2000
);

    // -------------------------------------------------------------------------
    // Dimensions (match the RTL defaults)
    // -------------------------------------------------------------------------
    localparam int FEATURE_ROWS   = 6;
    localparam int FEATURE_COLS   = 96;
    localparam int WEIGHT_ROWS    = 96;
    localparam int WEIGHT_COLS    = 3;
    localparam int FEATURE_WIDTH  = 5;
    localparam int WEIGHT_WIDTH   = 5;
    localparam int DOT_PROD_WIDTH = 17;
    localparam int ADDRESS_WIDTH  = 13;
    localparam int CNT_W_WIDTH    = $clog2(WEIGHT_COLS);
    localparam int CNT_F_WIDTH    = $clog2(FEATURE_ROWS);

    localparam logic [ADDRESS_WIDTH-1:0] FM_BASE_ADDR = ADDRESS_WIDTH'(12'h200);

    // -------------------------------------------------------------------------
    // DUT signals
    // -------------------------------------------------------------------------
    logic                      clk;
    logic                      reset;
    logic                      start;
    logic [WEIGHT_WIDTH-1:0]   data_in  [0:WEIGHT_ROWS-1];
    logic [CNT_F_WIDTH-1:0]    row_sel;
    logic [DOT_PROD_WIDTH-1:0] row_val  [0:WEIGHT_COLS-1];
    logic [ADDRESS_WIDTH-1:0]  addr;
    logic                      read_en;
    logic                      done;

    // -------------------------------------------------------------------------
    // Test data
    //   feature_mem[r][k] : feature row r, column k
    //   weight_mem[c][k]  : weight column c, row k
    // -------------------------------------------------------------------------
    logic [FEATURE_WIDTH-1:0] feature_mem [0:FEATURE_ROWS-1][0:FEATURE_COLS-1];
    logic [WEIGHT_WIDTH-1:0]  weight_mem  [0:WEIGHT_COLS-1][0:WEIGHT_ROWS-1];
    longint                   golden      [0:FEATURE_ROWS-1][0:WEIGHT_COLS-1];

    real   half_clk = 0.5;
    int    seed     = 1;
    bit    verbose;

    int    n_pass = 0;
    int    n_fail = 0;
    int    addr_errors;
    int    cycles;

    // -------------------------------------------------------------------------
    // DUT - one variant, picked by VARIANT
    // -------------------------------------------------------------------------
`define TB_TRANS_DUT(MODULE_NAME)                \
    MODULE_NAME #(                               \
        .FEATURE_ROWS          (FEATURE_ROWS),   \
        .FEATURE_COLS          (FEATURE_COLS),   \
        .WEIGHT_ROWS           (WEIGHT_ROWS),    \
        .WEIGHT_COLS           (WEIGHT_COLS),    \
        .FEATURE_WIDTH         (FEATURE_WIDTH),  \
        .WEIGHT_WIDTH          (WEIGHT_WIDTH),   \
        .DOT_PROD_WIDTH        (DOT_PROD_WIDTH), \
        .ADDRESS_WIDTH         (ADDRESS_WIDTH),  \
        .COUNTER_WEIGHT_WIDTH  (CNT_W_WIDTH),    \
        .COUNTER_FEATURE_WIDTH (CNT_F_WIDTH)     \
    ) u_dut (                                    \
        .clk     (clk),                          \
        .reset   (reset),                        \
        .start   (start),                        \
        .data_in (data_in),                      \
        .row_sel (row_sel),                      \
        .row_val (row_val),                      \
        .addr    (addr),                         \
        .read_en (read_en),                      \
        .done    (done)                          \
    );

    generate
        if      (VARIANT == 0) begin : g_dut `TB_TRANS_DUT(Transformation_Block_v0_Parallel)       end
        else if (VARIANT == 1) begin : g_dut `TB_TRANS_DUT(Transformation_Block_v1_ParallelEn)     end
        else if (VARIANT == 2) begin : g_dut `TB_TRANS_DUT(Transformation_Block_v2_FoldMux)        end
        else if (VARIANT == 3) begin : g_dut `TB_TRANS_DUT(Transformation_Block_v3_FoldSR)         end
        else if (VARIANT == 4) begin : g_dut `TB_TRANS_DUT(Transformation_Block_v4_FoldCircSR)     end
        else if (VARIANT == 5) begin : g_dut `TB_TRANS_DUT(Transformation_Block_v5_Fold32_8)       end
        else if (VARIANT == 6) begin : g_dut `TB_TRANS_DUT(Transformation_Block_v6_Fold32_4)       end
        else if (VARIANT == 7) begin : g_dut `TB_TRANS_DUT(Transformation_Block_v7_Fold32_Overlap) end
        else if (VARIANT == 8) begin : g_dut `TB_TRANS_DUT(Transformation_Block_v8_ParallelStream) end
        else begin : g_bad
            initial $fatal(1, "tb_transformation: VARIANT = %0d is not 0..8", VARIANT);
        end
    endgenerate

`undef TB_TRANS_DUT

    // -------------------------------------------------------------------------
    // Clock
    // -------------------------------------------------------------------------
    initial begin
        void'($value$plusargs("HALF_CLK=%f", half_clk));
        clk = 1'b0;
        forever #(half_clk) clk = ~clk;
    end

    // -------------------------------------------------------------------------
    // Memory model + address check
    // -------------------------------------------------------------------------
    always_latch begin
        if (read_en) begin
            for (int i = 0; i < WEIGHT_ROWS; i++) begin
                data_in[i] = (addr >= FM_BASE_ADDR)
                           ? WEIGHT_WIDTH'(feature_mem[CNT_F_WIDTH'(addr - FM_BASE_ADDR)][i])
                           : weight_mem[CNT_W_WIDTH'(addr)][i];
            end
        end
    end

    always @(posedge clk) begin
        if (!reset && read_en === 1'b1) begin
            if (!(addr < WEIGHT_COLS ||
                  (addr >= FM_BASE_ADDR && addr < FM_BASE_ADDR + FEATURE_ROWS))) begin
                if (addr_errors < 5) begin
                    $display("  ERROR: read from invalid address 0x%03h at %0t", addr, $time);
                end
                addr_errors++;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Waveform: FSDB with +define+FSDB (VCS + Verdi), VCD with +define+VCD
    // (Verilator + Surfer). +NO_WAVE skips the dump; +WAVEFILE=<name> sets the
    // file (default tb_transformation.fsdb / tb_transformation.vcd).
    // -------------------------------------------------------------------------
    initial begin
        string wavefile;
        if (!$test$plusargs("NO_WAVE")) begin
`ifdef FSDB
            if (!$value$plusargs("WAVEFILE=%s", wavefile)) begin
                wavefile = "tb_transformation.fsdb";
            end
            $fsdbDumpfile(wavefile);
            $fsdbDumpvars(0, tb_transformation, "+all");
`elsif VCD
            if (!$value$plusargs("WAVEFILE=%s", wavefile)) begin
                wavefile = "tb_transformation.vcd";
            end
            $dumpfile(wavefile);
            $dumpvars(0, tb_transformation);
`endif
        end
    end

    // -------------------------------------------------------------------------
    // Stimulus helpers
    // -------------------------------------------------------------------------
    task automatic fill_const(int v);
        for (int r = 0; r < FEATURE_ROWS; r++) begin
            for (int k = 0; k < FEATURE_COLS; k++) begin
                feature_mem[r][k] = FEATURE_WIDTH'(v);
            end
        end
        for (int c = 0; c < WEIGHT_COLS; c++) begin
            for (int k = 0; k < WEIGHT_ROWS; k++) begin
                weight_mem[c][k] = WEIGHT_WIDTH'(v);
            end
        end
    endtask

    task automatic fill_onehot();
        for (int r = 0; r < FEATURE_ROWS; r++) begin
            for (int k = 0; k < FEATURE_COLS; k++) begin
                feature_mem[r][k] = (k == 16 * r + 5) ? FEATURE_WIDTH'(1) : '0;
            end
        end
        for (int c = 0; c < WEIGHT_COLS; c++) begin
            for (int k = 0; k < WEIGHT_ROWS; k++) begin
                weight_mem[c][k] = WEIGHT_WIDTH'((k + c) % 32);
            end
        end
    endtask

    task automatic fill_ramp();
        for (int r = 0; r < FEATURE_ROWS; r++) begin
            for (int k = 0; k < FEATURE_COLS; k++) begin
                feature_mem[r][k] = FEATURE_WIDTH'((r + k) % 32);
            end
        end
        for (int c = 0; c < WEIGHT_COLS; c++) begin
            for (int k = 0; k < WEIGHT_ROWS; k++) begin
                weight_mem[c][k] = WEIGHT_WIDTH'((3 * k + 7 * c + 1) % 32);
            end
        end
    endtask

    // deterministic value in lo..hi from (a, b, salt): same on every simulator
    function automatic int hash_range(int a, int b, int salt, int lo, int hi);
        int unsigned h;
        h = 32'(a) * 32'd73856093 ^ 32'(b) * 32'd19349663 ^ 32'(salt) * 32'd83492791;
        h = h ^ (h >> 13);
        h = h * 32'd2654435761;
        h = h ^ (h >> 16);
        return lo + int'(h % 32'(hi - lo + 1));
    endfunction

    task automatic fill_random();
        for (int r = 0; r < FEATURE_ROWS; r++) begin
            for (int k = 0; k < FEATURE_COLS; k++) begin
                feature_mem[r][k] = FEATURE_WIDTH'(hash_range(r, k, 2 * seed, 0, 31));
            end
        end
        for (int c = 0; c < WEIGHT_COLS; c++) begin
            for (int k = 0; k < WEIGHT_ROWS; k++) begin
                weight_mem[c][k] = WEIGHT_WIDTH'(hash_range(c, k, 2 * seed + 1, 0, 31));
            end
        end
    endtask

    // -------------------------------------------------------------------------
    // Golden model: FM x WM, full width
    // -------------------------------------------------------------------------
    task automatic compute_golden();
        for (int r = 0; r < FEATURE_ROWS; r++) begin
            for (int c = 0; c < WEIGHT_COLS; c++) begin
                golden[r][c] = 0;
                for (int k = 0; k < FEATURE_COLS; k++) begin
                    golden[r][c] += longint'(feature_mem[r][k]) * longint'(weight_mem[c][k]);
                end
            end
        end
    endtask

    // -------------------------------------------------------------------------
    // One directed test: reset -> start -> wait done -> check
    // -------------------------------------------------------------------------
    task automatic run_test(string name);
        int     errors = 0;
        bit     timed_out = 0;
        longint hw;

        compute_golden();

        // reset (asynchronous, active high), 2 cycles
        addr_errors = 0;
        start       = 1'b0;
        row_sel     = '0;
        reset       = 1'b1;
        repeat (2) @(posedge clk);
        @(negedge clk) reset = 1'b0;

        // start is held until done, as in the GCN top level
        @(negedge clk) start = 1'b1;
        cycles = 0;
        while (done !== 1'b1) begin
            @(posedge clk);
            cycles++;
            if (cycles >= TIMEOUT_CYCLES) begin
                timed_out = 1;
                break;
            end
        end
        @(negedge clk) start = 1'b0;

        // read back all rows through the Combination-side read port
        if (!timed_out) begin
            for (int r = 0; r < FEATURE_ROWS; r++) begin
                row_sel = CNT_F_WIDTH'(r);
                #(half_clk / 4);
                for (int c = 0; c < WEIGHT_COLS; c++) begin
                    hw = longint'(row_val[c]);
                    if ($isunknown(row_val[c]) || hw != golden[r][c]) begin
                        if (errors < 5) begin
                            $display("  ERROR: row %0d col %0d  HW = %0d  golden = %0d", r, c, hw, golden[r][c]);
                        end
                        errors++;
                    end
                end
            end
        end

        if (verbose || errors != 0) begin
            $display("  %s: HW / golden", name);
            for (int r = 0; r < FEATURE_ROWS; r++) begin
                string line;
                row_sel = CNT_F_WIDTH'(r);
                #(half_clk / 4);
                line = $sformatf("  row %0d", r);
                for (int c = 0; c < WEIGHT_COLS; c++) begin
                    line = {line, $sformatf("   %5d / %5d", int'(row_val[c]), int'(golden[r][c]))};
                end
                $display("%s", line);
            end
        end

        if (timed_out) begin
            $display("  ERROR: done not asserted within %0d cycles", TIMEOUT_CYCLES);
        end

        if (timed_out || errors != 0 || addr_errors != 0) begin
            string why;
            n_fail++;
            why = $sformatf("%0d value, %0d address errors", errors, addr_errors);
            if (timed_out) why = {why, ", timeout"};
            $display("RESULT variant=%0d test=%-6s cycles=%0d FAIL (%s)",
                     VARIANT, name, cycles, why);
        end
        else begin
            n_pass++;
            $display("RESULT variant=%0d test=%-6s cycles=%0d PASS", VARIANT, name, cycles);
        end
    endtask

    // -------------------------------------------------------------------------
    // Test sequence
    // -------------------------------------------------------------------------
    initial begin
        void'($value$plusargs("SEED=%d", seed));
        verbose = $test$plusargs("VERBOSE");

        reset   = 1'b1;
        start   = 1'b0;
        row_sel = '0;

        $display("tb_transformation: VARIANT = %0d, SEED = %0d", VARIANT, seed);

        fill_const(0);                        run_test("zeros");
        fill_const(1);                        run_test("ones");
        fill_const(31);                       run_test("max");
        fill_onehot();                        run_test("onehot");
        fill_ramp();                          run_test("ramp");
        fill_random();                        run_test("random");

        $display("tb_transformation: %0d passed, %0d failed", n_pass, n_fail);
        if (n_fail == 0) $display("TEST PASSED");
        else             $display("TEST FAILED");
        $finish;
    end

endmodule
