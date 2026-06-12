//======================================================================
// slot_probe.v -- is there a bitstream in the update slot?
//
// Right after reset, borrow the SPI flash engine (spi_flash.v) for ~0.1 ms:
// READ (03) the first N bytes of the update slot and look for the Xilinx sync
// word AA 99 55 66. The recovery boot manager (icap_reboot.v) only jumps to
// the update slot when it is there.
//
// Why: an update slot with no sync word -- erased, or an update interrupted
// before its first page was committed (VARSITY UPDATE writes that page last)
// -- would fail by configuration watchdog and fall back to recovery after a
// few seconds of strikes. Checking first skips that, and keeps the erased-slot
// case from depending on fallback at all.
//
// While busy (done=0) the probe owns the engine; the top level muxes the
// engine's control inputs to it, then hands them back to the EU.
//
// Copyright (c) 2026 Interim Computer Museum.  SPDX-License-Identifier: MIT
//======================================================================

`default_nettype none

module slot_probe #(
    parameter [23:0] ADDR  = 24'h400000,
    parameter [7:0]  NBYTE = 8'd64,
    parameter [1:0]  TRIES = 2'd3,  // attempts before giving up (no sync word)
    parameter        GAP   = 17     // log2 core clocks between attempts (~1.2 ms)
) (
    input  wire       clk,
    input  wire       reset,        // active high; probe starts when released
    // to the spi_flash engine
    output reg        cs_set_wr,
    output reg        cs_val,
    output reg        xfer_wr,
    output reg  [7:0] tx_data,
    input  wire [7:0] rx_data,
    input  wire       busy,
    input  wire       miso,         // the flash DO pin (diagnostics only)
    // result
    output reg        done,         // probe finished (engine handed back)
    output reg        ok,           // sync word found
    output reg [415:0] seen,        // diagnostics: [159:0] the first 20 bytes attempt 1
                                    //   shifted in, command phase included (byte k at
                                    //   k*8); [287:160] / [415:288] attempts 2 / 3, first
                                    //   16 data bytes
    output reg [48:0] diag,         // diagnostics, after a failed attempt 1: status
                                    //   registers 1/2/3 at [7:0]/[15:8]/[23:16], JEDEC
                                    //   ID [47:24] (first byte low); [48] DO level with
                                    //   CS# high just before attempt 1
    output reg  [1:0] tries         // attempts made
);
    localparam S_CS    = 4'd0,      // assert CS#
               S_SEND  = 4'd1,      // start a byte
               S_WAITB = 4'd2,      // wait for the engine to go busy
               S_WAITD = 4'd3,      // wait for the byte to finish
               S_END   = 4'd4,      // deassert CS#
               S_DONE  = 4'd5,
               S_GAP   = 4'd6,      // wait, then try again
               S_DCS   = 4'd7,      // diagnostics transactions (after attempt 1 fails)
               S_DSEND = 4'd8,
               S_DWB   = 4'd9,
               S_DWD   = 4'd10,
               S_DEND  = 4'd11,
               S_DGAP  = 4'd12;
    reg [3:0] state;
    reg [7:0] n;                    // bytes sent so far (0 = command)
    reg [1:0] m;                    // sync-word bytes matched
    reg [GAP:0] gap;
    reg [3:0] d;                    // diagnostics byte index

    // byte n of the transaction: 03, address, then dummy bytes to clock data in
    wire [7:0] out_byte = (n == 8'd0) ? 8'h03 :
                          (n == 8'd1) ? ADDR[23:16] :
                          (n == 8'd2) ? ADDR[15:8] :
                          (n == 8'd3) ? ADDR[7:0] : 8'h00;
    wire [7:0] want = (m == 2'd0) ? 8'hAA : (m == 2'd1) ? 8'h99 :
                      (m == 2'd2) ? 8'h55 : 8'h66;
    // diagnostics transactions: RDSR1 (05), RDSR2 (35), RDSR3 (15), JEDEC ID (9F)
    wire [7:0] d_byte = (d == 4'd0) ? 8'h05 : (d == 4'd2) ? 8'h35 :
                        (d == 4'd4) ? 8'h15 : (d == 4'd6) ? 8'h9F : 8'h00;
    wire       d_last = (d == 4'd1) || (d == 4'd3) || (d == 4'd5) || (d == 4'd9);

    always @(posedge clk) begin
        if (reset) begin
            state <= S_CS; n <= 8'd0; m <= 2'd0; d <= 4'd0;
            cs_set_wr <= 1'b0; cs_val <= 1'b1; xfer_wr <= 1'b0; tx_data <= 8'h00;
            done <= 1'b0; ok <= 1'b0; seen <= 416'h0; diag <= 49'h0; tries <= 2'd0; gap <= 0;
        end
        else begin
            cs_set_wr <= 1'b0;
            xfer_wr   <= 1'b0;
            case (state)
            S_CS:    begin
                         if (tries == 2'd0) diag[48] <= miso;
                         cs_val <= 1'b0; cs_set_wr <= 1'b1; state <= S_SEND;
                     end
            S_SEND:  begin tx_data <= out_byte; xfer_wr <= 1'b1; state <= S_WAITB; end
            S_WAITB: if (busy) state <= S_WAITD;
            S_WAITD: if (!busy) begin
                         if (n < 8'd20) begin
                             if (tries == 2'd0) seen[n * 8 +: 8] <= rx_data;
                             else if (n >= 8'd4) seen[32 + tries * 128 + (n - 8'd4) * 8 +: 8] <= rx_data;
                         end
                         if (n >= 8'd4 && !ok) begin           // a data byte came back
                             if (rx_data == want) begin
                                 if (m == 2'd3) ok <= 1'b1;
                                 m <= m + 2'd1;
                             end
                             else m <= (rx_data == 8'hAA) ? 2'd1 : 2'd0;
                         end
                         n <= n + 8'd1;
                         state <= (n == NBYTE + 8'd3) ? S_END : S_SEND;
                     end
            S_END:   begin
                         cs_val <= 1'b1; cs_set_wr <= 1'b1;
                         tries  <= tries + 2'd1;
                         gap    <= 0;
                         state  <= (ok || tries + 2'd1 >= TRIES) ? S_DONE :
                                   (tries == 2'd0) ? S_DGAP : S_GAP;
                     end
            S_GAP:   if (gap[GAP]) begin n <= 8'd0; m <= 2'd0; state <= S_CS; end
                     else gap <= gap + 1'b1;
            // ---- diagnostics: CS# high >= 64 clocks between transactions ----
            S_DGAP:  if (gap[6]) begin
                         gap <= 0;
                         state <= (d == 4'd10) ? S_GAP : S_DCS;
                     end
                     else gap <= gap + 1'b1;
            S_DCS:   begin cs_val <= 1'b0; cs_set_wr <= 1'b1; state <= S_DSEND; end
            S_DSEND: begin tx_data <= d_byte; xfer_wr <= 1'b1; state <= S_DWB; end
            S_DWB:   if (busy) state <= S_DWD;
            S_DWD:   if (!busy) begin
                         case (d)
                         4'd1: diag[7:0]   <= rx_data;
                         4'd3: diag[15:8]  <= rx_data;
                         4'd5: diag[23:16] <= rx_data;
                         4'd7: diag[31:24] <= rx_data;
                         4'd8: diag[39:32] <= rx_data;
                         4'd9: diag[47:40] <= rx_data;
                         default: ;
                         endcase
                         d <= d + 4'd1;
                         state <= d_last ? S_DEND : S_DSEND;
                     end
            S_DEND:  begin cs_val <= 1'b1; cs_set_wr <= 1'b1; gap <= 0; state <= S_DGAP; end
            S_DONE:  done <= 1'b1;
            default: state <= S_DONE;
            endcase
        end
    end
endmodule

`default_nettype wire
