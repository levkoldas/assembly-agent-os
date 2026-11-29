; irq.asm - MSI-X device vector routing.
;
; platform/cpu.asm owns interrupt entry (register save, EOI, scheduler exit)
; and calls irq_device for vectors MSIX_FIRST..MSIX_LAST. Device routing sits
; here because platform must not import drivers, while runtime may: every
; target is a direct call, and the routing data belong to their drivers, so
; no registration call runs from a driver back into this module.
;   - the virtio-gpu configuration-change vector (the PCI record's
;     PCI_CONFIG_VECTOR, allocated by virtio_setup_config_irq) -> gpu_config_irq
;   - every queue vector -> virtio_queue_irq with the queue state page from
;     virtio_vector_queue (written at queue setup), one table lookup.
; A vector with neither target (allocated but not yet set up) is ignored.
; IRQ context: interrupts disabled, no SSE/x87 (platform/cpu.asm contract).

format ELF64
use64

include 'defs.inc'

extrn pci_gpu_dev
extrn gpu_config_irq
extrn virtio_vector_queue
extrn virtio_queue_irq

public irq_device

section '.text' executable

; edi = MSI-X vector (MSIX_FIRST..MSIX_LAST)
irq_device:
    cmp edi, [pci_gpu_dev + PCI_CONFIG_VECTOR]
    je gpu_config_irq
    sub edi, MSIX_FIRST
    mov rdi, [virtio_vector_queue + rdi*8]
    test rdi, rdi
    jz .none
    jmp virtio_queue_irq
.none:
    ret
