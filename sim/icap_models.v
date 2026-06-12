//======================================================================
// icap_models.v -- behavioural BUFG and ICAP_SPARTAN6 for testing
// rtl/icap_reboot.v (the MultiBoot boot manager) in Verilator.
//
// The ICAP model parses the configuration packet stream the way the device
// does for the subset the boot manager uses (UG380 ch. 5/7): bus-width/sync
// detection (AA99 5566), Type-1 writes to GENERAL1-5 and CMD (IPROG 0x000E,
// DESYNC 0x000D), MODE_REG, Type-1 reads of GENERAL5 and BOOTSTS (data returned on O
// while WRITE is High). I/O use SelectMAP bit order (bits reversed within
// each byte), as on silicon.
//
// Initial register contents come from plusargs: +g5=<hex> +bootsts=<hex>.
//
// Copyright (c) 2026 Interim Computer Museum.  SPDX-License-Identifier: MIT
//======================================================================

module BUFG (input wire I, output wire O);
    assign O = I;
endmodule

module ICAP_SPARTAN6 #(
    parameter [31:0] DEVICE_ID = 32'h04000093
) (
    output reg         BUSY,
    output wire [15:0] O,
    input  wire        CE,       // active low
    input  wire        CLK,
    input  wire [15:0] I,
    input  wire        WRITE     // 0 = write, 1 = read
);
    function [15:0] swap;
        input [15:0] w; integer k;
        begin for (k = 0; k < 8; k = k + 1) begin swap[k] = w[7-k]; swap[8+k] = w[15-k]; end end
    endfunction

    reg [15:0] general [1:5];
    reg [15:0] bootsts;
    reg        synced;
    reg        sync_half;        // saw AA99, waiting for 5566
    reg [5:0]  wr_reg;
    reg [4:0]  wr_cnt;
    reg [5:0]  rd_reg;
    reg [15:0] out_word;

    // what the testbench inspects
    reg [7:0]  iprog_count /*verilator public*/;
    reg [15:0] iprog_g1 /*verilator public*/, iprog_g2 /*verilator public*/;
    reg [15:0] iprog_g3 /*verilator public*/, iprog_g4 /*verilator public*/;
    reg [15:0] iprog_g5 /*verilator public*/;
    reg [15:0] mode_reg, iprog_mode /*verilator public*/;
    reg [7:0]  reads_g5 /*verilator public*/, reads_bootsts /*verilator public*/;
    reg [7:0]  protocol_errors /*verilator public*/;

    assign O = swap(out_word);

    integer v;
    initial begin
        general[1] = 0; general[2] = 0; general[3] = 0; general[4] = 0; general[5] = 0;
        bootsts = 16'h0001;                       // VALID_0: normal first configuration
        if ($value$plusargs("g5=%h", v)) general[5] = v[15:0];
        if ($value$plusargs("bootsts=%h", v)) bootsts = v[15:0];
        if ($value$plusargs("rd_lat=%d", v)) rd_lat = v;
        synced = 0; sync_half = 0; wr_cnt = 0; rd_reg = 0; out_word = 0; BUSY = 0; rd_k = 0;
        iprog_count = 0; iprog_g1 = 0; iprog_g2 = 0; iprog_g3 = 0; iprog_g4 = 0; iprog_g5 = 0;
        mode_reg = 0; iprog_mode = 0;
        reads_g5 = 0; reads_bootsts = 0; protocol_errors = 0;
    end

    wire [15:0] w = swap(I);

    // Read timing as seen on the board (dbg8 trace): BUSY is High from the
    // switch to read (CE High, WRITE High) on; after +rd_lat=<n> read cycles
    // (default 2) the word is on O with BUSY Low for exactly one cycle, then
    // BUSY is High again and O is 0. A capture that is too early (stale O) or
    // too late reads the wrong value. +rd_lat=40 (past the 4-bit counter): the word never comes.
    reg [3:0] rd_k;
    integer rd_lat = 2;
    reg [15:0] rd_value;
    always @(*) case (rd_reg)
        6'h17:   rd_value = general[5];
        6'h20:   rd_value = bootsts;
        default: rd_value = 16'hDEAD;
    endcase

    always @(posedge CLK) begin
        if (!CE && WRITE) begin
            if (rd_k < rd_lat)       begin BUSY <= 1'b1; out_word <= 16'h2000; end
            else if (rd_k == rd_lat) begin
                BUSY <= 1'b0; out_word <= rd_value;
                if (rd_reg == 6'h17) reads_g5 <= reads_g5 + 1;
                else if (rd_reg == 6'h20) reads_bootsts <= reads_bootsts + 1;
                else protocol_errors <= protocol_errors + 1;
            end
            else                     begin BUSY <= 1'b1; out_word <= 16'h0000; end
            if (rd_k != 4'hF) rd_k <= rd_k + 1;
        end
        else begin
            BUSY <= CE && WRITE;            // High from the switch to read on
            if (CE) rd_k <= 0;              // a deasserted cycle restarts the latency
        end
        if (!CE && !WRITE) begin
            if (!synced) begin
                if (w == 16'hAA99) sync_half <= 1'b1;
                else if (sync_half && w == 16'h5566) begin synced <= 1'b1; sync_half <= 1'b0; end
                else sync_half <= 1'b0;
            end
            else if (wr_cnt != 0) begin
                wr_cnt <= wr_cnt - 1;
                case (wr_reg)
                    6'h13: general[1] <= w;
                    6'h14: general[2] <= w;
                    6'h15: general[3] <= w;
                    6'h16: general[4] <= w;
                    6'h17: general[5] <= w;
                    6'h18: mode_reg   <= w;              // MODE_REG
                    6'h05: begin
                        if (w == 16'h000E) begin
                            iprog_count <= iprog_count + 1;
                            iprog_g1 <= general[1]; iprog_g2 <= general[2];
                            iprog_g3 <= general[3]; iprog_g4 <= general[4];
                            iprog_g5 <= general[5]; iprog_mode <= mode_reg;
                            synced <= 1'b0;
                        end
                        else if (w == 16'h000D) synced <= 1'b0;   // DESYNC
                    end
                    default: protocol_errors <= protocol_errors + 1;
                endcase
            end
            else if (w[15:13] == 3'b001) begin            // Type-1 header
                if (w[12:11] == 2'b10) begin wr_reg <= w[10:5]; wr_cnt <= w[4:0]; end
                else if (w[12:11] == 2'b01) rd_reg <= w[10:5];
                else if (w[12:11] != 2'b00) protocol_errors <= protocol_errors + 1;
            end
            else if (w != 16'hFFFF) protocol_errors <= protocol_errors + 1;
        end
    end
endmodule
