// slot_probe.v + spi_flash.v against spi_flash_model (sim_models.v).
// Copyright (c) 2026 Interim Computer Museum.  SPDX-License-Identifier: MIT
module probe_tb (input wire clk, input wire reset, output wire done, output wire ok,
                 output wire cs_n_out, output wire [1:0] tries, output wire [415:0] seen,
                 output wire [48:0] diag);
    wire cs_set_wr, cs_val, xfer_wr, busy, sck, cs_n, mosi, miso;
    wire [7:0] tx, rx;
    slot_probe PROBE (.clk(clk), .reset(reset), .cs_set_wr(cs_set_wr), .cs_val(cs_val),
        .xfer_wr(xfer_wr), .tx_data(tx), .rx_data(rx), .busy(busy), .miso(miso), .done(done), .ok(ok),
        .seen(seen), .diag(diag), .tries(tries));
    spi_flash ENGINE (.clk(clk), .reset(reset), .cs_set_wr(cs_set_wr), .cs_val(cs_val),
        .xfer_wr(xfer_wr), .tx_data(tx), .rx_data(rx), .busy(busy),
        .spi_sck(sck), .spi_cs_n(cs_n), .spi_mosi(mosi), .spi_miso(miso));
    spi_flash_model FLASH (.sck(sck), .cs_n(cs_n), .mosi(mosi), .miso(miso));
    assign cs_n_out = cs_n;
endmodule
