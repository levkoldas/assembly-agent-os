/* codec_video_self_test.c - runs the BOOT_DIAGNOSTICS video_self_test of
 * lib/media/codec_video.asm (tests/codec_video_boot_checks.o) on the host:
 * conformance-stream MD5 checks and the encoder/decoder round trip, with the
 * workspace sized by video_self_test_workspace_bytes and 64-byte aligned as
 * the kernel's boot probe supplies it. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

extern uint64_t video_self_test_workspace_bytes(void);
extern int video_self_test(void *workspace);

int main(void)
{
    uint64_t bytes = video_self_test_workspace_bytes();
    void *ws = aligned_alloc(64, (bytes + 63) & ~(uint64_t)63);
    if (!ws) {
        perror("aligned_alloc");
        return 2;
    }
    int rc = video_self_test(ws);
    free(ws);
    if (rc) {
        fprintf(stderr, "video_self_test failed: %d\n", rc);
        return 1;
    }
    printf("video_self_test passed (workspace %llu bytes)\n", (unsigned long long)bytes);
    return 0;
}
