/* Require QEMU post-load to update the registered guest generation slot. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static const char SOURCE[] = "11111111-2222-3333-4444-555555555555";
static const char DESTINATION[] = "12345678-90ab-cdef-0123-456789abcdef";

/* Hex of the UUID's little-endian (Microsoft GUID) byte layout, which is how
 * the guest reports the generation ID. */
static void uuid_le_hex(const char *uuid, char out[33])
{
    char hex[33];
    size_t n = 0;
    for (const char *p = uuid; *p; p++)
        if (*p != '-') hex[n++] = *p;
    hex[32] = 0;
    static const int order[16] = {3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15};
    for (int i = 0; i < 16; i++) {
        out[2 * i] = hex[2 * order[i]];
        out[2 * i + 1] = hex[2 * order[i] + 1];
    }
    out[32] = 0;
}

static void expect_id(struct qp_serial *s, const char *uuid)
{
    char hex[33], expected[64];
    uuid_le_hex(uuid, hex);
    snprintf(expected, sizeof expected, "vmgenid %s\n", hex);
    size_t len;
    const char *out = qp_command(s, "vmgenid", 20.0, &len);
    if (!qp_contains(out, len, expected))
        qp_fail("VM generation probe: expected %s got %s", expected, qp_tail(out, len, 2000));
}

static void migrate(struct qp_qmp *q, const char *uri)
{
    qp_json_free(qp_qmp_cmd(q, "{\"execute\":\"migrate\",\"arguments\":{\"uri\":\"%s\"}}", uri));
    double deadline = qp_now() + 30;
    for (;;) {
        struct qp_json *r = qp_qmp_cmd(q, "{\"execute\":\"query-migrate\"}");
        const char *status = qp_json_str(r, "status");
        if (status && !strcmp(status, "completed")) {
            qp_json_free(r);
            return;
        }
        if (!status || !strcmp(status, "failed") || !strcmp(status, "cancelled") || qp_now() >= deadline)
            qp_fail("VM generation probe: migration did not complete: %s", status ? status : "(no status)");
        qp_json_free(r);
        qp_sleep(0.1);
    }
}

int main(void)
{
    char source_dev[64], dest_dev[64];
    snprintf(source_dev, sizeof source_dev, "vmgenid,guid=%s", SOURCE);
    snprintf(dest_dev, sizeof dest_dev, "vmgenid,guid=%s", DESTINATION);

    const char *source_args[] = {"-device", source_dev, NULL};
    struct qp_options sopt = {.extra_args = source_args};
    struct qp_guest *source = qp_start("generation-source", &sopt);
    struct qp_serial *ss = qp_serial(source, false);
    size_t len;
    if (!qp_wait(ss, "$ ok\n", 30, true)) {
        const char *b = qp_buf(ss, &len);
        qp_fail("VM generation probe: source did not finish booting: %s", qp_tail(b, len, 2000));
    }
    expect_id(ss, SOURCE);

    char endpoint[PATH_MAX], uri[PATH_MAX + 8];
    snprintf(endpoint, sizeof endpoint, "%s/migration.sock", qp_workspace(source));
    snprintf(uri, sizeof uri, "unix:%s", endpoint);
    const char *dest_args[] = {"-device", dest_dev, "-incoming", uri, NULL};
    struct qp_options dopt = {.extra_args = dest_args};
    struct qp_guest *dest = qp_start("generation-destination", &dopt);
    struct qp_serial *ds = qp_serial(dest, false);
    double deadline = qp_now() + 5;
    while (access(endpoint, F_OK)) {
        if (qp_now() >= deadline) qp_fail("VM generation probe: migration socket did not appear: %s", endpoint);
        qp_sleep(0.05);
    }
    migrate(qp_qmp(source), uri);
    if (!qp_wait(ds, "vmgenid changed; rng reseeded\n", 20, true)) {
        const char *b = qp_buf(ds, &len);
        qp_fail("VM generation probe: destination did not reseed: %s", qp_tail(b, len, 2000));
    }
    expect_id(ds, DESTINATION);
    qp_stop(dest);
    qp_stop(source);
    puts("VM generation migration probe: PASS (post-load ID observed and RNG reseeded)");
    return 0;
}
