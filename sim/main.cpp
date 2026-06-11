// Test harness driver for ICM Varsity against Daniel Balsom's 8088 V2 test suite.
//
// Strategy:
//   1) Reset the CPU. The standard ICM Varsity reset boot loads the prefetch queue
//      from FFFF:0000.
//   2) At FFFF:0000 we place a tiny "loader": a sequence of 8088 instructions
//      that copy the test's initial register values from a fixed RAM block
//      into the actual registers, then far-jumps to the test's CS:IP.
//   3) Right after the test's instruction bytes we place a HALT (0xF4). The
//      CPU executes the test instruction, then HLT, halts.
//   4) After the CPU halts we read its registers via the dbg_* signals,
//      diff against the test's expected final state, and report.
//
// Memory layout for the loader / state-block:
//   FC00:0000 - FC00:007F  loader code (~80 bytes)
//   FC00:0080 - FC00:0089  CS-relative stash (far-ptr + SS + SP + AX)
//   FD00:0000 - FD00:0013  initial register values block accessed via DS=FD00
//                          (FLAGS at +12, ES at +0C, DS at +10, BX/CX/DX/SI/DI/BP at +00..+0A)
//   FFFF:0000              far jump to FC00:0000
//
// AX is loaded LAST from a CS-relative stash (FC00:0088) so it isn't
// clobbered by the segment-register loads that come before.
//
// The loader is built once at startup (not assembled at runtime).

#include "Vtb_top.h"
#include "verilated.h"
#include "svdpi.h"
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>
#include <map>
#include <cstdlib>

// DPI exports from tb_top.sv
extern "C" void ram_write(int addr, char data);
extern "C" char ram_read(int addr);

// ---------------------------------------------------------------------------
// 8088 loader: writes test's initial register values from RAM into registers.
// Layout of FD00:0000 block (little-endian word per slot):
//   00: AX   02: BX   04: CX   06: DX
//   08: SI   0A: DI   0C: BP
//   0E: ES   10: SS   12: DS
//   14: FLAGS
//   16: SP
//   18: IP   1A: CS    (far-jmp target)
// ---------------------------------------------------------------------------
//
// Loader at FC00:0000:
//   We treat FC00 as scratch CS, FD00 as data segment for the load.
//   Load order is: setup ds=FD00 first, then load other regs, FLAGS last
//   (POPF preserves the loaded value, but only after we've set SS:SP).
//   Final far-jmp uses an in-memory operand at FD00:0018.
//
// Assembled bytes (manual assembly):
//   B8 00 FD     mov  ax, 0xFD00       ; ds = FD00
//   8E D8        mov  ds, ax
//   B8 00 FC     mov  ax, 0xFC00       ; ss = FC00, sp = 0xFFF0 for safe popf
//   8E D0        mov  ss, ax
//   BC F0 FF     mov  sp, 0xFFF0
//   FF 36 14 00  push word [0014]      ; push FLAGS
//   9D           popf
//   8B 1E 02 00  mov  bx, [0002]
//   8B 0E 04 00  mov  cx, [0004]
//   8B 16 06 00  mov  dx, [0006]
//   8B 36 08 00  mov  si, [0008]
//   8B 3E 0A 00  mov  di, [000A]
//   8B 2E 0C 00  mov  bp, [000C]
//   A1 00 00     mov  ax, [0000]       ; ax  (do last so we don't clobber loader's ax usage)
//   A1 0E 00     mov  ax, [000E]       ; this loads ax with es-value, then mov es, ax (we just clobber ax temporarily)
//   8E C0        mov  es, ax           ; ax temp = es
//   A1 12 00     mov  ax, [0012]
//   8E D8        mov  ds, ax           ; ds  (after this we lose [xxxx] as FD00 base!)
//   ; (so we re-issue final loads via CS-relative or alternate scheme)
//   ; To handle this cleanly we set DS to FD00, do all loads, then set ES, SS, DS via stored values.
//   ; Implementation below uses a simpler approach: stash [10] (SS) into bx-saved location, etc.
//
// For simplicity, the loader just keeps DS = FD00 throughout the load except
// at the very end. SS:SP and ES are loaded mid-way; we restore them right
// before the far jmp.
//
// Final actual loader bytes (hand-assembled, length below) — see init_loader().

static const std::vector<uint8_t> LOADER = {
  // ds = FD00 (data block segment)
  0xB8, 0x00, 0xFD,        // mov ax, 0xFD00
  0x8E, 0xD8,              // mov ds, ax
  // ss = FC00, sp = FFF0 (scratch stack within loader segment)
  0xB8, 0x00, 0xFC,        // mov ax, 0xFC00
  0x8E, 0xD0,              // mov ss, ax
  0xBC, 0xF0, 0xFF,        // mov sp, 0xFFF0
  // FLAGS via push/popf
  0xFF, 0x36, 0x12, 0x00,  // push word [0012]   ; FLAGS
  0x9D,                    // popf
  // GP registers (DS=FD00 still active)
  0x8B, 0x1E, 0x00, 0x00,  // mov bx, [0000]   ; test.bx
  0x8B, 0x0E, 0x02, 0x00,  // mov cx, [0002]
  0x8B, 0x16, 0x04, 0x00,  // mov dx, [0004]
  0x8B, 0x36, 0x06, 0x00,  // mov si, [0006]
  0x8B, 0x3E, 0x08, 0x00,  // mov di, [0008]
  0x8B, 0x2E, 0x0A, 0x00,  // mov bp, [000A]
  // ES via ax temp
  0xA1, 0x0C, 0x00,        // mov ax, [000C]   ; test.es
  0x8E, 0xC0,              // mov es, ax
  // DS = test.ds (last DS-implicit load)
  0xA1, 0x10, 0x00,        // mov ax, [0010]   ; test.ds
  0x8E, 0xD8,              // mov ds, ax       ; DS now = test.ds
  // From here, all stashed values via CS-override (CS=FC00)
  0x2E, 0xA1, 0x84, 0x00,  // mov ax, cs:[0084] ; test.ss
  0x8E, 0xD0,              // mov ss, ax       ; SS = test.ss (stack switches)
  0x2E, 0xA1, 0x86, 0x00,  // mov ax, cs:[0086] ; test.sp
  0x89, 0xC4,              // mov sp, ax
  0x2E, 0xA1, 0x88, 0x00,  // mov ax, cs:[0088] ; test.ax (LAST)
  0x2E, 0xFF, 0x2E, 0x80, 0x00,  // jmp far cs:[0080]
};
// Total: 3+2+3+2+3+4+1+4+4+4+4+4+4+3+2+3+2+4+2+4+2+4+5 = 77 bytes

constexpr uint32_t LOADER_BASE = 0xFC000;       // FC00:0000
constexpr uint32_t LOADER_FARPTR = 0xFC080;     // FC00:0080
constexpr uint32_t DATABLOCK_BASE = 0xFD000;    // FD00:0000
constexpr uint8_t TRAP_OPCODE_1 = 0xEB;  // jmp rel8
constexpr uint8_t TRAP_OPCODE_2 = 0xFE;  // -2 (jump back to start of this instruction)

struct TestCase {
    std::string name;
    std::vector<uint8_t> bytes;
    struct Regs {
        uint16_t ax,bx,cx,dx,cs,ss,ds,es,sp,bp,si,di,ip,flags;
    } initial_regs, final_regs;
    std::map<uint32_t, uint8_t> initial_ram;
    std::map<uint32_t, uint8_t> final_ram;   // changes only
    std::vector<uint8_t> initial_queue;
    bool final_flags_set = false;
    bool final_ip_set = false;
    bool post_trap_skipped = false;  // set if post-trap install conflicted with loader
    int  bus_cycles = 0;             // # of CLK cycles the test instruction takes per V2 reference
};

static uint64_t g_sim_time = 0;
double sc_time_stamp() { return g_sim_time; }

// JSON parser - minimal, just enough for our test format
#include <variant>
#include <memory>
class Json {
public:
    enum Type { NULLT, BOOL, NUMBER, STRING, ARRAY, OBJECT };
    Type type = NULLT;
    double num = 0;
    bool bval = false;
    std::string str;
    std::vector<Json> arr;
    std::map<std::string, Json> obj;

    static Json parse(const std::string& s) {
        size_t pos = 0;
        return parse_value(s, pos);
    }

private:
    static void skip_ws(const std::string& s, size_t& p) {
        while (p < s.size() && (s[p]==' '||s[p]=='\t'||s[p]=='\n'||s[p]=='\r')) p++;
    }
    static Json parse_value(const std::string& s, size_t& p) {
        skip_ws(s, p);
        if (p >= s.size()) return Json();
        char c = s[p];
        if (c == '{') return parse_object(s, p);
        if (c == '[') return parse_array(s, p);
        if (c == '"') return parse_string(s, p);
        if (c == 't' || c == 'f') return parse_bool(s, p);
        if (c == 'n') { p += 4; return Json(); }
        return parse_number(s, p);
    }
    static Json parse_object(const std::string& s, size_t& p) {
        Json j; j.type = OBJECT; p++;  // skip '{'
        skip_ws(s, p);
        if (p < s.size() && s[p] == '}') { p++; return j; }
        while (p < s.size()) {
            skip_ws(s, p);
            Json key = parse_string(s, p);
            skip_ws(s, p); p++;  // skip ':'
            j.obj[key.str] = parse_value(s, p);
            skip_ws(s, p);
            if (s[p] == ',') { p++; continue; }
            if (s[p] == '}') { p++; break; }
        }
        return j;
    }
    static Json parse_array(const std::string& s, size_t& p) {
        Json j; j.type = ARRAY; p++;
        skip_ws(s, p);
        if (p < s.size() && s[p] == ']') { p++; return j; }
        while (p < s.size()) {
            j.arr.push_back(parse_value(s, p));
            skip_ws(s, p);
            if (s[p] == ',') { p++; continue; }
            if (s[p] == ']') { p++; break; }
        }
        return j;
    }
    static Json parse_string(const std::string& s, size_t& p) {
        Json j; j.type = STRING; p++;
        while (p < s.size() && s[p] != '"') {
            if (s[p] == '\\' && p+1 < s.size()) {
                char esc = s[p+1];
                if (esc=='n') j.str += '\n';
                else if (esc=='t') j.str += '\t';
                else if (esc=='r') j.str += '\r';
                else j.str += esc;
                p += 2;
            } else { j.str += s[p++]; }
        }
        p++; return j;
    }
    static Json parse_number(const std::string& s, size_t& p) {
        Json j; j.type = NUMBER;
        size_t start = p;
        if (s[p] == '-') p++;
        while (p < s.size() && ((s[p]>='0' && s[p]<='9') || s[p]=='.' || s[p]=='e' || s[p]=='E' || s[p]=='+' || s[p]=='-'))
            p++;
        j.num = std::strtod(s.substr(start, p-start).c_str(), nullptr);
        return j;
    }
    static Json parse_bool(const std::string& s, size_t& p) {
        Json j; j.type = BOOL;
        if (s[p] == 't') { j.bval = true; p += 4; }
        else { j.bval = false; p += 5; }
        return j;
    }
};

static void put_word(uint32_t addr, uint16_t v) {
    ram_write(addr,     v & 0xFF);
    ram_write(addr + 1, (v >> 8) & 0xFF);
}

// Install loader code + far-ptr + CS-relative stash at FC00 segment
static void install_loader(const TestCase& tc) {
    for (size_t i = 0; i < LOADER.size(); i++) {
        ram_write(LOADER_BASE + i, LOADER[i]);
    }
    // Far-ptr at FC00:0080: IP, CS
    put_word(LOADER_FARPTR + 0, tc.initial_regs.ip);
    put_word(LOADER_FARPTR + 2, tc.initial_regs.cs);
    // Stashed segment/stack/ax values at FC00:0084..0088
    put_word(LOADER_FARPTR + 4, tc.initial_regs.ss);  // [84]
    put_word(LOADER_FARPTR + 6, tc.initial_regs.sp);  // [86]
    put_word(LOADER_FARPTR + 8, tc.initial_regs.ax);  // [88]
}

// Install GP/segment values that the loader reads via DS=FD00
static void install_databblock(const TestCase& tc) {
    put_word(DATABLOCK_BASE + 0x00, tc.initial_regs.bx);
    put_word(DATABLOCK_BASE + 0x02, tc.initial_regs.cx);
    put_word(DATABLOCK_BASE + 0x04, tc.initial_regs.dx);
    put_word(DATABLOCK_BASE + 0x06, tc.initial_regs.si);
    put_word(DATABLOCK_BASE + 0x08, tc.initial_regs.di);
    put_word(DATABLOCK_BASE + 0x0A, tc.initial_regs.bp);
    put_word(DATABLOCK_BASE + 0x0C, tc.initial_regs.es);
    put_word(DATABLOCK_BASE + 0x0E, 0);   // unused (was SS, now in CS stash)
    put_word(DATABLOCK_BASE + 0x10, tc.initial_regs.ds);
    put_word(DATABLOCK_BASE + 0x12, tc.initial_regs.flags);
}

// At FFFF:0000 (the reset vector) put a far-jmp to FC00:0000 so the CPU
// jumps into the loader.
static void install_reset_vector() {
    constexpr uint32_t RESET_VEC = 0xFFFF0;
    // jmp far 0xFC00:0x0000  ->  EA 00 00 00 FC
    ram_write(RESET_VEC + 0, 0xEA);
    ram_write(RESET_VEC + 1, 0x00);
    ram_write(RESET_VEC + 2, 0x00);
    ram_write(RESET_VEC + 3, 0x00);
    ram_write(RESET_VEC + 4, 0xFC);
}

static void install_test_instruction(const TestCase& tc) {
    uint32_t test_addr = ((uint32_t)tc.initial_regs.cs << 4) + tc.initial_regs.ip;
    for (size_t i = 0; i < tc.bytes.size(); i++) {
        ram_write(test_addr + i, tc.bytes[i]);
    }
    // Place a jmp-to-self trap right after the instruction. For non-control-flow
    // ops this is exactly where IP lands. Using HLT was unreliable because the
    // BIU's HALT bus cycle completes (READY=1 in sim) and the CPU resumes
    // fetching past it.
    ram_write(test_addr + tc.bytes.size() + 0, TRAP_OPCODE_1);
    ram_write(test_addr + tc.bytes.size() + 1, TRAP_OPCODE_2);
    // For control-flow ops (CALL/RET/JMP/IRET/Jcc), CS:IP after the test isn't
    // test.cs:test.ip + len. Drop a second trap at the expected post-execution
    // CS:IP (and one byte further for safety) so the CPU also stops there.
    if (tc.final_ip_set) {
        uint32_t post_addr = ((uint32_t)tc.final_regs.cs << 4) + tc.final_regs.ip;
        post_addr &= 0xFFFFF;
        // A conflict with the loader/data-block region means we'd corrupt the
        // loader and break the test setup. A conflict with the test's own
        // bytes (short backward JMP) would corrupt the instruction itself
        // before it executes. In either case skip the post-trap and rely on
        // the snapshot mechanism to capture state at first arrival.
        auto inside = [](uint32_t a, uint32_t base, uint32_t len) {
            return a >= base && a < base + len;
        };
        bool conflict =
            inside(post_addr, LOADER_BASE, 0x90) ||
            inside(post_addr + 1, LOADER_BASE, 0x90) ||
            inside(post_addr, DATABLOCK_BASE, 0x14) ||
            inside(post_addr + 1, DATABLOCK_BASE, 0x14) ||
            inside(post_addr, test_addr, tc.bytes.size()) ||
            inside(post_addr + 1, test_addr, tc.bytes.size());
        if (!conflict) {
            ram_write(post_addr + 0, TRAP_OPCODE_1);
            ram_write(post_addr + 1, TRAP_OPCODE_2);
        } else {
            const_cast<TestCase&>(tc).post_trap_skipped = true;
        }
    }
}

static TestCase parse_test(const Json& t) {
    TestCase tc;
    tc.name = t.obj.at("name").str;
    for (const auto& b : t.obj.at("bytes").arr) tc.bytes.push_back((uint8_t)b.num);

    auto& ini = t.obj.at("initial");
    auto& iregs = ini.obj.at("regs");
    tc.initial_regs.ax    = (uint16_t)iregs.obj.at("ax").num;
    tc.initial_regs.bx    = (uint16_t)iregs.obj.at("bx").num;
    tc.initial_regs.cx    = (uint16_t)iregs.obj.at("cx").num;
    tc.initial_regs.dx    = (uint16_t)iregs.obj.at("dx").num;
    tc.initial_regs.cs    = (uint16_t)iregs.obj.at("cs").num;
    tc.initial_regs.ss    = (uint16_t)iregs.obj.at("ss").num;
    tc.initial_regs.ds    = (uint16_t)iregs.obj.at("ds").num;
    tc.initial_regs.es    = (uint16_t)iregs.obj.at("es").num;
    tc.initial_regs.sp    = (uint16_t)iregs.obj.at("sp").num;
    tc.initial_regs.bp    = (uint16_t)iregs.obj.at("bp").num;
    tc.initial_regs.si    = (uint16_t)iregs.obj.at("si").num;
    tc.initial_regs.di    = (uint16_t)iregs.obj.at("di").num;
    tc.initial_regs.ip    = (uint16_t)iregs.obj.at("ip").num;
    tc.initial_regs.flags = (uint16_t)iregs.obj.at("flags").num;

    if (ini.obj.count("ram")) {
        for (const auto& cell : ini.obj.at("ram").arr) {
            uint32_t addr = (uint32_t)cell.arr[0].num;
            uint8_t val = (uint8_t)cell.arr[1].num;
            tc.initial_ram[addr] = val;
        }
    }

    auto& fin = t.obj.at("final");
    if (fin.obj.count("regs")) {
        const auto& fr = fin.obj.at("regs");
        tc.final_regs = tc.initial_regs;
        if (fr.obj.count("ax")) tc.final_regs.ax = (uint16_t)fr.obj.at("ax").num;
        if (fr.obj.count("bx")) tc.final_regs.bx = (uint16_t)fr.obj.at("bx").num;
        if (fr.obj.count("cx")) tc.final_regs.cx = (uint16_t)fr.obj.at("cx").num;
        if (fr.obj.count("dx")) tc.final_regs.dx = (uint16_t)fr.obj.at("dx").num;
        if (fr.obj.count("cs")) tc.final_regs.cs = (uint16_t)fr.obj.at("cs").num;
        if (fr.obj.count("ss")) tc.final_regs.ss = (uint16_t)fr.obj.at("ss").num;
        if (fr.obj.count("ds")) tc.final_regs.ds = (uint16_t)fr.obj.at("ds").num;
        if (fr.obj.count("es")) tc.final_regs.es = (uint16_t)fr.obj.at("es").num;
        if (fr.obj.count("sp")) tc.final_regs.sp = (uint16_t)fr.obj.at("sp").num;
        if (fr.obj.count("bp")) tc.final_regs.bp = (uint16_t)fr.obj.at("bp").num;
        if (fr.obj.count("si")) tc.final_regs.si = (uint16_t)fr.obj.at("si").num;
        if (fr.obj.count("di")) tc.final_regs.di = (uint16_t)fr.obj.at("di").num;
        if (fr.obj.count("ip")) { tc.final_regs.ip = (uint16_t)fr.obj.at("ip").num; tc.final_ip_set = true; }
        if (fr.obj.count("flags")) {
            tc.final_regs.flags = (uint16_t)fr.obj.at("flags").num;
            tc.final_flags_set = true;
        }
    }
    if (fin.obj.count("ram")) {
        for (const auto& cell : fin.obj.at("ram").arr) {
            uint32_t addr = (uint32_t)cell.arr[0].num;
            uint8_t val = (uint8_t)cell.arr[1].num;
            tc.final_ram[addr] = val;
        }
    }
    if (t.obj.count("cycles")) tc.bus_cycles = (int)t.obj.at("cycles").arr.size();
    return tc;
}

__attribute__((unused))
static void load_initial_ram(const TestCase& tc) {
    for (auto& kv : tc.initial_ram) ram_write(kv.first, kv.second);
}

__attribute__((unused))
static std::string flags_str(uint16_t f) {
    char b[64];
    snprintf(b, sizeof(b), "[%c%c%c%c%c%c%c%c%c]",
        (f & 0x800) ? 'O' : '-',
        (f & 0x400) ? 'D' : '-',
        (f & 0x200) ? 'I' : '-',
        (f & 0x100) ? 'T' : '-',
        (f & 0x080) ? 'S' : '-',
        (f & 0x040) ? 'Z' : '-',
        (f & 0x010) ? 'A' : '-',
        (f & 0x004) ? 'P' : '-',
        (f & 0x001) ? 'C' : '-');
    return b;
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    if (argc < 3) {
        fprintf(stderr, "usage: %s <opcode_file.json.gz> <max_tests>\n", argv[0]);
        return 1;
    }
    const char* json_path = argv[1];
    int max_tests = std::atoi(argv[2]);

    // Read test JSON via zcat
    std::string cmd = std::string("zcat '") + json_path + "'";
    FILE* f = popen(cmd.c_str(), "r");
    if (!f) { perror("popen"); return 1; }
    std::string content;
    char buf[65536];
    size_t n;
    while ((n = fread(buf, 1, sizeof(buf), f)) > 0) content.append(buf, n);
    pclose(f);

    Json all = Json::parse(content);
    fprintf(stderr, "loaded %zu tests from %s\n", all.arr.size(), json_path);

    // Single DUT instance reused across tests (Verilator can't re-instantiate
    // after time has advanced).
    Vtb_top* dut = new Vtb_top;
    svScope scope = svGetScopeFromName("TOP.tb_top");
    if (!scope) { fprintf(stderr, "no TOP.tb_top scope\n"); return 1; }
    svSetScope(scope);

    int run = 0, passed = 0, failed = 0, skipped = 0;
    int load_done_failures = 0;
    // Skip tests whose instruction bytes would overwrite the harness's own
    // setup regions: the 77-byte loader at 0xFC000 (with stash extending to
    // 0xFC08F), the 0x14-byte data block at 0xFD000, or the 5-byte reset
    // vector at 0xFFFF0. The 8088 V2 suite picks initial CS:IP at random,
    // so a small fraction of tests place the instruction inside one of
    // these regions; the bytes get clobbered by install_loader/...
    // afterward, leaving a partly-written loader that runs the test
    // instruction at the wrong point in setup. (Example previously seen:
    // 82.4 idx 22, AND byte at CS:IP=F234:9CF2 = 0xFC032, which lands on
    // the loader's "mov ds, ax" — DS never gets loaded with test.ds and
    // the test runs in loader register state.)
    auto in_region = [](uint32_t a, uint32_t base, uint32_t len) {
        return a >= base && a < base + len;
    };
    auto test_addr_conflicts = [&](const TestCase& tc) {
        uint32_t base = ((uint32_t)tc.initial_regs.cs << 4) + tc.initial_regs.ip;
        // Test instruction + 2-byte trap that follows it.
        for (uint32_t off = 0; off < tc.bytes.size() + 2; off++) {
            uint32_t a = (base + off) & 0xFFFFF;
            if (in_region(a, LOADER_BASE, 0x90)) return "loader";
            if (in_region(a, DATABLOCK_BASE, 0x14)) return "datablock";
            if (in_region(a, 0xFFFF0, 5))           return "reset-vector";
        }
        return (const char*)nullptr;
    };
    for (size_t ti = 0; ti < all.arr.size() && (int)ti < max_tests; ti++) {
        TestCase tc = parse_test(all.arr[ti]);

        if (const char* region = test_addr_conflicts(tc)) {
            skipped++;
            if (skipped <= 3 && argc >= 4 && std::atoi(argv[3]) > 0) {
                printf("SKIP [%4zu] %s: instruction at %05X overlaps %s region\n",
                    ti, tc.name.c_str(),
                    ((uint32_t)tc.initial_regs.cs << 4) + tc.initial_regs.ip,
                    region);
            }
            continue;
        }

        // Hold CPU in reset
        dut->reset = 1;
        dut->halt_cpu = 0;
        dut->core_clk = 0;
        dut->clk_8088 = 0;
        for (int i = 0; i < 100; i++) {
            dut->core_clk = !dut->core_clk; dut->eval();
            g_sim_time += 1;
        }

        // Set up RAM and loader while in reset
        for (uint32_t a = 0; a < 0x100000; a++) ram_write(a, 0x00);
        for (auto& kv : tc.initial_ram) ram_write(kv.first, kv.second);
        install_loader(tc);
        install_databblock(tc);
        install_reset_vector();
        install_test_instruction(tc);

        dut->reset = 0;
        // Run cycles. Need enough for: reset boot (~hundreds of cycles), loader
        // (~30 instructions × ~30 cycles = ~900), test instruction (~50), trap.
        // Loader takes ~5500 core_clks. The BIU's slow path uses ~50 core_clks
        // per CLK (the 8088 bus cycle is split across many internal sub-states
        // gated by clk_falling_edge / clk_rising_edge), so size the budget for
        // the test instruction at ~64 core_clks per V2 reference cycle plus
        // slack. Early-break (snapshot for control-flow conflicts, stable
        // counter for installed traps) almost always terminates well before
        // this bound.
        constexpr int LOADER_BUDGET = 8000;
        constexpr int CORE_CLKS_PER_BUS = 64;
        constexpr int MIN_TEST_BUDGET = 8000;
        int test_budget_cycles = tc.bus_cycles > 0
            ? std::max(MIN_TEST_BUDGET, tc.bus_cycles * CORE_CLKS_PER_BUS + 1000)
            : 200000;
        const int MAX_CYCLES = LOADER_BUDGET + test_budget_cycles;
        int trace = (argc >= 5) ? std::atoi(argv[4]) : 0;
        // trace==1: every 2000 cycles. trace==2: every 50 cycles.
        // Also remember AX/CX history when CS first becomes test.cs.
        uint16_t prev_ax = 0xFFFF, prev_cx = 0xFFFF, prev_pfq = 0xFFFF;
        int saw_far_jmp_at = -1;

        // Snapshot register state the FIRST time CS:IP reaches the expected
        // post-test location. This handles control-flow tests where the
        // post-trap conflicts with our loader region — the CPU will only
        // briefly visit final.cs:final.ip before drifting, but that brief
        // visit is when registers match the test's expectation.
        struct Snap {
            uint16_t ax, bx, cx, dx, sp, bp, si, di, cs, ds, es, ss, flags;
            bool taken = false;
        } snap;
        bool reached_test_seg = false;
        int stable_at_final = 0;

        for (int i = 0; i < MAX_CYCLES; i++) {
            dut->core_clk = 1; dut->eval();
            if ((i & 1) == 0) dut->clk_8088 = !dut->clk_8088;
            dut->core_clk = 0; dut->eval();
            g_sim_time += 2;
            uint16_t ax = dut->dbg_ax;
            uint16_t cx = dut->dbg_cx;
            uint16_t pfq = dut->dbg_pfq_addr_out;
            if (saw_far_jmp_at < 0 && dut->dbg_cs == tc.initial_regs.cs) saw_far_jmp_at = i;

            if (!reached_test_seg && saw_far_jmp_at >= 0) reached_test_seg = true;
            // First-match snapshot: the moment CS:IP reaches the expected
            // end state, capture register values. Used only for the conflict
            // case (post-trap couldn't be installed), since for non-control-
            // flow ops pfq_addr_out advances ahead of the EU's writeback —
            // it'd snapshot stale state. With the post-trap installed the
            // CPU loops at final.cs:final.ip and the end-of-run state is
            // already correct.
            if (tc.post_trap_skipped && reached_test_seg && !snap.taken
                && tc.final_ip_set
                && dut->dbg_cs == tc.final_regs.cs
                && pfq == tc.final_regs.ip) {
                snap.ax = dut->dbg_ax; snap.bx = dut->dbg_bx;
                snap.cx = dut->dbg_cx; snap.dx = dut->dbg_dx;
                snap.sp = dut->dbg_sp; snap.bp = dut->dbg_bp;
                snap.si = dut->dbg_si; snap.di = dut->dbg_di;
                snap.cs = dut->dbg_cs; snap.ds = dut->dbg_ds;
                snap.es = dut->dbg_es; snap.ss = dut->dbg_ss;
                snap.flags = dut->dbg_flags;
                snap.taken = true;
                break;
            }
            // Once the test reaches a steady JMP-self loop at final.cs:final.ip
            // (post-trap installed and looping), there's no point in continuing
            // to clock. Detect K consecutive cycles of stable pfq at final.ip
            // and stop early — the end-of-run register state is already correct.
            if (!tc.post_trap_skipped && reached_test_seg && tc.final_ip_set
                && dut->dbg_cs == tc.final_regs.cs
                && pfq == tc.final_regs.ip) {
                stable_at_final++;
                if (stable_at_final >= 50) break;
            } else {
                stable_at_final = 0;
            }
            if (trace >= 2 && (ax != prev_ax || cx != prev_cx)) {
                fprintf(stderr, "  cyc=%6d  pc=%04X  ax=%04X cx=%04X cs=%04X pfq=%04X (regchg)\n",
                        i, dut->dbg_eu_pc, ax, cx, dut->dbg_cs, pfq);
            }
            // trace==3: dump eu_pc + flags every cycle in test segment
            if (trace == 3 && saw_far_jmp_at >= 0 && i >= saw_far_jmp_at && i < saw_far_jmp_at + 500) {
                fprintf(stderr, "  cyc=%6d (+%3d) eu_pc=%04X flags=%04X(AF=%d) ax=%04X pfq=%04X\n",
                        i, i - saw_far_jmp_at, dut->dbg_eu_pc, dut->dbg_flags,
                        (dut->dbg_flags >> 4) & 1, dut->dbg_ax, pfq);
            }
            if (trace == 1 && (i % 2000 == 0)) {
                fprintf(stderr, "  cyc=%6d  pc=%04X  ax=%04X cx=%04X cs=%04X pfq=%04X\n",
                        i, dut->dbg_eu_pc, ax, cx, dut->dbg_cs, pfq);
            }
            prev_ax = ax; prev_cx = cx; prev_pfq = pfq;
        }

        // Compare final registers — prefer the snapshot taken at first
        // arrival at final.cs:final.ip, since by end-of-run state may have
        // drifted (e.g., when the post-trap conflicted with our loader).
        bool ok = true;
        std::string diff;
        auto pick = [&](uint16_t snap_v, uint16_t live_v) {
            return snap.taken ? snap_v : live_v;
        };
        uint16_t got_ax = pick(snap.ax, dut->dbg_ax);
        uint16_t got_bx = pick(snap.bx, dut->dbg_bx);
        uint16_t got_cx = pick(snap.cx, dut->dbg_cx);
        uint16_t got_dx = pick(snap.dx, dut->dbg_dx);
        uint16_t got_si = pick(snap.si, dut->dbg_si);
        uint16_t got_di = pick(snap.di, dut->dbg_di);
        uint16_t got_bp = pick(snap.bp, dut->dbg_bp);
        uint16_t got_sp = pick(snap.sp, dut->dbg_sp);
        uint16_t got_cs = pick(snap.cs, dut->dbg_cs);
        uint16_t got_ds = pick(snap.ds, dut->dbg_ds);
        uint16_t got_es = pick(snap.es, dut->dbg_es);
        uint16_t got_ss = pick(snap.ss, dut->dbg_ss);
        uint16_t got_flags = pick(snap.flags, dut->dbg_flags);
        auto check = [&](const char* n, uint16_t got, uint16_t exp) {
            if (got != exp) {
                char b[80]; snprintf(b, sizeof(b), " %s=%04X(exp%04X)", n, got, exp);
                diff += b; ok = false;
            }
        };
        check("AX", got_ax, tc.final_regs.ax);
        check("BX", got_bx, tc.final_regs.bx);
        check("CX", got_cx, tc.final_regs.cx);
        check("DX", got_dx, tc.final_regs.dx);
        check("SI", got_si, tc.final_regs.si);
        check("DI", got_di, tc.final_regs.di);
        check("BP", got_bp, tc.final_regs.bp);
        check("SP", got_sp, tc.final_regs.sp);
        check("CS", got_cs, tc.final_regs.cs);
        check("DS", got_ds, tc.final_regs.ds);
        check("ES", got_es, tc.final_regs.es);
        check("SS", got_ss, tc.final_regs.ss);
        // Per-flag breakdown so we can categorize bugs
        std::string flag_diff;
        if (tc.final_flags_set) {
            uint16_t got = got_flags;
            uint16_t exp = tc.final_regs.flags;
            uint16_t mask = 0x0CD5;  // CF, PF, AF, ZF, SF, OF, DF, IF
            uint16_t diffbits = (got ^ exp) & mask;
            if (diffbits) {
                ok = false;
                if (diffbits & 0x001) flag_diff += "CF ";
                if (diffbits & 0x004) flag_diff += "PF ";
                if (diffbits & 0x010) flag_diff += "AF ";
                if (diffbits & 0x040) flag_diff += "ZF ";
                if (diffbits & 0x080) flag_diff += "SF ";
                if (diffbits & 0x200) flag_diff += "IF ";
                if (diffbits & 0x400) flag_diff += "DF ";
                if (diffbits & 0x800) flag_diff += "OF ";
                diff += " FLG[" + flag_diff + "]";
            }
        }
        if (ok) {
            passed++;
            if (passed + failed <= 3 && argc >= 4 && std::atoi(argv[3]) > 0) {
                printf("PASS [%4zu] %s [eu_pc=%04X pfq=%04X]\n",
                       ti, tc.name.c_str(),
                       dut->dbg_eu_pc, dut->dbg_pfq_addr_out);
            }
        } else {
            failed++;
            if (failed <= 5) {  // limit verbose output
                printf("FAIL [%4zu] %s:%s [eu_pc=%04X pfq=%04X]\n",
                       ti, tc.name.c_str(), diff.c_str(),
                       dut->dbg_eu_pc, dut->dbg_pfq_addr_out);
            }
        }
        (void)load_done_failures;
        run++;
    }
    printf("\n=== %d run, %d passed, %d failed, %d skipped ===\n", run, passed, failed, skipped);
    delete dut;
    return failed > 0 ? 1 : 0;
}
