// Testbench top for rtl/icap_reboot.v with the behavioural ICAP model
// (icap_models.v). IS_REC selects the recovery or update build.
// Copyright (c) 2026 Interim Computer Museum.  SPDX-License-Identifier: MIT
module icap_tb #(parameter IS_REC = 1) (
    input  wire        clk,
    input  wire        reset,
    input  wire        reboot_req,
    input  wire        slot,
    input  wire        slot_ok,
    input  wire        slot_ok_valid,
    output wire        busy,
    output wire [7:0]  iprog_count,
    output wire [15:0] iprog_g1, iprog_g2, iprog_g3, iprog_g4, iprog_g5, iprog_mode,
    output wire [7:0]  reads_g5, reads_bootsts, protocol_errors,
    output wire [15:0] cur_g5,
    output wire [79:0] dbg,
    output reg  [15:0] early      // ICAP cycles with CE Low before the probe result
);
    initial early = 0;
    always @(posedge clk) if (!reset && !slot_ok_valid && !dut.icap_ce_n && early != 16'hFFFF) early <= early + 1;
    icap_reboot #(.IS_RECOVERY(IS_REC)) dut (
        .clk_in(clk), .reset(reset), .reboot_req(reboot_req), .slot(slot),
        .slot_ok(slot_ok), .slot_ok_valid(slot_ok_valid), .busy(busy), .dbg(dbg));
    assign iprog_count     = dut.icap_inst.iprog_count;
    assign iprog_g1        = dut.icap_inst.iprog_g1;
    assign iprog_g2        = dut.icap_inst.iprog_g2;
    assign iprog_g3        = dut.icap_inst.iprog_g3;
    assign iprog_g4        = dut.icap_inst.iprog_g4;
    assign iprog_g5        = dut.icap_inst.iprog_g5;
    assign iprog_mode      = dut.icap_inst.iprog_mode;
    assign reads_g5        = dut.icap_inst.reads_g5;
    assign reads_bootsts   = dut.icap_inst.reads_bootsts;
    assign protocol_errors = dut.icap_inst.protocol_errors;
    assign cur_g5          = dut.icap_inst.general[5];
endmodule
