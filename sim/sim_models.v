// Behavioral sim models for the ICM Varsity Verilator co-simulation.
//
// These replace the Xilinx CORE Generator IP with simple functional
// equivalents so the design can be verilated on the host without ISE.
// Sim-only -- never synthesized (the real build uses the .xco IP cores).
//
// Copyright (c) 2026 Interim Computer Museum
// SPDX-License-Identifier: MIT

`timescale 1ns/1ps

// ---------------------------------------------------------------------------
// spartan6_pll -- the generated PLL wrapper. The testbench drives one clock,
// so this is a passthrough (functionally identical to running everything at
// the input clock frequency).
// ---------------------------------------------------------------------------
module spartan6_pll (input CLK_IN1, output CLK_OUT1);
  assign CLK_OUT1 = CLK_IN1;
endmodule

// ---------------------------------------------------------------------------
// EU4Kx32 -- the EU microcode ROM (4Kx32, single-port, synchronous read),
// initialized from microcode.mem (ucode_assembler.py assemble --mem ...).
// Functional equivalent of the block-RAM IP instantiated in eu.v.
// ---------------------------------------------------------------------------
module EU4Kx32 (
  input             clka,
  input      [11:0] addra,
  output reg [31:0] douta
);
  reg [31:0] mem [0:4095];
  initial $readmemh("microcode.mem", mem);
  always @(posedge clka) douta <= mem[addra];
endmodule
