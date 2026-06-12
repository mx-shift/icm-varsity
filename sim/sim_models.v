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
// spi_flash_model -- a minimal SPI-mode-0 slave standing in for the W25Q128JV
// config flash, so the DOWNLOAD MICROCODE path (WRMSR/RDMSR indices 2/3 ->
// spi_flash.v) is exercised end-to-end in cosim. Samples MOSI on SCK rising,
// drives MISO on SCK falling (CPOL=0/CPHA=0, MSB first), resetting per CS#.
// Recognizes JEDEC ID (0x9F -> EF 40 18) and read-status (0x05 -> 0x00); all
// other commands shift out 0xFF. Sim-only -- never synthesized.
// ---------------------------------------------------------------------------
module spi_flash_model (
  input  wire sck,
  input  wire cs_n,
  input  wire mosi,
  output wire miso
);
  reg  [7:0]  rx_shift = 8'h00;
  reg  [7:0]  tx_shift = 8'hFF;
  reg  [2:0]  bitcnt   = 3'd0;   // input-side bit position
  reg  [2:0]  tbit     = 3'd0;   // output-side bit position
  reg  [31:0] obytecnt = 32'd0;  // response bytes shifted out so far
  reg  [7:0]  cmd      = 8'h00;
  reg  [7:0]  inbytes  = 8'd0;   // bytes received after the command
  reg  [23:0] raddr    = 24'd0;  // READ (03) address

  // READ (03) contents: erased (FF) everywhere, except that +slot_sync=1 puts
  // the start of a bitstream (16 dummy FF, then AA 99 55 66, then data) at
  // the update slot 0x400000, and +slot_sync_at=<hex> moves the sync word.
  // +read_fail=<n>: the first n READ transactions return 00 (seen on the
  // board: the probe's first read after configuration came back as zeros).
  integer slot_sync = 0, sync_at = 16, read_fail = 0, n_reads = 0;
  initial begin
    if ($value$plusargs("slot_sync=%d", slot_sync)) ;
    if ($value$plusargs("slot_sync_at=%h", sync_at)) ;
    if ($value$plusargs("read_fail=%d", read_fail)) ;
  end
  function [7:0] mem_byte;
    input [23:0] a;
    integer off;
    begin
      off = a - 24'h400000;
      if (slot_sync != 0 && a >= 24'h400000 && off >= sync_at && off < sync_at + 4)
        case (off - sync_at)
          0: mem_byte = 8'hAA;  1: mem_byte = 8'h99;
          2: mem_byte = 8'h55;  default: mem_byte = 8'h66;
        endcase
      else if (slot_sync != 0 && a >= 24'h400000 && off >= sync_at + 4 && off < 4096)
        mem_byte = off[7:0] ^ 8'h3C;                 // some non-FF "configuration data"
      else
        mem_byte = 8'hFF;
    end
  endfunction

  assign miso = cs_n ? 1'b1 : tx_shift[7];

  function [7:0] resp_byte;
    input [31:0] done;   // response bytes already produced (0 = first)
    input [7:0]  c;
    begin
      if (c == 8'h9F) begin
        case (done)
          32'd0:   resp_byte = 8'hEF;  // Winbond manufacturer
          32'd1:   resp_byte = 8'h40;  // memory type
          32'd2:   resp_byte = 8'h18;  // capacity (128 Mbit)
          default: resp_byte = 8'h00;
        endcase
      end else if (c == 8'h05) begin
        resp_byte = 8'h00;             // status: WIP=0, WEL=0
      end else if (c == 8'h03) begin
        resp_byte = (done < 32'd3) ? 8'hFF :
                    (n_reads <= read_fail) ? 8'h00 : mem_byte(raddr + done[23:0] - 24'd3);
      end else begin
        resp_byte = 8'hFF;
      end
    end
  endfunction

  // Input side: sample MOSI on SCK rising; latch the command byte; reset per CS#.
  always @(posedge sck or posedge cs_n) begin
    if (cs_n) begin
      bitcnt   <= 3'd0;
      cmd      <= 8'h00;
      rx_shift <= 8'h00;
      inbytes  <= 8'd0;
    end else begin
      rx_shift <= {rx_shift[6:0], mosi};
      if (bitcnt == 3'd7) begin
        bitcnt <= 3'd0;
        if (cmd == 8'h00) begin                          // first byte = command
          cmd <= {rx_shift[6:0], mosi};
          if ({rx_shift[6:0], mosi} == 8'h03) n_reads <= n_reads + 1;
        end
        else begin
          if (inbytes < 8'd3) raddr <= {raddr[15:0], rx_shift[6:0], mosi};
          if (inbytes != 8'hFF) inbytes <= inbytes + 8'd1;
        end
      end else
        bitcnt <= bitcnt + 1'b1;
    end
  end

  // Output side: shift MISO on SCK falling; load the next response byte at each
  // byte boundary; reset per CS#.
  always @(negedge sck or posedge cs_n) begin
    if (cs_n) begin
      tx_shift <= 8'hFF;
      tbit     <= 3'd0;
      obytecnt <= 32'd0;
    end else begin
      if (tbit == 3'd7) begin
        tx_shift <= resp_byte(obytecnt, cmd);
        obytecnt <= obytecnt + 1'b1;
        tbit     <= 3'd0;
      end else begin
        tx_shift <= {tx_shift[6:0], 1'b1};
        tbit     <= tbit + 1'b1;
      end
    end
  end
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
