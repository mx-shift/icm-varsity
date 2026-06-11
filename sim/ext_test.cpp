// VARSITY's ext_begin()/ext_end() byte sequence on the core (tools/varsity/varsity.c):
//   ./obj_dir_ext/ext_test <initial feature byte, hex>
// Loads a program that:
//   1) plain-loads the initial feature byte through the 0xFFFF0 snoop,
//   2) runs VARSITY's prefix_on() probe (0F 32 F8 with CS pushed: RDMSR when
//      the prefix is on, POP CS when it is off) -> [0100],
//   3) if the prefix was off: OR-mode write 0x84 (prefix bit only), probe -> [0102],
//   4) RDMSR -> [0104] (the byte ext_begin() saves; prefix bit cleared again
//      below if it was off),
//   5) WRMSR the saved byte back (ext_end()), probe -> [0106] (FFFF = prefix off),
//   6) OR-mode write 0x84 and RDMSR -> [0108]: the fast bits after the round trip.
// Checks the fast bits and the prefix state end as they started.
//
// SPDX-License-Identifier: MIT  (c) 2026 Interim Computer Museum

#include "Vtb_top.h"
#include "verilated.h"
#include "svdpi.h"
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <vector>

extern "C" void ram_write(int addr, char data);          // DPI exports from tb_top
extern "C" unsigned char ram_read(int addr);

static std::vector<uint8_t> p;
static void b(std::initializer_list<int> v) { for (int x : v) p.push_back((uint8_t) x); }
static void probe(void) {                                 // varsity.c prefix_on()
    b({0x57, 0x89, 0xE7, 0xB8, 0xFF, 0xFF, 0x89, 0xC2, 0x31, 0xC9,
       0x0E, 0x0F, 0x32, 0xF8, 0x89, 0xFC, 0x5F});
}
static void store(int off) { b({0xA3, off & 0xFF, off >> 8}); }         // mov [off], ax

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    int init = argc > 1 ? (int) strtol(argv[1], 0, 16) : 0;

    Vtb_top* dut = new Vtb_top;
    svScope scope = svGetScopeFromName("TOP.tb_top");
    if (!scope) { fprintf(stderr, "no TOP.tb_top scope\n"); return 1; }
    svSetScope(scope);

    dut->reset = 1; dut->halt_cpu = 0; dut->core_clk = 0; dut->clk_8088 = 0;
    for (int i = 0; i < 100; i++) { dut->core_clk = !dut->core_clk; dut->eval(); }
    for (uint32_t a = 0; a < 0x100000; a++) ram_write((int)a, 0x00);

    // Reset vector FFFF:0000 -> far JMP F000:0000
    ram_write(0xFFFF0, (char)0xEA); ram_write(0xFFFF1, 0x00);
    ram_write(0xFFFF2, 0x00); ram_write(0xFFFF3, 0x00); ram_write(0xFFFF4, (char)0xF0);

    b({0xB8, 0x00, 0xF0, 0x8E, 0xD8});                    // mov ax,F000 / mov ds,ax
    b({0xB8, 0x00, 0x90, 0x8E, 0xD0, 0xBC, 0xFE, 0xFF});  // mov ax,9000 / mov ss,ax / mov sp,FFFE
    b({0xB0, init, 0xA2, 0xF0, 0xFF});                    // mov al,init / mov [FFF0],al
    probe(); store(0x100);
    b({0x3D, 0xFF, 0xFF});                                // cmp ax,FFFF
    b({0x75, 0x05});                                      // jne +5 (prefix already on)
    b({0xB0, 0x84, 0xA2, 0xF0, 0xFF});                    // mov al,84 / mov [FFF0],al
    probe(); store(0x102);
    b({0x31, 0xC9, 0x0F, 0x32}); store(0x104);            // xor cx,cx / RDMSR
    b({0x8B, 0x16, 0x00, 0x01});                          // mov dx,[0100]
    b({0x81, 0xFA, 0xFF, 0xFF});                          // cmp dx,FFFF
    b({0x75, 0x03});                                      // jne +3
    b({0x25, 0xFB, 0xFF});                                // and ax,FFFB (prefix was off)
    b({0x31, 0xC9, 0x31, 0xD2, 0x0F, 0x30});              // xor cx,cx / xor dx,dx / WRMSR
    probe(); store(0x106);
    b({0xB0, 0x84, 0xA2, 0xF0, 0xFF});                    // mov al,84 / mov [FFF0],al
    b({0x31, 0xC9, 0x0F, 0x32}); store(0x108);            // RDMSR
    b({0xEB, 0xFE});                                      // jmp $
    if (p.size() >= 0x100) { fprintf(stderr, "program overlaps results\n"); return 1; }
    for (uint32_t i = 0; i < p.size(); i++) ram_write((int)(0xF0000 + i), (char)p[i]);

    dut->reset = 0;
    for (int i = 0; i < 200000; i++) {
        dut->core_clk = 1; dut->eval();
        if ((i & 1) == 0) dut->clk_8088 = !dut->clk_8088;
        dut->core_clk = 0; dut->eval();
    }
    auto rd = [](int off) { return (unsigned)(ram_read(0xF0000 + off) | (ram_read(0xF0000 + off + 1) << 8)); };
    unsigned p1 = rd(0x100), p2 = rd(0x102), saved = rd(0x104), p3 = rd(0x106), after = rd(0x108);
    int was_on = (init & 0x04) != 0;
    printf("init=%02X probe=%04X probe-after-enable=%04X rdmsr=%04X probe-after-restore=%04X fast-after=%04X\n",
           init, p1, p2, saved, p3, after);
    int ok = (was_on ? p1 == (unsigned) init : p1 == 0xFFFF)          // probe tells on from off
          && (saved & 0xFF) == (unsigned)(init | 0x04)                 // fast bits survive the enable
          && (was_on ? p3 == (unsigned) init : p3 == 0xFFFF)          // prefix ends as found
          && (after & 0x03) == (unsigned)(init & 0x03);               // fast bits end as found
    printf("%s\n", ok ? "PASS" : "FAIL");
    delete dut;
    return ok ? 0 : 1;
}
