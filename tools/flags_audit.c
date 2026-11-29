/* flags_audit.c - static audit for reads of architecturally undefined
 * RFLAGS status bits.
 *
 * Usage: flags_audit <object>...
 *
 * The SDM leaves some status flags undefined after common instructions
 * (SF/ZF/AF/PF after MUL/IMUL, OF/AF after multi-bit shifts, all six after
 * DIV, CF/OF/SF/AF/PF after BSF/BSR, ...).  Different cores define them
 * differently: on the i7-1370P a Golden Cove P-core clears ZF after an IMUL
 * whose product is 0 while a Gracemont E-core sets it.  Code that branches
 * on such a flag runs one way per core type, so a hybrid machine that
 * migrates the thread between core types mid-run makes it
 * nondeterministic, and no functional test on one core type sees it.
 *
 * Each object is disassembled with `objdump -d -M intel` (binutils, the
 * host linker's suite).  Per section the audit builds the control-flow
 * graph of direct branches and solves the forward may-analysis "flag f may
 * hold an undefined value here" by worklist iteration to the least fixed
 * point (the lattice is the 6-bit set CF PF AF ZF SF OF, so each
 * instruction's state grows at most six times: O(6 * edges) transfers).
 * It fails on every Jcc / SETcc / CMOVcc / ADC / SBB / RCL / RCR / LAHF
 * whose read flags intersect that set.
 *
 * Conventions (sound for the audited code, stated because they bound the
 * analysis): function entry and the return from CALL count as fully
 * defined flags (a callee that returns a status in the flags defines it
 * with CMP / TEST / STC / CLC - not checked here); indirect branch targets
 * get no edge (they start defined, the entry convention); PUSHF is not a
 * read (it only saves the flags); a shift or rotate by CL may have count 0,
 * which leaves every flag unchanged, so it defines nothing and makes OF/AF
 * possibly undefined.  Text that is data (strings in a code section)
 * disassembles to noise: audit only objects whose text is code.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { F_C = 1, F_P = 2, F_A = 4, F_Z = 8, F_S = 16, F_O = 32, F_ALL = 63 };

struct insn {
    uint64_t addr;
    char mn[24];
    char ops[160];
    unsigned in;            /* may-undefined flags on entry */
    int target;             /* index of a direct branch target, -1 none */
};

static struct insn *ins;
static size_t nins, cap;

static void flag_names(unsigned f, char *out)
{
    static const char names[] = "CPAZSO";
    size_t n = 0;
    for (int i = 0; i < 6; i++)
        if (f & (1u << i))
            out[n++] = names[i];
    out[n] = 0;
}

/* condition code suffix -> flags read; 0 if not a condition code */
static unsigned cc_flags(const char *cc)
{
    static const struct { const char *cc; unsigned f; } t[] = {
        { "o", F_O }, { "no", F_O }, { "b", F_C }, { "c", F_C }, { "nae", F_C },
        { "ae", F_C }, { "nb", F_C }, { "nc", F_C }, { "e", F_Z }, { "z", F_Z },
        { "ne", F_Z }, { "nz", F_Z }, { "be", F_C | F_Z }, { "na", F_C | F_Z },
        { "a", F_C | F_Z }, { "nbe", F_C | F_Z }, { "s", F_S }, { "ns", F_S },
        { "p", F_P }, { "pe", F_P }, { "np", F_P }, { "po", F_P },
        { "l", F_S | F_O }, { "nge", F_S | F_O }, { "ge", F_S | F_O }, { "nl", F_S | F_O },
        { "le", F_Z | F_S | F_O }, { "ng", F_Z | F_S | F_O }, { "g", F_Z | F_S | F_O },
        { "nle", F_Z | F_S | F_O },
    };
    for (size_t i = 0; i < sizeof t / sizeof t[0]; i++)
        if (!strcmp(cc, t[i].cc))
            return t[i].f;
    return 0;
}

static int is_jcc(const char *mn)
{
    return mn[0] == 'j' && strcmp(mn, "jmp") && cc_flags(mn + 1);
}

/* flags an instruction reads (0 = none) */
static unsigned reads(const char *mn)
{
    if (mn[0] == 'j')
        return is_jcc(mn) ? cc_flags(mn + 1) : 0;
    if (!strncmp(mn, "set", 3))
        return cc_flags(mn + 3);
    if (!strncmp(mn, "cmov", 4))
        return cc_flags(mn + 4);
    if (!strcmp(mn, "adc") || !strcmp(mn, "sbb") || !strcmp(mn, "rcl") || !strcmp(mn, "rcr") ||
        !strcmp(mn, "cmc"))
        return F_C;
    if (!strcmp(mn, "lahf"))
        return F_S | F_Z | F_A | F_P | F_C;
    return 0;
}

static int in_list(const char *mn, const char *const *list)
{
    for (; *list; list++)
        if (!strcmp(mn, *list))
            return 1;
    return 0;
}

/* the shift / rotate count operand: -1 = CL, else the immediate (masked
 * as the hardware does: 5 bits, 6 for 64-bit operands) */
static int shift_count(const char *ops)
{
    const char *comma = strrchr(ops, ',');
    if (!comma)
        return 1;           /* the one-operand form shifts by 1 */
    const char *c = comma + 1;
    if (!strcmp(c, "cl"))
        return -1;
    long v = strtol(c, NULL, 0);
    size_t dl = strcspn(ops, ",");         /* destination operand */
    char last = dl ? ops[dl - 1] : 0;
    int wide = !strncmp(ops, "QWORD", 5) ||
               (ops[0] == 'r' && last != 'd' && last != 'w' && last != 'b');
    return (int)(v & (wide ? 63 : 31));
}

/* the flags after the instruction, given the may-undefined set before */
static unsigned transfer(const struct insn *x, unsigned u)
{
    static const char *const all_defined[] = {
        "add", "sub", "cmp", "neg", "adc", "sbb", "xadd", "cmpxchg", "popf", "popfq",
        "popcnt", "ptest", "vptest", "comiss", "ucomiss", "comisd", "ucomisd", "vcomiss",
        "vucomiss", "vcomisd", "vucomisd", "call", "scas", "cmps", "cmpsb", "cmpsw",
        "cmpsd", "cmpsq", "scasb", "scasw", "scasd", "scasq", NULL,
    };
    static const char *const logic[] = { "and", "or", "xor", "test", NULL };
    static const char *const shifts[] = { "shl", "sal", "shr", "sar", "shld", "shrd", NULL };
    static const char *const rotates[] = { "rol", "ror", "rcl", "rcr", NULL };
    static const char *const bmi[] = { "andn", "bextr", "bzhi", "blsi", "blsr", "blsmsk", NULL };
    static const char *const bts[] = { "bt", "bts", "btr", "btc", NULL };
    const char *mn = x->mn;
    if (in_list(mn, all_defined))
        return 0;
    if (in_list(mn, logic))
        return F_A;
    if (!strcmp(mn, "inc") || !strcmp(mn, "dec"))
        return u & F_C;
    if (!strcmp(mn, "mul") || !strcmp(mn, "imul"))
        return F_S | F_Z | F_A | F_P;
    if (!strcmp(mn, "div") || !strcmp(mn, "idiv"))
        return F_ALL;
    if (!strcmp(mn, "bsf") || !strcmp(mn, "bsr"))
        return F_ALL & ~(unsigned)F_Z;
    if (!strcmp(mn, "lzcnt") || !strcmp(mn, "tzcnt"))
        return F_O | F_S | F_P | F_A;
    if (in_list(mn, bmi))
        return F_A | F_P;
    if (in_list(mn, bts))
        return F_O | F_S | F_A | F_P;
    if (!strcmp(mn, "sahf"))
        return u & F_O;
    if (!strcmp(mn, "clc") || !strcmp(mn, "stc"))
        return u & ~(unsigned)F_C;
    if (in_list(mn, shifts)) {
        int n = shift_count(x->ops);
        if (n < 0)
            return u | F_O | F_A;
        if (n == 0)
            return u;
        return n == 1 ? F_A : F_O | F_A;
    }
    if (in_list(mn, rotates)) {
        int n = shift_count(x->ops);
        if (n < 0)
            return u | F_O;
        if (n == 0)
            return u;
        return (u & ~(unsigned)(F_C | F_O)) | (n == 1 ? 0 : F_O);
    }
    return u;
}

static int ends_flow(const char *mn)
{
    return !strcmp(mn, "ret") || !strcmp(mn, "jmp") || !strcmp(mn, "ud2") || !strcmp(mn, "hlt");
}

static int find_addr(uint64_t a)
{
    size_t lo = 0, hi = nins;
    while (lo < hi) {
        size_t mid = (lo + hi) / 2;
        if (ins[mid].addr < a)
            lo = mid + 1;
        else
            hi = mid;
    }
    return lo < nins && ins[lo].addr == a ? (int)lo : -1;
}

/* solve and report one section; returns findings */
static int audit_section(const char *obj, const char *sec)
{
    if (!nins)
        return 0;
    for (size_t i = 0; i < nins; i++) {
        struct insn *x = &ins[i];
        x->in = 0;
        x->target = -1;
        if (x->mn[0] == 'j') {
            char *end;
            uint64_t t = strtoull(x->ops, &end, 16);
            if (end != x->ops && *end == ' ')
                x->target = find_addr(t);
        }
    }
    int *work = malloc(nins * sizeof *work);
    char *queued = calloc(nins, 1);
    if (!work || !queued) {
        fprintf(stderr, "flags_audit: out of memory\n");
        exit(2);
    }
    size_t top = 0;
    for (size_t i = nins; i-- > 0;) {
        work[top++] = (int)i;
        queued[i] = 1;
    }
    while (top) {
        int i = work[--top];
        queued[i] = 0;
        const struct insn *x = &ins[i];
        unsigned out = transfer(x, x->in);
        int succ[2], ns = 0;
        if (!ends_flow(x->mn) && (size_t)i + 1 < nins)
            succ[ns++] = i + 1;
        if (x->target >= 0)
            succ[ns++] = x->target;
        for (int s = 0; s < ns; s++) {
            struct insn *y = &ins[succ[s]];
            if ((y->in | out) != y->in) {
                y->in |= out;
                if (!queued[succ[s]]) {
                    queued[succ[s]] = 1;
                    work[top++] = succ[s];
                }
            }
        }
    }
    int found = 0;
    for (size_t i = 0; i < nins; i++) {
        unsigned bad = reads(ins[i].mn) & ins[i].in;
        if (bad) {
            char f[8];
            flag_names(bad, f);
            printf("%s %s+0x%llx: %s %s reads possibly undefined %s\n", obj, sec,
                   (unsigned long long)ins[i].addr, ins[i].mn, ins[i].ops, f);
            found++;
        }
    }
    free(work);
    free(queued);
    nins = 0;
    return found;
}

static const char *const prefixes[] = {
    "rep", "repz", "repnz", "repe", "repne", "lock", "data16", "addr32", "bnd", "notrack",
    "cs", "ds", "es", "ss", "fs", "gs", NULL,
};

static int audit_object(const char *obj)
{
    char cmd[4200];
    if (strchr(obj, '\'') || strlen(obj) > 4000) {
        fprintf(stderr, "flags_audit: unsupported path %s\n", obj);
        return -1;
    }
    snprintf(cmd, sizeof cmd, "objdump -d -w -M intel --no-show-raw-insn '%s'", obj);
    FILE *p = popen(cmd, "r");
    if (!p) {
        perror("popen");
        return -1;
    }
    char line[1024], sec[256] = "";
    int found = 0;
    while (fgets(line, sizeof line, p)) {
        line[strcspn(line, "\n")] = 0;
        if (!strncmp(line, "Disassembly of section ", 23)) {
            found += audit_section(obj, sec);
            snprintf(sec, sizeof sec, "%.255s", line + 23);
            sec[strcspn(sec, ":")] = 0;
            continue;
        }
        char *s = line;
        while (*s == ' ')
            s++;
        char *end;
        uint64_t a = strtoull(s, &end, 16);
        if (end == s || end[0] != ':' || end[1] != '\t')
            continue;
        s = end + 2;
        char mn[24];
        int n;
        for (;;) {
            if (sscanf(s, "%23s%n", mn, &n) != 1)
                break;
            if (!in_list(mn, prefixes))
                break;
            s += n;
        }
        if (!*s)
            continue;
        if (nins == cap) {
            cap = cap ? cap * 2 : 4096;
            ins = realloc(ins, cap * sizeof *ins);
            if (!ins) {
                fprintf(stderr, "flags_audit: out of memory\n");
                exit(2);
            }
        }
        struct insn *x = &ins[nins++];
        x->addr = a;
        snprintf(x->mn, sizeof x->mn, "%s", mn);
        s += n;
        while (*s == ' ')
            s++;
        /* operands without blanks (objdump writes "eax,0x1") */
        size_t k = 0;
        for (; *s && k + 1 < sizeof x->ops; s++)
            if (*s != ' ' || (k && s[1] == '<'))
                x->ops[k++] = *s;
        x->ops[k] = 0;
    }
    found += audit_section(obj, sec);
    int st = pclose(p);
    if (st != 0) {
        fprintf(stderr, "flags_audit: objdump failed on %s\n", obj);
        return -1;
    }
    return found;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: %s <object>...\n", argv[0]);
        return 2;
    }
    int total = 0;
    for (int i = 1; i < argc; i++) {
        int f = audit_object(argv[i]);
        if (f < 0)
            return 2;
        total += f;
    }
    if (total) {
        printf("flags_audit: %d read(s) of undefined flags\n", total);
        return 1;
    }
    return 0;
}
