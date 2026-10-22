// Boot-manager scenarios for rtl/icap_reboot.v against the ICAP model.
//   ./obj_dir_icap/icap_test +g5=<hex> +bootsts=<hex> [reboot=0|1]
//   DUMP_DBG=1 also prints the dbg (JTAG USER1) bus as hex, MSB first.
// Prints one line of results; build_icap_test.sh runs the scenario table.
// Copyright (c) 2026 Interim Computer Museum.  SPDX-License-Identifier: MIT
#include "Vicap_tb.h"
#include "verilated.h"
#include <cstdio>
#include <cstring>
#include <cstdlib>

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    int reboot = -1, slot = 1, probe_delay = 0;
    for (int i = 1; i < argc; i++) {
        if (!strncmp(argv[i], "reboot=", 7)) reboot = argv[i][7] - '0';
        if (!strncmp(argv[i], "slot=", 5)) slot = argv[i][5] - '0';      // probe result
        if (!strncmp(argv[i], "probe_delay=", 12)) probe_delay = atoi(argv[i] + 12);
    }
    Vicap_tb *t = new Vicap_tb;
    auto tick = [&](int n) { for (int i = 0; i < n; i++) { t->clk = 0; t->eval(); t->clk = 1; t->eval(); } };
    t->reset = 1; t->reboot_req = 0; t->slot = 0; t->slot_ok = 0; t->slot_ok_valid = 0;
    tick(200);
    t->reset = 0;
    tick(probe_delay);                             // probe still running
    t->slot_ok = slot; t->slot_ok_valid = 1;
    tick(20000);                                   // power-up decision
    if (reboot >= 0) {                             // then a software reboot request
        unsigned before = t->iprog_count;
        t->slot = reboot; t->reboot_req = 1;
        // a real IPROG reconfigures the device; the model doesn't, so stop
        // at the first one rather than let the held request repeat it
        for (int i = 0; i < 20000 && t->iprog_count == before; i++) tick(1);
    }
    printf("iprog=%u g1=%04X g2=%04X g3=%04X g4=%04X g5w=%04X mode=%04X reads(g5=%u bootsts=%u) perr=%u busy=%u early=%u g5now=%04X\n",
           t->iprog_count, t->iprog_g1, t->iprog_g2, t->iprog_g3, t->iprog_g4, t->iprog_g5, t->iprog_mode,
           t->reads_g5, t->reads_bootsts, t->protocol_errors, t->busy, t->early, t->cur_g5);
    if (getenv("DUMP_DBG")) {                      // for tools/bootjtag: bootjtag.py status --hex
        printf("dbg=");
        for (int w = 2; w >= 0; w--) printf(w == 2 ? "%04X" : "%08X", t->dbg[w]);
        printf("\n");
    }
    delete t;
    return 0;
}
