; gpu.inc - virtio-gpu protocol constants and the request record layout
; (drivers/gpu.asm).
; Ownership and lifetime rules: drivers/gpu.asm header.

; Commands and responses (OASIS virtio v1.2 cs01 §5.7.6).
GPU_CMD_GET_DISPLAY_INFO        = 0x0100
GPU_CMD_RESOURCE_CREATE_2D      = 0x0101
GPU_CMD_RESOURCE_UNREF          = 0x0102
GPU_CMD_SET_SCANOUT             = 0x0103
GPU_CMD_RESOURCE_FLUSH          = 0x0104
GPU_CMD_TRANSFER_TO_HOST_2D     = 0x0105
GPU_CMD_RESOURCE_ATTACH_BACKING = 0x0106
GPU_CMD_RESOURCE_DETACH_BACKING = 0x0107
GPU_CMD_GET_CAPSET_INFO         = 0x0108
GPU_CMD_RESOURCE_CREATE_BLOB    = 0x010C
GPU_CMD_SET_SCANOUT_BLOB        = 0x010D
GPU_CMD_UPDATE_CURSOR           = 0x0300
GPU_CMD_MOVE_CURSOR             = 0x0301
GPU_RESP_OK_NODATA              = 0x1100
GPU_RESP_OK_DISPLAY_INFO        = 0x1101
GPU_RESP_OK_CAPSET_INFO         = 0x1102
GPU_FLAG_FENCE                  = 1
VIRTIO_GPU_F_RESOURCE_BLOB      = 3
GPU_BLOB_MEM_GUEST              = 1

GPU_RESP_HEADER                 = 24
GPU_RESP_CAPSET_BYTES           = 40
GPU_RESP_DISPLAY_BYTES          = 24 + 16 * 24
GPU_CURSOR_CMD_BYTES            = 64

; GpuRequest: control record i owns control-queue descriptors 2i (command)
; and 2i+1 (response). Every field belongs to the GPU owner task; the device
; owns the command/response buffers while GQ_PUBLISHED is set.
GQ_STATE        = 0                 ; dword GQS_*
GQ_HEAD         = 4                 ; dword command descriptor 2i (chain head)
GQ_LEN          = 8                 ; dword command bytes
GQ_EXPECT       = 12                ; dword expected response type
GQ_RESP_TYPE    = 16                ; dword response type from the device
GQ_PUBLISHED    = 20                ; dword 1 from gpu_send until taken/reset
GQ_FENCE        = 24                ; qword fence id carried by the command
GQ_RESP_LEN     = 32                ; dword validated response bytes
GQ_RESP_CAP     = 36                ; dword response buffer capacity
GQ_CMD          = 40                ; command buffer
GQ_RESP         = 48                ; response buffer
GQ_USED_LEN     = 56                ; dword used length of the taken completion
GQ_SIZE         = 64

GQS_FREE        = 0                 ; record available to gpu_begin
GQS_PENDING     = 1                 ; allocated or published, not retired
GQS_DONE        = 2                 ; validated expected response
GQS_ERROR       = 3                 ; error response, invalid completion, reset

if GQ_SIZE mod 16
    err "GpuRequest must keep 16-byte record alignment"
end if
