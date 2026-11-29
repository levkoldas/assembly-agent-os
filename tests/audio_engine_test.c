/* Host tests for runtime/audio.asm, the playback engine, against a fake
 * virtio-sound transmit queue (snd_play_* below) with the real dsp_audio
 * mixer and resampler.  The fake device keeps the published periods in
 * order; device_play completes the oldest ones and appends their S16 PCM to
 * the "heard" stream, which is compared with values computed here from the
 * documented conversion (float x -> round-to-nearest(x * 32767), saturating)
 * and the documented gain ramp, pause fade and resampler behaviour.
 *
 * Covered: silence at start, exact stereo frames across the ring wrap and
 * its mirror, played position and pending counts, gain ramps, pause fade
 * without losing frames, two-source mixing, close/reopen of the same SOURCE
 * memory (no stale credit), 24 kHz mono resampling, the clock (S_OK and
 * latency), device-reset and lifecycle recovery, the capture request
 * mailbox (answered, gate closed, owner timeout with withdrawal) and
 * argument validation. */
#define _GNU_SOURCE
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PERIOD 256
#define RING 65536
#define SOURCE_BYTES (1024 * 1024) /* >= AUDIO_SOURCE_SIZE (596 KiB) */
#define S_OK 0x8000
#define PI 3.14159265358979323846

/* runtime/audio.asm */
extern void audio_start(void *wait);
extern void audio_service(void);
extern void audio_quiesce(void);
extern void audio_resume(void);
extern int audio_source_open(void *src, uint32_t channels, uint32_t rate);
extern uint32_t audio_source_write(uint32_t id, const float *frames, uint32_t count);
extern void audio_source_gain(uint32_t id, float gain);
extern void audio_source_pause(uint32_t id, uint32_t pause);
extern void audio_source_close(uint32_t id);
extern uint64_t audio_source_position(uint32_t id);
extern uint64_t audio_source_pending(uint32_t id);
extern uint64_t audio_now_frames(void);
extern uint32_t audio_capture_open(void);
extern uint32_t audio_capture_stop(void);

/* ------------------------------------------------------------------ */
/* Fake device and runtime                                             */

static int16_t pcm[3][PERIOD * 2] __attribute__((aligned(16)));
static int fifo[8], nfifo;
static int done_q[8], ndone;
static uint32_t resets, opens, closes, open_fail;
static uint32_t next_status = S_OK, next_latency = 512;
static uint32_t cap_opens, cap_stops, cap_drains, cap_flushes, cap_open_result;
static uint32_t gate_closed, park_timeout, owner_wakes;
static uint64_t now_ns;
static unsigned char owner_wait[64];

static int16_t *heard;
static size_t nheard, heard_cap; /* frames */

void *snd_play_buffer(uint32_t p) { return pcm[p]; }
void snd_play_publish(uint32_t p)
{
    for (int i = 0; i < nfifo; i++)
        if (fifo[i] == (int)p) { printf("period %u published twice\n", p); exit(90); }
    fifo[nfifo++] = (int)p;
}
int snd_play_take(uint32_t *rec)
{
    if (!ndone) return -1;
    int p = done_q[0];
    memmove(done_q, done_q + 1, (size_t)--ndone * sizeof *done_q);
    rec[0] = next_status;
    rec[1] = next_latency;
    return p;
}
int snd_play_open(void) { opens++; return open_fail ? -1 : 0; }
void snd_play_close(void)
{
    closes++;
    for (int i = 0; i < nfifo; i++) done_q[ndone++] = fifo[i]; /* returned unplayed */
    nfifo = 0;
    while (ndone) { uint32_t r[2]; snd_play_take(r); }        /* settled by the driver */
}
uint32_t snd_reset_count(void) { return resets; }
uint32_t snd_capture_open(void) { cap_opens++; return cap_open_result; }
uint32_t snd_capture_stop(void) { cap_stops++; return 0; }
void snd_capture_drain(void) { cap_drains++; }
void snd_capture_flush(void) { cap_flushes++; }
void wait_prepare(void *w) { (void)w; }
/* The only park in the engine is the capture client's: emulate the owner
 * task answering it (or not, for the timeout case). */
long wait_park(void *w, uint64_t deadline)
{
    (void)w, (void)deadline;
    if (park_timeout) return 1; /* WAIT_ETIMEDOUT */
    audio_service();
    return 0;
}
void wait_complete(void *w, uint64_t r)
{
    (void)r;
    if (w == owner_wait) owner_wakes++;
}
uint64_t time_now_ns(void) { return now_ns += 1000; }
uint32_t life_gate(void) { return gate_closed; }
void *sched_current(void) { return NULL; }
void sched_yield(void) {}

/* Complete the n oldest published periods: the device "plays" them. */
static void device_play(int n)
{
    while (n-- && nfifo) {
        int p = fifo[0];
        memmove(fifo, fifo + 1, (size_t)--nfifo * sizeof *fifo);
        if (nheard + PERIOD > heard_cap) {
            heard_cap = heard_cap ? 2 * heard_cap : 65536;
            heard = realloc(heard, heard_cap * 4);
        }
        memcpy(heard + 2 * nheard, pcm[p], PERIOD * 4);
        nheard += PERIOD;
        done_q[ndone++] = p;
    }
}

/* One period: the device plays the oldest, the engine refills it. */
static void run(int n)
{
    while (n--) {
        device_play(1);
        audio_service();
    }
}

static int16_t s16(float x)
{
    float v = x * 32767.0f;
    long r = lrintf(v);
    return (int16_t)(r > 32767 ? 32767 : r < -32768 ? -32768 : r);
}

static int fail(int id, const char *what)
{
    printf("audio_engine_test: %d %s\n", id, what);
    return id;
}

static void *source_mem(void) { return aligned_alloc(4096, SOURCE_BYTES); }

/* ------------------------------------------------------------------ */

static float sig(uint64_t n) { return (float)((int)(n % 997) - 498) / 1000.0f; }

static int test_stream(void)
{
    audio_start(owner_wait);
    if (opens != 1 || nfifo != 3) return fail(1, "start publishes three periods");
    device_play(3);
    for (size_t i = 0; i < nheard * 2; i++) if (heard[i]) return fail(1, "start is silent");
    audio_service();
    if (nfifo != 3) return fail(1, "refill");
    nheard = 0;

    /* 2: 80000 frames through a 65536-frame ring: exact samples across the
     * wrap and the mirror, then position == written and nothing pending. */
    void *a = source_mem();
    int id = audio_source_open(a, 2, 48000);
    if (id < 0) return fail(2, "open");
    const uint64_t total = 80000;
    float chunk[2 * 1000];
    uint64_t written = 0;
    size_t start = nheard + 3 * PERIOD; /* three silent periods are in flight */
    while (written < total) {
        uint32_t n = total - written < 1000 ? (uint32_t)(total - written) : 1000;
        for (uint32_t i = 0; i < n; i++) {
            chunk[2 * i] = sig(written + i);
            chunk[2 * i + 1] = -sig(written + i) / 2;
        }
        uint32_t got = audio_source_write((uint32_t)id, chunk, n);
        written += got;
        if (got < n) run(1);
    }
    for (int i = 0; i < 400 && audio_source_pending((uint32_t)id); i++) run(1);
    if (audio_source_pending((uint32_t)id) != 0) return fail(2, "pending after playback");
    if (audio_source_position((uint32_t)id) != total) return fail(2, "position");
    for (uint64_t n = 0; n < total; n++) {
        if (heard[2 * (start + n)] != s16(sig(n)) || heard[2 * (start + n) + 1] != s16(-sig(n) / 2))
            return fail(2, "sample");
    }
    for (size_t f = start + total; f < nheard; f++)
        if (heard[2 * f] || heard[2 * f + 1]) return fail(2, "silence after the end");

    /* 3: gain 1 -> 0.25 ramps over 256 frames: 255 intermediate values. */
    size_t from = nheard;
    float half[2 * 512];
    for (int i = 0; i < 1024; i++) half[i] = 0.5f;
    uint64_t gw = 0;
    while (gw < 512 * 8) gw += audio_source_write((uint32_t)id, half, 512);
    run(4);
    audio_source_gain((uint32_t)id, 0.25f);
    for (int i = 0; i < 40 && audio_source_pending((uint32_t)id); i++) run(1);
    int mid = 0, high = 0, low = 0;
    for (size_t f = from; f < nheard; f++) {
        int16_t v = heard[2 * f];
        if (v == s16(0.5f)) high++;
        else if (v == s16(0.125f)) low++;
        else if (v > s16(0.125f) && v < s16(0.5f)) mid++;
        else if (v) return fail(3, "unexpected value");
        if (heard[2 * f + 1] != v) return fail(3, "channels differ");
    }
    if (mid != 255 || high + mid + low != 512 * 8) return fail(3, "ramp");
    audio_source_gain((uint32_t)id, 1.0f); /* ramps back while 1024 frames play */
    for (gw = 0; gw < 1024;) gw += audio_source_write((uint32_t)id, half, 512);
    for (int i = 0; i < 40 && audio_source_pending((uint32_t)id); i++) run(1);

    /* 4: pause fades out over exactly 128 frames, consumes nothing while
     * paused, fades back in, and every written frame is played. */
    from = nheard;
    uint64_t base = audio_source_position((uint32_t)id), pw = 0;
    while (pw < 512 * 20) pw += audio_source_write((uint32_t)id, half, 512);
    run(6);
    audio_source_pause((uint32_t)id, 1);
    run(6);
    uint64_t held = audio_source_pending((uint32_t)id);
    size_t paused_at = nheard;
    run(5);
    if (audio_source_pending((uint32_t)id) != held) return fail(4, "consumed while paused");
    for (size_t f = paused_at; f < nheard; f++) if (heard[2 * f]) return fail(4, "sound while paused");
    audio_source_pause((uint32_t)id, 0);
    for (int i = 0; i < 80 && audio_source_pending((uint32_t)id); i++) run(1);
    if (audio_source_position((uint32_t)id) != base + pw) return fail(4, "frames lost across pause");
    int fade = 0;
    for (size_t f = from; f < nheard; f++)
        if (heard[2 * f] && heard[2 * f] != s16(0.5f)) fade++;
    if (fade != 127 + 127) return fail(4, "fade lengths"); /* both ramps start or end at 0 */

    /* 5: a second source is summed with the first. */
    void *b = source_mem();
    int id2 = audio_source_open(b, 2, 48000);
    if (id2 < 0 || id2 == id) return fail(5, "second open");
    float q[2 * 256], e[2 * 256];
    for (int i = 0; i < 512; i++) q[i] = 0.25f, e[i] = 0.125f;
    from = nheard + 3 * PERIOD;
    audio_source_write((uint32_t)id, q, 256);
    audio_source_write((uint32_t)id2, e, 256);
    run(6);
    for (size_t f = from; f < from + 256; f++)
        if (heard[2 * f] != s16(0.375f)) return fail(5, "mix sum");

    /* 6: close with frames in flight, reopen the same memory: the new
     * source gets no credit for the old one's periods. */
    audio_source_write((uint32_t)id2, e, 256);
    run(1); /* its frames are now in a published period */
    audio_source_close((uint32_t)id2);
    int id3 = audio_source_open(b, 2, 48000);
    if (id3 < 0) return fail(6, "reopen");
    run(4);
    if (audio_source_position((uint32_t)id3) != 0) return fail(6, "stale credit");
    audio_source_close((uint32_t)id3);

    /* 7: clock = S_OK frames - latency; other statuses do not count. */
    uint64_t c0 = audio_now_frames() + next_latency / 4;
    run(4);
    if (audio_now_frames() != c0 + 4 * PERIOD - 128) return fail(7, "clock");
    next_status = 0x8001; /* VIRTIO_SND_S_BAD_MSG */
    run(2);
    next_status = S_OK;
    if (audio_now_frames() != c0 + 4 * PERIOD - 128) return fail(7, "bad status counted");

    /* 8: a device reset unpublishes everything; the engine reopens the
     * stream, credits the lost periods and republishes three. */
    audio_source_write((uint32_t)id, q, 256);
    run(1);
    uint32_t o = opens;
    resets++;
    nfifo = 0;
    audio_service();
    if (opens != o + 1 || nfifo != 3) return fail(8, "reset recovery");
    if (audio_source_pending((uint32_t)id) != 0) return fail(8, "lost periods credited");

    /* 9: lifecycle: quiesce closes the stream and takes the periods back;
     * resume reopens it with three periods. */
    uint32_t c = closes;
    audio_quiesce();
    if (closes != c + 1 || nfifo != 0) return fail(9, "quiesce");
    audio_resume();
    if (opens != o + 2 || nfifo != 3) return fail(9, "resume");

    audio_source_close((uint32_t)id);
    free(a);
    free(b);
    return 0;
}

static int test_resample(void)
{
    /* 10: 24 kHz mono 1 kHz sine at 0.5 -> 48 kHz: exactly twice the
     * frames (primed and end-padded resampler), amplitude and frequency kept,
     * and the first output frame is input frame 0 (zero phase). */
    void *a = source_mem();
    int id = audio_source_open(a, 1, 24000);
    if (id < 0) return fail(10, "open");
    enum { IN = 24000 };
    static float in[IN];
    for (int i = 0; i < IN; i++) in[i] = (float)(0.5 * sin(2 * PI * 1000.0 * i / 24000.0));
    size_t from = nheard + 3 * PERIOD;
    uint32_t at = 0;
    for (int guard = 0; at < IN && guard < 10000; guard++) {
        uint32_t got = audio_source_write((uint32_t)id, in + at, IN - at);
        at += got;
        if (at < IN) run(1);
    }
    for (int i = 0; i < 400; i++) {
        audio_source_write((uint32_t)id, NULL, 0); /* end of input */
        if (!audio_source_pending((uint32_t)id)) break;
        run(1);
    }
    uint64_t out = audio_source_position((uint32_t)id);
    if (out < 2 * IN - 1 || out > 2 * IN) return fail(10, "frame count");
    int peak = 0, cross = 0;
    for (size_t f = from + 400; f < from + out - 400; f++) {
        int v = heard[2 * f];
        if (abs(v) > peak) peak = abs(v);
        if (heard[2 * f + 1] != v) return fail(10, "mono to stereo");
        if (heard[2 * (f - 1)] < 0 && v >= 0) cross++;
    }
    for (size_t k = 64; k < 2000; k++) {
        double want = 0.5 * sin(2 * PI * 1000.0 * (double)k / 48000.0);
        if (fabs(heard[2 * (from + k)] / 32767.0 - want) > 0.005) return fail(10, "phase");
    }
    double secs = (double)(out - 800) / 48000.0;
    if (peak < s16(0.49f) || peak > s16(0.51f)) return fail(10, "amplitude");
    if (fabs(cross / secs - 1000.0) > 3.0) return fail(10, "frequency");
    audio_source_close((uint32_t)id);
    free(a);
    return 0;
}

static int test_capture(void)
{
    /* 11: the client's request is answered by the owner. */
    uint32_t w = owner_wakes;
    if (audio_capture_open() != 0 || cap_opens != 1 || cap_flushes != 1 || owner_wakes != w + 1)
        return fail(11, "open answered");
    uint32_t d = cap_drains;
    run(1);
    if (cap_drains != d + 1) return fail(11, "capture drained while open");
    /* Quiesce stops capture; resume reopens it. */
    audio_quiesce();
    audio_resume();
    if (cap_stops != 1 || cap_opens != 2) return fail(11, "capture across the gate");
    if (audio_capture_stop() != 0 || cap_stops != 2) return fail(11, "stop answered");
    d = cap_drains;
    run(1);
    if (cap_drains != d) return fail(11, "drained after stop");

    /* 12: refused while the gate is closed, without waking the owner. */
    gate_closed = 1;
    w = owner_wakes;
    if (audio_capture_open() != 1 || owner_wakes != w) return fail(12, "gate closed");
    gate_closed = 0;

    /* 13: the owner never answers: the request is withdrawn, not left for
     * the owner to perform later. */
    park_timeout = 1;
    if (audio_capture_open() != 1) return fail(13, "timeout result");
    park_timeout = 0;
    uint32_t o = cap_opens;
    run(1);
    if (cap_opens != o) return fail(13, "withdrawn request performed");
    /* The device refusing is reported. */
    cap_open_result = 1;
    if (audio_capture_open() != 1) return fail(13, "device refusal");
    cap_open_result = 0;
    return 0;
}

static int test_arguments(void)
{
    /* 14: argument validation and the slot limit. */
    char *m = source_mem();
    if (audio_source_open(m + 8, 2, 48000) != -1) return fail(14, "unaligned");
    if (audio_source_open(NULL, 2, 48000) != -1) return fail(14, "null");
    if (audio_source_open(m, 0, 48000) != -1 || audio_source_open(m, 3, 48000) != -1)
        return fail(14, "channels");
    if (audio_source_open(m, 2, 7999) != -1 || audio_source_open(m, 2, 192001) != -1)
        return fail(14, "rate");
    free(m);
    void *mem[17];
    int ids[17];
    for (int i = 0; i < 16; i++) {
        mem[i] = source_mem();
        ids[i] = audio_source_open(mem[i], 2, 48000);
        if (ids[i] < 0) return fail(14, "sixteen sources");
    }
    mem[16] = source_mem();
    if (audio_source_open(mem[16], 2, 48000) != -1) return fail(14, "seventeenth source");
    for (int i = 0; i < 16; i++) audio_source_close((uint32_t)ids[i]);
    for (int i = 0; i < 17; i++) free(mem[i]);
    if (audio_source_write(16, NULL, 0) != 0 || audio_source_pending(99) != 0) return fail(14, "bad id");
    return 0;
}

int main(void)
{
    int r = test_stream();
    if (!r) r = test_resample();
    if (!r) r = test_capture();
    if (!r) r = test_arguments();
    if (r) return r;
    puts("audio_engine_test: passed");
    return 0;
}
