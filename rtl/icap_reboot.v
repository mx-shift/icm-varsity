//======================================================================
// icap_reboot.v -- Spartan-6 MultiBoot warm-reboot via ICAP_SPARTAN6.
//
// On a software request (the boot-control MSR: WRMSR index 1), clocks the
// IPROG command sequence (UG380 Table 7-1) into the internal configuration
// access port, which warm-reboots the FPGA from a chosen flash address:
//
//     slot 0 -> RECOVERY image (flash 0x000000, the immutable fallback)
//     slot 1 -> UPDATE   image (flash 0x400000, the field-updatable slot)
//
// The IPROG sequence also programs the fallback (GENERAL3/4) address to the
// recovery image, so a corrupt target triggers the Spartan-6 fallback back to
// recovery automatically. Like Xilinx's MultiBoot header (XTP038) it writes
// MODE_REG = 0x2100 (NEW_MODE=1, SPI x1, BOOTMODE=001) before IPROG -- UG380 Table
// 5-38 calls NEW_MODE "required for MultiBoot and Fallback"; without it a jump
// into an image that does not configure halts the device instead of falling
// back -- and uses the plain READ opcode (03) in GENERAL2/4, as the examples do.
//
// Clocking: ICAP_SPARTAN6 tops out near 20 MHz, far below the ~110 MHz core
// clock, so a global divided clock (core/8) drives the sequencer and ICAP.
// The request is raised in the core-clock domain and synchronized in here.
//
// Bit ordering: ICAP I[15:0] follows SelectMAP data ordering -- the bits
// within EACH byte are reversed (UG380 Table 2-4/2-5: e.g. 0xAB is driven as
// 0xD5). icap_swap() applies that per-byte reversal to every command word.
//
// NOTE: this is a terminal operation -- a successful IPROG resets the whole
// device, so the FSM never "returns"; the chip reconfigures.
//
// Copyright (c) 2026 Interim Computer Museum.  SPDX-License-Identifier: MIT
//======================================================================

`default_nettype none

module icap_reboot #(
    parameter [23:0] RECOVERY_ADDR = 24'h000000,  // recovery image base
    parameter [23:0] UPDATE_ADDR   = 24'h400000,  // update   image base
    parameter [7:0]  SPI_OPCODE    = 8'h03        // SPI READ (x1), as in Xilinx's examples
) (
    input  wire        clk_in,       // buffered core clock; divided internally for ICAP
    input  wire        reset,        // active-high reset (core-domain; resets the FSM)
    input  wire        reboot_req,   // level, set in core domain, held until reconfig
    input  wire        slot,         // 0 = recovery, 1 = update (stable when req set)
    output reg         busy          // high while the sequence is being issued
);

    // ICAP_SPARTAN6 tops out near 20 MHz, far below the ~110 MHz core clock, so
    // derive a divided clock (core/8 ~= 14 MHz) on a global buffer and run the
    // whole sequencer + ICAP on it. Driving ICAP off the CLK input pin instead
    // fails place (Place:1108): that pin is not a clock-capable IOB.
    reg [2:0] divcnt = 3'b000;
    always @(posedge clk_in) divcnt <= divcnt + 1'b1;
    wire icap_clk;
    BUFG icap_clk_buf (.I(divcnt[2]), .O(icap_clk));

    // ---- per-byte bit reversal (SelectMAP/ICAP ordering) ----
    function [7:0] bitrev8;
        input [7:0] b;
        integer i;
        begin
            for (i = 0; i < 8; i = i + 1) bitrev8[i] = b[7-i];
        end
    endfunction

    function [15:0] icap_swap;
        input [15:0] w;
        begin
            icap_swap = { bitrev8(w[15:8]), bitrev8(w[7:0]) };
        end
    endfunction

    // ---- target addresses for this request ----
    wire [23:0] mb_addr = slot ? UPDATE_ADDR : RECOVERY_ADDR;  // MultiBoot (GENERAL1/2)
    wire [23:0] rc_addr = RECOVERY_ADDR;                       // fallback (GENERAL3/4)

    // ---- IPROG command sequence (UG380 Table 7-1), pre-swap ----
    // 16 words: dummy, sync, sync, GEN1 hdr, MB[15:0], GEN2 hdr,
    //           {op,MB[23:16]}, GEN3 hdr, RC[15:0], GEN4 hdr,
    //           {op,RC[23:16]}, MODE hdr, 0x2100, CMD hdr, IPROG, NOOP.
    localparam SEQ_LEN = 16;
    reg [3:0] idx;

    reg [15:0] seq_word;
    always @(*) begin
        case (idx)
            4'd0:  seq_word = 16'hFFFF;                       // dummy
            4'd1:  seq_word = 16'hAA99;                       // sync
            4'd2:  seq_word = 16'h5566;                       // sync
            4'd3:  seq_word = 16'h3261;                       // write GENERAL1
            4'd4:  seq_word = mb_addr[15:0];                  //   MultiBoot[15:0]
            4'd5:  seq_word = 16'h3281;                       // write GENERAL2
            4'd6:  seq_word = { SPI_OPCODE, mb_addr[23:16] }; //   {opcode, MB[23:16]}
            4'd7:  seq_word = 16'h32A1;                       // write GENERAL3
            4'd8:  seq_word = rc_addr[15:0];                  //   fallback[15:0]
            4'd9:  seq_word = 16'h32C1;                       // write GENERAL4
            4'd10: seq_word = { SPI_OPCODE, rc_addr[23:16] }; //   {opcode, fallback[23:16]}
            4'd11: seq_word = 16'h3301;                       // write MODE_REG
            4'd12: seq_word = 16'h2100;                       //   NEW_MODE, SPI x1, BOOTMODE 001
            4'd13: seq_word = 16'h30A1;                       // write CMD
            4'd14: seq_word = 16'h000E;                       // IPROG command
            4'd15: seq_word = 16'h2000;                       // NOOP
            default: seq_word = 16'h2000;
        endcase
    end

    // ---- synchronize the core-domain request into icap_clk ----
    reg req_meta, req_sync;
    always @(posedge icap_clk) begin
        req_meta <= reboot_req;
        req_sync <= req_meta;
    end

    // ---- ICAP_SPARTAN6 instance ----
    // CE  : active-Low ICAP enable.
    // WRITE: 0 = write, 1 = read (UG380).
    // The data bus is driven combinationally from the (registered) index, so
    // word[idx] is stable and sampled by ICAP on each clk edge while CE is Low.
    reg         icap_ce_n;
    reg         icap_write_n;
    wire [15:0] icap_i = running ? icap_swap(seq_word) : 16'hFFFF;
    wire        icap_busy;
    wire [15:0] icap_o;

    ICAP_SPARTAN6 #(
        .DEVICE_ID(32'h04000093)
    ) icap_inst (
        .BUSY  (icap_busy),
        .O     (icap_o),
        .CE    (icap_ce_n),
        .CLK   (icap_clk),
        .I     (icap_i),
        .WRITE (icap_write_n)
    );

    // ---- sequencer FSM ----
    // CE/WRITE are asserted in the same edge that latches running=1 (idx=0),
    // so the data bus and CE line up: word[idx] is sampled with CE Low for
    // idx = 0..SEQ_LEN-1, including the IPROG command at index 14.
    reg running;
    always @(posedge icap_clk) begin
        if (reset) begin
            running      <= 1'b0;
            busy         <= 1'b0;
            idx          <= 4'd0;
            icap_ce_n    <= 1'b1;   // disabled
            icap_write_n <= 1'b1;
        end
        else if (!running) begin
            idx <= 4'd0;
            if (req_sync) begin
                running      <= 1'b1;
                busy         <= 1'b1;
                icap_ce_n    <= 1'b0;   // enable, aligned with idx=0
                icap_write_n <= 1'b0;
            end
            else begin
                icap_ce_n    <= 1'b1;
                icap_write_n <= 1'b1;
            end
        end
        else begin
            // word[idx] is presented (combinationally) and sampled this edge.
            if (idx == (SEQ_LEN-1)) begin
                // IPROG (idx 14) already issued and the NOOP (idx 15) flushed;
                // the device reconfigures, so this path doesn't really return.
                running      <= 1'b0;
                busy         <= 1'b0;
                icap_ce_n    <= 1'b1;
                icap_write_n <= 1'b1;
            end
            else begin
                idx <= idx + 1'b1;
            end
        end
    end

endmodule

`default_nettype wire
