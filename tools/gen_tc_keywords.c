/*
 * gen_tc_keywords - the in-guest assembler's keyword table as a static
 * perfect hash (system/toolchain/tc_keywords.inc).
 *
 * This file is the single owner of the keyword list: every mnemonic,
 * directive, register, size and jump-modifier keyword with its FASM value
 * expression (resolved against system/toolchain/assembler.asm's KWK_* /
 * IC_* / D_* / REGA_* constants when the table is assembled).
 *
 * Algorithm: CHD, "hash, displace and compress" (D. Belazzougui,
 * F. C. Botelho, M. Dietzfelbinger, "Hash, displace, and compress",
 * ESA 2009, LNCS 5757, pp. 682-693).  Keys are split into r buckets by
 * g(x); buckets are placed largest first, each choosing the first
 * displacement pair (d0, d1) for which slot(x) = (f1(x) + d0*f2(x) + d1)
 * mod m sends all of its keys to distinct free slots.  Lookup is O(1): one
 * hash of the lowercased token, one displacement load, one slot load and
 * one length-bounded compare (a miss is rejected by length or bytes).
 * Chosen over the per-request strmap the assembler built from the same
 * list (rebuilt every assembly: ~220 inserts plus 37 KiB of workspace) and
 * over a sorted table (O(log n) compares): the set is fixed at build time.
 * m is a power of two >= n / 0.85, r a power of two >= n / 4.  f2 is odd,
 * so d0 * f2 walks every slot.
 *
 * Hash, shared bit-for-bit with assembler.asm kw_classify: FNV-1a 64
 * (offset basis xor seed) over the lowercased bytes, then the MurmurHash3
 * fmix64 finaliser; g = h & (r-1), f1 = (h >> 24) & (m-1),
 * f2 = ((h >> 44) & (m-1)) | 1.
 *
 * usage: gen_tc_keywords OUT.inc
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const struct { const char *name, *value; } KW[] = {
    {"mov", "(KWK_INSN shl 24) or (IC_MOV shl 16) or (0)"},
    {"add", "(KWK_INSN shl 24) or (IC_ALU shl 16) or (0)"},
    {"or", "(KWK_INSN shl 24) or (IC_ALU shl 16) or (1)"},
    {"adc", "(KWK_INSN shl 24) or (IC_ALU shl 16) or (2)"},
    {"sbb", "(KWK_INSN shl 24) or (IC_ALU shl 16) or (3)"},
    {"and", "(KWK_INSN shl 24) or (IC_ALU shl 16) or (4)"},
    {"sub", "(KWK_INSN shl 24) or (IC_ALU shl 16) or (5)"},
    {"xor", "(KWK_INSN shl 24) or (IC_ALU shl 16) or (6)"},
    {"cmp", "(KWK_INSN shl 24) or (IC_ALU shl 16) or (7)"},
    {"test", "(KWK_INSN shl 24) or (IC_TEST shl 16) or (0)"},
    {"lea", "(KWK_INSN shl 24) or (IC_LEA shl 16) or (0)"},
    {"inc", "(KWK_INSN shl 24) or (IC_UNARY shl 16) or (0)"},
    {"dec", "(KWK_INSN shl 24) or (IC_UNARY shl 16) or (1)"},
    {"not", "(KWK_INSN shl 24) or (IC_UNARY shl 16) or (2)"},
    {"neg", "(KWK_INSN shl 24) or (IC_UNARY shl 16) or (3)"},
    {"rol", "(KWK_INSN shl 24) or (IC_SHIFT shl 16) or (0)"},
    {"ror", "(KWK_INSN shl 24) or (IC_SHIFT shl 16) or (1)"},
    {"shl", "(KWK_INSN shl 24) or (IC_SHIFT shl 16) or (4)"},
    {"sal", "(KWK_INSN shl 24) or (IC_SHIFT shl 16) or (4)"},
    {"shr", "(KWK_INSN shl 24) or (IC_SHIFT shl 16) or (5)"},
    {"sar", "(KWK_INSN shl 24) or (IC_SHIFT shl 16) or (7)"},
    {"imul", "(KWK_INSN shl 24) or (IC_IMUL shl 16) or (0)"},
    {"push", "(KWK_INSN shl 24) or (IC_PUSH shl 16) or (0)"},
    {"pop", "(KWK_INSN shl 24) or (IC_POP shl 16) or (0)"},
    {"jmp", "(KWK_INSN shl 24) or (IC_JMP shl 16) or (0)"},
    {"call", "(KWK_INSN shl 24) or (IC_CALL shl 16) or (0)"},
    {"jo", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (0)"},
    {"jno", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (1)"},
    {"jb", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (2)"},
    {"jc", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (2)"},
    {"jnae", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (2)"},
    {"jae", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (3)"},
    {"jnb", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (3)"},
    {"jnc", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (3)"},
    {"je", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (4)"},
    {"jz", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (4)"},
    {"jne", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (5)"},
    {"jnz", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (5)"},
    {"jbe", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (6)"},
    {"jna", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (6)"},
    {"ja", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (7)"},
    {"jnbe", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (7)"},
    {"js", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (8)"},
    {"jns", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (9)"},
    {"jp", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (10)"},
    {"jpe", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (10)"},
    {"jnp", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (11)"},
    {"jpo", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (11)"},
    {"jl", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (12)"},
    {"jnge", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (12)"},
    {"jge", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (13)"},
    {"jnl", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (13)"},
    {"jle", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (14)"},
    {"jng", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (14)"},
    {"jg", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (15)"},
    {"jnle", "(KWK_INSN shl 24) or (IC_JCC shl 16) or (15)"},
    {"ret", "(KWK_INSN shl 24) or (IC_RET shl 16) or (0)"},
    {"nop", "(KWK_INSN shl 24) or (IC_FIXED shl 16) or (fx_nop - fixed_table)"},
    {"hlt", "(KWK_INSN shl 24) or (IC_FIXED shl 16) or (fx_hlt - fixed_table)"},
    {"int3", "(KWK_INSN shl 24) or (IC_FIXED shl 16) or (fx_int3 - fixed_table)"},
    {"cpuid", "(KWK_INSN shl 24) or (IC_FIXED shl 16) or (fx_cpuid - fixed_table)"},
    {"rdtsc", "(KWK_INSN shl 24) or (IC_FIXED shl 16) or (fx_rdtsc - fixed_table)"},
    {"mfence", "(KWK_INSN shl 24) or (IC_FIXED shl 16) or (fx_mfence - fixed_table)"},
    {"lfence", "(KWK_INSN shl 24) or (IC_FIXED shl 16) or (fx_lfence - fixed_table)"},
    {"sfence", "(KWK_INSN shl 24) or (IC_FIXED shl 16) or (fx_sfence - fixed_table)"},
    {"clc", "(KWK_INSN shl 24) or (IC_FIXED shl 16) or (fx_clc - fixed_table)"},
    {"stc", "(KWK_INSN shl 24) or (IC_FIXED shl 16) or (fx_stc - fixed_table)"},
    {"cld", "(KWK_INSN shl 24) or (IC_FIXED shl 16) or (fx_cld - fixed_table)"},
    {"std", "(KWK_INSN shl 24) or (IC_FIXED shl 16) or (fx_std - fixed_table)"},
    {"movsb", "(KWK_INSN shl 24) or (IC_STR shl 16) or (0xA4)"},
    {"movsq", "(KWK_INSN shl 24) or (IC_STR shl 16) or (0x1A5)"},
    {"stosb", "(KWK_INSN shl 24) or (IC_STR shl 16) or (0xAA)"},
    {"stosq", "(KWK_INSN shl 24) or (IC_STR shl 16) or (0x1AB)"},
    {"rep", "(KWK_PREFIX shl 24) or (0 shl 16) or (0)"},
    {"if", "(KWK_DIR shl 24) or (0 shl 16) or (D_IF)"},
    {"else", "(KWK_DIR shl 24) or (0 shl 16) or (D_ELSE)"},
    {"end", "(KWK_DIR shl 24) or (0 shl 16) or (D_END)"},
    {"format", "(KWK_DIR shl 24) or (0 shl 16) or (D_FORMAT)"},
    {"use64", "(KWK_DIR shl 24) or (0 shl 16) or (D_USE64)"},
    {"section", "(KWK_DIR shl 24) or (0 shl 16) or (D_SECTION)"},
    {"public", "(KWK_DIR shl 24) or (0 shl 16) or (D_PUBLIC)"},
    {"extrn", "(KWK_DIR shl 24) or (0 shl 16) or (D_EXTRN)"},
    {"entry", "(KWK_DIR shl 24) or (0 shl 16) or (D_ENTRY)"},
    {"align", "(KWK_DIR shl 24) or (0 shl 16) or (D_ALIGN)"},
    {"db", "(KWK_DIR shl 24) or (0 shl 16) or (D_DB)"},
    {"dw", "(KWK_DIR shl 24) or (0 shl 16) or (D_DW)"},
    {"dd", "(KWK_DIR shl 24) or (0 shl 16) or (D_DD)"},
    {"dq", "(KWK_DIR shl 24) or (0 shl 16) or (D_DQ)"},
    {"rb", "(KWK_DIR shl 24) or (0 shl 16) or (D_RB)"},
    {"rw", "(KWK_DIR shl 24) or (0 shl 16) or (D_RW)"},
    {"rd", "(KWK_DIR shl 24) or (0 shl 16) or (D_RD)"},
    {"rq", "(KWK_DIR shl 24) or (0 shl 16) or (D_RQ)"},
    {"macro", "(KWK_DIR shl 24) or (0 shl 16) or (D_MACRO)"},
    {"local", "(KWK_DIR shl 24) or (0 shl 16) or (D_LOCAL)"},
    {"byte", "(KWK_SIZE shl 24) or (0 shl 16) or (1)"},
    {"word", "(KWK_SIZE shl 24) or (0 shl 16) or (2)"},
    {"dword", "(KWK_SIZE shl 24) or (0 shl 16) or (4)"},
    {"qword", "(KWK_SIZE shl 24) or (0 shl 16) or (8)"},
    {"short", "(KWK_JMOD shl 24) or (0 shl 16) or (JM_SHORT)"},
    {"near", "(KWK_JMOD shl 24) or (0 shl 16) or (JM_NEAR)"},
    {"use16", "(KWK_UNSUP shl 24)"},
    {"use32", "(KWK_UNSUP shl 24)"},
    {"equ", "(KWK_UNSUP shl 24)"},
    {"define", "(KWK_UNSUP shl 24)"},
    {"fix", "(KWK_UNSUP shl 24)"},
    {"rept", "(KWK_UNSUP shl 24)"},
    {"irp", "(KWK_UNSUP shl 24)"},
    {"irps", "(KWK_UNSUP shl 24)"},
    {"match", "(KWK_UNSUP shl 24)"},
    {"struc", "(KWK_UNSUP shl 24)"},
    {"purge", "(KWK_UNSUP shl 24)"},
    {"restore", "(KWK_UNSUP shl 24)"},
    {"restruc", "(KWK_UNSUP shl 24)"},
    {"include", "(KWK_UNSUP shl 24)"},
    {"times", "(KWK_UNSUP shl 24)"},
    {"virtual", "(KWK_UNSUP shl 24)"},
    {"label", "(KWK_UNSUP shl 24)"},
    {"org", "(KWK_UNSUP shl 24)"},
    {"du", "(KWK_UNSUP shl 24)"},
    {"dt", "(KWK_UNSUP shl 24)"},
    {"dp", "(KWK_UNSUP shl 24)"},
    {"df", "(KWK_UNSUP shl 24)"},
    {"rt", "(KWK_UNSUP shl 24)"},
    {"rp", "(KWK_UNSUP shl 24)"},
    {"rf", "(KWK_UNSUP shl 24)"},
    {"load", "(KWK_UNSUP shl 24)"},
    {"store", "(KWK_UNSUP shl 24)"},
    {"display", "(KWK_UNSUP shl 24)"},
    {"err", "(KWK_UNSUP shl 24)"},
    {"assert", "(KWK_UNSUP shl 24)"},
    {"heap", "(KWK_UNSUP shl 24)"},
    {"stack", "(KWK_UNSUP shl 24)"},
    {"forward", "(KWK_UNSUP shl 24)"},
    {"reverse", "(KWK_UNSUP shl 24)"},
    {"common", "(KWK_UNSUP shl 24)"},
    {"extern", "(KWK_UNSUP shl 24)"},
    {"global", "(KWK_UNSUP shl 24)"},
    {"resb", "(KWK_UNSUP shl 24)"},
    {"resd", "(KWK_UNSUP shl 24)"},
    {"resq", "(KWK_UNSUP shl 24)"},
    {"movzx", "(KWK_UNSUP shl 24)"},
    {"movsx", "(KWK_UNSUP shl 24)"},
    {"xchg", "(KWK_UNSUP shl 24)"},
    {"mul", "(KWK_UNSUP shl 24)"},
    {"div", "(KWK_UNSUP shl 24)"},
    {"idiv", "(KWK_UNSUP shl 24)"},
    {"int", "(KWK_UNSUP shl 24)"},
    {"syscall", "(KWK_UNSUP shl 24)"},
    {"loop", "(KWK_UNSUP shl 24)"},
    {"rax", "(KWK_REG shl 24) or (0) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"rcx", "(KWK_REG shl 24) or (1) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"rdx", "(KWK_REG shl 24) or (2) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"rbx", "(KWK_REG shl 24) or (3) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"rsp", "(KWK_REG shl 24) or (4) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"rbp", "(KWK_REG shl 24) or (5) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"rsi", "(KWK_REG shl 24) or (6) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"rdi", "(KWK_REG shl 24) or (7) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"eax", "(KWK_REG shl 24) or (0) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"ecx", "(KWK_REG shl 24) or (1) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"edx", "(KWK_REG shl 24) or (2) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"ebx", "(KWK_REG shl 24) or (3) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"esp", "(KWK_REG shl 24) or (4) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"ebp", "(KWK_REG shl 24) or (5) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"esi", "(KWK_REG shl 24) or (6) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"edi", "(KWK_REG shl 24) or (7) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"ax", "(KWK_REG shl 24) or (0) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"cx", "(KWK_REG shl 24) or (1) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"dx", "(KWK_REG shl 24) or (2) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"bx", "(KWK_REG shl 24) or (3) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"sp", "(KWK_REG shl 24) or (4) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"bp", "(KWK_REG shl 24) or (5) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"si", "(KWK_REG shl 24) or (6) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"di", "(KWK_REG shl 24) or (7) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"al", "(KWK_REG shl 24) or (0) or ((1) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"cl", "(KWK_REG shl 24) or (1) or ((1) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"dl", "(KWK_REG shl 24) or (2) or ((1) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"bl", "(KWK_REG shl 24) or (3) or ((1) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"ah", "(KWK_REG shl 24) or (4) or ((1) shl REGA_SIZE_SHIFT) or ((RF_HIGH) shl REGA_FL_SHIFT)"},
    {"ch", "(KWK_REG shl 24) or (5) or ((1) shl REGA_SIZE_SHIFT) or ((RF_HIGH) shl REGA_FL_SHIFT)"},
    {"dh", "(KWK_REG shl 24) or (6) or ((1) shl REGA_SIZE_SHIFT) or ((RF_HIGH) shl REGA_FL_SHIFT)"},
    {"bh", "(KWK_REG shl 24) or (7) or ((1) shl REGA_SIZE_SHIFT) or ((RF_HIGH) shl REGA_FL_SHIFT)"},
    {"spl", "(KWK_REG shl 24) or (4) or ((1) shl REGA_SIZE_SHIFT) or ((RF_REX) shl REGA_FL_SHIFT)"},
    {"bpl", "(KWK_REG shl 24) or (5) or ((1) shl REGA_SIZE_SHIFT) or ((RF_REX) shl REGA_FL_SHIFT)"},
    {"sil", "(KWK_REG shl 24) or (6) or ((1) shl REGA_SIZE_SHIFT) or ((RF_REX) shl REGA_FL_SHIFT)"},
    {"dil", "(KWK_REG shl 24) or (7) or ((1) shl REGA_SIZE_SHIFT) or ((RF_REX) shl REGA_FL_SHIFT)"},
    {"r8", "(KWK_REG shl 24) or (8) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r8d", "(KWK_REG shl 24) or (8) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r8w", "(KWK_REG shl 24) or (8) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r8b", "(KWK_REG shl 24) or (8) or ((1) shl REGA_SIZE_SHIFT) or ((RF_REX) shl REGA_FL_SHIFT)"},
    {"r9", "(KWK_REG shl 24) or (9) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r9d", "(KWK_REG shl 24) or (9) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r9w", "(KWK_REG shl 24) or (9) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r9b", "(KWK_REG shl 24) or (9) or ((1) shl REGA_SIZE_SHIFT) or ((RF_REX) shl REGA_FL_SHIFT)"},
    {"r10", "(KWK_REG shl 24) or (10) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r10d", "(KWK_REG shl 24) or (10) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r10w", "(KWK_REG shl 24) or (10) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r10b", "(KWK_REG shl 24) or (10) or ((1) shl REGA_SIZE_SHIFT) or ((RF_REX) shl REGA_FL_SHIFT)"},
    {"r11", "(KWK_REG shl 24) or (11) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r11d", "(KWK_REG shl 24) or (11) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r11w", "(KWK_REG shl 24) or (11) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r11b", "(KWK_REG shl 24) or (11) or ((1) shl REGA_SIZE_SHIFT) or ((RF_REX) shl REGA_FL_SHIFT)"},
    {"r12", "(KWK_REG shl 24) or (12) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r12d", "(KWK_REG shl 24) or (12) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r12w", "(KWK_REG shl 24) or (12) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r12b", "(KWK_REG shl 24) or (12) or ((1) shl REGA_SIZE_SHIFT) or ((RF_REX) shl REGA_FL_SHIFT)"},
    {"r13", "(KWK_REG shl 24) or (13) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r13d", "(KWK_REG shl 24) or (13) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r13w", "(KWK_REG shl 24) or (13) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r13b", "(KWK_REG shl 24) or (13) or ((1) shl REGA_SIZE_SHIFT) or ((RF_REX) shl REGA_FL_SHIFT)"},
    {"r14", "(KWK_REG shl 24) or (14) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r14d", "(KWK_REG shl 24) or (14) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r14w", "(KWK_REG shl 24) or (14) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r14b", "(KWK_REG shl 24) or (14) or ((1) shl REGA_SIZE_SHIFT) or ((RF_REX) shl REGA_FL_SHIFT)"},
    {"r15", "(KWK_REG shl 24) or (15) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r15d", "(KWK_REG shl 24) or (15) or ((4) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r15w", "(KWK_REG shl 24) or (15) or ((2) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
    {"r15b", "(KWK_REG shl 24) or (15) or ((1) shl REGA_SIZE_SHIFT) or ((RF_REX) shl REGA_FL_SHIFT)"},
    {"rip", "(KWK_REG shl 24) or (REG_RIP) or ((8) shl REGA_SIZE_SHIFT) or ((0) shl REGA_FL_SHIFT)"},
};
enum { N = sizeof KW / sizeof KW[0] };

static uint64_t khash(const char *s, uint64_t seed)
{
    uint64_t h = 0xcbf29ce484222325ull ^ seed;
    for (; *s; s++) {
        unsigned c = (unsigned char)*s;
        if (c >= 'A' && c <= 'Z') c |= 0x20;
        h ^= c;
        h *= 0x100000001b3ull;
    }
    h ^= h >> 33;
    h *= 0xff51afd7ed558ccdull;
    h ^= h >> 33;
    return h;
}

static unsigned pow2_at_least(unsigned v)
{
    unsigned p = 1;
    while (p < v) p <<= 1;
    return p;
}

int main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "usage: gen_tc_keywords OUT.inc\n");
        return 2;
    }
    unsigned m = pow2_at_least((N * 100 + 84) / 85);
    unsigned r = pow2_at_least((N + 3) / 4);
    unsigned maxlen = 0;
    for (int i = 0; i < N; i++) {
        size_t l = strlen(KW[i].name);
        if (l > maxlen) maxlen = (unsigned)l;
        for (int j = 0; j < i; j++)
            if (!strcmp(KW[i].name, KW[j].name)) {
                fprintf(stderr, "duplicate keyword %s\n", KW[i].name);
                return 1;
            }
    }
    int *slot_of = malloc(sizeof(int) * m);
    unsigned *d0 = malloc(sizeof(unsigned) * r), *d1 = malloc(sizeof(unsigned) * r);
    int *order = malloc(sizeof(int) * r), *count = malloc(sizeof(int) * r);
    uint64_t seed;
    for (seed = 0;; seed++) {
        for (unsigned b = 0; b < r; b++) count[b] = 0, order[b] = (int)b;
        for (int i = 0; i < N; i++) count[khash(KW[i].name, seed) & (r - 1)]++;
        for (unsigned a = 1; a < r; a++) /* stable insertion sort, largest first */
            for (unsigned b = a; b > 0 && count[order[b]] > count[order[b - 1]]; b--) {
                int t = order[b]; order[b] = order[b - 1]; order[b - 1] = t;
            }
        for (unsigned s = 0; s < m; s++) slot_of[s] = -1;
        int ok = 1;
        for (unsigned bi = 0; bi < r && ok; bi++) {
            unsigned b = (unsigned)order[bi];
            d0[b] = d1[b] = 0;
            if (!count[b]) continue;
            int placed = 0;
            for (unsigned d = 0; d < m * m && !placed; d++) {
                unsigned a0 = d / m, a1 = d % m, slots[64], k = 0;
                int fit = 1;
                for (int i = 0; i < N && fit; i++) {
                    uint64_t h = khash(KW[i].name, seed);
                    if ((h & (r - 1)) != b) continue;
                    unsigned f1 = (unsigned)(h >> 24) & (m - 1);
                    unsigned f2 = ((unsigned)(h >> 44) & (m - 1)) | 1;
                    unsigned s = (f1 + a0 * f2 + a1) & (m - 1);
                    if (slot_of[s] >= 0) fit = 0;
                    for (unsigned q = 0; q < k && fit; q++)
                        if (slots[q] == s) fit = 0;
                    if (fit) slots[k++] = s;
                }
                if (!fit) continue;
                k = 0;
                for (int i = 0; i < N; i++) {
                    if ((khash(KW[i].name, seed) & (r - 1)) == b) slot_of[slots[k++]] = i;
                }
                d0[b] = a0;
                d1[b] = a1;
                placed = 1;
            }
            if (!placed) ok = 0;
        }
        if (ok) break;
    }
    FILE *f = fopen(argv[1], "w");
    if (!f) {
        perror(argv[1]);
        return 1;
    }
    fprintf(f, "; tc_keywords.inc - assembler keyword table, CHD perfect hash.\n"
               "; Generated by tools/gen_tc_keywords.c (the owner of the keyword list and\n"
               "; of the hash; see its header); verified by make tables-verify.  Do not edit.\n"
               ";\n"
               "; tck_disp: TCK_BUCKETS x {d0 u16, d1 u16}\n"
               "; tck_slots: TCK_SLOTS x {name offset u16, length u8, 0, value u32};\n"
               ";   length 0 marks an empty slot\n"
               "; tck_names: lowercase names\n\n");
    fprintf(f, "TCK_COUNT   = %d\nTCK_SLOTS   = %u\nTCK_BUCKETS = %u\nTCK_MAXLEN  = %u\nTCK_SEED    = %llu\n\n",
            N, m, r, maxlen, (unsigned long long)seed);
    fprintf(f, "align 4\ntck_disp:\n");
    for (unsigned b = 0; b < r; b++) fprintf(f, "    dw %u, %u\n", d0[b], d1[b]);
    fprintf(f, "align 8\ntck_slots:\n");
    unsigned *off = malloc(sizeof(unsigned) * N), o = 0;
    for (int i = 0; i < N; i++) off[i] = o, o += (unsigned)strlen(KW[i].name);
    for (unsigned s = 0; s < m; s++) {
        int i = slot_of[s];
        if (i < 0)
            fprintf(f, "    dw 0\n    db 0, 0\n    dd 0\n");
        else
            fprintf(f, "    dw %u\n    db %u, 0\n    dd %s            ; %s\n", off[i],
                    (unsigned)strlen(KW[i].name), KW[i].value, KW[i].name);
    }
    fprintf(f, "tck_names:\n");
    for (int i = 0; i < N; i++) fprintf(f, "    db '%s'\n", KW[i].name);
    fclose(f);
    return 0;
}
