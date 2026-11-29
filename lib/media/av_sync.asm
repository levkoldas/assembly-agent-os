; av_sync.asm - video presentation policy against a master clock (contract:
; lib/media/av_sync.inc).
;
; Method: audio-master synchronisation as specified in docs/architecture.md
; (Audio: "compare video presentation timestamps" with the audio clock):
; present the newest frame whose timestamp is at most half a frame period
; ahead of the clock and drop the older ones.  This is the presentation
; rule of the audio-master players (ffplay's video_refresh /
; compute_target_delay keeps the video within one frame duration of the
; master clock and drops a late frame only when a later one is queued;
; mpv's display-sync "drop" mode likewise selects the frame due at the
; vsync) reduced to the decision on one frame-clock tick: one O(n) pass
; over the n ready frames (n <= the player's surface ring,
; apps/video_player.inc VIDEO_SURFACES), no state.  The tick schedule
; (avsync_next_due) is phase-locked to the clock rather than free-running:
; the next tick is placed where the clock reaches the next frame's
; timestamp, which keeps every decision half a period away from the
; window edges (see av_sync.inc).

format ELF64
use64

include 'lib/media/av_sync.inc'

public avsync_pick
public avsync_next_due

section '.text' executable

; rdi = pts[], esi = n, rdx = clock, rcx = period, r8 = action[] -> eax
avsync_pick:
    mov r10, rcx
    sar r10, 1
    add r10, rdx                    ; due up to clock + period / 2
    mov eax, -1
    xor r11d, r11d                  ; pts of the chosen frame
    xor ecx, ecx
.scan:
    cmp ecx, esi
    jae .chosen
    mov rdx, [rdi + rcx*8]
    cmp rdx, r10
    jg .keep
    cmp eax, -1
    je .take
    cmp rdx, r11
    jle .drop
.take:
    mov eax, ecx
    mov r11, rdx
.drop:
    mov byte [r8 + rcx], AVS_DROP   ; the chosen one is marked SHOW below
    inc ecx
    jmp .scan
.keep:
    mov byte [r8 + rcx], AVS_KEEP
    inc ecx
    jmp .scan
.chosen:
    cmp eax, -1
    je .out
    mov byte [r8 + rax], AVS_SHOW
.out:
    ret

; rdi = pts of the earliest kept frame or AVS_NO_FRAME, rsi = clock,
; rdx = now, rcx = period -> rax next tick
avsync_next_due:
    mov rax, AVS_NO_FRAME
    cmp rdi, rax
    je .starved
    mov rax, rdi
    sub rax, rsi                    ; time until the clock reaches pts
    lea r8, [rcx + rcx]
    cmp rax, r8
    jle .low
    mov rax, r8
.low:
    cmp rax, 1
    jge .add
    mov eax, 1
.add:
    add rax, rdx
    ret
.starved:
    mov rax, rcx
    mov r9, rdx
    cqo
    mov r10d, AVS_STARVED_DIV
    idiv r10
    add rax, r9
    ret
