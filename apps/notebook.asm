; notebook.asm - the ten notebooks: open, switch, edit, debounced save.
;
; Notebook d (0..9) is one Markdown document (apps/notebook_doc.asm MDOC)
; stored as the object "/notebook-<d>.md" in collection 1.  It is created
; on first use with the content "# Notebook <d>\n".  Command cells are
; fenced blocks with the info string `run`; their outputs follow directly
; (apps/notebook_out.asm).  This module is the single owner of the
; notebooks' records: their documents, fs object ids, scroll positions and
; save deadlines.
;
; Persistence.  An edit schedules a save NB_SAVE_DELAY_NS after the last
; change (the debounce runs on ui_task's park deadline: nb_poll returns the
; earliest due time, app_poll folds it into its own); switching notebooks
; saves the one being left at once.  A save reads the document into one
; contiguous span and publishes it with fs_replace, which commits all bytes
; and the exact length in one filesystem transaction, so a crash leaves
; either the old or the new notebook, never a mix.  Cost: O(n) copy per
; save of an n-byte notebook, at most twice a second while output streams.
;
; Loading reads the stored bytes straight into piece-tree chunks
; (mdoc_load); the index is built by the first mdoc_sync.  A notebook stays
; loaded once opened (ten documents at most), so switching back keeps its
; scroll position and its derived index and layouts.
;
; Ownership: ui_task only.

format ELF64
use64

include 'defs.inc'
include 'runtime/wait.inc'
include 'apps/notebook.inc'

extrn mdoc_init
extrn mdoc_free
extrn mdoc_bytes
extrn mdoc_edit
extrn mdoc_read
extrn mdoc_load
extrn mdoc_scratch
extrn fs_find
extrn fs_create
extrn fs_stat
extrn fs_read
extrn ui_fs_op
extrn fs_replace
extrn time_now_ns

public nb_init
public nb_ensure
public nb_current
public nb_record
public nb_open
public nb_switch
public nb_edit
public nb_append
public nb_changed
public nb_poll
public nb_save
public nb_clear
public nb_name
public nb_index_of_name

NB_HISTORY      = 64                ; undo entries kept per notebook
NB_HISTORY_BUDGET = 16 shl 20       ; retained piece-tree growth for undo
NB_COLLECTION   = 1
NB_TYPE         = 1

section '.text' executable

; nb_init() -> eax nb_open status: boot shows notebook 1, read or created
; here (app_init runs after the filesystem is mounted).
nb_init:
    mov dword [nb_cur], 1
    mov edi, 1
    jmp nb_open

; nb_ensure() -> eax nb_open status of the current notebook.  Every
; ui_task pass calls it before touching the shown notebook, so a notebook
; whose open failed (storage full, no memory) is retried instead of being
; used unopened.

nb_ensure:
    mov edi, [nb_cur]
    jmp nb_open

; -> eax current notebook digit
nb_current:
    mov eax, [nb_cur]
    ret

; edi = digit -> rax NB record (NB_DOC is its MDOC)
nb_record:
    mov eax, edi
    imul rax, rax, NB_SIZE
    lea rax, [nb_table + rax]
    ret

; edi = digit, rsi = out buffer (NB_NAME_MAX bytes) -> eax name length.
nb_name:
    lea rdx, [nb_name_tpl]
    xor ecx, ecx
.copy:
    mov al, [rdx + rcx]
    mov [rsi + rcx], al
    inc ecx
    cmp ecx, nb_name_tpl_end - nb_name_tpl
    jb .copy
    lea eax, [rdi + '0']
    mov [rsi + NB_DIGIT_AT], al
    mov eax, nb_name_tpl_end - nb_name_tpl
    ret

; rdi = name, esi = length -> eax digit when the name is a notebook's
; object name, else -1.
nb_index_of_name:
    cmp esi, nb_name_tpl_end - nb_name_tpl
    jne .no
    xor ecx, ecx
.cmp:
    cmp ecx, nb_name_tpl_end - nb_name_tpl
    jae .digit
    cmp ecx, NB_DIGIT_AT
    je .skip
    mov al, [rdi + rcx]
    cmp al, [nb_name_tpl + rcx]
    jne .no
.skip:
    inc ecx
    jmp .cmp
.digit:
    movzx eax, byte [rdi + NB_DIGIT_AT]
    sub eax, '0'
    cmp eax, 9
    ja .no
    ret
.no:
    mov eax, -1
    ret

; reader for mdoc_load: rdi dst, rsi offset, rdx length -> rax bytes read
nb_reader:
    mov ecx, edx
    mov rdx, rdi
    mov rdi, [nb_load_id]
    sub rsp, 8
    lea r9, [ui_fs_op]
    call fs_read
    add rsp, 8
    movsxd rax, eax
    ret

; nb_open(edi = digit) -> eax 0, or 1 (filesystem or memory failure; the
; notebook stays closed).  Idempotent once open.
nb_open:
    push rbx
    push r12
    push r13
    sub rsp, 32
    mov r12d, edi
    call nb_record
    mov rbx, rax
    cmp byte [rbx + NB_LOADED], 0
    jne .ok
    mov edi, r12d
    lea rsi, [rsp]
    call nb_name
    mov r13d, eax
    lea rdi, [rbx + NB_DOC]
    mov esi, NB_HISTORY
    mov edx, NB_HISTORY_BUDGET
    call mdoc_init
    test eax, eax
    jnz .fail
    mov edi, NB_COLLECTION
    lea rsi, [rsp]
    mov edx, r13d
    call fs_find
    test rax, rax
    jz .create
    mov [rbx + NB_ID], rax
    mov rdi, rax
    lea rsi, [rsp + 16]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .fail_doc
    mov rax, [rbx + NB_ID]
    mov [nb_load_id], rax
    lea rdi, [rbx + NB_DOC]
    lea rsi, [nb_reader]
    mov rdx, [rsp + 16]
    call mdoc_load
    test eax, eax
    jnz .fail_doc
    jmp .opened
.create:
    mov edi, NB_COLLECTION
    lea rsi, [rsp]
    mov edx, r13d
    mov ecx, NB_TYPE
    lea r8, [rbx + NB_ID]
    lea r9, [ui_fs_op]
    call fs_create
    test eax, eax
    jnz .fail_doc
    mov edi, r12d
    call nb_heading                 ; rsi bytes, edx length
    lea rdi, [rbx + NB_DOC]
    mov rcx, rsi
    mov r8d, edx
    xor esi, esi
    xor edx, edx
    call mdoc_edit
    test eax, eax
    jnz .fail_doc
    mov edi, r12d
    call nb_save
.opened:
    mov byte [rbx + NB_LOADED], 1
    mov byte [rbx + NB_FOLLOW], 1
    mov qword [rbx + NB_SCROLL], 0
.ok:
    xor eax, eax
    jmp .out
.fail_doc:
    lea rdi, [rbx + NB_DOC]
    call mdoc_free
.fail:
    mov eax, 1
.out:
    add rsp, 32
    pop r13
    pop r12
    pop rbx
    ret

; edi = digit -> rsi "# Notebook <d>\n" (static buffer), edx length
nb_heading:
    lea eax, [rdi + '0']
    mov [nb_heading_text + NB_HEADING_DIGIT], al
    lea rsi, [nb_heading_text]
    mov edx, nb_heading_end - nb_heading_text
    ret

; nb_switch(edi = digit) -> eax 0, 1 when the target cannot be opened (the
; current notebook stays).  Saves the notebook being left when it has
; unsaved changes.
nb_switch:
    push rbx
    mov ebx, edi
    call nb_open
    test eax, eax
    jnz .out
    mov edi, [nb_cur]
    cmp edi, ebx
    je .same
    call nb_record
    cmp qword [rax + NB_SAVE_DUE], 0
    je .switch
    mov edi, [nb_cur]
    call nb_save
.switch:
    mov [nb_cur], ebx
.same:
    xor eax, eax
.out:
    pop rbx
    ret

; nb_edit(edi = digit, rsi = offset, rdx = removed, rcx = bytes, r8 =
; length) -> eax mdoc_edit status; schedules the save.
nb_edit:
    push rbx
    mov ebx, edi
    push rsi
    push rdx
    push rcx
    push r8
    call nb_record
    lea rdi, [rax + NB_DOC]
    pop r8
    pop rcx
    pop rdx
    pop rsi
    call mdoc_edit
    test eax, eax
    jnz .out
    mov edi, ebx
    call nb_changed
    xor eax, eax
.out:
    pop rbx
    ret

; nb_append(edi = digit, rsi = bytes, rdx = length) -> eax status
nb_append:
    push rbx
    push r12
    push r13
    mov ebx, edi
    mov r12, rsi
    mov r13, rdx
    call nb_record
    lea rdi, [rax + NB_DOC]
    call mdoc_bytes
    mov edi, ebx
    mov rsi, rax
    xor edx, edx
    mov rcx, r12
    mov r8, r13
    call nb_edit
    pop r13
    pop r12
    pop rbx
    ret

; edi = digit: the notebook changed; save it NB_SAVE_DELAY_NS from now.
nb_changed:
    push rbx
    call nb_record
    mov rbx, rax
    call time_now_ns
    add rax, NB_SAVE_DELAY_NS
    mov [rbx + NB_SAVE_DUE], rax
    pop rbx
    ret

; nb_poll() -> rax earliest pending save deadline, WAIT_FOREVER when none.
; Saves every notebook whose deadline has passed.
nb_poll:
    push rbx
    push r12
    push r13
    call time_now_ns
    mov r12, rax
    mov r13, WAIT_FOREVER
    xor ebx, ebx
.next:
    cmp ebx, NB_COUNT
    jae .out
    mov edi, ebx
    call nb_record
    mov rcx, [rax + NB_SAVE_DUE]
    test rcx, rcx
    jz .skip
    cmp rcx, r12
    ja .later
    mov edi, ebx
    call nb_save
    jmp .skip
.later:
    cmp rcx, r13
    jae .skip
    mov r13, rcx
.skip:
    inc ebx
    jmp .next
.out:
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    ret

; nb_save(edi = digit) -> eax 0, or -1 (memory or filesystem failure; the
; save stays due and is retried after the delay).
nb_save:
    push rbx
    push r12
    push r13
    mov r12d, edi
    call nb_record
    mov rbx, rax
    cmp byte [rbx + NB_LOADED], 0
    jne .loaded
    cmp qword [rbx + NB_ID], 0      ; nb_open's first save
    je .fail
.loaded:
    lea rdi, [rbx + NB_DOC]
    call mdoc_bytes
    mov r13, rax
    cmp r13, 0x7FFFFFFF
    ja .fail
    lea rsi, [r13 + 1]
    call mdoc_scratch
    test rax, rax
    jz .fail
    mov r12, rax
    test r13, r13
    jz .write
    lea rdi, [rbx + NB_DOC]
    xor esi, esi
    mov rdx, r13
    mov rcx, r12
    call mdoc_read
    cmp rax, r13
    jne .fail
.write:
    mov rdi, [rbx + NB_ID]
    mov rsi, r12
    mov edx, r13d
    lea r9, [ui_fs_op]
    call fs_replace
    cmp eax, r13d
    jne .fail
    mov qword [rbx + NB_SAVE_DUE], 0
    xor eax, eax
    jmp .out
.fail:
    call time_now_ns
    add rax, NB_SAVE_DELAY_NS
    mov [rbx + NB_SAVE_DUE], rax
    mov eax, -1
.out:
    pop r13
    pop r12
    pop rbx
    ret

; nb_clear(edi = digit) -> eax status: the notebook becomes its heading.
nb_clear:
    push rbx
    push r12
    sub rsp, 8
    mov ebx, edi
    call nb_record
    lea rdi, [rax + NB_DOC]
    call mdoc_bytes
    mov r12, rax
    mov edi, ebx
    call nb_heading
    mov rcx, rsi
    mov r8d, edx
    mov edi, ebx
    xor esi, esi
    mov rdx, r12
    call nb_edit
    add rsp, 8
    pop r12
    pop rbx
    ret

section '.rodata' align 16
nb_name_tpl:    db "/notebook-0.md"
nb_name_tpl_end:
NB_DIGIT_AT     = 10
assert nb_name_tpl_end - nb_name_tpl <= NB_NAME_MAX

section '.data' writeable align 16
nb_heading_text: db "# Notebook 0", 10
nb_heading_end:
NB_HEADING_DIGIT = 11

section '.bss' writeable align 16
nb_table:       rb NB_COUNT * NB_SIZE
nb_cur:         rd 1
nb_load_id:     rq 1
