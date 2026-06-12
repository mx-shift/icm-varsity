// ./obj_dir_probe/probe_test [+slot_sync=1] [+slot_sync_at=<hex>]
#include "Vprobe_tb.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    Vprobe_tb *t = new Vprobe_tb;
    auto tick = [&] { t->clk = 0; t->eval(); t->clk = 1; t->eval(); };
    t->reset = 1; for (int i = 0; i < 10; i++) tick();
    t->reset = 0;
    long n = 0;
    while (!t->done && n < 2000000) { tick(); n++; }
    for (int i = 0; i < 100; i++) tick();
    printf("done=%d ok=%d cs_n=%d tries=%d after %ld clocks; first bytes per attempt:",
           t->done, t->ok, t->cs_n_out, t->tries, n);
    auto byte = [&](int bit) { return (t->seen[bit / 32] >> (bit % 32)) & 0xFF; };
    for (int a = 0; a < 3; a++) {               // attempt a: data bytes 0, 5, 10, 15
        int base = a == 0 ? 32 : 32 + a * 128;   // attempt 1 logs the command phase too
        printf(" [");
        for (int k = 0; k < 16; k += 5) printf("%02X", byte(base + k * 8));
        printf("]");
    }
    unsigned long long dg = t->diag;               // 49 bits: a QData
    printf(" diag sr=%02X/%02X/%02X id=%02X%02X%02X idle=%d",
           (int)(dg & 0xFF), (int)(dg >> 8 & 0xFF), (int)(dg >> 16 & 0xFF),
           (int)(dg >> 24 & 0xFF), (int)(dg >> 32 & 0xFF), (int)(dg >> 40 & 0xFF), (int)(dg >> 48 & 1));
    printf("\n");
    delete t;
    return 0;
}
