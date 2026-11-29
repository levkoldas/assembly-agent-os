; notebook_out.asm - command output into the notebook transcript.
;
; Every byte a command writes reaches the notebook that ran it and, unchanged,
; the serial console (the automation channel: probes read the serial log, so
; the console keeps mirroring every output byte).  Layout written for a
; command line L entered in notebook d (CommonMark fenced code blocks, spec
; 4.5; the fence is longer than any backtick run inside):
;
;   ```run                <- out_cell; "run error=<code>" after out_error
;   L
;   ```
;   ```output             <- text output: plain text, never parsed as
;   ...                      Markdown, shown in Victor Mono
;   ```
;   ![image](/cat.jpg)    <- out_embed: one embed line + blank line
;   | a | b |             <- out_md: literal Markdown blocks + blank line
;
; Text output is buffered (OUT_BUF_BYTES) and committed to the document as
; one edit by out_flush - the view flushes before every frame and every
; structural call flushes first - so a command printing byte by byte costs
; one piece-tree edit per frame, not per byte.  Invariants of an open output
; fence: out_insert is where the next bytes go; when the last written line
; is unfinished (out_partial) a synthetic line feed sits at out_insert so
; the closing fence always starts a line; a written line that would close
; the fence (up to three spaces, then a backtick run at least the fence
; length) first lengthens both fences to that run + 1.  C0 controls other
; than LF and TAB are dropped from the notebook copy (CR, BS, BEL, escape
; sequences): the transcript is text, not a terminal.  An output fence that
; stays empty is removed when the output closes.
;
; Running state: out_nb (the notebook receiving output, -1 when no command
; runs) and out_cell (the run cell's first byte) are read by the view for
; the cell badge.  Ownership: ui_task only.

format ELF64
use64

include 'defs.inc'
include 'apps/notebook.inc'

extrn nb_current
extrn nb_record
extrn nb_edit
extrn nb_append
extrn mdoc_bytes
extrn mdoc_read
extrn serial_print_len

public out_begin
public out_write
public out_embed
public out_md
public out_error
public out_end
public out_abandon
public out_flush
public out_nb
public out_cell

OUT_BUF_BYTES   = 65536
OUT_IDLE        = 0                 ; no fence open
OUT_TEXT        = 1                 ; an output fence is open at out_insert

section '.text' executable

; rdi = bytes, rsi = length -> eax longest backtick run
out_longest_ticks:
    xor eax, eax
    xor ecx, ecx
    xor edx, edx
.scan:
    cmp rdx, rsi
    jae .done
    cmp byte [rdi + rdx], '`'
    jne .reset
    inc ecx
    cmp ecx, eax
    cmova eax, ecx
    jmp .next
.reset:
    xor ecx, ecx
.next:
    inc rdx
    jmp .scan
.done:
    ret

; rdi = MDOC of out_nb -> rax its byte count
out_doc_end:
    sub rsp, 8
    mov edi, [out_nb]
    call nb_record
    lea rdi, [rax + NB_DOC]
    call mdoc_bytes
    add rsp, 8
    ret

; Append bytes at the end of out_nb: rsi = bytes, rdx = length -> eax status
out_append:
    mov edi, [out_nb]
    jmp nb_append

; Make the document end with a line feed (a new block starts on its own line).
out_line_break:
    push rbx
    sub rsp, 16
    call out_doc_end
    test rax, rax
    jz .done
    mov rbx, rax
    mov edi, [out_nb]
    call nb_record
    lea rdi, [rax + NB_DOC]
    lea rsi, [rbx - 1]
    mov edx, 1
    lea rcx, [rsp]
    call mdoc_read
    cmp byte [rsp], 10
    je .done
    lea rsi, [out_lf]
    mov edx, 1
    call out_append
.done:
    add rsp, 16
    pop rbx
    ret

; out_begin(rdi = command line, rsi = length): a run cell and an empty
; output fence at the end of the current notebook.  Text written next lands
; in that fence.
out_begin:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    call out_end
    call nb_current
    mov [out_nb], eax
    call out_line_break
    mov rdi, r12
    mov rsi, r13
    call out_longest_ticks
    inc eax
    cmp eax, 3
    jae .len
    mov eax, 3
.len:
    mov r14d, eax                   ; cell fence length
    call out_doc_end
    mov [out_cell], rax
    ; "<fence>run\n<line>\n<fence>\n"
    lea rdi, [out_stage]
    mov ecx, r14d
    mov al, '`'
    rep stosb
    mov dword [rdi], 'run' + 10 shl 24
    add rdi, 4
    mov rsi, r12
    mov rcx, r13
    cmp rcx, OUT_BUF_BYTES - 512
    jbe .copy
    mov rcx, OUT_BUF_BYTES - 512
.copy:
    rep movsb
    mov byte [rdi], 10
    inc rdi
    mov ecx, r14d
    mov al, '`'
    rep stosb
    mov byte [rdi], 10
    inc rdi
    lea rsi, [out_stage]
    mov rdx, rdi
    sub rdx, rsi
    call out_append
    call out_open_fence
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Open an empty output fence at the end of out_nb.
out_open_fence:
    sub rsp, 8
    call out_line_break
    call out_doc_end
    mov [out_fence_open], rax
    mov dword [out_fence_len], 3
    lea rsi, [out_fence_text]
    mov edx, out_fence_end - out_fence_text
    call out_append
    call out_doc_end
    sub rax, 4                      ; before the closing "```\n"
    mov [out_insert], rax
    mov [out_content], rax
    mov byte [out_partial], 0
    mov dword [out_state], OUT_TEXT
    add rsp, 8
    ret

; out_write(rdi = UTF-8 bytes, rsi = length): mirrored to serial at once,
; buffered for the notebook.  Without a running command the text goes to a
; fresh output block of the current notebook.
out_write:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    test r13, r13
    jz .out
    mov rsi, r12
    mov ecx, r13d
    call serial_print_len
.chunk:
    test r13, r13
    jz .out
    mov rbx, OUT_BUF_BYTES
    sub rbx, [out_buf_len]
    jnz .room
    call out_flush
    jmp .chunk
.room:
    cmp rbx, r13
    jbe .copy
    mov rbx, r13
.copy:
    lea rdi, [out_buf]
    add rdi, [out_buf_len]
    mov rsi, r12
    mov rcx, rbx
    rep movsb
    add [out_buf_len], rbx
    add r12, rbx
    sub r13, rbx
    jmp .chunk
.out:
    pop r13
    pop r12
    pop rbx
    ret

; out_flush(): commit buffered text to the notebook.
out_flush:
    push rbx
    push r12
    push r13
    push r14
    push r15
    cmp qword [out_buf_len], 0
    je .out
    cmp dword [out_nb], -1
    jne .target
    call nb_current
    mov [out_nb], eax
.target:
    cmp dword [out_state], OUT_TEXT
    je .filter
    call out_open_fence
.filter:
    ; drop C0 controls except LF and TAB; find fence-like lines
    lea rsi, [out_buf]
    lea rdi, [out_stage]
    mov rcx, [out_buf_len]
    xor r12d, r12d                  ; longest closing-candidate run
    movzx r13d, byte [out_partial]
    xor r13d, 1                     ; 1 = at a line start
    xor r14d, r14d                  ; leading spaces on this line
    xor r15d, r15d                  ; backticks after them, -1 = not a fence
.byte:
    test rcx, rcx
    jz .filtered
    lodsb
    dec rcx
    cmp al, 10
    je .keep_lf
    cmp al, 9
    je .keep
    cmp al, 32
    jb .byte
    cmp al, 127
    je .byte
.keep:
    stosb
    test r13d, r13d
    jz .byte
    test r15d, r15d
    js .byte
    cmp al, '`'
    je .tick
    test r15d, r15d
    jnz .after_ticks
    cmp al, ' '
    jne .not_fence
    inc r14d
    cmp r14d, 3
    ja .not_fence
    jmp .byte
.tick:
    inc r15d
    cmp r15d, r12d
    jbe .byte
    mov r12d, r15d
    jmp .byte
.after_ticks:
    ; text after the run: a closing fence allows only spaces; count it
    ; anyway (lengthening is harmless and keeps the rule simple)
.not_fence:
    mov r15d, -1
    jmp .byte
.keep_lf:
    stosb
    mov r13d, 1
    xor r14d, r14d
    xor r15d, r15d
    jmp .byte
.filtered:
    mov qword [out_buf_len], 0
    lea rbx, [out_stage]
    mov r14, rdi
    sub r14, rbx                    ; staged bytes
    jz .out
    cmp r12d, [out_fence_len]
    jb .no_lengthen
    inc r12d
    mov edi, r12d
    call out_lengthen
.no_lengthen:
    ; one edit: insert the text; drop the synthetic LF when the text ends
    ; its line, add one when it does not
    xor edx, edx
    cmp byte [out_partial], 0
    je .no_synth
    cmp byte [rbx + r14 - 1], 10
    jne .no_synth
    mov edx, 1                      ; the text completes the line
.no_synth:
    mov r15, r14
    cmp byte [rbx + r14 - 1], 10
    je .insert
    cmp byte [out_partial], 0
    jne .insert
    mov byte [rbx + r14], 10        ; unfinished line: synthetic LF
    inc r15
.insert:
    mov edi, [out_nb]
    mov rsi, [out_insert]
    mov rcx, rbx
    mov r8, r15
    call nb_edit
    test eax, eax
    jnz .out
    add [out_insert], r14
    xor eax, eax
    cmp byte [rbx + r14 - 1], 10
    setne al
    mov [out_partial], al
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; edi = new fence length (> out_fence_len): lengthen the open output
; fence's opening and closing runs.
out_lengthen:
    push rbx
    push r12
    sub rsp, 8
    mov ebx, edi
    sub ebx, [out_fence_len]
    mov [out_fence_len], edi
    lea rdi, [out_ticks]
    mov ecx, ebx
    mov al, '`'
    rep stosb
    ; closing fence first (later offset), at the insertion point plus the
    ; synthetic line feed
    mov rsi, [out_insert]
    movzx eax, byte [out_partial]
    add rsi, rax
    mov edi, [out_nb]
    xor edx, edx
    lea rcx, [out_ticks]
    mov r8d, ebx
    call nb_edit
    mov edi, [out_nb]
    mov rsi, [out_fence_open]
    xor edx, edx
    lea rcx, [out_ticks]
    mov r8d, ebx
    call nb_edit
    add [out_insert], rbx
    add [out_content], rbx
    add rsp, 8
    pop r12
    pop rbx
    ret

; Close the open output fence; an empty one is removed.
out_close:
    sub rsp, 8
    call out_flush
    cmp dword [out_state], OUT_TEXT
    jne .out
    mov dword [out_state], OUT_IDLE
    mov rax, [out_insert]
    cmp rax, [out_content]
    jne .out
    ; "```output\n```\n" with the current fence length
    mov edi, [out_nb]
    mov rsi, [out_fence_open]
    mov edx, [out_fence_len]
    lea rdx, [rdx*2 + out_fence_end - out_fence_text - 6]
    xor ecx, ecx
    xor r8d, r8d
    call nb_edit
.out:
    add rsp, 8
    ret

; out_embed(rdi = path, esi = length, edx = OUT_EMBED_*) -> rax document
; offset of the embed line in out_nb: close the text output and append
; "![<kind>](<path>)" and a blank line (the line is mirrored to serial).
out_embed:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov r12, rdi
    mov r13d, esi
    mov ebx, edx
    call out_target
    call out_close
    call out_line_break
    call out_doc_end
    mov r14, rax
    lea rdi, [out_stage]
    mov word [rdi], '!['
    add rdi, 2
    mov rsi, [out_kind_names + rbx*8]
.kind:
    lodsb
    test al, al
    jz .kind_done
    stosb
    jmp .kind
.kind_done:
    mov word [rdi], ']('
    add rdi, 2
    ; a destination with spaces or parentheses goes in angle brackets
    xor ecx, ecx
    xor edx, edx
.scan:
    cmp ecx, r13d
    jae .scanned
    mov al, [r12 + rcx]
    cmp al, ' '
    je .angle
    cmp al, '('
    je .angle
    cmp al, ')'
    je .angle
    inc ecx
    jmp .scan
.angle:
    mov edx, 1
.scanned:
    test edx, edx
    jz .plain
    mov byte [rdi], '<'
    inc rdi
.plain:
    mov rsi, r12
    mov ecx, r13d
    cmp ecx, 4096
    jbe .path
    mov ecx, 4096
.path:
    rep movsb
    test edx, edx
    jz .close
    mov byte [rdi], '>'
    inc rdi
.close:
    mov dword [rdi], ')' + 10 shl 8 + 10 shl 16
    add rdi, 3
    lea rsi, [out_stage]
    mov rdx, rdi
    sub rdx, rsi
    mov [rsp], rdx
    mov ecx, edx
    dec ecx                         ; serial: the line, one line feed
    call serial_print_len
    lea rsi, [out_stage]
    mov rdx, [rsp]
    call out_append
    mov rax, r14
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Output outside a command goes to the current notebook.
out_target:
    cmp dword [out_nb], -1
    jne .done
    sub rsp, 8
    call nb_current
    mov [out_nb], eax
    add rsp, 8
.done:
    ret

; out_md(rdi = Markdown bytes, rsi = length): close the text output and
; append the Markdown blocks, then a blank line.  Serial gets the bytes.
out_md:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    test r12, r12
    jz .out
    mov rsi, rbx
    mov ecx, r12d
    call serial_print_len
    call out_target
    call out_close
    call out_line_break
    mov rsi, rbx
    mov rdx, r12
    call out_append
    call out_line_break
    lea rsi, [out_lf]
    mov edx, 1
    call out_append
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; out_error(edi = code, rsi = NUL-terminated message or 0): the running
; cell's badge becomes "failed <code>" (its info string becomes
; "run error=<code>") and the message is written as output.
out_error:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov ebx, edi
    mov r12, rsi
    cmp dword [out_nb], -1
    je .message
    call out_flush
    mov edi, [out_nb]
    call nb_record
    lea r14, [rax + NB_DOC]
    mov rdi, r14
    call mdoc_bytes
    sub rax, [out_cell]
    cmp rax, 64
    jbe .span
    mov eax, 64
.span:
    mov r15d, eax
    mov rdi, r14
    mov rsi, [out_cell]
    mov edx, r15d
    lea rcx, [out_ticks]
    call mdoc_read
    xor r13d, r13d
.ticks:
    cmp r13d, r15d
    jae .message
    cmp byte [out_ticks + r13], '`'
    jne .info
    inc r13d
    jmp .ticks
.info:
    ; the info string runs to the line feed
    mov ecx, r13d
.info_end:
    cmp ecx, r15d
    jae .message
    cmp byte [out_ticks + rcx], 10
    je .replace
    inc ecx
    jmp .info_end
.replace:
    sub ecx, r13d
    mov r15d, ecx                   ; old info length
    lea rdi, [out_stage]
    mov rsi, out_error_info
    mov ecx, out_error_info_end - out_error_info
    rep movsb
    mov eax, ebx
    call out_decimal
    lea rcx, [out_stage]
    mov r8, rdi
    sub r8, rcx
    mov r14, r8                     ; new info length
    mov edi, [out_nb]
    mov rsi, [out_cell]
    add rsi, r13
    mov edx, r15d
    call nb_edit
    test eax, eax
    jnz .message
    sub r14, r15                    ; growth
    add [out_insert], r14
    add [out_content], r14
    add [out_fence_open], r14
.message:
    test r12, r12
    jz .out
    mov rdi, r12
    xor esi, esi
.len:
    cmp byte [rdi + rsi], 0
    je .write
    inc rsi
    jmp .len
.write:
    call out_write
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; eax = value, rdi = destination -> decimal digits stored, rdi advanced,
; rax = 0
out_decimal:
    push rbx
    mov ebx, 10
    xor ecx, ecx
.div:
    xor edx, edx
    div ebx
    add dl, '0'
    push rdx
    inc ecx
    test eax, eax
    jnz .div
.pop:
    pop rax
    stosb
    dec ecx
    jnz .pop
    xor eax, eax
    pop rbx
    ret

; out_abandon(): the receiving notebook was replaced (notebook-clear): its
; output position no longer exists; buffered text is dropped.
out_abandon:
    mov dword [out_nb], -1
    mov dword [out_state], OUT_IDLE
    mov qword [out_buf_len], 0
    mov byte [out_partial], 0
    ret

; out_end(): the command finished: close its output; no notebook receives
; output until the next out_begin (or out_write, which targets the current
; notebook).
out_end:
    sub rsp, 8
    cmp dword [out_nb], -1
    je .out
    call out_close
    mov dword [out_nb], -1
.out:
    add rsp, 8
    ret

section '.rodata' align 16
out_fence_text: db "```output", 10, "```", 10
out_fence_end:
out_lf:         db 10
out_error_info: db "run error="
out_error_info_end:
s_kind_image:   db "image", 0
s_kind_svg:     db "svg", 0
s_kind_audio:   db "audio", 0
s_kind_video:   db "video", 0
out_kind_names: dq s_kind_image, s_kind_svg, s_kind_audio, s_kind_video

section '.data' writeable align 16
out_nb:         dd -1

section '.bss' writeable align 16
out_cell:       rq 1
out_fence_open: rq 1
out_insert:     rq 1
out_content:    rq 1                ; first content byte of the open fence
out_buf_len:    rq 1
out_fence_len:  rd 1
out_state:      rd 1
out_partial:    rb 1
out_ticks:      rb 256
out_buf:        rb OUT_BUF_BYTES
out_stage:      rb OUT_BUF_BYTES + 4096 + 64
