//======================================================================
// jtag_dbg.v -- read-only diagnostics over JTAG (USER1, IR 0x02).
//
// A BSCAN_SPARTAN6 data register: Capture-DR snapshots `data`, Shift-DR shifts
// it out on TDO, bit 0 first. Lets a JTAG host on the bench see the boot
// manager's power-up decision on a board that has no PCjr.
//
// `data` comes from the core clock domain; it is only read once it has
// settled (after the power-up decision), so a plain Capture-DR sample is fine.
// TCK goes through a BUFG: on local routing the skew across a long shift
// chain (8 ns in PAR) breaks hold, and bits drop or repeat on the way out.
//
// Copyright (c) 2026 Interim Computer Museum.  SPDX-License-Identifier: MIT
//======================================================================

`default_nettype none

module jtag_dbg #(
    parameter W = 704
) (
    input wire [W-1:0] data
);
    wire tck_raw, tck, sel, capture, shift, tdi;
    reg  [W-1:0] sr;

    BSCAN_SPARTAN6 #(.JTAG_CHAIN(1)) bscan (
        .CAPTURE(capture), .DRCK(), .RESET(), .RUNTEST(), .SEL(sel), .SHIFT(shift),
        .TCK(tck_raw), .TDI(tdi), .TMS(), .UPDATE(), .TDO(sr[0])
    );

    BUFG tck_buf (.I(tck_raw), .O(tck));

    always @(posedge tck)
        if (sel && capture)     sr <= data;
        else if (sel && shift)  sr <= { tdi, sr[W-1:1] };
endmodule

`default_nettype wire
