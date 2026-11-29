; composition_u32 host test - composition/IME state, Unicode boundaries and
; the app adapter.  No runtime, no allocation: static records only.

format ELF64
use64

include '../lib/text/composition_u32.inc'
include '../lib/text/dict_fst.inc'
include '../apps/ime_cmds.inc'

extrn composition_init
extrn composition_reset
extrn composition_focus
extrn composition_key
extrn composition_text
extrn composition_select
extrn composition_move
extrn composition_backspace
extrn composition_delete
extrn composition_set_preedit
extrn composition_pending_len
extrn composition_commit
extrn composition_status
extrn dict_fst_build
extrn grapheme_count
extrn app_ime_key
extrn app_ime_text
extrn app_ime_focus
extrn app_ime_status
extrn app_ime_commit
extrn app_ime_cancel

NWORDS = 7
WORK_CAP = 64

section '.text' executable
public _start
_start:
    cld

    ; Build the immutable dictionary over the ordered word table.
    lea rax, [payloads]
    mov [dict + D_PAYLOADS], rax
    mov dword [dict + D_PAYLOAD_CAP], 16
    lea rax, [nodes]
    mov [build + DB_NODES], rax
    mov dword [build + DB_NODE_CAP], 128
    lea rax, [tedges]
    mov [build + DB_TEDGES], rax
    mov dword [build + DB_TEDGE_CAP], 256
    lea rax, [class_of]
    mov [build + DB_CLASS], rax
    lea rax, [states]
    mov [build + DB_STATES], rax
    mov dword [build + DB_STATE_CAP], 128
    lea rax, [sedges]
    mov [build + DB_SEDGES], rax
    mov dword [build + DB_SEDGE_CAP], 256
    lea rax, [hash_slots]
    mov [build + DB_HASH], rax
    mov dword [build + DB_HASH_CAP], 512
    lea rax, [state_hash]
    mov [build + DB_STATE_HASH], rax
    lea rax, [cstack]
    mov [build + DB_STACK], rax
    mov dword [build + DB_STACK_CAP], 128
    lea rdi, [build]
    lea rsi, [words]
    mov edx, NWORDS
    lea rcx, [dict]
    call dict_fst_build
    test eax, eax
    jnz fail1
    cmp dword [dict + D_WORD_COUNT], NWORDS
    jne fail1

    ; Two independent configs, then a third with a two-candidate bound.
    lea rax, [dict]
    mov [cfg_a + CC_DICT], rax
    mov [cfg_b + CC_DICT], rax
    mov [cfg_c + CC_DICT], rax
    lea rax, [words]
    mov [cfg_a + CC_WORDS], rax
    mov [cfg_b + CC_WORDS], rax
    mov [cfg_c + CC_WORDS], rax
    mov dword [cfg_a + CC_MAXCAND], COMP_CAND_MAX
    mov dword [cfg_b + CC_MAXCAND], COMP_CAND_MAX
    mov dword [cfg_c + CC_MAXCAND], 2
    mov dword [cfg_a + CC_WORD_COUNT], NWORDS
    mov dword [cfg_b + CC_WORD_COUNT], NWORDS
    mov dword [cfg_c + CC_WORD_COUNT], NWORDS
    lea rax, [work_a]
    mov [cfg_a + CC_WORK], rax
    lea rax, [work_b]
    mov [cfg_b + CC_WORK], rax
    lea rax, [work_c]
    mov [cfg_c + CC_WORK], rax
    mov dword [cfg_a + CC_WORK_CAP], WORK_CAP
    mov dword [cfg_b + CC_WORK_CAP], WORK_CAP
    mov dword [cfg_c + CC_WORK_CAP], WORK_CAP

    lea rdi, [comp_a]
    lea rsi, [cfg_a]
    call composition_init
    test eax, eax
    jnz fail2
    lea rdi, [comp_b]
    lea rsi, [cfg_b]
    call composition_init
    test eax, eax
    jnz fail2
    lea rdi, [comp_c]
    lea rsi, [cfg_c]
    call composition_init
    test eax, eax
    jnz fail2

    ; ---------------------------------------------------- interleaved input
    lea rdi, [comp_a]
    mov esi, 1
    mov edx, 100
    call composition_focus
    cmp eax, COMP_ACT_FOCUS
    jne fail3
    lea rdi, [comp_b]
    mov esi, 2
    mov edx, 200
    call composition_focus
    cmp eax, COMP_ACT_FOCUS
    jne fail3

    lea rdi, [comp_a]
    mov esi, 'c'
    call app_ime_key
    cmp eax, COMP_ACT_UPDATE
    jne fail4
    lea rdi, [comp_b]
    mov esi, 'b'
    call app_ime_key
    cmp eax, COMP_ACT_UPDATE
    jne fail4
    lea rdi, [comp_a]
    mov esi, 'a'
    call app_ime_key
    cmp eax, COMP_ACT_UPDATE
    jne fail4

    lea rdi, [comp_a]
    lea rsi, [status]
    call app_ime_status
    test eax, eax
    jnz fail5
    cmp dword [status + CS_ACTIVE], 1
    jne fail5
    cmp dword [status + CS_PREEDIT_LEN], 2
    jne fail5
    cmp dword [status + CS_CURSOR], 2
    jne fail5
    cmp dword [status + CS_CAND_COUNT], 3
    jne fail5
    cmp dword [status + CS_SELECTED], 0
    jne fail5
    cmp dword [status + CS_FOCUS_OWNER], 1
    jne fail5
    cmp dword [status + CS_FOCUS_TOKEN], 100
    jne fail5
    cmp dword [status + CS_COMMIT_LEN], 2
    jne fail5
    test dword [status + CS_FLAGS], COMP_F_CAND_OVERFLOW or COMP_F_CAND_TRUNC
    jnz fail5
    cmp dword [comp_a + C_PREEDIT_LEN], 2
    jne fail5
    cmp byte [comp_a + C_PREEDIT], 'c'
    jne fail5
    cmp byte [comp_a + C_PREEDIT + 1], 'a'
    jne fail5

    ; Candidate entries are bounded IDs and ranks with copied UTF-8 text.
    cmp dword [comp_a + C_CANDS + 0 * CE_SIZE + CE_ID], 4
    jne fail6
    cmp dword [comp_a + C_CANDS + 0 * CE_SIZE + CE_RANK], 0
    jne fail6
    cmp dword [comp_a + C_CANDS + 0 * CE_SIZE + CE_LEN], 2
    jne fail6
    cmp dword [comp_a + C_CANDS + 1 * CE_SIZE + CE_ID], 5
    jne fail6
    cmp dword [comp_a + C_CANDS + 1 * CE_SIZE + CE_RANK], 1
    jne fail6
    cmp dword [comp_a + C_CANDS + 1 * CE_SIZE + CE_LEN], 5
    jne fail6
    cmp dword [comp_a + C_CANDS + 2 * CE_SIZE + CE_ID], 6
    jne fail6
    cmp dword [comp_a + C_CANDS + 2 * CE_SIZE + CE_RANK], 2
    jne fail6
    cmp dword [comp_a + C_CANDS + 2 * CE_SIZE + CE_LEN], 3
    jne fail6
    mov eax, [comp_a + C_CANDS + 1 * CE_SIZE + CE_OFF]
    lea rdi, [comp_a + C_CAND_BYTES]
    add rdi, rax
    lea rsi, [w_cafe]
    mov ecx, w_cafe_len
    call mem_equal
    test eax, eax
    jz fail6

    ; B still owns its own independent preedit and candidate.
    lea rdi, [comp_b]
    lea rsi, [status]
    call composition_status
    test eax, eax
    jnz fail7
    cmp dword [status + CS_PREEDIT_LEN], 1
    jne fail7
    cmp dword [status + CS_CAND_COUNT], 1
    jne fail7
    cmp dword [comp_b + C_PREEDIT], 'b'
    jne fail7
    cmp dword [comp_b + C_CANDS + CE_ID], 3
    jne fail7

    ; ------------------------------------------ candidate select and commit
    lea rdi, [comp_a]
    mov esi, 2
    call composition_select
    cmp eax, COMP_ACT_CANDIDATES
    jne fail8
    lea rdi, [comp_a]
    mov esi, 13
    call app_ime_key
    cmp eax, COMP_ACT_COMMIT
    jne fail8
    lea rdi, [comp_a]
    lea rsi, [status]
    call composition_status
    cmp dword [status + CS_COMMIT_MODE], 1
    jne fail8
    cmp dword [status + CS_COMMIT_LEN], 3
    jne fail8

    lea rax, [doc_a_buf]
    mov [doc_a + ID_BUF], rax
    mov dword [doc_a + ID_CAP], 32
    mov dword [doc_a + ID_LEN], 2
    mov dword [doc_a + ID_CURSOR], 1
    mov byte [doc_a_buf], 'x'
    mov byte [doc_a_buf + 1], 'y'
    lea rdi, [comp_a]
    lea rsi, [doc_a]
    call app_ime_commit
    test eax, eax
    jnz fail9
    cmp rdx, 3
    jne fail9
    cmp dword [doc_a + ID_LEN], 5
    jne fail9
    cmp dword [doc_a + ID_CURSOR], 4
    jne fail9
    lea rdi, [doc_a_buf]
    lea rsi, [doc_xcaty]
    mov ecx, 5
    call mem_equal
    test eax, eax
    jz fail9

    ; Committed composition is empty and B was not disturbed.
    lea rdi, [comp_a]
    lea rsi, [status]
    call composition_status
    cmp dword [status + CS_ACTIVE], 0
    jne fail10
    cmp dword [status + CS_PREEDIT_LEN], 0
    jne fail10
    cmp dword [status + CS_CAND_COUNT], 0
    jne fail10
    cmp dword [status + CS_COMMIT_LEN], 0
    jne fail10
    lea rdi, [comp_a]
    lea rsi, [doc_a]
    call app_ime_commit
    test eax, eax
    jnz fail10
    test rdx, rdx
    jnz fail10
    lea rdi, [comp_b]
    lea rsi, [status]
    call composition_status
    cmp dword [status + CS_PREEDIT_LEN], 1
    jne fail10

    ; Escape cancels only B's preedit.
    lea rdi, [comp_b]
    mov esi, 27
    call app_ime_key
    cmp eax, COMP_ACT_CANCEL
    jne fail11
    lea rdi, [comp_b]
    lea rsi, [status]
    call composition_status
    cmp dword [status + CS_PREEDIT_LEN], 0
    jne fail11
    cmp dword [status + CS_CAND_COUNT], 0
    jne fail11

    ; ------------------------------------ grapheme-safe cursor and backspace
    lea rdi, [comp_a]
    lea rsi, [uni_comb]
    mov edx, uni_comb_len
    call composition_set_preedit
    cmp eax, COMP_ACT_UPDATE
    jne fail12
    cmp dword [comp_a + C_CURSOR], 4
    jne fail12
    lea rdi, [comp_a]
    mov esi, -1
    call composition_move
    cmp eax, COMP_ACT_UPDATE
    jne fail13
    cmp dword [comp_a + C_CURSOR], 3
    jne fail13
    lea rdi, [comp_a]
    mov esi, -1
    call composition_move
    cmp eax, COMP_ACT_UPDATE
    jne fail13
    cmp dword [comp_a + C_CURSOR], 0
    jne fail13
    lea rdi, [comp_a]
    mov esi, -1
    call composition_move
    test eax, eax
    jnz fail13
    cmp dword [comp_a + C_CURSOR], 0
    jne fail13
    lea rdi, [comp_a]
    mov esi, 1
    call composition_move
    cmp dword [comp_a + C_CURSOR], 3
    jne fail14
    lea rdi, [comp_a]
    mov esi, 1
    call composition_move
    cmp dword [comp_a + C_CURSOR], 4
    jne fail14
    lea rdi, [comp_a]
    call composition_backspace
    cmp eax, COMP_ACT_UPDATE
    jne fail15
    cmp dword [comp_a + C_PREEDIT_LEN], 3
    jne fail15
    cmp dword [comp_a + C_CURSOR], 3
    jne fail15
    lea rdi, [comp_a]
    call composition_backspace
    cmp eax, COMP_ACT_UPDATE
    jne fail15
    cmp dword [comp_a + C_PREEDIT_LEN], 0
    jne fail15
    cmp dword [comp_a + C_CURSOR], 0
    jne fail15

    ; Emoji ZWJ sequence and a regional-indicator pair are one cluster each.
    lea rdi, [comp_a]
    lea rsi, [emoji_zwj]
    mov edx, emoji_zwj_len
    call composition_set_preedit
    cmp eax, COMP_ACT_UPDATE
    jne fail16
    lea rdi, [emoji_zwj]
    mov esi, emoji_zwj_len
    call grapheme_count
    cmp eax, 1
    jne fail16
    lea rdi, [comp_a]
    call composition_backspace
    cmp dword [comp_a + C_PREEDIT_LEN], 0
    jne fail16
    lea rdi, [comp_a]
    lea rsi, [flag_us]
    mov edx, flag_us_len
    call composition_set_preedit
    cmp eax, COMP_ACT_UPDATE
    jne fail17
    lea rdi, [flag_us]
    mov esi, flag_us_len
    call grapheme_count
    cmp eax, 1
    jne fail17
    lea rdi, [comp_a]
    call composition_backspace
    cmp dword [comp_a + C_PREEDIT_LEN], 0
    jne fail17

    ; Unicode scalar input through the app text entry point.
    lea rdi, [comp_a]
    mov esi, 0x03B1
    call app_ime_text
    cmp eax, COMP_ACT_UPDATE
    jne fail18
    lea rdi, [comp_a]
    mov esi, 0x0301
    call app_ime_text
    cmp eax, COMP_ACT_UPDATE
    jne fail18
    cmp dword [comp_a + C_PREEDIT_LEN], 4
    jne fail18
    lea rdi, [comp_a + C_PREEDIT]
    mov esi, 4
    call grapheme_count
    cmp eax, 1
    jne fail18
    lea rdi, [comp_a]
    call composition_backspace
    cmp dword [comp_a + C_PREEDIT_LEN], 0
    jne fail18
    lea rdi, [comp_a]
    mov esi, 0xD800
    call composition_text
    cmp eax, COMP_E_UTF8
    jne fail18

    ; ---------------------------------------- Unicode candidate completion
    lea rdi, [comp_a]
    lea rsi, [uni_caf]
    mov edx, uni_caf_len
    call composition_set_preedit
    cmp eax, COMP_ACT_UPDATE
    jne fail19
    lea rdi, [comp_a]
    mov esi, 0x00E9
    call app_ime_text
    cmp eax, COMP_ACT_UPDATE
    jne fail19
    cmp dword [comp_a + C_PREEDIT_LEN], 5
    jne fail19
    cmp dword [comp_a + C_CAND_COUNT], 1
    jne fail19
    cmp dword [comp_a + C_CANDS + CE_ID], 5
    jne fail19
    cmp dword [comp_a + C_CANDS + CE_LEN], 5
    jne fail19
    mov eax, [comp_a + C_CANDS + CE_OFF]
    lea rdi, [comp_a + C_CAND_BYTES]
    add rdi, rax
    lea rsi, [w_cafe]
    mov ecx, w_cafe_len
    call mem_equal
    test eax, eax
    jz fail19

    lea rax, [doc_b_buf]
    mov [doc_b + ID_BUF], rax
    mov dword [doc_b + ID_CAP], 8
    mov dword [doc_b + ID_LEN], 0
    mov dword [doc_b + ID_CURSOR], 0
    lea rdi, [comp_a]
    mov esi, 13
    call app_ime_key
    cmp eax, COMP_ACT_COMMIT
    jne fail20
    lea rdi, [comp_a]
    lea rsi, [doc_b]
    call app_ime_commit
    test eax, eax
    jnz fail20
    cmp rdx, 5
    jne fail20
    cmp dword [doc_b + ID_LEN], 5
    jne fail20
    lea rdi, [doc_b_buf]
    lea rsi, [w_cafe]
    mov ecx, 5
    call mem_equal
    test eax, eax
    jz fail20

    ; ------------------------------------------------------- space commits
    lea rdi, [comp_a]
    lea rsi, [uni_c]
    mov edx, 1
    call composition_set_preedit
    cmp eax, COMP_ACT_UPDATE
    jne fail21
    cmp dword [comp_a + C_CAND_COUNT], 3
    jne fail21
    lea rdi, [comp_a]
    mov esi, 9
    call app_ime_key
    cmp eax, COMP_ACT_CANDIDATES
    jne fail21
    cmp dword [comp_a + C_SELECTED], 1
    jne fail21
    lea rdi, [comp_a]
    mov esi, 0x102
    call app_ime_key
    cmp dword [comp_a + C_SELECTED], 2
    jne fail21
    lea rdi, [comp_a]
    mov esi, 0x101
    call app_ime_key
    cmp dword [comp_a + C_SELECTED], 1
    jne fail21
    lea rdi, [comp_a]
    mov esi, 32
    call app_ime_key
    cmp eax, COMP_ACT_COMMIT
    jne fail21
    mov dword [doc_b + ID_CAP], 16
    lea rdi, [comp_a]
    lea rsi, [doc_b]
    call app_ime_commit
    test eax, eax
    jnz fail21
    cmp rdx, 5
    jne fail21
    cmp dword [doc_b + ID_LEN], 10
    jne fail21
    lea rdi, [doc_b_buf + 5]
    lea rsi, [w_cafe]
    mov ecx, 5
    call mem_equal
    test eax, eax
    jz fail21

    ; -------------------------------------------------- focus change cancels
    lea rdi, [comp_b]
    lea rsi, [uni_cat]
    mov edx, 3
    call composition_set_preedit
    cmp eax, COMP_ACT_UPDATE
    jne fail22
    lea rdi, [comp_b]
    mov esi, 13
    call app_ime_key
    cmp eax, COMP_ACT_COMMIT
    jne fail22
    lea rdi, [comp_b]
    mov esi, 3
    mov edx, 999
    call app_ime_focus
    test eax, eax
    jnz fail22
    lea rdi, [comp_b]
    lea rsi, [status]
    call app_ime_status
    test eax, eax
    jnz fail22
    cmp dword [status + CS_ACTIVE], 0
    jne fail22
    cmp dword [status + CS_PREEDIT_LEN], 0
    jne fail22
    cmp dword [status + CS_COMMIT_MODE], 0
    jne fail22
    cmp dword [status + CS_COMMIT_LEN], 0
    jne fail22
    cmp dword [status + CS_FOCUS_OWNER], 3
    jne fail22
    cmp dword [status + CS_FOCUS_TOKEN], 999
    jne fail22
    lea rdi, [comp_b]
    lea rsi, [doc_b]
    call app_ime_commit
    test eax, eax
    jnz fail22
    test rdx, rdx
    jnz fail22

    ; ------------------------------------------------------- capacity limits
    lea rdi, [comp_b]
    call composition_reset
    test eax, eax
    jnz fail23
    xor r12d, r12d
.fill_preedit:
    cmp r12d, COMP_PREEDIT_CAP
    jae .preedit_full
    lea rdi, [comp_b]
    mov esi, 'x'
    call app_ime_key
    cmp eax, COMP_ACT_UPDATE
    jne fail23
    inc r12d
    jmp .fill_preedit
.preedit_full:
    lea rdi, [comp_b]
    mov esi, 'x'
    call app_ime_key
    cmp eax, COMP_E_CAP
    jne fail23
    cmp dword [comp_b + C_PREEDIT_LEN], COMP_PREEDIT_CAP
    jne fail23
    lea rdi, [comp_b]
    mov esi, 'x'
    call composition_text
    cmp eax, COMP_E_CAP
    jne fail23
    lea rdi, [comp_b]
    lea rsi, [status]
    call composition_status
    cmp dword [status + CS_PREEDIT_LEN], COMP_PREEDIT_CAP
    jne fail23

    ; A prefix with more completions than maxcand is reported, not unbounded.
    lea rdi, [comp_c]
    mov esi, 4
    mov edx, 400
    call composition_focus
    test eax, eax
    js fail24
    lea rdi, [comp_c]
    lea rsi, [uni_a]
    mov edx, 1
    call composition_set_preedit
    cmp eax, COMP_ACT_UPDATE
    jne fail24
    cmp dword [comp_c + C_CAND_COUNT], 0
    jne fail24
    test dword [comp_c + C_FLAGS], COMP_F_CAND_OVERFLOW
    jz fail24

    ; Document capacity is checked before shifting; the composition can retry.
    lea rdi, [comp_a]
    lea rsi, [uni_cat]
    mov edx, 3
    call composition_set_preedit
    cmp eax, COMP_ACT_UPDATE
    jne fail25
    lea rdi, [comp_a]
    mov esi, 13
    call app_ime_key
    cmp eax, COMP_ACT_COMMIT
    jne fail25
    mov dword [doc_b + ID_CAP], 7
    lea rdi, [comp_a]
    lea rsi, [doc_b]
    call app_ime_commit
    cmp eax, IME_E_DOC_CAP
    jne fail25
    cmp dword [doc_b + ID_LEN], 10
    jne fail25
    cmp dword [comp_a + C_PREEDIT_LEN], 3
    jne fail25
    cmp dword [comp_a + C_COMMIT_MODE], 1
    jne fail25
    mov dword [doc_b + ID_CAP], 16
    lea rdi, [comp_a]
    lea rsi, [doc_b]
    call app_ime_commit
    test eax, eax
    jnz fail25
    cmp rdx, 3
    jne fail25
    cmp dword [doc_b + ID_LEN], 13
    jne fail25
    cmp dword [doc_b + ID_CURSOR], 13
    jne fail25

    ; Insertion never splits a grapheme; an interior cursor is rejected.
    lea rax, [doc_comb_buf]
    mov [doc_comb + ID_BUF], rax
    mov dword [doc_comb + ID_CAP], 16
    mov dword [doc_comb + ID_LEN], 3
    mov dword [doc_comb + ID_CURSOR], 1
    mov byte [doc_comb_buf], 'e'
    mov byte [doc_comb_buf + 1], 0xCC
    mov byte [doc_comb_buf + 2], 0x81
    lea rdi, [comp_a]
    lea rsi, [uni_a]
    mov edx, 1
    call composition_set_preedit
    cmp eax, COMP_ACT_UPDATE
    jne fail26
    lea rdi, [comp_a]
    mov esi, 13
    call app_ime_key
    cmp eax, COMP_ACT_COMMIT
    jne fail26
    lea rdi, [comp_a]
    lea rsi, [doc_comb]
    call app_ime_commit
    cmp eax, IME_E_BOUNDARY
    jne fail26
    cmp dword [doc_comb + ID_LEN], 3
    jne fail26
    cmp dword [comp_a + C_PREEDIT_LEN], 1
    jne fail26
    mov dword [doc_comb + ID_CURSOR], 3
    lea rdi, [comp_a]
    lea rsi, [doc_comb]
    call app_ime_commit
    test eax, eax
    jnz fail26
    cmp rdx, 1
    jne fail26
    cmp dword [doc_comb + ID_LEN], 4
    jne fail26
    cmp dword [doc_comb + ID_CURSOR], 4
    jne fail26
    mov byte [doc_comb_buf + 3], 'a'
    ; doc_comb_buf must equal "e\xCC\x81a"
    lea rdi, [doc_comb_buf]
    lea rsi, [uni_comb_e]
    mov ecx, 4
    call mem_equal
    test eax, eax
    jz fail26

    ; ----------------------------------------------------- argument checks
    lea rdi, [comp_a]
    lea rsi, [status]
    call app_ime_status
    test eax, eax
    jnz fail27
    cmp dword [status + CS_PREEDIT_CAP], COMP_PREEDIT_CAP
    jne fail27
    cmp dword [status + CS_CAND_CAP], COMP_CAND_MAX
    jne fail27
    xor edi, edi
    lea rsi, [doc_a]
    call app_ime_commit
    cmp eax, IME_E_ARGS
    jne fail28
    xor edi, edi
    call app_ime_cancel
    cmp eax, IME_E_ARGS
    jne fail28
    lea rdi, [comp_a]
    lea rsi, [status]
    call composition_status
    test eax, eax
    jnz fail28
    cmp dword [comp_a + C_PREEDIT_LEN], 0
    jne fail28

    xor edi, edi
    jmp exit

; ------------------------------------------------------------- helpers -----
; rdi=a, rsi=b, ecx=len -> eax 1 equal / 0 different.
mem_equal:
    test ecx, ecx
    jz .yes
    repe cmpsb
    jne .no
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

fail1:  mov edi, 1
        jmp exit
fail2:  mov edi, 2
        jmp exit
fail3:  mov edi, 3
        jmp exit
fail4:  mov edi, 4
        jmp exit
fail5:  mov edi, 5
        jmp exit
fail6:  mov edi, 6
        jmp exit
fail7:  mov edi, 7
        jmp exit
fail8:  mov edi, 8
        jmp exit
fail9:  mov edi, 9
        jmp exit
fail10: mov edi, 10
        jmp exit
fail11: mov edi, 11
        jmp exit
fail12: mov edi, 12
        jmp exit
fail13: mov edi, 13
        jmp exit
fail14: mov edi, 14
        jmp exit
fail15: mov edi, 15
        jmp exit
fail16: mov edi, 16
        jmp exit
fail17: mov edi, 17
        jmp exit
fail18: mov edi, 18
        jmp exit
fail19: mov edi, 19
        jmp exit
fail20: mov edi, 20
        jmp exit
fail21: mov edi, 21
        jmp exit
fail22: mov edi, 22
        jmp exit
fail23: mov edi, 23
        jmp exit
fail24: mov edi, 24
        jmp exit
fail25: mov edi, 25
        jmp exit
fail26: mov edi, 26
        jmp exit
fail27: mov edi, 27
        jmp exit
fail28: mov edi, 28
        jmp exit
exit:
    mov eax, 60
    syscall

section '.data' writeable
w_a:        db "a"
w_a_len = $ - w_a
w_ab:       db "ab"
w_ab_len = $ - w_ab
w_abc:      db "abc"
w_abc_len = $ - w_abc
w_b:        db "b"
w_b_len = $ - w_b
w_ca:       db "ca"
w_ca_len = $ - w_ca
w_cafe:     db "caf", 0xC3, 0xA9
w_cafe_len = $ - w_cafe
w_cat:      db "cat"
w_cat_len = $ - w_cat

align 8
words:
    dq w_a
    dd w_a_len, 0
    dq w_ab
    dd w_ab_len, 1
    dq w_abc
    dd w_abc_len, 2
    dq w_b
    dd w_b_len, 3
    dq w_ca
    dd w_ca_len, 4
    dq w_cafe
    dd w_cafe_len, 5
    dq w_cat
    dd w_cat_len, 6

doc_xcaty:      db "xcaty"
uni_comb:       db 'a', 0xCC, 0x81, 'b'
uni_comb_len = $ - uni_comb
emoji_zwj:      db 0xF0, 0x9F, 0x91, 0xA9, 0xE2, 0x80, 0x8D, 0xF0, 0x9F, 0x92, 0xBB
emoji_zwj_len = $ - emoji_zwj
flag_us:        db 0xF0, 0x9F, 0x87, 0xBA, 0xF0, 0x9F, 0x87, 0xB8
flag_us_len = $ - flag_us
uni_caf:        db 'c', 'a', 'f'
uni_caf_len = $ - uni_caf
uni_c:          db 'c'
uni_a:          db 'a'
uni_cat:        db "cat"
uni_comb_e:     db 'e', 0xCC, 0x81, 'a'

section '.bss' writeable align 16
build:      rb DB_SIZE
dict:       rb DICT_SIZE
nodes:      rb 128 * NODE_SIZE
tedges:     rb 256 * TRIE_EDGE_SIZE
class_of:   rb 128 * 4
states:     rb 128 * STATE_SIZE
sedges:     rb 256 * STATE_EDGE_SIZE
hash_slots: rb 512 * 4
state_hash: rb 128 * 8
cstack:     rb 128 * 8
payloads:   rb 16 * 4

cfg_a:      rb CC_SIZE
cfg_b:      rb CC_SIZE
cfg_c:      rb CC_SIZE
work_a:     rb WORK_CAP * 8
work_b:     rb WORK_CAP * 8
work_c:     rb WORK_CAP * 8

comp_a:     rb C_SIZE
comp_b:     rb C_SIZE
comp_c:     rb C_SIZE
status:     rb CS_SIZE

doc_a:      rb ID_SIZE
doc_b:      rb ID_SIZE
doc_comb:   rb ID_SIZE
doc_a_buf:  rb 64
doc_b_buf:  rb 64
doc_comb_buf: rb 16
