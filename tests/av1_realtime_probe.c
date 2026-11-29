/* AV1 real-time playback probe (plan step H4 gate on the H3 player).
 *
 * QEMU (the Makefile's QEMU_BASE: KVM, host CPU, 4 vCPUs, 2 GiB) with the
 * virtio-sound output recorded by the wav audiodev.  The guest's disk holds
 * /bbb.webm (tests/media/bbb_1080p30_av1.webm: 10 s of 1920x1080 AV1 at
 * 30 fps, 300 frames, plus stereo Opus).  The probe types `play /bbb.webm`
 * at the notebook prompt; the video block opens an apps/video_player.asm
 * player that decodes on media_task and presents on ui_task against the
 * audio clock.  While it plays, the probe times console round trips: a
 * serial line "console-print k<N>" sent, until its output "k<N> \n" and the
 * next "$ " prompt arrive (every byte crosses COM1 -> input_task ->
 * ui_task -> the notebook -> serial: the key-echo path; the notebook draws
 * the idle prompt only on the canvas, so a whole line is the shortest
 * serial echo).  When playback ends the player prints
 *   "video stats: decoded D presented P dropped X av-p99 A ms av-max M ms"
 * (apps/video_player.inc: av-p99 is the 99th percentile of |pts - audio
 * clock| over the frames shown, as a 1 ms bucket upper bound).
 *
 * Pass: P >= 297 of 300, X <= 3 (1%), A <= 40 ms, round-trip p99 < 50 ms
 * over at least MIN_SAMPLES samples taken during playback, and the WAV
 * recording holds at least AUDIBLE_MIN_S of audible stereo (20 ms windows
 * with RMS > 0.01 of full scale): the fixture's own Opus track decoded on
 * the host (ffmpeg/libopus) has 7.74 s of such windows in its 10 s (quiet
 * passages are not counted), so a track that played to its end without
 * lost refills reaches it; the clock the statistics refer to is then the
 * device's. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <errno.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define WHO "av1 realtime probe"
#define FRAMES 300
#define MIN_PRESENTED 297
#define MAX_DROPPED 3
#define AV_P99_MS 40
#define ECHO_P99_MS 50.0
#define MIN_SAMPLES 40
#define MAX_SAMPLES 4096
#define PLAY_S 30.0     /* stats line deadline after the play command */
#define AUDIBLE_MIN_S 7.5  /* reference decode: 7.74 s */

static struct qp_serial *ser;

static int cmp_double(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

struct stats {
    unsigned decoded, presented, dropped, p99, max;
};

static bool parse_stats(const char *buf, size_t len, struct stats *st)
{
    const char *at = qp_find(buf, len, "video stats: ", 13);
    if (!at || !memchr(at, '\n', len - (size_t)(at - buf))) return false;
    return sscanf(at, "video stats: decoded %u presented %u dropped %u av-p99 %u ms av-max %u ms",
                  &st->decoded, &st->presented, &st->dropped, &st->p99, &st->max) == 5;
}

static bool stats_done(const char *buf, size_t len, void *ctx)
{
    (void)ctx;
    const char *at = qp_find(buf, len, "video stats: ", 13);
    return at && memchr(at, '\n', len - (size_t)(at - buf));
}

struct echo_wait {
    char needle[32];
    size_t needle_len;
};

static bool echoed(const char *buf, size_t len, void *ctx)
{
    const struct echo_wait *w = ctx;
    const char *at = qp_find(buf, len, w->needle, w->needle_len);
    return at && qp_find(at, len - (size_t)(at - buf), "$ ", 2);
}

/* Seconds of the recording whose 20 ms windows have RMS above 0.01. */
static double audible_seconds(const char *path)
{
    FILE *f = fopen(path, "rb");
    if (!f) qp_fail(WHO ": %s: %s", path, strerror(errno));
    unsigned char hdr[44];
    if (fread(hdr, 1, 44, f) != 44 || memcmp(hdr, "RIFF", 4) || memcmp(hdr + 8, "WAVE", 4))
        qp_fail(WHO ": %s is not a WAV recording", path);
    unsigned rate = hdr[24] | hdr[25] << 8 | hdr[26] << 16 | (unsigned)hdr[27] << 24;
    unsigned channels = hdr[22] | hdr[23] << 8;
    if (channels != 2 || rate != 48000) qp_fail(WHO ": recording is %u ch at %u Hz", channels, rate);
    const size_t win = 960;
    int16_t buf[960 * 2];
    size_t audible = 0;
    for (;;) {
        size_t n = fread(buf, 4, win, f);
        if (n < win) break;
        double e = 0;
        for (size_t i = 0; i < 2 * win; i++) e += (double)buf[i] * buf[i];
        if (sqrt(e / (2.0 * win)) > 0.01 * 32768.0) audible++;
    }
    fclose(f);
    return (double)audible * 0.02;
}

int main(void)
{
    char dir[] = "/tmp/av1-realtime-probe-XXXXXX";
    if (!mkdtemp(dir)) qp_fail(WHO ": mkdtemp: %s", strerror(errno));
    char wav[sizeof dir + 16], audiodev[sizeof dir + 128];
    snprintf(wav, sizeof wav, "%s/out.wav", dir);
    snprintf(audiodev, sizeof audiodev,
             "wav,id=audio0,path=%s,out.frequency=48000,out.channels=2,out.format=s16", wav);
    const char *extra[] = {"-audiodev", audiodev, "-device", "virtio-sound-pci,audiodev=audio0,vectors=5", NULL};
    struct qp_options opt = {.extra_args = extra};
    struct qp_guest *g = qp_start("assembly-agent-av1-realtime", &opt);
    ser = qp_serial(g, false);
    if (!qp_wait(ser, "$ ok\n", 45.0, true)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": guest did not reach workspace readiness: %s", qp_tail(b, len, 1200));
    }
    qp_drain(ser, 1.0);

    qp_clear(ser);
    qp_send_str(ser, "play /bbb.webm\n");
    if (!qp_wait(ser, "play /bbb.webm\n", 10.0, false)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": the notebook did not accept the play command: %s", qp_tail(b, len, 800));
    }
    double start = qp_now();

    /* Round trips while the video plays (the stats line ends playback). */
    static double ms[MAX_SAMPLES];
    size_t n = 0;
    struct stats st;
    for (unsigned k = 0;; k++) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        if (stats_done(b, len, NULL)) break;
        if (qp_now() - start > PLAY_S)
            qp_fail(WHO ": no video stats %.0f s after the play command; guest: %s", PLAY_S,
                    qp_tail(b, len, 1200));
        if (n == MAX_SAMPLES) qp_fail(WHO ": sample buffer full");
        struct echo_wait w;
        char cmd[48];
        w.needle_len = (size_t)snprintf(w.needle, sizeof w.needle, "k%u \n", k);
        snprintf(cmd, sizeof cmd, "console-print k%u\n", k);
        double t0 = qp_now();
        qp_send_str(ser, cmd);
        if (!qp_wait_for(ser, 5.0, echoed, &w)) {
            b = qp_buf(ser, &len);
            qp_fail(WHO ": no echo of %s within 5 s; guest: %s", w.needle, qp_tail(b, len, 1200));
        }
        double t = (qp_now() - t0) * 1000.0;
        b = qp_buf(ser, &len);
        if (stats_done(b, len, NULL)) break; /* the round trip straddled the end */
        ms[n++] = t;
        qp_drain(ser, 0.1); /* keep reading: a full socket stalls the guest UART */
    }
    size_t len;
    const char *b = qp_buf(ser, &len);
    if (!parse_stats(b, len, &st)) qp_fail(WHO ": malformed stats line: %s", qp_tail(b, len, 600));
    const char *line = qp_find(b, len, "video stats: ", 13);
    printf(WHO ": guest: %.*s", (int)((const char *)memchr(line, '\n', len - (size_t)(line - b)) - line + 1), line);
    double took = qp_now() - start;

    qp_stop(g);
    double audible = audible_seconds(wav);
    unlink(wav);
    rmdir(dir);

    qsort(ms, n, sizeof *ms, cmp_double);
    double p99 = n ? ms[(size_t)ceil(0.99 * (double)n) - 1] : 0;
    printf(WHO ": playback took %.2f s; decoded %u presented %u/%d dropped %u; |pts - audio clock| p99 "
           "<= %u ms, max %u ms\n", took, st.decoded, st.presented, FRAMES, st.dropped, st.p99, st.max);
    printf(WHO ": %zu console round trips during playback: median %.1f ms, p99 %.1f ms, max %.1f ms\n", n,
           n ? ms[n / 2] : 0.0, p99, n ? ms[n - 1] : 0.0);
    printf(WHO ": recording holds %.2f s of audible audio (reference decode 7.74 s)\n", audible);
    int fail = 0;
    if (st.presented < MIN_PRESENTED) printf(WHO ": FAIL presented %u < %d\n", st.presented, MIN_PRESENTED), fail = 1;
    if (st.dropped > MAX_DROPPED) printf(WHO ": FAIL dropped %u > %d\n", st.dropped, MAX_DROPPED), fail = 1;
    if (st.p99 > AV_P99_MS) printf(WHO ": FAIL A/V p99 %u ms > %d ms\n", st.p99, AV_P99_MS), fail = 1;
    if (n < MIN_SAMPLES) printf(WHO ": FAIL only %zu round trips, need %d\n", n, MIN_SAMPLES), fail = 1;
    if (p99 >= ECHO_P99_MS) printf(WHO ": FAIL round-trip p99 %.1f ms >= %.0f ms\n", p99, ECHO_P99_MS), fail = 1;
    if (audible < AUDIBLE_MIN_S) printf(WHO ": FAIL %.2f s audible < %.1f s\n", audible, AUDIBLE_MIN_S), fail = 1;
    if (fail) return 1;
    puts(WHO ": PASS");
    return 0;
}
