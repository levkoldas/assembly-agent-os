/* Drive the native workspace over the serial console and assert user-visible
 * command results.  This complements the boot checks.
 *
 * Every shell command is matched against its own response: the probe waits
 * for the shell's echo of the command line and requires the expected text in
 * the output that follows it, so a late line from an earlier command can
 * never satisfy a later check.  Two host TCP services back the network
 * commands: a FLAC stream on 12009 and an HTTP responder on 12081. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define WHO "guest command check"

static char long_print[16 + 600];
static char long_print_expect[201];
static char media_import[2048];
#define LONG_PRINT long_print
#define LONG_PRINT_EXPECT long_print_expect
#define MEDIA_IMPORT media_import
#define EDIT_BIG edit_big
static const char edit_big[] = "edit /big";

static const struct {
    const char *line, *expect;
} COMMANDS[] = {
    {"system-memory", "fs blocks "},
    {"help", "fetch-http"},
    {"shell state", "status=0 id=1"},
    {"find-operations", "pvpanic backup-copy vmgenid commands "},
    {"find-operations backup-", "backup-archive backup-restore backup-verify backup-copy "},
    {"find-operations vmg", "vmgenid "},
    {"find-operations audio-", "audio-input-probe audio-mix-demo audio-play audio-analyze audio-record audio-trim audio-stream-play "},
    {"help audio-trim", "\naudio-trim <input> <output> <start-frame> <frame-count>\n"},
    {"help vmgenid", "\nvmgenid\n"},
    {"read-document", "usage error"},
    {"shell state", "status=2"},
    {"create-document /too-many x x x x x x x x x x x x x x x", "usage error"},
    {"read-document /too-many", "not found"},
    {"unknowncmdxyz", "unknown command"},
    {"shell state", "status=1"},
    {"help create", "unknown command"},
    {"help append", "unknown command"},
    {"help truncate", "unknown command"},
    {LONG_PRINT, LONG_PRINT_EXPECT},
    {"system-overview", "ring 0, copy-on-write storage, SMP rendering, modern Virtio"},
    {"shell state", "status=0 id=23"},
    {"clock-elapsed", " ns\n"},
    {"clock-wall", "wall ns "},
    {"entropy-sample", "entropy "},
    {"find-operations as", "assemble-object"},
    {"system-processors", "cpus online "},
    {"snapshot-list", "snapshots "},
    {"find-operations storage-", "storage-check storage-reclaim storage-flush "},
    {"storage-flush", "storage flushed"},
    {"storage-reclaim", "storage reclaimed"},
    {"create-document /big", "created"},
    {"resize-document /big 46116860184273879040", "usage error"},
    {"device-zero-sectors invalid 1", "usage error"},
    {"device-discard-sectors 0 4294967297", "usage error"},
    {"device-zero-sectors 0 1", "block range overlaps mounted storage"},
    {"device-discard-sectors 0 1", "block range overlaps mounted storage"},
    {"resize-document /big 33554432", "document resized"},
    {"inspect-document /big", " len="},
    {"append-document /big range-tail", "written"},
    {EDIT_BIG, NULL},
    {"read-document /big 33554438 4", "\ntail$ "},
    {"read-document /big 33554438 65537", "usage error"},
    {"delete-document /big", "removed"},
    {"save-document /settest hello world with a stale suffix", "saved"},
    {"save-document /settest hello world", "saved"},
    {"read-document /settest", "\nhello world$ "},
    {"document-digest /settest", "sha256 b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9"},
    {"export /settest", "68656c6c6f20776f726c64"},
    {"delete-document /settest", "removed"},
    {"system-devices", "blk "},
    {"fwcfg", "fw_cfg files "},
    {"audio-mix-demo", "audio mix status "},
    {"graphics-report", "gfx frames "},
    {"create-document /edge_name_0123456789012345678901234567890123456789012345678901234567890123", "name too long"},
    {"create-document /cmdtest", "created"},
    {"append-document /cmdtest hello", "written"},
    {"storage-check", "checker: clean"},
    {"read-document /cmdtest", "\nhello$ "},
    {"search-document he /cmdtest", "matches 1\n0 "},
    {"copy /cmdtest", "copied "},
    {"paste /pasted", "pasted "},
    {"read-document /pasted", "he"},
    {"delete-document /pasted", "removed"},
    {"resize-document /cmdtest 2", "document resized"},
    {"storage-check", "checker: clean"},
    {"read-document /cmdtest", "he"},
    {"inspect-document /cmdtest", " len="},
    {"import /tab-text 410942", "imported"},
    {"read-document /tab-text", "A\tB"},
    {"delete-document /tab-text", "removed"},
    {"import /a.asm 75736536340a6d6f76207261782c20310a7265740a", "imported"},
    {"assemble-object /a.asm /a.obj", "assembled"},
    {"inspect-document /a.obj", " len="},
    {"import /b.asm 75736536340a6e6f700a7265740a", "imported"},
    {"assemble-object /b.asm /b.obj", "assembled"},
    {"compose-image /a.img /a.obj /b.obj", "linked"},
    {"inspect-code /a.img", "nop"},
    /* the same sources assembled as parallel parts then linked: byte-equal */
    {"build-image /c.img /a.asm /b.asm", "built"},
    {"compare-documents /a.img /c.img", "diff edits 1\n=0:0:18 "},
    {"delete-document /c.img", "removed"},
    {"delete-document /a.asm", "removed"},
    {"delete-document /a.obj", "removed"},
    {"delete-document /b.asm", "removed"},
    {"delete-document /b.obj", "removed"},
    {"create-document /da abc", "created"},
    {"append-document /da def", "written"},
    {"read-document /da", "\nabcdef$ "},
    {"create-document /db", "created"},
    {"append-document /db abXdef", "written"},
    {"search-document def /da", "matches 1"},
    {"compare-documents /da /db", "diff edits"},
    {MEDIA_IMPORT, "imported"},
    {"audio-trim /t.flac /tt.flac 0x 100", "usage error"},
    {"audio-trim /t.flac /tt.flac 0 100", "audio trim status 0"},
    {"audio-play /tt.flac", "media status 0 100"},
    {"delete-document /tt.flac", "removed"},
    {"audio-stream-play 10 0 2 258 12009", "usage error"},
    {"connection-open 10 0 2 2 65536", "usage error"},
    {"connection-close 4294967296", "usage error"},
    {"fetch-http 10.0.2.2 12081junk example.test /", "usage error"},
    {"create-document /stream.audio stale audio", "created"},
    {"audio-stream-play 10 0 2 2 12009", "stream status 0 "},
    {"fetch-http 10.0.2.2 12081 example.test /", "HTTP 200 body bytes 5\n"},
    {"fetch-http 10.0.2.2 12081 example.test /gz", "HTTP 200 body bytes 25 gzip\n"},
    {"fetch-http 10.0.2.2 12081 example.test /br", "HTTP 200 body bytes 9 br\n"},
    {"delete-document /stream.audio", "removed"},
    {"audio-play /t.flac", "media status"},
    {"audio-analyze /t.flac", "media status"},
    {"delete-document /t.flac", "removed"},
    {"delete-document /da", "removed"},
    {"delete-document /db", "removed"},
    {"find-operations zstd-", "zstd-encode-document zstd-decode-document"},
    {"help zstd", "unknown command"},
    {"help unzstd", "unknown command"},
    {"create-document /zsrc", "created"},
    {"append-document /zsrc zstd payload zstd payload zstd payload", "written"},
    {"zstd-encode-document /zsrc /zdst", "document encoded"},
    {"zstd-decode-document /zdst /zback", "document decoded"},
    {"read-document /zback", "zstd payload zstd payload zstd payload"},
    {"delete-document /zsrc", "removed"},
    {"delete-document /zdst", "removed"},
    {"delete-document /zback", "removed"},
    {"connection-list", "connections "},
    {"connection-summary", "tcp live/timewait "},
    {"connection-close 0", "tcp close 2"},
    {"audio-record /r.flac 4800", "media record status 0 "},
    {"create-document /vid.av1 stale video", "created"},
    {"video-sample /vid.av1", "video written "},
    {"video-inspect /vid.av1", "video 64x64 bits 8 AV1\n"},
    {"create-document /vid.png stale export", "created"},
    {"video-frame-export /vid.av1 /vid.png", "video export status 0 "},
    {"image-view /vid.png", "\n![image](/vid.png)\n$ "},
    {"delete-document /vid.av1", "removed"},
    {"delete-document /vid.png", "removed"},
    {"create-document /vid.av2 stale video", "created"},
    {"video-sample-av2 /vid.av2", "video written "},
    {"video-inspect /vid.av2", "video 64x64 bits 10 AV2\n"},
    {"create-document /vid2.png stale export", "created"},
    {"video-frame-export /vid.av2 /vid2.png", "video export status 0 "},
    {"image-view /vid2.png", "\n![image](/vid2.png)\n$ "},
    {"delete-document /vid.av2", "removed"},
    {"delete-document /vid2.png", "removed"},
    {"delete-document /r.flac", "removed"},
    {"create-document /img.png stale image", "created"},
    {"image-sample /img.png", "image written "},
    {"image-view /img.png", "\n![image](/img.png)\n$ "},
    {"image-view /cmdtest", "\nnot an image (PNG, JPEG, GIF or WebP)\n$ "},
    {"delete-document /img.png", "removed"},
    {"find-operations input-", "input-touch input-pointer "},
    {"input-touch", "touch ready/contacts/overflow "},
    {"audio-input-probe", "capture bytes 1024\n"},
    {"access", "access records "},
    {"catalog build /cat alpha 7junk", "usage error"},
    {"catalog build /cat alpha 18446744073709551616", "usage error"},
    {"catalog build /cat alpha 7 beta 18446744073709551615", "catalog status 0"},
    {"catalog lookup /cat beta", "catalog status 0 18446744073709551615\n"},
    {"catalog lookup /cat absent", "catalog status 12\n"},
    {"catalog prefix /cat", "usage error"},
    {"catalog prefix /cat a", "catalog status 0 1\nalpha id=7\n"},
    {"compose abc", "composed 3 abc"},
    {"find-operations as", "assemble-object"},
    {"create-document /bsrc", "created"},
    {"append-document /bsrc backup payload backup payload", "written"},
    {"backup-copy /bsrc", "backed up and verified"},
    {"read-document /bsrc.bak", "\nbackup payload backup payload$ "},
    {"delete-document /bsrc.bak", "removed"},
    {"backup-archive /bsrc", "backup status 0\nsource bytes 29, stored payload bytes 29, reused chunks 0\n"},
    {"storage-check", "checker: clean"},
    {"backup-verify /bsrc.abk", "backup status 0"},
    {"system-processors", "cpus online "},
    {"snapshot-list", "snapshots "},
    {"delete-document /bsrc", "removed"},
    {"backup-restore /bsrc.abk", "backup status 0"},
    {"read-document /bsrc", "\nbackup payload backup payload$ "},
    {"delete-document /bsrc", "removed"},
    {"delete-document /bsrc.abk", "removed"},
    {"snapshot-create", "snapshot created"},
    {"storage-check", "checker: clean"},
    {"storage-flush", "storage flushed"},
    {"help lifecycle", "request <suspend|clone|shutdown|reboot>"},
    {"help poweroff", "unknown command"},
    {"help reboot", "unknown command"},
    {"lifecycle status", "lifecycle state running"},
    {"lifecycle cancel", "refused"},
    {"delete-document /cmdtest", "removed"},
    {"storage-check", "checker: clean"},
};

static struct qp_serial *ser;
static struct qp_str out; /* matched responses, for failure reports */
static unsigned char *flac;
static size_t flac_len;

/* ------------------------------------------------------------------ */
/* Host services                                                       */

static void send_all(int fd, const void *data, size_t len)
{
    const char *p = data;
    while (len) {
        ssize_t n = send(fd, p, len, MSG_NOSIGNAL);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return; /* the guest closed early; its command reports it */
        p += n;
        len -= (size_t)n;
    }
}

static void *flac_client(void *arg)
{
    int fd = (int)(intptr_t)arg;
    send_all(fd, flac, flac_len);
    /* Keep the write side open long enough for the guest TCP stack to consume
     * the payload; an immediate close can turn into an RST while the guest is
     * still scheduling the reader. */
    qp_sleep(0.25);
    close(fd);
    return NULL;
}

static void *http_client(void *arg)
{
    int fd = (int)(intptr_t)arg;
    char req[8192 + 4096];
    size_t n = 0;
    while (n < 8192 && !memmem(req, n, "\r\n\r\n", 4)) {
        ssize_t r = recv(fd, req + n, 4096, 0);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) {
            close(fd);
            return NULL;
        }
        n += (size_t)r;
    }
    /* "/" is identity; "/gz" and "/br" carry "hello" content-coded (gzip with
     * MTIME 0, and one uncompressed Brotli meta-block).  The guest reports
     * the body as received, so it prints the coded length and the coding. */
    static const char plain[] = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n"
                                "Connection: close\r\n\r\nhello";
    static const char gz[] = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n"
                             "Content-Length: 25\r\nConnection: close\r\n\r\n"
                             "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xcb\x48\xcd\xc9\xc9"
                             "\x07\x00\x86\xa6\x10\x36\x05\x00\x00\x00";
    static const char br[] = "HTTP/1.1 200 OK\r\nContent-Encoding: br\r\n"
                             "Content-Length: 9\r\nConnection: close\r\n\r\n"
                             "\x0f\x02\x80hello\x03";
    if (n >= 8 && !memcmp(req, "GET /gz ", 8))
        send_all(fd, gz, sizeof gz - 1);
    else if (n >= 8 && !memcmp(req, "GET /br ", 8))
        send_all(fd, br, sizeof br - 1);
    else
        send_all(fd, plain, sizeof plain - 1);
    close(fd);
    return NULL;
}

struct service {
    int fd;
    void *(*client)(void *);
};

static void *serve(void *arg)
{
    struct service *s = arg;
    for (;;) {
        int fd = accept4(s->fd, NULL, NULL, SOCK_CLOEXEC);
        if (fd < 0) {
            if (errno == EINTR || errno == ECONNABORTED) continue;
            qp_fail(WHO ": accept: %s", strerror(errno));
        }
        pthread_t t;
        if (pthread_create(&t, NULL, s->client, (void *)(intptr_t)fd))
            qp_fail(WHO ": cannot start a service thread");
        pthread_detach(t);
    }
    return NULL;
}

static void start_service(struct service *s, int port, void *(*client)(void *))
{
    s->client = client;
    s->fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    int one = 1;
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (s->fd < 0 || setsockopt(s->fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one) ||
        bind(s->fd, (struct sockaddr *)&addr, sizeof addr) || listen(s->fd, 16))
        qp_fail(WHO ": cannot listen on 127.0.0.1:%d: %s", port, strerror(errno));
    pthread_t t;
    if (pthread_create(&t, NULL, serve, s)) qp_fail(WHO ": cannot start the service on %d", port);
    pthread_detach(t);
}

/* ------------------------------------------------------------------ */
/* Serial matching                                                     */

/* The idle display presenter may log a transient GPU diagnostic on the same
 * serial line as command output.  It is unrelated to the command's result, so
 * whole "display: ...\n" diagnostics are dropped before matching. */
static void clean(const char *buf, size_t len, struct qp_str *dst)
{
    qp_str_clear(dst);
    qp_str_put(dst, "", 0);
    size_t i = 0;
    while (i < len) {
        const char *noise = qp_find(buf + i, len - i, "display: ", 9);
        const char *nl = noise ? memchr(noise, '\n', (size_t)(buf + len - noise)) : NULL;
        if (!nl) {
            qp_str_put(dst, buf + i, len - i);
            return;
        }
        qp_str_put(dst, buf + i, (size_t)(noise - (buf + i)));
        i = (size_t)(nl + 1 - buf);
    }
}

struct response {
    const char *line, *expect;
    struct qp_str cleaned;
    size_t start; /* offset of the echo in cleaned */
};

static bool echoed_and_expected(const char *buf, size_t len, void *ctx)
{
    struct response *r = ctx;
    clean(buf, len, &r->cleaned);
    size_t n = strlen(r->line);
    const char *c = r->cleaned.data, *end = c + r->cleaned.len;
    for (const char *echo = c; (echo = qp_find(echo, (size_t)(end - echo), r->line, n)); echo++) {
        if ((echo != c && echo[-1] != '\n' && echo[-1] != ' ') || echo + n >= end || echo[n] != '\n') continue;
        r->start = (size_t)(echo - c);
        /* The echo's newline may begin the expected output. */
        const char *after = echo + n;
        if (qp_find(after, (size_t)(end - after), r->expect, strlen(r->expect))) return true;
    }
    return false;
}

/* Send one shell command and require expect in its own response.  Returns the
 * cleaned response starting at the echo (valid until the next call). */
static const char *send_expect(const char *line, const char *expect, size_t *len)
{
    static struct response r;
    r.line = line;
    r.expect = expect;
    qp_clear(ser);
    qp_send_str(ser, line);
    qp_send_str(ser, "\n");
    if (!qp_wait_for(ser, 60.0, echoed_and_expected, &r)) {
        size_t blen;
        const char *b = qp_buf(ser, &blen);
        fprintf(stderr, "FAIL '%s': wanted '%s', got:\n%s\nfull:\n%s\n", line, expect,
                qp_tail(b, blen, 400), qp_tail(out.data, out.len, 1200));
        qp_fail(WHO ": FAIL");
    }
    qp_str_put(&out, r.cleaned.data + r.start, r.cleaned.len - r.start);
    if (len) *len = r.cleaned.len - r.start;
    return r.cleaned.data + r.start;
}

static bool delete_response(const char *buf, size_t len, void *ctx)
{
    (void)ctx;
    return qp_contains(buf, len, "removed\n") || qp_contains(buf, len, "not found\n");
}

/* Delete a document that may be absent: the response must say which. */
static void delete_if_present(const char *path)
{
    char line[128];
    snprintf(line, sizeof line, "delete-document %s", path);
    qp_clear(ser);
    qp_send_str(ser, line);
    qp_send_str(ser, "\n");
    if (!qp_wait(ser, line, 10.0, true) || !qp_wait_for(ser, 10.0, delete_response, NULL)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": '%s' neither removed nor reported absent: %s", line, qp_tail(b, len, 400));
    }
}

/* Wait for more output after a command's matched response. */
static void expect_more(const char *needle, const char *message)
{
    if (!qp_wait(ser, needle, 10.0, true)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": %s: %s", message, qp_tail(b, len, 600));
    }
}

/* The 32 MiB document opens whole in the editor, which prints nothing until
 * Ctrl+S reports the save; Ctrl+Q then returns to the prompt.  A failed open
 * would print the prompt right after the echo and never report "saved". */
static void edit_big_document(void)
{
    qp_clear(ser);
    qp_send_str(ser, EDIT_BIG);
    qp_send_str(ser, "\n");
    expect_more("edit /big\n", "edit /big was not accepted");
    qp_send(ser, "\x13", 1);
    if (!qp_wait(ser, "saved\n", 60.0, false)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": the editor did not save /big: %s", qp_tail(b, len, 600));
    }
    size_t len;
    const char *b = qp_buf(ser, &len);
    if (qp_find(b, len, "$ ", 2)) qp_fail(WHO ": edit /big returned to the prompt: %s", qp_tail(b, len, 600));
    qp_clear(ser);
    qp_send(ser, "\x11", 1);
    expect_more("$ ", "the editor did not close /big");
}

/* The handle of the access record labelled label: "<label> role ... handle N". */
static long find_handle(const char *c, size_t len, const char *label)
{
    size_t ll = strlen(label);
    const char *end = c + len;
    for (const char *line = c; line < end; ) {
        const char *nl = memchr(line, '\n', (size_t)(end - line));
        if (!nl) break;
        if ((size_t)(nl - line) > ll + 6 && !memcmp(line, label, ll) && !memcmp(line + ll, " role ", 6)) {
            const char *d = nl;
            while (d > line && d[-1] >= '0' && d[-1] <= '9') d--;
            if (d < nl && d - line >= 8 && !memcmp(d - 8, " handle ", 8)) return strtol(d, NULL, 10);
        }
        line = nl + 1;
    }
    qp_fail(WHO ": no semantic control labelled '%s': %s", label, qp_tail(c, len, 1200));
}

/* The documents table: its header, then one linked row per document.  Each
 * fixture /btNN is an empty text document listed exactly once, and the
 * listing is not truncated. */
static void check_documents(const char *c, size_t len)
{
    static const char header[] = "\n| Name | Size | Type |\n|---|---:|---|\n";
    if (!qp_find(c, len, header, strlen(header)) || qp_contains(c, len, "listing truncated"))
        qp_fail(WHO ": malformed documents table: %s", qp_tail(c, len, 1200));
    for (int i = 0; i < 80; i++) {
        char row[64], name[16];
        snprintf(name, sizeof name, "[/bt%02d]", i);
        snprintf(row, sizeof row, "\n| [/bt%02d](</bt%02d>) | 0 | text |\n", i, i);
        if (qp_count(c, len, name) != 1 || qp_count(c, len, row) != 1)
            qp_fail(WHO ": documents lists /bt%02d %zu times (row: %zu): %s", i, qp_count(c, len, name),
                    qp_count(c, len, row), qp_tail(c, len, 1200));
    }
}

static bool snapshot_count(const char *buf, size_t len, void *ctx)
{
    long *count = ctx;
    for (const char *p = buf; (p = qp_find(p, len - (size_t)(p - buf), "snapshots ", 10)); p++) {
        const char *d = p + 10, *e = d;
        while (e < buf + len && *e >= '0' && *e <= '9') e++;
        if (e > d && e < buf + len && *e == '\n') {
            *count = strtol(d, NULL, 10);
            return true;
        }
    }
    return false;
}

static void read_disk(const char *path, long sector, unsigned char *dst, size_t len)
{
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0 || pread(fd, dst, len, (off_t)sector * 512) != (ssize_t)len)
        qp_fail(WHO ": cannot read %s: %s", path, strerror(errno));
    close(fd);
}

int main(void)
{
    FILE *f = fopen("assets/media_test.flac", "rb");
    if (!f) qp_fail(WHO ": cannot open assets/media_test.flac");
    flac = qp_alloc(1 << 16);
    flac_len = fread(flac, 1, 1 << 16, f);
    if (ferror(f) || !feof(f) || !flac_len) qp_fail(WHO ": cannot read assets/media_test.flac");
    fclose(f);
    int used = snprintf(media_import, sizeof media_import, "import /t.flac ");
    for (size_t i = 0; i < flac_len; i++) {
        if ((size_t)used + 3 > sizeof media_import) qp_fail(WHO ": media fixture too large");
        used += snprintf(media_import + used, sizeof media_import - (size_t)used, "%02x", flac[i]);
    }
    snprintf(long_print, sizeof long_print, "console-print ");
    memset(long_print + 14, 'x', 600);
    long_print[614] = 0;
    memset(long_print_expect, 'x', 200);

    struct qp_options opt = {.persistent = true};
    struct qp_guest *g = qp_prepare("assembly-agent-app", &opt);
    /* A disposable tail range beyond the source image for raw block commands. */
    int disk = open(qp_disk(g), O_WRONLY | O_APPEND | O_CLOEXEC);
    off_t size = disk < 0 ? -1 : lseek(disk, 0, SEEK_END);
    unsigned char sentinel[1024];
    memset(sentinel, 0xB7, sizeof sentinel);
    if (size < 0 || size % 512 || write(disk, sentinel, sizeof sentinel) != (ssize_t)sizeof sentinel || close(disk))
        qp_fail(WHO ": cannot extend the scratch disk: %s", strerror(errno));
    long raw_test_sector = (long)(size / 512);

    static struct service flac_service, http_service;
    start_service(&flac_service, 12009, flac_client);
    start_service(&http_service, 12081, http_client);
    qp_launch(g);
    ser = qp_serial(g, false);
    qp_str_put(&out, "", 0);
    if (!qp_wait(ser, "$ ok\n", 45.0, true)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": guest did not reach workspace readiness: %s", qp_tail(b, len, 1200));
    }
    /* The source image may hold leftovers from an interactive run. */
    static const char *const stale[] = {
        "/cmdtest", "/a.asm", "/a.obj", "/a.img", "/da", "/db", "/zsrc", "/zdst", "/zback",
        "/t.flac", "/bsrc", "/settest", "/bsrc.abk", "/img.png", "/r.flac", "/vid.av1",
        "/vid.png", "/pasted", "/shot.png", "/tt.flac", "/stream.audio", "/big",
    };
    for (size_t i = 0; i < sizeof stale / sizeof stale[0]; i++) delete_if_present(stale[i]);

    for (size_t i = 0; i < sizeof COMMANDS / sizeof COMMANDS[0]; i++) {
        if (COMMANDS[i].line == EDIT_BIG)
            edit_big_document();
        else
            send_expect(COMMANDS[i].line, COMMANDS[i].expect, NULL);
    }

    /* A published handle must perform the same operation as the UI control:
     * a notebook digit switches notebooks, Commands opens the palette. */
    size_t access_len;
    const char *access = send_expect("access", "\n$ ", &access_len);
    long nb1 = find_handle(access, access_len, "Notebook 1");
    long nb2 = find_handle(access, access_len, "Notebook 2");
    long commands = find_handle(access, access_len, "Commands \xc2\xb7 Ctrl+P");
    char line[256], want[128];
    snprintf(line, sizeof line, "access do %ld", nb2);
    snprintf(want, sizeof want, "\naccess action 0 2 %ld\n", nb2);
    send_expect(line, want, NULL);
    expect_more("notebook 2\n", "Notebook 2 did not switch the notebook");
    send_expect("shell state", "status=0 id=43 action=Notebook 2\n", NULL);
    send_expect("access do 999", "\naccess action 3 0 999\n$ ", NULL);
    send_expect("shell state", "status=0 id=43 action=Notebook 2\n", NULL);
    snprintf(line, sizeof line, "access do %ld", nb1);
    snprintf(want, sizeof want, "\naccess action 0 2 %ld\n", nb1);
    send_expect(line, want, NULL);
    expect_more("notebook 1\n", "Notebook 1 did not switch the notebook back");
    snprintf(line, sizeof line, "access do %ld", commands);
    snprintf(want, sizeof want, "\naccess action 0 9 %ld\n", commands);
    send_expect(line, want, NULL);
    expect_more("COMMAND PALETTE\n", "Commands did not open the palette");
    qp_clear(ser);
    qp_send(ser, "\x10", 1); /* Ctrl+P closes the palette */
    expect_more("$ ", "Ctrl+P did not close the palette");
    send_expect("shell state", "status=0 id=43 action=Commands \xc2\xb7 Ctrl+P\n", NULL);

    /* Require the emitted result followed by a prompt, not just the input
     * line containing the same marker. */
    send_expect("console-print PRINTPROBE123", "\nPRINTPROBE123 \n$ ", NULL);

    /* A full page of files forces root splits: enumeration, lookup and
     * deletion must all follow the correct child at every internal node.
     * The documents table must list every name exactly once; the prompt
     * after its last row marks it complete. */
    for (int i = 0; i < 80; i++) {
        snprintf(line, sizeof line, "create-document /bt%02d", i);
        send_expect(line, "created", NULL);
    }
    size_t docs_len;
    const char *docs = send_expect("documents", "|\n$ ", &docs_len);
    check_documents(docs, docs_len);
    send_expect("shell state", "status=0 ", NULL);
    send_expect("storage-check", "checker: clean", NULL);

    /* Snapshot list, restore and delete through the newest snapshot taken
     * above (which still contains /cmdtest = "he"). */
    qp_clear(ser);
    qp_send_str(ser, "snapshot-list\n");
    long snapshots = -1;
    if (!qp_wait_for(ser, 6.0, snapshot_count, &snapshots)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": snapshot count not reported: %s", qp_tail(b, len, 200));
    }
    long last = snapshots - 1;
    if (last < 0) qp_fail(WHO ": snapshot list unexpectedly empty");
    send_expect("snapshot-delete 0junk", "usage error", NULL);
    send_expect("snapshot-restore 4294967296", "usage error", NULL);
    send_expect("read-document /cmdtest", "not found", NULL);
    snprintf(line, sizeof line, "snapshot-restore %ld", last);
    send_expect(line, "snapshot restored", NULL);
    send_expect("read-document /cmdtest", "he", NULL);
    send_expect("delete-document /cmdtest", "removed", NULL);
    snprintf(line, sizeof line, "snapshot-delete %ld", last);
    send_expect(line, "snapshot removed", NULL);
    send_expect("storage-check", "checker: clean", NULL);

    unsigned char raw[1024];
    read_disk(qp_disk(g), raw_test_sector, raw, sizeof raw);
    if (memcmp(raw, sentinel, sizeof raw)) qp_fail(WHO ": scratch tail changed before the raw block probe");
    snprintf(line, sizeof line, "device-zero-sectors %ld 3", raw_test_sector);
    send_expect(line, "block status 4\n", NULL);
    send_expect("device-discard-sectors 18446744073709551615 1", "block status 4\n", NULL);
    snprintf(line, sizeof line, "device-zero-sectors %ld 1", raw_test_sector);
    send_expect(line, "block status 0\n", NULL);
    send_expect("storage-flush", "storage flushed", NULL);
    read_disk(qp_disk(g), raw_test_sector, raw, sizeof raw);
    static const unsigned char zero[512];
    if (memcmp(raw, zero, 512) || memcmp(raw + 512, sentinel, 512))
        qp_fail(WHO ": guest write-zeroes at %ld: expected zeroes then sentinel, got %02x%02x%02x%02x "
                "then %02x%02x%02x%02x", raw_test_sector, raw[0], raw[1], raw[2], raw[3], raw[512],
                raw[513], raw[514], raw[515]);
    snprintf(line, sizeof line, "device-discard-sectors %ld 1", raw_test_sector + 1);
    send_expect(line, "block status 0\n", NULL);
    char expect[64];
    snprintf(expect, sizeof expect, ",%ld)\n", raw_test_sector + 2);
    send_expect("system-devices", expect, NULL);
    qp_stop(g);
    puts("guest command check: PASS");
    return 0;
}
