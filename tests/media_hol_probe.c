/* Media head-of-line probe: video playback under concurrent image decodes.
 *
 * QEMU (the Makefile's QEMU_BASE with the virtio-sound output recorded by
 * the wav audiodev, as tests/av1_realtime_probe.c).  The probe types
 * `play /bbb.webm` (tests/media/bbb_1080p30_av1.webm: 300 frames of
 * 1920x1080 AV1 at 30 fps plus stereo Opus) at the notebook prompt and,
 * every 500 ms while the video plays, `open` of /photo.jpg, /photo.webp and
 * /anim.gif in turn (tests/notebook fixtures on disk.img).  Each open
 * appends an image block whose decode the notebook schedules next to the
 * video decode; the command's echo "![image](/<file>)" is awaited before
 * the next tick.  When playback ends the player prints
 *   "video stats: decoded D presented P dropped X av-p99 A ms av-max M ms
 *    decode-avg U us decode-max V us audio-starved S"
 * (apps/video_player.inc; S is player_underruns of the audio track:
 * runtime/audio.inc SRC_STARVED periods since the source opened, which is
 * 0 when playback starts).
 *
 * Pass: P >= 297 of 300, S == 0 (no underrun added during playback), and
 * at least MIN_OPENS image opens completed during playback.
 *
 * Between ticks the probe keeps reading the serial socket (qp_drain, not
 * qp_sleep). QEMU writes each UART byte as its own socket buffer, so a
 * few hundred unread bytes fill the 208 KiB send buffer by truesize. The
 * guest's transmit then waits in serial_putc_raw while holding
 * serial_lock, which stalls ui_task. Measured with ss: QEMU's Send-Q was
 * at 213504 bytes while the probe held 278 unread bytes. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define WHO "media hol probe"
#define FRAMES 300
#define MIN_PRESENTED 297
#define MIN_OPENS 12        /* 10 s of playback at one open per 500 ms */
#define PERIOD_S 0.5
#define PLAY_S 40.0         /* stats line deadline after the play command */

struct stats {
    unsigned decoded, presented, dropped, p99, max, dec_avg, dec_max, starved;
};

static bool stats_done(const char *buf, size_t len, void *ctx)
{
    (void)ctx;
    const char *at = qp_find(buf, len, "video stats: ", 13);
    return at && memchr(at, '\n', len - (size_t)(at - buf));
}

static bool parse_stats(const char *buf, size_t len, struct stats *st)
{
    if (!stats_done(buf, len, NULL)) return false;
    const char *at = qp_find(buf, len, "video stats: ", 13);
    return sscanf(at,
                  "video stats: decoded %u presented %u dropped %u av-p99 %u ms av-max %u ms "
                  "decode-avg %u us decode-max %u us audio-starved %u",
                  &st->decoded, &st->presented, &st->dropped, &st->p99, &st->max, &st->dec_avg,
                  &st->dec_max, &st->starved) == 8;
}

struct echo_wait {
    char needle[48];
    size_t needle_len;
    unsigned want; /* occurrences of the needle in the buffer */
};

static unsigned count(const char *buf, size_t len, const char *needle, size_t needle_len)
{
    unsigned n = 0;
    const char *at = buf;
    while ((at = qp_find(at, len - (size_t)(at - buf), needle, needle_len))) {
        n++;
        at += needle_len;
    }
    return n;
}

static bool echoed(const char *buf, size_t len, void *ctx)
{
    const struct echo_wait *w = ctx;
    return count(buf, len, w->needle, w->needle_len) >= w->want || stats_done(buf, len, NULL);
}

int main(void)
{
    char dir[] = "/tmp/media-hol-probe-XXXXXX";
    if (!mkdtemp(dir)) qp_fail(WHO ": mkdtemp: %s", strerror(errno));
    char wav[sizeof dir + 16], audiodev[sizeof dir + 128];
    snprintf(wav, sizeof wav, "%s/out.wav", dir);
    snprintf(audiodev, sizeof audiodev,
             "wav,id=audio0,path=%s,out.frequency=48000,out.channels=2,out.format=s16", wav);
    const char *extra[] = {"-audiodev", audiodev, "-device", "virtio-sound-pci,audiodev=audio0,vectors=5", NULL};
    struct qp_options opt = {.extra_args = extra};
    struct qp_guest *g = qp_start("assembly-agent-media-hol", &opt);
    struct qp_serial *ser = qp_serial(g, false);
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

    static const char *const files[3] = {"photo.jpg", "photo.webp", "anim.gif"};
    unsigned opens = 0, seen[3] = {0, 0, 0};
    double next = start;
    for (unsigned k = 0;; k++) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        if (stats_done(b, len, NULL)) break;
        if (qp_now() - start > PLAY_S)
            qp_fail(WHO ": no video stats %.0f s after the play command; guest: %s", PLAY_S,
                    qp_tail(b, len, 1200));
        double now = qp_now();
        if (now < next) qp_drain(ser, next - now); /* keep reading: a full socket stalls the UART */
        next += PERIOD_S;
        unsigned f = k % 3;
        struct echo_wait w;
        w.needle_len = (size_t)snprintf(w.needle, sizeof w.needle, "![image](/%s)\n", files[f]);
        w.want = ++seen[f];
        char cmd[48];
        snprintf(cmd, sizeof cmd, "open /%s\n", files[f]);
        qp_send_str(ser, cmd);
        if (!qp_wait_for(ser, 5.0, echoed, &w)) {
            b = qp_buf(ser, &len);
            qp_fail(WHO ": open /%s not echoed within 5 s; guest: %s", files[f], qp_tail(b, len, 1200));
        }
        b = qp_buf(ser, &len);
        if (count(b, len, w.needle, w.needle_len) >= w.want) opens++;
    }
    double took = qp_now() - start;
    size_t len;
    const char *b = qp_buf(ser, &len);
    struct stats st;
    if (!parse_stats(b, len, &st)) qp_fail(WHO ": malformed stats line: %s", qp_tail(b, len, 600));
    const char *line = qp_find(b, len, "video stats: ", 13);
    printf(WHO ": guest: %.*s", (int)((const char *)memchr(line, '\n', len - (size_t)(line - b)) - line + 1), line);
    qp_stop(g);
    unlink(wav);
    rmdir(dir);

    printf(WHO ": playback took %.2f s with %u image opens; presented %u/%d dropped %u audio-starved %u "
           "decode-avg %u us decode-max %u us\n",
           took, opens, st.presented, FRAMES, st.dropped, st.starved, st.dec_avg, st.dec_max);
    int fail = 0;
    if (st.presented < MIN_PRESENTED) printf(WHO ": FAIL presented %u < %d\n", st.presented, MIN_PRESENTED), fail = 1;
    if (st.starved) printf(WHO ": FAIL %u audio underrun periods\n", st.starved), fail = 1;
    if (opens < MIN_OPENS) printf(WHO ": FAIL only %u image opens during playback, need %d\n", opens, MIN_OPENS), fail = 1;
    if (fail) return 1;
    puts(WHO ": PASS");
    return 0;
}
