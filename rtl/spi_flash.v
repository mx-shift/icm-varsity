//======================================================================
// spi_flash.v -- byte-level SPI master for the config flash (W25Q128JV).
//
// Backs the DOWNLOAD MICROCODE feature: lets software erase/program/read the
// SPI configuration flash at run time, so the update slot (0x400000) can be
// rewritten in the field (and deliberately corrupted, to test the MultiBoot
// fallback). See docs/multiboot.md.
//
// On Spartan-6 the config flash pins are DUAL-PURPOSE: after configuration
// CCLK, CSO_B, MOSI and DIN become ordinary user I/O (UG380: "CCLK ... after
// configuration, it is a user pin unless PERSIST is used"). So the engine
// bit-bangs all four directly -- no STARTUP_SPARTAN6 (which has no USRCCLKO on
// Spartan-6 anyway). The board wires the flash to these pins for boot:
//     CCLK (P70) -> flash CLK    CSO_B (P38) -> flash CS#
//     MOSI (P64) -> flash DI     DIN  (P65) <- flash DO
//
// Interface is a raw 8-bit shifter so software can build any flash command
// (WREN 06, sector-erase 20, page-program 02, read 03, status 05, ...):
//   - cs_set_wr / cs_val  : drive CS# (software frames each transaction)
//   - xfer_wr / tx_data   : shift one byte out (MOSI) and one in (MISO)
//   - rx_data / busy      : the shifted-in byte / engine-busy
// SPI mode 0 (CPOL=0, CPHA=0), MSB first. SCK = core / 32 (~3.4 MHz), well
// within the flash and the dual-purpose-pin slew.
//
// Copyright (c) 2026 Interim Computer Museum.  SPDX-License-Identifier: MIT
//======================================================================

`default_nettype none

module spi_flash #(
    parameter HALF = 5'd15        // SCK half-period in core clocks - 1 (16 -> /32)
) (
    input  wire       clk,        // core clock
    input  wire       reset,      // active high
    input  wire       cs_set_wr,  // strobe: cs_n <= cs_val
    input  wire       cs_val,     // 0 = assert (select), 1 = deassert
    input  wire       xfer_wr,    // strobe: start an 8-bit transfer of tx_data
    input  wire [7:0] tx_data,
    output reg  [7:0] rx_data,    // last byte shifted in
    output reg        busy,
    // SPI flash pins (dual-purpose config pins, post-config user I/O)
    output reg        spi_sck,
    output reg        spi_cs_n,
    output reg        spi_mosi,
    input  wire       spi_miso
);
    reg  [4:0] divcnt;
    reg        phase;     // 0 = SCK-low half, 1 = SCK-high half
    reg  [2:0] bitcnt;
    reg  [7:0] shreg;
    reg        miso_s;

    always @(posedge clk) begin
        if (reset) begin
            spi_cs_n <= 1'b1;
            spi_sck  <= 1'b0;
            spi_mosi <= 1'b0;
            busy     <= 1'b0;
            rx_data  <= 8'h00;
            divcnt   <= 5'd0;
            phase    <= 1'b0;
            bitcnt   <= 3'd0;
        end
        else begin
            if (cs_set_wr) spi_cs_n <= cs_val;

            if (!busy) begin
                spi_sck <= 1'b0;
                if (xfer_wr) begin
                    busy     <= 1'b1;
                    shreg    <= tx_data;
                    spi_mosi <= tx_data[7];   // first (MSB) bit, set while SCK low
                    bitcnt   <= 3'd0;
                    phase    <= 1'b0;
                    divcnt   <= 5'd0;
                end
            end
            else begin
                if (divcnt == HALF) begin
                    divcnt <= 5'd0;
                    if (phase == 1'b0) begin
                        // end of low half -> SCK rising edge: sample MISO
                        spi_sck <= 1'b1;
                        phase   <= 1'b1;
                        miso_s  <= spi_miso;
                    end
                    else begin
                        // end of high half -> SCK falling edge: shift, advance
                        spi_sck  <= 1'b0;
                        phase    <= 1'b0;
                        shreg    <= { shreg[6:0], miso_s };
                        spi_mosi <= shreg[6];            // next bit out
                        if (bitcnt == 3'd7) begin
                            busy    <= 1'b0;
                            rx_data <= { shreg[6:0], miso_s };
                        end
                        else bitcnt <= bitcnt + 1'b1;
                    end
                end
                else divcnt <= divcnt + 1'b1;
            end
        end
    end

endmodule

`default_nettype wire
