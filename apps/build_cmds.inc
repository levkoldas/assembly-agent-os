; build_cmds.inc - results of apps/build_cmds.asm beyond the toolchain's
; own TC_* statuses (system/toolchain/toolchain.inc, 1..TC_E_MAX).
TB_OK     = 0
TB_ENOENT = 0x100                   ; a named input does not exist
TB_EIO    = 0x101                   ; filesystem failure or oversized input
