// Standalone RDMSR (0F 32) / WRMSR (0F 30) test driver for the ICM Varsity.
//
// Exercises the feature-register MSR read/write path that gives software a
// read-modify-write handle on feature_reg (instead of the write-only 0xFFFF0
// snoop).  Loads a tiny program that:
//   1) enables the extension prefix by snoop-writing 0x04 to physical 0xFFFF0,
//   2) RDMSR(CX=0) -> stores the feature byte (expect 0x04) at F000:0110,
//   3) WRMSR(CX=0, AX=0x06) -> rewrites the feature register,
//   4) RDMSR(CX=0) -> stores it again (expect 0x06) at F000:0112,
//   5) snoop-writes 0x81 (bit 7: OR mode) -> RDMSR, stores it (expect 0x07:
//      fast clock ORed in, prefix and fast SRAM kept) at F000:0114,
//   6) snoop-writes 0x04 (plain load) -> RDMSR, stores it (expect 0x04) at
//      F000:0116,
//   7) with CX=0x00FF (no MSR there): WRMSR(AX=0), which must be ignored, then
//      RDMSR with DX:AX preset to 5A5A:A5A5, storing AX at F000:0118 and DX at
//      F000:011A (expect 0 and 0),
//   8) RDMSR(CX=0) -> stores it (expect 0x04: the ignored write kept the
//      prefix on) at F000:011C,
//   9) spins (JMP $),
// then reads the stored words back via the ram_read DPI and checks them.
//
//   ./obj_dir_msr/msr_test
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

    // Program at F000:0000.  DS = F000 throughout, so the results at [0110]..
    // [011C] land at physical 0xF0110.. (clear of the program).
    uint8_t prog[] = {
        0xB8, 0x00, 0xF0,             // mov ax, F000h
        0x8E, 0xD8,                   // mov ds, ax
        0xB0, 0x04,                   // mov al, 04h         ; ext-prefix bit
        0xA2, 0xF0, 0xFF,             // mov [0FFF0h], al     ; snoop -> feature=0x04
        0x31, 0xC9,                   // xor cx, cx           ; MSR index 0
        0x0F, 0x32,                   // RDMSR                ; AX = feature (0x04)
        0xA3, 0x10, 0x01,             // mov [0110h], ax      ; save first read
        0xB8, 0x06, 0x00,             // mov ax, 0006h        ; new feature value
        0x0F, 0x30,                   // WRMSR                ; feature = 0x06
        0x0F, 0x32,                   // RDMSR                ; AX = feature (0x06)
        0xA3, 0x12, 0x01,             // mov [0112h], ax      ; save second read
        0xB0, 0x81,                   // mov al, 81h          ; OR mode: + fast clock
        0xA2, 0xF0, 0xFF,             // mov [0FFF0h], al     ; snoop -> feature=0x07
        0x0F, 0x32,                   // RDMSR                ; AX = feature (0x07)
        0xA3, 0x14, 0x01,             // mov [0114h], ax
        0xB0, 0x04,                   // mov al, 04h          ; plain load
        0xA2, 0xF0, 0xFF,             // mov [0FFF0h], al     ; snoop -> feature=0x04
        0x0F, 0x32,                   // RDMSR                ; AX = feature (0x04)
        0xA3, 0x16, 0x01,             // mov [0116h], ax
        0xB9, 0xFF, 0x00,             // mov cx, 00FFh        ; no MSR at this index
        0x31, 0xC0,                   // xor ax, ax
        0x0F, 0x30,                   // WRMSR                ; ignored
        0xBA, 0x5A, 0x5A,             // mov dx, 5A5Ah
        0xB8, 0xA5, 0xA5,             // mov ax, 0A5A5h
        0x0F, 0x32,                   // RDMSR                ; DX:AX = 0
        0xA3, 0x18, 0x01,             // mov [0118h], ax
        0x89, 0x16, 0x1A, 0x01,       // mov [011Ah], dx
        0x31, 0xC9,                   // xor cx, cx           ; MSR index 0
        0x0F, 0x32,                   // RDMSR                ; AX = feature (0x04)
        0xA3, 0x1C, 0x01,             // mov [011Ch], ax
        0xEB, 0xFE                    // jmp $
    };
    for (uint32_t i = 0; i < sizeof(prog); i++) ram_write((int)(0xF0000 + i), (char)prog[i]);

    dut->reset = 0;
    for (int i = 0; i < 120000; i++) {
        dut->core_clk = 1; dut->eval();
        if ((i & 1) == 0) dut->clk_8088 = !dut->clk_8088;
        dut->core_clk = 0; dut->eval();
    }

    uint16_t first  = (uint16_t)(ram_read(0xF0110) | (ram_read(0xF0111) << 8));
    uint16_t second = (uint16_t)(ram_read(0xF0112) | (ram_read(0xF0113) << 8));
    uint16_t third  = (uint16_t)(ram_read(0xF0114) | (ram_read(0xF0115) << 8));
    uint16_t fourth = (uint16_t)(ram_read(0xF0116) | (ram_read(0xF0117) << 8));
    uint16_t un_ax  = (uint16_t)(ram_read(0xF0118) | (ram_read(0xF0119) << 8));
    uint16_t un_dx  = (uint16_t)(ram_read(0xF011A) | (ram_read(0xF011B) << 8));
    uint16_t fifth  = (uint16_t)(ram_read(0xF011C) | (ram_read(0xF011D) << 8));

    printf("RDMSR after enable (expect 0x0004): AX=0x%04X\n", first);
    printf("RDMSR after WRMSR  (expect 0x0006): AX=0x%04X\n", second);
    printf("RDMSR after 0x81 OR-mode snoop (expect 0x0007): AX=0x%04X\n", third);
    printf("RDMSR after 0x04 plain snoop   (expect 0x0004): AX=0x%04X\n", fourth);
    printf("RDMSR CX=00FF (expect 0000:0000): DX:AX=%04X:%04X\n", un_dx, un_ax);
    printf("RDMSR after WRMSR CX=00FF (expect 0x0004): AX=0x%04X\n", fifth);

    int ok = (first == 0x0004) && (second == 0x0006) && (third == 0x0007) && (fourth == 0x0004)
          && (un_ax == 0) && (un_dx == 0) && (fifth == 0x0004);
    printf("%s\n", ok ? "PASS: feature-register RDMSR/WRMSR RMW and index dispatch work"
                      : "FAIL: MSR read/write path mismatch");

    delete dut;
    return ok ? 0 : 1;
}
