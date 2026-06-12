//======================================================================
// icap_reboot.v -- Spartan-6 MultiBoot boot manager + warm reboot via ICAP.
//
// See docs/multiboot.md. The latest UPDATE image (flash 0x400000)
// runs by default; the immutable RECOVERY image (0x000000) is the fallback and
// carries this boot manager. GENERAL5 (the config scratchpad: survives a soft
// IPROG reboot, cleared by POR) is a boot-attempt counter that also proves each
// image's fabric actually ran:
//     0        update healthy (cleared by the update image on bring-up)
//     1..N-1   boot attempt(s) in flight
//     >= N     stay in recovery (counter exhausted, or deliberate sentinel)
//
// At power-up:
//   recovery (IS_RECOVERY=1): read GENERAL5 and BOOTSTS, and wait for
//     slot_probe; stay (run as the accelerator) if the update slot has no sync
//     word, if GENERAL5 >= MAX_TRIES (1: any attempt already made), or if
//     BOOTSTS shows this recovery boot is a FALLBACK (or any strike / error);
//     else write GENERAL5+1 and IPROG to the update slot. GENERAL5 only
//     survives that far because the bitstreams are built with
//     -g next_config_register_write:Disable (otherwise every bitstream load,
//     recovery's own included, writes GENERAL1-5 = 0 and the counter is lost).
//
//     A jump into an image that does not configure (CRC error, no sync word)
//     falls back here -- provided the IPROG wrote MODE_REG NEW_MODE (see
//     P_IPROG) -- with GENERAL5 = 1, so recovery stays. BOOTSTS does not
//     record the failed attempt on the board (it still reads 0x0001), so the
//     counter is what catches it; the BOOTSTS check is a second line.
//   update   (IS_RECOVERY=0): write GENERAL5=0 (proves the update fabric ran),
//     then run.
// On a software request (boot-control MSR, WRMSR index 1):
//   slot 1 (update):   GENERAL5 = 1 (attempt in flight), IPROG to 0x400000.
//   slot 0 (recovery): write GENERAL5 = sentinel, IPROG to 0x000000 (so the
//                      recovery boot manager reads >= N and stays).
//
// ICAP specifics (UG380): I/O use SelectMAP
// ordering (bits reversed within each byte; icap_swap, an involution). Type-1
// header [15:13]=001, [12:11]=op (01 read / 10 write), [10:5]=reg, [4:0]=count.
// GENERAL5 = reg 0x17 -> write hdr 0x32E1, read hdr 0x2AE1. BOOTSTS = reg 0x20
// (read only) -> read hdr 0x2C01; [15:12] strike count, [11:9]/[5:3] CRC/ID/
// watchdog errors (_1 previous, _0 last), [7]/[1] FALLBACK, [6]/[0] VALID
// (UG380 Table 5-48; reset by POR/PROGRAM_B, not by IPROG). IPROG = 0x000E,
// DESYNC = 0x000D. ICAP tops out ~20 MHz -> core/8 BUFG-divided clock.
//
// A successful IPROG reconfigures the whole device, so those paths don't return.
//
// Copyright (c) 2026 Interim Computer Museum.  SPDX-License-Identifier: MIT
//======================================================================

`default_nettype none

module icap_reboot #(
    parameter        IS_RECOVERY   = 1,            // 1 = recovery build, 0 = update
    parameter [23:0] RECOVERY_ADDR = 24'h000000,
    parameter [23:0] UPDATE_ADDR   = 24'h400000,
    parameter [7:0]  SPI_OPCODE    = 8'h03,        // SPI READ (x1), as in Xilinx's examples
    parameter [15:0] MAX_TRIES     = 16'h0001,     // stay in recovery at this count
    parameter [15:0] STAY_SENTINEL = 16'h00FF      // REBOOT RECOVERY value (>= MAX_TRIES)
) (
    input  wire        clk_in,       // buffered core clock; divided internally for ICAP
    input  wire        reset,        // active-high (core domain)
    input  wire        reboot_req,   // level, sticky in core domain, held until reconfig
    input  wire        slot,         // software reboot target: 0=recovery, 1=update
    input  wire        slot_ok,      // slot_probe: the update slot holds a sync word
    input  wire        slot_ok_valid,// slot_probe: finished (core domain, level)
    output reg         busy,         // high while an ICAP sequence is running
    output wire [79:0] dbg           // diagnostics (read over JTAG USER1, jtag_dbg.v)
);

    // ---- per-byte bit reversal (SelectMAP/ICAP ordering); involution ----
    function [7:0] bitrev8;
        input [7:0] b; integer i;
        begin for (i=0;i<8;i=i+1) bitrev8[i] = b[7-i]; end
    endfunction
    function [15:0] icap_swap;
        input [15:0] w;
        begin icap_swap = { bitrev8(w[15:8]), bitrev8(w[7:0]) }; end
    endfunction

    // ---- divided clock for ICAP (core/8 ~= 14 MHz), on a global buffer ----
    reg [2:0] divcnt = 3'b000;
    always @(posedge clk_in) divcnt <= divcnt + 1'b1;
    wire icap_clk;
    BUFG icap_clk_buf (.I(divcnt[2]), .O(icap_clk));

    // ---- synchronize the core-domain reboot request into icap_clk ----
    reg req_meta, req_sync;
    always @(posedge icap_clk) begin req_meta <= reboot_req; req_sync <= req_meta; end
    reg pv_meta, pv_sync, po_meta, po_sync;        // slot_probe result, synchronized
    always @(posedge icap_clk) begin
        pv_meta <= slot_ok_valid; pv_sync <= pv_meta;
        po_meta <= slot_ok;       po_sync <= po_meta;
    end

    // ---- ICAP_SPARTAN6 ----
    reg         icap_ce_n;
    reg         icap_write_n;   // 0 = write, 1 = read
    wire [15:0] icap_i;          // combinational: swapped current word
    wire        icap_busy, icap_busy_raw;
    wire [15:0] icap_o, icap_o_raw;
    ICAP_SPARTAN6 #(.DEVICE_ID(32'h04000093)) icap_inst (
        .BUSY(icap_busy_raw), .O(icap_o_raw),
        .CE(icap_ce_n), .CLK(icap_clk), .I(icap_i), .WRITE(icap_write_n)
    );
    // BUSY and O change after the ICAP's rising clock edge, and icap_clk is a
    // fabric-divided clock that ISE does not time against them; sampling on
    // the same rising edge raced (hardware trace: two registers on one edge
    // saw different values). Take them on the falling edge, mid-cycle, and use
    // those on the next rising edge -- the same cycle-level timing, no race.
    reg         icap_busy_n;
    reg  [15:0] icap_o_n;
    always @(negedge icap_clk) begin icap_busy_n <= icap_busy_raw; icap_o_n <= icap_o_raw; end
    assign icap_busy = icap_busy_n;
    assign icap_o    = icap_o_n;

    // ---- dynamic words for the active IPROG sequence ----
    // GENERAL5 value to program + MultiBoot target are latched when a sequence
    // starts so the word mux is stable for its whole run.
    reg [23:0] seq_mb;     // MultiBoot (GENERAL1/2) address
    reg [15:0] seq_g5;     // GENERAL5 value to write
    wire [23:0] seq_rc = RECOVERY_ADDR;   // fallback (GENERAL3/4) is always recovery

    // ---- phases ----
    localparam P_READ  = 2'd0;   // read GENERAL5 (recovery power-up)
    localparam P_CLEAR = 2'd1;   // write GENERAL5 = 0, DESYNC (update power-up)
    localparam P_IPROG = 2'd2;   // write addrs + GENERAL5, IPROG (jump / reboot)
    localparam P_RDBS  = 2'd3;   // read BOOTSTS (recovery power-up, after P_READ)
    reg [1:0] phase;
    reg [4:0] sidx;              // word index within the phase

    // Word + read flag for (phase, sidx). Writes unless rd=1 (the capture word).
    reg [15:0] seq_word;
    reg        seq_rd;
    reg        seq_end;
    always @(*) begin
        seq_word = 16'h2000; seq_rd = 1'b0; seq_end = 1'b0;
        case (phase)
        // ---- read GENERAL5: sync, read-header, NOOPs, capture, DESYNC ----
        P_READ: case (sidx)
            5'd0:  seq_word = 16'hFFFF;
            5'd1:  seq_word = 16'hFFFF;
            5'd2:  seq_word = 16'hAA99;
            5'd3:  seq_word = 16'h5566;
            5'd4:  seq_word = 16'h2000;
            5'd5:  seq_word = 16'h2AE1;   // Type1 read GENERAL5
            5'd6:  seq_word = 16'h2000;
            5'd7:  seq_word = 16'h2000;
            5'd8:  seq_word = 16'h2000;
            5'd9:  seq_word = 16'h2000;
            5'd10: seq_rd   = 1'b1;        // capture O -> GENERAL5 value
            5'd11: seq_word = 16'h30A1;
            5'd12: seq_word = 16'h000D;    // DESYNC
            5'd13: seq_word = 16'h2000;
            default: seq_end = 1'b1;
        endcase
        // ---- read BOOTSTS: same shape as the GENERAL5 read ----
        P_RDBS: case (sidx)
            5'd0:  seq_word = 16'hFFFF;
            5'd1:  seq_word = 16'hFFFF;
            5'd2:  seq_word = 16'hAA99;
            5'd3:  seq_word = 16'h5566;
            5'd4:  seq_word = 16'h2000;
            5'd5:  seq_word = 16'h2C01;   // Type1 read BOOTSTS (reg 0x20)
            5'd6:  seq_word = 16'h2000;
            5'd7:  seq_word = 16'h2000;
            5'd8:  seq_word = 16'h2000;
            5'd9:  seq_word = 16'h2000;
            5'd10: seq_rd   = 1'b1;        // capture O -> BOOTSTS value
            5'd11: seq_word = 16'h30A1;
            5'd12: seq_word = 16'h000D;    // DESYNC
            5'd13: seq_word = 16'h2000;
            default: seq_end = 1'b1;
        endcase
        // ---- write GENERAL5 = 0, DESYNC ----
        P_CLEAR: case (sidx)
            5'd0:  seq_word = 16'hFFFF;
            5'd1:  seq_word = 16'hAA99;
            5'd2:  seq_word = 16'h5566;
            5'd3:  seq_word = 16'h32E1;    // write GENERAL5
            5'd4:  seq_word = 16'h0000;    //   value 0
            5'd5:  seq_word = 16'h30A1;
            5'd6:  seq_word = 16'h000D;    // DESYNC
            5'd7:  seq_word = 16'h2000;
            default: seq_end = 1'b1;
        endcase
        // ---- write addresses + GENERAL5, MODE, IPROG (UG380 Table 7-1 + G5) ----
        // MODE_REG = 0x2100 (NEW_MODE=1, SPI x1, BOOTMODE=001) as in Xilinx's
        // MultiBoot header (XTP038): UG380 Table 5-38 calls NEW_MODE "required
        // for MultiBoot and Fallback". Without it the jump itself works, but on
        // the board a jump into a bad image (CRC error, or no sync word) never
        // fell back to recovery -- the device halted, DONE and INIT_B Low.
        P_IPROG: case (sidx)
            5'd0:  seq_word = 16'hFFFF;
            5'd1:  seq_word = 16'hAA99;
            5'd2:  seq_word = 16'h5566;
            5'd3:  seq_word = 16'h3261;            // GENERAL1
            5'd4:  seq_word = seq_mb[15:0];
            5'd5:  seq_word = 16'h3281;            // GENERAL2
            5'd6:  seq_word = { SPI_OPCODE, seq_mb[23:16] };
            5'd7:  seq_word = 16'h32A1;            // GENERAL3
            5'd8:  seq_word = seq_rc[15:0];
            5'd9:  seq_word = 16'h32C1;            // GENERAL4
            5'd10: seq_word = { SPI_OPCODE, seq_rc[23:16] };
            5'd11: seq_word = 16'h32E1;            // GENERAL5
            5'd12: seq_word = seq_g5;
            5'd13: seq_word = 16'h3301;            // MODE_REG
            5'd14: seq_word = 16'h2100;            //   NEW_MODE, SPI x1, BOOTMODE 001
            5'd15: seq_word = 16'h30A1;            // CMD
            5'd16: seq_word = 16'h000E;            // IPROG
            5'd17: seq_word = 16'h2000;
            default: seq_end = 1'b1;
        endcase
        default: seq_end = 1'b1;
        endcase
    end

    // ICAP data is driven combinationally from the current word so it lines up
    // with CE on each edge (no pipeline lag). Ignored on read words (WRITE=1).
    assign icap_i = icap_swap(seq_word);

    // ---- captured GENERAL5 / BOOTSTS values (un-swapped from O) ----
    reg [15:0] g5_val;
    reg [15:0] bootsts_val;
    // This recovery boot came from a failed update attempt: a fallback, any
    // strike, or any recorded CRC / IDCODE / watchdog error.
    wire bootsts_failed = (bootsts_val[15:12] != 4'd0) | bootsts_val[11] | bootsts_val[10] |
                          bootsts_val[9] | bootsts_val[7] | bootsts_val[5] | bootsts_val[4] |
                          bootsts_val[3] | bootsts_val[1];

    // ---- orchestration ----
    localparam S_RESET  = 3'd0;
    localparam S_PU     = 3'd1;   // power-up: pick READ (recovery) or CLEAR (update)
    localparam S_RUNSEQ = 3'd2;   // walking the active phase's words
    localparam S_DECIDE = 3'd3;   // after READ: stay or jump
    localparam S_IDLE   = 3'd4;   // accelerator running; wait for reboot_req
    localparam S_RDBS   = 3'd5;   // CE High for a cycle, then read BOOTSTS
    reg [2:0] state;

    // small timeout guard for the read capture (don't hang if BUSY never clears)
    reg [4:0] rd_wait;
    reg       resume;                // first cycle back to writing after a read
    reg       rd_got;                // this read's word has been captured
    reg       rd_hi;                 // BUSY has been High during this read
    localparam [4:0] RD_LEN = 5'd31; // read cycles per register read

    // ---- diagnostics: why the power-up decision went the way it did ----
    reg [2:0]  why;                  // 0 none, 1 jump, 2 no slot, 3 g5, 4 bootsts, 5 update clear
    reg [3:0]  n_timeout;            // reads that ended without BUSY Low
    reg [4:0]  g5_at, bs_at;         // read cycle the word was taken at (0: timed out)

    task start_phase;
        input [1:0] ph;
        begin phase <= ph; sidx <= 5'd0; busy <= 1'b1; state <= S_RUNSEQ;
              icap_ce_n <= 1'b0; icap_write_n <= 1'b0; end
    endtask

    always @(posedge icap_clk) begin
        if (reset) begin
            state <= S_RESET; busy <= 1'b0; sidx <= 5'd0; phase <= P_READ;
            icap_ce_n <= 1'b1; icap_write_n <= 1'b1;
            g5_val <= 16'h0000; bootsts_val <= 16'h0000; rd_wait <= 5'd0; resume <= 1'b0;
            rd_got <= 1'b0; rd_hi <= 1'b0; why <= 3'd0; n_timeout <= 4'd0; g5_at <= 5'd0; bs_at <= 5'd0;
        end
        else case (state)
        // -------- power-up: branch on slot identity --------
        S_RESET: state <= S_PU;
        S_PU: begin
            // both images wait for slot_probe to finish before touching ICAP:
            // on the board, the probe's SPI read failed while recovery's ICAP
            // reads ran alongside, and update's GENERAL5 clear was lost while
            // the probe ran alongside it
            if (!pv_sync) ;
            else if (IS_RECOVERY) start_phase(P_READ);
            else begin
                seq_g5 <= 16'h0000;          // (unused by CLEAR, kept tidy)
                why    <= 3'd5;
                start_phase(P_CLEAR);
            end
        end
        // -------- walk the active phase, one word per clk --------
        // icap_i is combinational on sidx, so word[sidx] is sampled with CE Low
        // on each edge; sidx advances per word. Read words pause to switch to
        // read mode and capture O once BUSY clears.
        S_RUNSEQ: begin
            icap_ce_n <= 1'b0;
            if (seq_end) begin
                // sequence finished without an IPROG (READ, RDBS or CLEAR)
                icap_ce_n <= 1'b1; icap_write_n <= 1'b1; busy <= 1'b0;
                state <= (phase == P_READ) ? S_RDBS :     // GENERAL5 read: now BOOTSTS
                         (phase == P_RDBS) ? S_DECIDE : S_IDLE;
            end
            else if (seq_rd) begin
                // UG380 register read (Table 6-1, 6-3): deassert CE for a cycle
                // while switching to read, then read with CE Low. On the board
                // BUSY is High from the switch on and goes Low for exactly one
                // cycle, with the word on O (then High again); the cycle it
                // lands on varies (3rd or 4th read cycle seen). So the word is
                // taken on the first BUSY-Low cycle after BUSY was seen High.
                // A read that never completes counts as FFFF, which keeps
                // recovery in place (GENERAL5 >= MAX_TRIES, BOOTSTS failed).
                // CE is deasserted again before writing resumes.
                // rd_wait 0: switch; 1..: read cycles; RD_LEN: give up.
                if (rd_wait == 5'd0) begin
                    icap_ce_n    <= 1'b1;
                    icap_write_n <= 1'b1;
                    rd_wait      <= 5'd1;
                    rd_got       <= 1'b0;
                    rd_hi        <= 1'b0;
                end
                else if (rd_wait == RD_LEN) begin
                    if (!rd_got) begin                    // no word: fail safe
                        if (phase == P_RDBS) bootsts_val <= 16'hFFFF;
                        else                 g5_val      <= 16'hFFFF;
                        n_timeout <= n_timeout + 1'b1;
                    end
                    rd_wait      <= 5'd0;
                    icap_ce_n    <= 1'b1;                 // deassert before writing again
                    icap_write_n <= 1'b0;
                    sidx         <= sidx + 1'b1;
                    resume       <= 1'b1;                 // re-assert CE before the next word
                end
                else begin
                    if (icap_busy) rd_hi <= 1'b1;
                    if (rd_hi && icap_busy == 1'b0 && !rd_got) begin
                        if (phase == P_RDBS) bootsts_val <= icap_swap(icap_o);  // un-swap
                        else                 g5_val      <= icap_swap(icap_o);  // SelectMAP order
                        if (phase == P_RDBS) bs_at <= rd_wait; else g5_at <= rd_wait;
                        rd_got <= 1'b1;
                    end
                    icap_ce_n    <= 1'b0;                 // read cycle
                    icap_write_n <= 1'b1;
                    rd_wait      <= rd_wait + 1'b1;
                end
            end
            else if (resume) begin
                // CE was High for the cycle after a read: bring it Low with the
                // next word presented; that word is written on the next edge.
                icap_ce_n    <= 1'b0;
                icap_write_n <= 1'b0;
                resume       <= 1'b0;
            end
            else begin
                icap_write_n <= 1'b0;                     // write word
                sidx         <= sidx + 1'b1;
            end
        end
        S_RDBS: start_phase(P_RDBS);
        // -------- after READ + RDBS: stay in recovery or jump to update --------
        S_DECIDE: begin
            if (!pv_sync) begin
                state <= S_DECIDE;          // wait for the update-slot probe
            end
            else if (!po_sync || g5_val >= MAX_TRIES || bootsts_failed) begin
                state <= S_IDLE;            // no bitstream in the slot / attempt already
                                            // made / sentinel / fallback: stay
                why   <= !po_sync ? 3'd2 : (g5_val >= MAX_TRIES) ? 3'd3 : 3'd4;
            end
            else begin
                why    <= 3'd1;
                seq_g5 <= g5_val + 16'h0001;   // record the attempt
                seq_mb <= UPDATE_ADDR;
                start_phase(P_IPROG);          // ...and boot the update slot
            end
        end
        // -------- accelerator running: handle a software reboot --------
        S_IDLE: begin
            busy <= 1'b0;
            if (req_sync) begin
                if (slot) begin                // -> update: an attempt in flight; the
                    seq_g5 <= 16'h0001;        // update image clears it when it runs, so
                    seq_mb <= UPDATE_ADDR;     // a failure falls back to a recovery that stays
                end
                else begin                     // -> recovery (force stay)
                    seq_g5 <= STAY_SENTINEL;
                    seq_mb <= RECOVERY_ADDR;
                end
                start_phase(P_IPROG);
            end
        end
        default: state <= S_IDLE;
        endcase
    end

    // dbg layout (bit 0 first out of USER1):
    //   [15:0]  0xB007       [18:16] state  [19] pv_sync  [20] po_sync
    //   [21] bootsts_failed  [24:22] why    [28:25] n_timeout  [30:29] phase  [31] IS_RECOVERY
    //   [47:32] g5_val  [63:48] bootsts_val  [68:64] g5_at  [73:69] bs_at
    assign dbg = { 6'h0, bs_at, g5_at,
                   bootsts_val, g5_val,
                   IS_RECOVERY[0], phase, n_timeout, why, bootsts_failed, po_sync, pv_sync, state,
                   16'hB007 };

endmodule

`default_nettype wire
