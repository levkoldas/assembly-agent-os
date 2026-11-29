; merge_runs_u64.inc - stable k-way merge of sorted u64 runs.
;
; Context (MR_*), caller-owned:
;   +0  values      u64 array containing all runs
;   +8  bounds      u32[count+1] element offsets; run r is
;                   values[bounds[r] .. bounds[r+1])
;   +16 count       u64 number of runs
;   +24 out         u64 output array
;   +32 out_cap     u64 output elements
;   +40 work        caller-owned scratch
;   +48 work_bytes  u64
;   +56 out_count   u64 output: merged elements
;   +64 size
;
; merge_runs_work_bytes(rdi=count) -> RAX bytes, or 0 on overflow.
;   The tournament tree has 2*m entries where m is count rounded up to a
;   power of two, followed by count current-run cursors:
;   4*(2*m + count) bytes. Zero runs need no work.
;
; merge_runs_u64(rdi=context) -> EAX
;   0 success, 1 invalid argument or unsorted run, 2 output too small,
;   3 work too small.
;
; Every input run must be sorted ascending. The tournament tree stores the
; winning run at each node; equal keys select the lower run index, so equal
; values preserve run order. Runs shorter than the maximum simply become
; unavailable winners. The complete output capacity is checked before any
; element is written.

MR_VALUES      = 0
MR_BOUNDS      = 8
MR_COUNT       = 16
MR_OUT         = 24
MR_OUT_CAP     = 32
MR_WORK        = 40
MR_WORK_BYTES  = 48
MR_OUT_COUNT   = 56
MR_SIZE        = 64

MR_OK          = 0
MR_EINVAL      = 1
MR_ECAP        = 2
MR_EWORK       = 3

assert MR_SIZE = 64
