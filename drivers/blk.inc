; blk.inc - virtio-blk request results (drivers/blk.asm).
;
;   blk_read/blk_write(rdi sector, rsi count, rdx buffer) -> eax BLK_*
;   blk_flush() / blk_discard / blk_write_zeroes(rdi sector, rsi count)
;   blk_submit(rdi sector, rsi count, rdx buffer, ecx type) -> rax request
;       or 0 with edx BLK_EREJECT; blk_finish(rdi request, rsi deadline ns)
;       -> eax BLK_* and releases the request.
;   blk_submit_deferred(same arguments) publishes without notifying the device;
;       blk_kick() notifies it once for the whole batch.
; Request types (ecx of blk_submit / blk_submit_deferred):
BLK_T_READ    = 0
BLK_T_WRITE   = 1
BLK_T_FLUSH   = 4
BLK_T_DISCARD = 11
BLK_T_WRITE_ZEROES = 13
BLK_OK        = 0
BLK_EIO       = 2                   ; device I/O error or malformed completion
BLK_EUNSUPP   = 3                   ; operation not offered by the device
BLK_EREJECT   = 4                   ; range, size or request resources
BLK_ETIMEDOUT = 5                   ; deadline passed; device was reset
BLK_ECANCELED = 6                   ; retired by a device reset
