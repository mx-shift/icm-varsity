// Standalone CPUID (0F A2) test driver for the ICM Varsity.
//
// The 8088 single-step suite can't exercise CPUID (it isn't an 8088
// instruction), so this loads a tiny program that:
//   1) enables the extension prefix (writes 0x04 to physical 0xFFFF0,
//      which the BIU snoops into feature_reg[2]),
//   2) runs CPUID with AX = leaf,
//   3) spins (JMP $),
// then reads back AX:BX:CX:DX from the EU debug signals.
//
//   ./obj_dir_cpuid/cpuid_test <leaf>     (leaf default 0)
//
// SPDX-License-Identifier: MIT  (c) 2026 Interim Computer Museum

#include "Vtb_top.h"
#include "verilated.h"
#include "svdpi.h"
#include <cstdio>
#include <cstdint>
#include <cstdlib>

extern "C" void ram_write(int addr, char data);   // DPI export from tb_top

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    uint16_t leaf = (argc >= 2) ? (uint16_t)strtol(argv[1], nullptr, 0) : 0;

    Vtb_top* dut = new Vtb_top;
    svScope scope = svGetScopeFromName("TOP.tb_top");
    if (!scope) { fprintf(stderr, "no TOP.tb_top scope\n"); return 1; }
    svSetScope(scope);

    // Hold the CPU in reset and prime the clocks.
    dut->reset = 1; dut->halt_cpu = 0; dut->core_clk = 0; dut->clk_8088 = 0;
    for (int i = 0; i < 100; i++) { dut->core_clk = !dut->core_clk; dut->eval(); }

    // Clear RAM.
    for (uint32_t a = 0; a < 0x100000; a++) ram_write((int)a, 0x00);

    // Reset vector FFFF:0000 -> far JMP F000:0000  (EA 00 00 00 F0)
    ram_write(0xFFFF0, (char)0xEA); ram_write(0xFFFF1, 0x00);
    ram_write(0xFFFF2, 0x00); ram_write(0xFFFF3, 0x00); ram_write(0xFFFF4, (char)0xF0);

    // Program at F000:0000 (physical 0xF0000):
    //   mov ax,F000 / mov ds,ax / mov al,4 / mov [FFF0],al  (enable prefix)
    //   mov ax,leaf / CPUID (0F A2) / jmp $
    uint8_t prog[] = {
        0xB8, 0x00, 0xF0,                                   // mov ax, F000h
        0x8E, 0xD8,                                         // mov ds, ax
        0xB0, 0x04,                                         // mov al, 04h
        0xA2, 0xF0, 0xFF,                                   // mov [0FFF0h], al
        0xB8, (uint8_t)(leaf & 0xFF), (uint8_t)(leaf >> 8), // mov ax, leaf
        0x0F, 0xA2,                                         // CPUID
        0xEB, 0xFE                                          // jmp $
    };
    for (uint32_t i = 0; i < sizeof(prog); i++) ram_write((int)(0xF0000 + i), (char)prog[i]);

    // Release reset and clock the program through (fixed budget; the JMP $
    // loop preserves AX:BX:CX:DX once CPUID has run).
    dut->reset = 0;
    for (int i = 0; i < 120000; i++) {
        dut->core_clk = 1; dut->eval();
        if ((i & 1) == 0) dut->clk_8088 = !dut->clk_8088;
        dut->core_clk = 0; dut->eval();
    }

    printf("CPUID leaf 0x%04X -> AX=%04X BX=%04X CX=%04X DX=%04X\n",
           leaf, dut->dbg_ax, dut->dbg_bx, dut->dbg_cx, dut->dbg_dx);

    // Decode the AX:BX:CX:DX bytes as ASCII (vendor / string leaves).  Leaf 0
    // is special (AX = max leaf), so show only BX:CX:DX there.
    uint16_t r[4] = { dut->dbg_ax, dut->dbg_bx, dut->dbg_cx, dut->dbg_dx };
    int start = (leaf == 0) ? 1 : 0;
    printf("   ascii = \"");
    for (int k = start; k < 4; k++) {
        int lo = r[k] & 0xFF, hi = (r[k] >> 8) & 0xFF;
        if (lo) putchar(lo);
        if (hi) putchar(hi);
    }
    printf("\"\n");

    delete dut;
    return 0;
}
