/* av2_self_test.c - runs the BOOT_DIAGNOSTICS av2_self_test
 * (tests/av2_boot_checks.o) on the host: the AV2 conformance-stream MD5
 * check, with the workspace sized by av2_self_test_workspace_bytes and
 * 64-byte aligned as the kernel's boot probe supplies it. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

extern uint64_t av2_self_test_workspace_bytes(void);
extern int av2_self_test(void *workspace);

int main(void)
{
    uint64_t bytes = av2_self_test_workspace_bytes();
    void *ws = aligned_alloc(64, (bytes + 63) & ~(uint64_t)63);
    if (!ws) {
        perror("aligned_alloc");
        return 2;
    }
    int rc = av2_self_test(ws);
    free(ws);
    if (rc) {
        fprintf(stderr, "av2_self_test failed: %d\n", rc);
        return 1;
    }
    printf("av2_self_test passed (workspace %llu bytes)\n", (unsigned long long)bytes);
    return 0;
}
