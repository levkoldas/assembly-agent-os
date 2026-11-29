; work_dispatch.inc - whole-image task composition.
;
; The composition root spawns the owner tasks and one exec worker per CPU
; (workspace_start, ap_main); platform and scheduler code import neither a
; renderer nor a decoder.
;
; workers_start_wait(): BSP, after smp_init: returns once every AP has
;     spawned its exec worker.
; net_task_wait, input_task_wait, ui_task_wait, audio_task_wait,
;     media_task_wait: the owner tasks' WAIT records (W_SIZE each), passed
;     by system/kernel.asm to the device, stack and job-queue initialisers
;     whose events complete them (work_dispatch.asm).
; ui_fs_op, media_fs_op: FS_OP records (runtime/fs.inc, FS_OP_SIZE bytes,
;     4096-aligned .bss) passed in r9 to the op-taking fs entries.
;     ui_fs_op is owned by the BSP boot context (system/kernel.asm) until
;     workspace_start spawns ui_task, then by ui_task; media_fs_op by
;     media_task.  Each owner uses its record for one operation at a time.

; Lifecycle gate membership (work_dispatch.asm).  Each owner task loop
; checks life_gate at its top and, while it is closed, calls gate_hold with
; its WAIT and GATE_* bit.  net/input/ui are permanent members; the audio
; and media owners join with gate_register when they start and leave with
; gate_unregister before their WAIT stops being valid.
;   gate_register(rdi = owner WAIT, esi = GATE_* bit)
;   gate_unregister(esi = GATE_* bit)
;   gate_hold(rdi = owner WAIT, esi = GATE_* bit)
GATE_NET    = 1
GATE_INPUT  = 2
GATE_UI     = 4
GATE_AUDIO  = 8
GATE_MEDIA  = 16
GATE_BITS   = 5
