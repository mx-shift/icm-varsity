// Standalone DOWNLOAD MICROCODE SPI-flash test driver for the ICM Varsity.
//
// Exercises the WRMSR/RDMSR flash path (indices 2 = CS#, 3 = byte shift /
// status -> spi_flash.v) against the behavioral spi_flash_model in
// sim_models.v.  Loads a program that frames a JEDEC-ID read (command 0x9F)
// and stores the three returned ID bytes:
//   1) enable the extension prefix (snoop-write 0x04 to physical 0xFFFF0),
//   2) WRMSR(CX=2, AX=0) -> assert CS#,
//   3) WRMSR(CX=3, AX=0x9F) -> shift the command byte, poll RDMSR(CX=3) busy,
//   4) three dummy shifts, each polling busy then storing AL (= shifted-in byte)
//      at F000:0010/0011/0012  (expect EF 40 18 = Winbond W25Q128JV),
//   5) WRMSR(CX=2, AX=1) -> deassert CS#, then spin (JMP $),
// then reads the three stored bytes back via ram_read and checks them.
//
//   ./obj_dir_flash/flash_test
//
// SPDX-License-Identifier: MIT  (c) 2026 Interim Computer Museum

#include "Vtb_top.h"
#include "verilated.h"
#include "svdpi.h"
#include <cstdio>
#include <cstdint>
#include <cstdlib>

extern "C" void ram_write(int addr, char data);          // DPI exports from tb_top
extern "C" unsigned char ram_read(int addr);

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);

    Vtb_top* dut = new Vtb_top;
    svScope scope = svGetScopeFromName("TOP.tb_top");
    if (!scope) { fprintf(stderr, "no TOP.tb_top scope\n"); return 1; }
    svSetScope(scope);

    dut->reset = 1; dut->halt_cpu = 0; dut->core_clk = 0; dut->clk_8088 = 0;
    for (int i = 0; i < 100; i++) { dut->core_clk = !dut->core_clk; dut->eval(); }

    for (uint32_t a = 0; a < 0x100000; a++) ram_write((int)a, 0x00);

    // Reset vector FFFF:0000 -> far JMP F000:0000  (EA 00 00 00 F0)
    ram_write(0xFFFF0, (char)0xEA); ram_write(0xFFFF1, 0x00);
    ram_write(0xFFFF2, 0x00); ram_write(0xFFFF3, 0x00); ram_write(0xFFFF4, (char)0xF0);

    // Program at F000:0000.  DS = F000, so [0010..0012] -> physical 0xF0010..2.
    // Each poll block (mov cx,3 / RDMSR / test ah,80h / jnz) is 10 bytes, so the
    // jnz rel8 back to its top is -10 = 0xF6.
    uint8_t prog[] = {
        0xB8, 0x00, 0xF0,             // mov ax, F000h
        0x8E, 0xD8,                   // mov ds, ax
        0xB0, 0x04,                   // mov al, 04h          ; ext-prefix bit
        0xA2, 0xF0, 0xFF,             // mov [0FFF0h], al      ; snoop -> feature=0x04

        // assert CS#
        0xB9, 0x02, 0x00,             // mov cx, 2            ; flash CS index
        0x31, 0xC0,                   // xor ax, ax           ; CS# = 0 (assert)
        0x0F, 0x30,                   // WRMSR                ; CS# asserted

        // shift command 0x9F (JEDEC ID), poll busy
        0xB9, 0x03, 0x00,             // mov cx, 3            ; flash xfer index
        0xB8, 0x9F, 0x00,             // mov ax, 009Fh
        0x0F, 0x30,                   // WRMSR                ; shift 0x9F
        0xB9, 0x03, 0x00,             // poll0: mov cx, 3
        0x0F, 0x32,                   // RDMSR                ; AX = {busy,0,rx}
        0xF6, 0xC4, 0x80,             // test ah, 80h         ; AX[15] = busy
        0x75, 0xF6,                   // jnz poll0

        // dummy shift -> manufacturer byte
        0xB9, 0x03, 0x00,             // mov cx, 3
        0xB8, 0x00, 0x00,             // mov ax, 0
        0x0F, 0x30,                   // WRMSR
        0xB9, 0x03, 0x00,             // poll1: mov cx, 3
        0x0F, 0x32,                   // RDMSR
        0xF6, 0xC4, 0x80,             // test ah, 80h
        0x75, 0xF6,                   // jnz poll1
        0xA2, 0x10, 0x00,             // mov [0010h], al       ; manufacturer (EF)

        // dummy shift -> memory type byte
        0xB9, 0x03, 0x00,             // mov cx, 3
        0xB8, 0x00, 0x00,             // mov ax, 0
        0x0F, 0x30,                   // WRMSR
        0xB9, 0x03, 0x00,             // poll2: mov cx, 3
        0x0F, 0x32,                   // RDMSR
        0xF6, 0xC4, 0x80,             // test ah, 80h
        0x75, 0xF6,                   // jnz poll2
        0xA2, 0x11, 0x00,             // mov [0011h], al       ; memory type (40)

        // dummy shift -> capacity byte
        0xB9, 0x03, 0x00,             // mov cx, 3
        0xB8, 0x00, 0x00,             // mov ax, 0
        0x0F, 0x30,                   // WRMSR
        0xB9, 0x03, 0x00,             // poll3: mov cx, 3
        0x0F, 0x32,                   // RDMSR
        0xF6, 0xC4, 0x80,             // test ah, 80h
        0x75, 0xF6,                   // jnz poll3
        0xA2, 0x12, 0x00,             // mov [0012h], al       ; capacity (18)

        // deassert CS#
        0xB9, 0x02, 0x00,             // mov cx, 2
        0xB8, 0x01, 0x00,             // mov ax, 1            ; CS# = 1 (deassert)
        0x0F, 0x30,                   // WRMSR

        0xEB, 0xFE                    // jmp $
    };
    for (uint32_t i = 0; i < sizeof(prog); i++) ram_write((int)(0xF0000 + i), (char)prog[i]);

    dut->reset = 0;
    for (int i = 0; i < 800000; i++) {
        dut->core_clk = 1; dut->eval();
        if ((i & 1) == 0) dut->clk_8088 = !dut->clk_8088;
        dut->core_clk = 0; dut->eval();
    }

    uint8_t mfr = ram_read(0xF0010);
    uint8_t typ = ram_read(0xF0011);
    uint8_t cap = ram_read(0xF0012);

    printf("JEDEC ID via SPI flash path (expect EF 40 18):\n");
    printf("  manufacturer = 0x%02X\n", mfr);
    printf("  memory type  = 0x%02X\n", typ);
    printf("  capacity     = 0x%02X\n", cap);

    int ok = (mfr == 0xEF) && (typ == 0x40) && (cap == 0x18);
    printf("%s\n", ok ? "PASS: DOWNLOAD MICROCODE SPI flash read works"
                      : "FAIL: SPI flash path mismatch");

    delete dut;
    return ok ? 0 : 1;
}
