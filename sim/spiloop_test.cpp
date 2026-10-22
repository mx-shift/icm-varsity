// VARSITY's machine-code SPI block loops (tools/varsity/varsity.c,
// flash_tx_block / flash_rx_cmp) on the core, against the flash model:
//   ./obj_dir_spiloop/spiloop_test +slot_sync=1
// Loads a program that, with the extension prefix on:
//   1) JEDEC ID: CS#, TX loop sends {9F}, RX-compare loop against {EF 40 18}
//      -> BX/AX/SI stored at [0300] (expect BX = 0: all matched), CS# off,
//   2) READ:  CS#, TX loop sends {03 40 00 10}, RX-compare against {AA 99 55 66}
//      (the model's sync word at 0x400010) -> [0310] (expect BX = 0), CS# off,
//   3) mismatch: JEDEC again against {EF 41 18} -> [0320] (expect BX = 2 left,
//      AL = 40: stopped at the second byte, with the byte that was read), CS# off,
// then spins.  The loops rely on WRMSR/RDMSR leaving CX alone.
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

// the loops, byte for byte as in varsity.c
static const int TX_LOOP[] = {           // DS:SI = bytes, BX = count (> 0)
    0xAC,                   // lodsb
    0x32, 0xE4,             // xor ah,ah
    0x31, 0xD2,             // xor dx,dx
    0xB9, 0x03, 0x00,       // mov cx,3
    0x0F, 0x30,             // WRMSR: shift AL
    0x0F, 0x32,             // poll: RDMSR
    0xF6, 0xC4, 0x80,       // test ah,80h
    0x75, 0xF9,             // jnz poll
    0x4B,                   // dec bx
    0x75, 0xEC              // jnz top
};
static const int RX_LOOP[] = {           // DS:SI = expected, BX = count (> 0)
    0x31, 0xC0,             // xor ax,ax
    0x31, 0xD2,             // xor dx,dx
    0xB9, 0x03, 0x00,       // mov cx,3
    0x0F, 0x30,             // WRMSR: shift 00
    0x0F, 0x32,             // poll: RDMSR
    0xF6, 0xC4, 0x80,       // test ah,80h
    0x75, 0xF9,             // jnz poll
    0x3A, 0x04,             // cmp al,[si]
    0x75, 0x04,             // jne done
    0x46,                   // inc si
    0x4B,                   // dec bx
    0x75, 0xE8              // jnz top
};                          // done: BX = bytes left (0 = all matched), AL = last read
static void loop(const int *l, size_t n) { for (size_t i = 0; i < n; i++) p.push_back((uint8_t) l[i]); }
static void cs(int v) { b({0xB9, 0x02, 0x00, 0xB8, v, 0x00, 0x31, 0xD2, 0x0F, 0x30}); }  // WRMSR(2, v)
static void si_bx(int si, int bx) { b({0xBE, si & 0xFF, si >> 8, 0xBB, bx & 0xFF, bx >> 8}); }
static void results(int off) {                            // [off]=BX [off+2]=AX [off+4]=SI
    b({0x89, 0x1E, off & 0xFF, off >> 8, 0xA3, (off + 2) & 0xFF, (off + 2) >> 8,
       0x89, 0x36, (off + 4) & 0xFF, (off + 4) >> 8});
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vtb_top* dut = new Vtb_top;
    svScope scope = svGetScopeFromName("TOP.tb_top");
    if (!scope) { fprintf(stderr, "no TOP.tb_top scope\n"); return 1; }
    svSetScope(scope);

    dut->reset = 1; dut->halt_cpu = 0; dut->core_clk = 0; dut->clk_8088 = 0;
    for (int i = 0; i < 100; i++) { dut->core_clk = !dut->core_clk; dut->eval(); }
    for (uint32_t a = 0; a < 0x100000; a++) ram_write((int)a, 0x00);
    ram_write(0xFFFF0, (char)0xEA); ram_write(0xFFFF1, 0x00);
    ram_write(0xFFFF2, 0x00); ram_write(0xFFFF3, 0x00); ram_write(0xFFFF4, (char)0xF0);

    // data (DS = F000): [0200] TX JEDEC cmd, [0204] TX READ cmd + address,
    // [0210] JEDEC ID, [0214] sync word, [0218] wrong JEDEC ID
    ram_write(0xF0200, (char)0x9F);
    const uint8_t rd[] = {0x03, 0x40, 0x00, 0x10}, id[] = {0xEF, 0x40, 0x18},
                  sync[] = {0xAA, 0x99, 0x55, 0x66}, bad[] = {0xEF, 0x41, 0x18};
    for (int i = 0; i < 4; i++) ram_write(0xF0204 + i, (char) rd[i]);
    for (int i = 0; i < 3; i++) ram_write(0xF0210 + i, (char) id[i]);
    for (int i = 0; i < 4; i++) ram_write(0xF0214 + i, (char) sync[i]);
    for (int i = 0; i < 3; i++) ram_write(0xF0218 + i, (char) bad[i]);

    b({0xB8, 0x00, 0xF0, 0x8E, 0xD8, 0xFC});               // mov ax,F000 / mov ds,ax / cld
    b({0xB0, 0x04, 0xA2, 0xF0, 0xFF});                     // prefix on
    cs(0); si_bx(0x200, 1); loop(TX_LOOP, sizeof TX_LOOP / sizeof *TX_LOOP);
           si_bx(0x210, 3); loop(RX_LOOP, sizeof RX_LOOP / sizeof *RX_LOOP); results(0x300); cs(1);
    cs(0); si_bx(0x204, 4); loop(TX_LOOP, sizeof TX_LOOP / sizeof *TX_LOOP);
           si_bx(0x214, 4); loop(RX_LOOP, sizeof RX_LOOP / sizeof *RX_LOOP); results(0x310); cs(1);
    cs(0); si_bx(0x200, 1); loop(TX_LOOP, sizeof TX_LOOP / sizeof *TX_LOOP);
           si_bx(0x218, 3); loop(RX_LOOP, sizeof RX_LOOP / sizeof *RX_LOOP); results(0x320); cs(1);
    b({0xEB, 0xFE});
    if (p.size() >= 0x200) { fprintf(stderr, "program overlaps data\n"); return 1; }
    for (uint32_t i = 0; i < p.size(); i++) ram_write((int)(0xF0000 + i), (char)p[i]);

    dut->reset = 0;
    for (int i = 0; i < 3000000; i++) {
        dut->core_clk = 1; dut->eval();
        if ((i & 1) == 0) dut->clk_8088 = !dut->clk_8088;
        dut->core_clk = 0; dut->eval();
    }
    auto rd16 = [](int off) { return (unsigned)(ram_read(0xF0000 + off) | (ram_read(0xF0000 + off + 1) << 8)); };
    struct { const char *name; int off; unsigned bx, al, si; } t[] = {
        { "JEDEC ID matches",           0x300, 0, 0x18, 0x213 },
        { "READ 0x400010 = sync word",  0x310, 0, 0x66, 0x218 },
        { "mismatch stops at byte 2",   0x320, 2, 0x40, 0x219 },
    };
    int ok = 1;
    for (auto &c : t) {
        unsigned bx = rd16(c.off), ax = rd16(c.off + 2), si = rd16(c.off + 4);
        int good = bx == c.bx && (ax & 0xFF) == c.al && si == c.si;
        printf("%s [%s] BX=%04X AX=%04X SI=%04X\n", good ? "ok  " : "FAIL", c.name, bx, ax, si);
        ok &= good;
    }
    delete dut;
    return ok ? 0 : 1;
}
