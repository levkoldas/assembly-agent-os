/* Private QEMU workspace and serial/QMP transports for guest probes.
 *
 * A probe launches QEMU from GUEST_QEMU (default qemu-system-x86_64) with the
 * whitespace-separated GUEST_ARGS, a private copy of the disk, a serial console
 * on a Unix socket (QEMU waits for the probe to connect before it runs the
 * guest, so no boot output is lost) and a QMP socket.  All waits are
 * event-driven: they block in poll(2) until the awaited bytes arrive or their
 * deadline passes.
 *
 * Failure is fatal: qp_fail prints the message and the QEMU output of every
 * live guest, kills and reaps QEMU, removes the workspaces and exits 1.  QEMU
 * also receives SIGKILL if the probe process dies. */
#ifndef QEMU_PROBE_H
#define QEMU_PROBE_H

#include <stdbool.h>
#include <stddef.h>

#define QP_IO_TIMEOUT 5.0

struct qp_guest;
struct qp_serial;
struct qp_qmp;

_Noreturn void qp_fail(const char *fmt, ...);
double qp_now(void);
void qp_sleep(double seconds);
void *qp_alloc(size_t size);

/* Growable byte string, always NUL-terminated. */
struct qp_str {
    char *data;
    size_t len, cap;
};
void qp_str_put(struct qp_str *s, const void *data, size_t len);
void qp_str_printf(struct qp_str *s, const char *fmt, ...);
void qp_str_clear(struct qp_str *s);
bool qp_contains(const char *hay, size_t len, const char *needle);
const char *qp_find(const char *hay, size_t len, const void *needle, size_t needle_len);
/* Non-overlapping occurrence count. */
size_t qp_count(const char *hay, size_t len, const char *needle);
/* Printable rendering of the last max bytes of data (for diagnostics). */
const char *qp_tail(const char *data, size_t len, size_t max);

struct qp_options {
    const char *const *trace;      /* NULL-terminated QEMU trace events */
    const char *const *extra_args; /* NULL-terminated extra QEMU arguments */
    const char *disk_source;       /* default: disk.img in the repository */
    double startup_timeout;        /* socket appearance deadline; default 25 s */
    bool no_multitouch;            /* drop virtio-multitouch devices */
    bool persistent;               /* omit -snapshot: writes reach qp_disk() */
};

/* qp_prepare creates the workspace and the disk copy; qp_launch starts QEMU.
 * qp_start does both. */
struct qp_guest *qp_prepare(const char *name, const struct qp_options *opt);
void qp_launch(struct qp_guest *g);
struct qp_guest *qp_start(const char *name, const struct qp_options *opt);
const char *qp_workspace(const struct qp_guest *g);
const char *qp_disk(const struct qp_guest *g);
/* Terminate QEMU (which must still be running), require a clean SIGTERM
 * exit, and remove the workspace. */
void qp_stop(struct qp_guest *g);
/* Wait for QEMU to exit on its own; returns its exit code (fails if it was
 * killed by a signal or did not exit in time) and removes the workspace. */
int qp_wait_exit(struct qp_guest *g, double timeout);

/* QEMU's combined stdout/stderr so far (malloc'd, NUL-terminated). */
char *qp_log(struct qp_guest *g, size_t *len);

struct qp_serial *qp_serial(struct qp_guest *g, bool capture);
void qp_send(struct qp_serial *s, const void *data, size_t len);
void qp_send_str(struct qp_serial *s, const char *text);
/* Pending output since the last consume/clear (NUL-terminated). */
const char *qp_buf(const struct qp_serial *s, size_t *len);
void qp_clear(struct qp_serial *s);
/* Everything received (requires capture). */
const char *qp_transcript(const struct qp_serial *s, size_t *len);
/* Wait for text in the pending output.  With consume, drop everything up to
 * and including the match. */
bool qp_wait(struct qp_serial *s, const char *text, double timeout, bool consume);
/* Wait until done(buf, len, ctx) holds for the pending output. */
bool qp_wait_for(struct qp_serial *s, double timeout,
                 bool (*done)(const char *buf, size_t len, void *ctx), void *ctx);
/* Receive whatever arrives within seconds. */
void qp_drain(struct qp_serial *s, double seconds);
/* Clear, send "cmd\n", wait for the shell's echo of cmd and the next "$ "
 * prompt after it.  Returns the pending output starting at the echo. */
const char *qp_command(struct qp_serial *s, const char *cmd, double timeout, size_t *len);

/* Parsed QMP JSON. */
enum qp_json_type { QJ_NULL, QJ_BOOL, QJ_NUMBER, QJ_STRING, QJ_ARRAY, QJ_OBJECT };
struct qp_json {
    enum qp_json_type type;
    bool boolean;
    double number;
    char *string;
    size_t n;
    char **keys;
    struct qp_json *items;
};
const struct qp_json *qp_json_get(const struct qp_json *obj, const char *key);
const char *qp_json_str(const struct qp_json *obj, const char *key);
void qp_json_free(struct qp_json *j);

struct qp_qmp *qp_qmp(struct qp_guest *g);
/* Send the formatted request and return its "return" value; an "error" reply
 * is fatal.  The caller frees the result with qp_json_free. */
struct qp_json *qp_qmp_cmd(struct qp_qmp *q, const char *fmt, ...);

/* input-send-event batches: build with qp_ev_*, send with qp_inject. */
struct qp_events {
    struct qp_str json;
    size_t count;
};
void qp_ev_key(struct qp_events *e, const char *qcode, bool down);
void qp_ev_press(struct qp_events *e, const char *qcode); /* down + up */
void qp_ev_abs(struct qp_events *e, const char *axis, long value);
void qp_ev_rel(struct qp_events *e, const char *axis, long value);
void qp_ev_btn(struct qp_events *e, const char *button, bool down);
void qp_ev_mtt(struct qp_events *e, const char *type, long slot, long tracking_id,
               const char *axis, long value);
void qp_inject(struct qp_qmp *q, struct qp_events *e); /* sends and resets e */
void qp_screendump(struct qp_qmp *q, const char *path);

/* Shared probe checks. */

/* PPM P6 frame loaded from a screendump. */
struct qp_frame {
    unsigned width, height;
    unsigned char *pixels;
    char *data;
};
bool qp_frame_load(const char *path, struct qp_frame *f, const char **error);
void qp_frame_free(struct qp_frame *f);
/* A screendump shows rendered UI: valid PPM, not black, varied, with a dark
 * background.  On success detail is "WxH, N distinct samples". */
bool qp_check_frame(const char *path, char *detail, size_t detail_size);
/* Boot negotiates a couple of modes; wait until scanout binds stop changing
 * and return their count. */
size_t qp_wait_stable(struct qp_guest *g, const char *who, double timeout);
/* Wait until count(log) exceeds before: a traced device operation. */
void qp_wait_trace_after(struct qp_guest *g, size_t (*count)(const char *, size_t),
                         size_t before, const char *who, const char *context, double timeout);
/* Return the first ring-0 boot check without a PASS line between its
 * "<name> self-test " anchor and the next anchor, or NULL when all passed.
 * The returned name may be end_name when end_marker itself is missing. */
const char *qp_incomplete_probe(const char *transcript, size_t len,
                                const char *const *required, const char *end_marker,
                                const char *end_name);

#endif
