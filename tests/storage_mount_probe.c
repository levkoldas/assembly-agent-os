/* Provision genuinely blank media and refuse a damaged volume without writes. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define SIZE (4 * 1024 * 1024)

static char dir[PATH_MAX - 32], source[PATH_MAX];

static void remove_fixture(void)
{
    unlink(source);
    rmdir(dir);
}

int main(void)
{
    const char *tmp = getenv("TMPDIR");
    snprintf(dir, sizeof dir, "%s/native-storage-fixture-XXXXXX", tmp && *tmp ? tmp : "/tmp");
    if (!mkdtemp(dir)) qp_fail("storage probe: mkdtemp: %s", strerror(errno));
    snprintf(source, sizeof source, "%s/source.img", dir);
    atexit(remove_fixture);
    int fd = open(source, O_RDWR | O_CREAT | O_TRUNC, 0644);
    if (fd < 0 || ftruncate(fd, SIZE)) qp_fail("storage probe: cannot create %s: %s", source, strerror(errno));
    close(fd);
    size_t len;

    struct qp_options opt = {.disk_source = source};
    struct qp_guest *g = qp_start("storage-blank", &opt);
    struct qp_serial *s = qp_serial(g, true);
    if (!qp_wait(s, "fs formatted\n", 30, true) || !qp_wait(s, "$ ok\n", 30, true))
        qp_fail("storage probe: blank disk did not provision: %s",
                qp_tail(qp_transcript(s, &len), len, 800));
    qp_send_str(s, "save-document /fixture blank-disk-works\n");
    if (!qp_wait(s, "\nsaved\n", 10, true))
        qp_fail("storage probe: provisioned disk is not writable: %s",
                qp_tail(qp_transcript(s, &len), len, 800));
    qp_stop(g);

    /* A zero header is insufficient proof, even if the only surviving data
     * is at the end of the managed volume. */
    fd = open(source, O_WRONLY);
    unsigned char mark = 0xA5;
    if (fd < 0 || pwrite(fd, &mark, 1, SIZE - 1) != 1 || close(fd))
        qp_fail("storage probe: cannot damage %s: %s", source, strerror(errno));
    g = qp_start("storage-damaged", &opt);
    s = qp_serial(g, true);
    if (!qp_wait(s, "fs: invalid volume; not reformatted\n", 30, true))
        qp_fail("storage probe: damaged disk was not refused: %s",
                qp_tail(qp_transcript(s, &len), len, 800));
    struct qp_json *devices = qp_qmp_cmd(qp_qmp(g), "{\"execute\":\"query-blockstats\"}");
    if (devices->type != QJ_ARRAY || devices->n == 0)
        qp_fail("storage probe: damaged disk received writes: no block devices reported");
    for (size_t i = 0; i < devices->n; i++) {
        const struct qp_json *w = qp_json_get(qp_json_get(&devices->items[i], "stats"), "wr_operations");
        if (!w || w->type != QJ_NUMBER)
            qp_fail("storage probe: query-blockstats lacks stats.wr_operations");
        if (w->number != 0)
            qp_fail("storage probe: damaged disk received writes: device %zu wr_operations %.0f", i, w->number);
    }
    qp_json_free(devices);
    qp_stop(g);
    puts("storage mount probe: PASS (blank disk provisioned, damaged disk untouched)");
    return 0;
}
