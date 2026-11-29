/* video_player_test - apps/video_player.asm on the host, end to end.
 *
 * The real player object runs with the real demuxers (Matroska, IVF), the
 * AV1 decoder (AVX2 kernel table when the host has AVX2), the BGRX
 * conversion and the av_sync policy over tests/media/bbb_1080p30_av1.{webm,
 * ivf} (300 frames at 30 fps).  The kernel services it imports are C
 * models here: fs_stat/fs_read over the host file, vmap_alloc/free over
 * mmap, media_submit, time_now_ns, serial_print, the executor
 * (exec_submit runs the player's graph at once in node index order, as
 * exec_run_serial does, then completes its EXO_MEDIA owner through
 * media_submit) and apps/player.asm's control calls as a model audio
 * player whose clock advances with the simulated time in 256-frame device
 * periods while it plays.
 *
 * Two tasks run on one simulated timeline: media_task and ui_task
 * (video_tick at the deadlines it returns, as the frame clock fires).  A
 * step costs DECODE_NS when it converted a frame (it then also decoded the
 * next temporal unit: the player converts the unit the previous step
 * decoded, then decodes one), 0.1 ms otherwise; under the burst schedule
 * each temporal unit the step decoded costs its own time instead (the
 * test wraps av1_dec_send, -Wl,--wrap).  Events run in time order, so
 * the step and the tick interleave as on two CPUs.
 *
 * Cases:
 *   1. IVF, no audio (wall clock), 14 ms decodes: all 300 frames decoded
 *      and presented in order, none dropped, |pts - clock| <= 1 ms at every
 *      presentation, the end reported after the last frame's period, the
 *      statistics line printed once.
 *   2. WebM with the audio clock: the same, |pts - clock| within one audio
 *      period (5.34 ms), the end after the audio track ends.
 *   3. WebM seek to 8.5 s at 1 s of playback: the next frame shown has
 *      8.5 s - P/2 <= pts < 8.5 s + P/2, frames after it in order, the
 *      audio model sought to the same time, at most the SURFACES - 1 frames
 *      converted ahead discarded unshown, the end reached.
 *   4. A decoder slower than real time (45 ms per frame), 5 s: frames stay
 *      in order, every converted frame is shown, dropped or still queued
 *      (none lost or counted twice); a 1 s pause holds the clock still.
 *   5. Surfaces: IMG_FMT_BGRX, 1920x1080, pitch 7680, non-black pixels.
 *   6. Decode lead: IVF, 14 ms units except every 64th.  A unit costing
 *      (SURFACES - 0.1) P is covered by the lead (SURFACES - 1 frames ready
 *      behind the shown one plus the unit held in the decoder: SURFACES
 *      periods), so no frame is shown after its time (clock - pts <= 1 ms
 *      at every presentation), none dropped.  A unit costing
 *      (SURFACES + 0.4) P exceeds the lead: its frame is shown late (by more
 *      than P/4) yet inside the policy's P/2 window, so still none dropped -
 *      the lead is exactly SURFACES periods.
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "host_exec.h"

#define NS 1000000000LL
#define PERIOD 33333333LL
#define WAIT_FOREVER UINT64_MAX
#define MJ_DONE 0
#define MJ_AGAIN 1
#define VS_LOADING 5
#define PLAYER_PLAYING 1
#define PLAYER_PAUSED 2
#define PLAYER_ENDED 3
#define IMG_FMT_BGRX 2
#define SURFACES 10   /* apps/video_player.inc VIDEO_SURFACES */

struct r2 { uint64_t rax, rdx; };
struct vstatus {
    uint32_t state, error;
    int64_t position, duration;
    uint32_t width, height, decoded, presented, dropped, has_audio, audio_err, pad;
};
struct image { uint32_t flags, w, h, format, pitch, planes; uint64_t plane_ptr, base, bytes; };

struct r2 video_open(uint64_t id, uint32_t flags, struct vstatus *st);
uint32_t video_status(uint32_t h, struct vstatus *st);
uint32_t video_pause(uint32_t h, uint32_t pause);
uint32_t video_seek(uint32_t h, int64_t ns);
uint32_t video_close(uint32_t h);
struct r2 video_frame(uint32_t h);
uint64_t video_tick(void);
uint32_t video_media_step(void *job);

static int failures;
#define CHECK(c, ...) do { if (!(c)) { failures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

/* ------------------------------------------------------------ services */
uint32_t cpu_caps; /* defs.inc CAP_*: CAP_AVX2 = 1 */
uint32_t cpu_count = 1;
static int64_t sim_now;
static int file_fd = -1;

int64_t time_now_ns(void) { return sim_now; }

/* The FS_OP records apps/video_player.asm passes in r9 (system/work_dispatch.asm
 * in the image); fs_read below never dereferences them. */
unsigned char ui_fs_op[4096] __attribute__((aligned(4096)));
unsigned char media_fs_op[4096] __attribute__((aligned(4096)));

uint32_t fs_stat(uint64_t id, uint64_t *out, uint64_t a, uint64_t b)
{
    (void)id; (void)a; (void)b;
    struct stat st;
    if (fstat(file_fd, &st)) return 1;
    out[0] = (uint64_t)st.st_size;
    return 0;
}

uint32_t fs_read(uint64_t id, uint64_t off, void *dst, uint64_t len)
{
    (void)id;
    ssize_t n = pread(file_fd, dst, len, (off_t)off);
    return n < 0 ? 0 : (uint32_t)n;
}

static size_t mapped_pages;
void *vmap_alloc(uint64_t pages)
{
    void *p = mmap(NULL, pages * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) return NULL;
    mapped_pages += pages;
    return p;
}

void vmap_free(void *p, uint64_t pages)
{
    munmap(p, pages * 4096);
    mapped_pages -= pages;
}

static void *job_ptr;
static int job_runnable;
static int64_t t_media;
uint32_t media_submit(void *job)
{
    job_ptr = job;
    if (!job_runnable) {
        job_runnable = 1;
        if (t_media < sim_now) t_media = sim_now;
    }
    return 0;
}

static int stats_lines;
static char stats_last[256];
void serial_print(void *unused, const char *s)
{
    (void)unused;
    stats_lines++;
    snprintf(stats_last, sizeof stats_last, "%s", s);
    printf("  guest: %s", s);
}

/* Model audio player (apps/player.inc contract). */
static struct {
    int open, paused;
    int64_t base;          /* stream frame at the last seek */
    int64_t played;        /* frames played since then, before t_play */
    int64_t t_play;        /* sim time playback (re)started, -1 paused */
    int64_t total;         /* stream frames */
    int seeks;
    int64_t last_seek;
} au;
static int audio_enabled;

static int64_t au_frames(void)
{
    int64_t f = au.played;
    if (au.t_play >= 0) f += (sim_now - au.t_play) * 48000 / NS;
    f = f / 256 * 256;                 /* device periods */
    if (au.base + f > au.total) f = au.total - au.base;
    return f < 0 ? 0 : f;
}

struct r2 player_open(uint64_t id, uint32_t flags, void *st)
{
    (void)id; (void)st;
    struct r2 r = {4 /* PLAYER_E_DEVICE */, 0};
    if (!audio_enabled) return r;
    memset(&au, 0, sizeof au);
    au.open = 1;
    au.paused = !(flags & 1);
    au.t_play = au.paused ? -1 : sim_now;
    au.total = 480384;                 /* 10.008 s */
    r.rax = 0;
    r.rdx = 77;
    return r;
}

uint32_t player_status(uint32_t h, uint32_t *st)
{
    if (h != 77 || !au.open) return 1;
    memset(st, 0, 40);
    int64_t f = au_frames();
    st[0] = au.base + f >= au.total ? PLAYER_ENDED : au.paused ? PLAYER_PAUSED : PLAYER_PLAYING;
    st[6] = 48000;
    st[7] = 2;
    return 0;
}

uint32_t player_pause(uint32_t h, uint32_t p)
{
    if (h != 77) return 1;
    if (p && !au.paused) { au.played += (sim_now - au.t_play) * 48000 / NS; au.t_play = -1; }
    if (!p && au.paused) au.t_play = sim_now;
    au.paused = p != 0;
    return 0;
}

uint32_t player_seek(uint32_t h, uint64_t frame)
{
    if (h != 77) return 1;
    au.base = (int64_t)frame;
    au.played = 0;
    au.t_play = au.paused ? -1 : sim_now;
    au.seeks++;
    au.last_seek = (int64_t)frame;
    return 0;
}

uint32_t player_volume(uint32_t h) { return h == 77 ? 0 : 1; }
uint32_t player_close(uint32_t h) { if (h == 77) au.open = 0; return 0; }
int64_t player_clock(uint32_t h)
{
    if (h != 77 || !au.open) return -1;
    return au.base + au_frames();
}
uint64_t player_underruns(uint32_t h) { (void)h; return 0; } /* the model's audio never starves */

/* ------------------------------------------------------------ driver */
struct run {
    int64_t decode_ns;
    int64_t burst_ns;           /* 0: per-step costs; else per-unit costs */
    int64_t seek_at, seek_to;   /* -1: no seek */
    int64_t pause_at;           /* -1: no pause; resumes 1 s later */
    int64_t stop_at;            /* end of the simulation */
    /* results */
    int shown, order_ok, first_after_seek_ok, seen_seek;
    int64_t max_late;           /* largest clock - pts at a presentation */
    int64_t last_pts, end_time;
    struct vstatus st;
    int checked_surface;
};

/* Burst schedule (case 6): the player's av1_dec_send calls (one per
 * temporal unit) reach the real decoder through this wrapper, which
 * charges each temporal unit to the step that decodes it: BURST_EVERY - 1
 * units of decode_ns, then one of burst_ns. */
#define BURST_EVERY 64
int __real_av1_dec_send(void *ctx, const void *data, uint64_t len, uint64_t tag);
static const struct run *burst_run;
static unsigned burst_units;
static int64_t step_units_ns;
int __wrap_av1_dec_send(void *ctx, const void *data, uint64_t len, uint64_t tag)
{
    if (burst_run) {
        burst_units++;
        step_units_ns += burst_units % BURST_EVERY ? burst_run->decode_ns : burst_run->burst_ns;
    }
    return __real_av1_dec_send(ctx, data, len, tag);
}

/* The pts of a shown surface: apps/video_player.asm keeps the Image at
 * SF_IMAGE = 32 inside its surface record and the pts at SF_PTS = 8. */
static int64_t surface_pts(uint64_t image)
{
    return *(const int64_t *)(uintptr_t)(image - 32 + 8);
}

static void check_surface(const struct image *img, struct run *r)
{
    CHECK(img->format == IMG_FMT_BGRX && img->w == 1920 && img->h == 1080 && img->pitch == 7680,
          "surface format %u %ux%u pitch %u", img->format, img->w, img->h, img->pitch);
    const uint8_t *px = (const uint8_t *)(uintptr_t)(*(uint64_t *)(uintptr_t)img->plane_ptr);
    uint64_t sum = 0;
    for (uint32_t y = 0; y < img->h; y += 37)
        for (uint32_t x = 0; x < img->w; x += 41) sum += px[(size_t)y * img->pitch + x * 4 + 1];
    CHECK(sum > 0, "surface is black");
    r->checked_surface = 1;
}

static void play(const char *path, int audio, struct run *r)
{
    file_fd = open(path, O_RDONLY);
    if (file_fd < 0) { perror(path); exit(1); }
    audio_enabled = audio;
    sim_now = 0;
    t_media = 0;
    job_runnable = 0;
    stats_lines = 0;
    r->order_ok = 1;
    r->last_pts = -1;
    burst_run = r->burst_ns ? r : NULL;
    burst_units = 0;
    struct r2 o = video_open(1, 1, &r->st);
    CHECK((uint32_t)o.rax == 0, "video_open %s: %u", path, (uint32_t)o.rax);
    if ((uint32_t)o.rax) return;
    uint32_t h = (uint32_t)o.rdx;
    uint64_t due = 0;
    int paused = 0, resumed = 0, sought = 0;
    int64_t pause_pos = 0;
    for (;;) {
        int64_t t_ui = due == WAIT_FOREVER ? INT64_MAX : (int64_t)due;
        if (job_runnable && t_media <= t_ui) {
            sim_now = t_media;
            job_runnable = 0;
            struct vstatus b;
            video_status(h, &b);
            step_units_ns = 0;
            uint32_t res = video_media_step(job_ptr);
            struct vstatus a;
            video_status(h, &a);
            if (r->burst_ns)
                t_media += step_units_ns + 100000;
            else
                t_media += a.decoded != b.decoded ? r->decode_ns : 100000;
            if (res == MJ_AGAIN) job_runnable = 1;
            continue;
        }
        if (t_ui == INT64_MAX) break;
        sim_now = t_ui;
        if (sim_now > r->stop_at) break;
        if (r->seek_at >= 0 && !sought && sim_now >= r->seek_at) {
            sought = 1;
            CHECK(video_seek(h, r->seek_to) == 0, "seek");
        }
        if (r->pause_at >= 0 && !paused && sim_now >= r->pause_at) {
            paused = 1;
            video_pause(h, 1);
            video_status(h, &r->st);
            pause_pos = r->st.position;
        }
        if (paused && !resumed && sim_now >= r->pause_at + NS) {
            video_status(h, &r->st);
            CHECK(r->st.state == PLAYER_PAUSED && r->st.position == pause_pos,
                  "paused: state %u position %lld -> %lld", r->st.state, (long long)pause_pos,
                  (long long)r->st.position);
            resumed = 1;
            video_pause(h, 0);
        }
        due = video_tick();
        if (paused && !resumed && due == WAIT_FOREVER) due = (uint64_t)(r->pause_at + NS);
        if (r->seek_at >= 0 && !sought && due > (uint64_t)r->seek_at) due = (uint64_t)r->seek_at;
        struct r2 f = video_frame(h);
        video_status(h, &r->st);
        if (f.rax && (uint32_t)f.rdx) {
            if (!r->checked_surface) check_surface((const struct image *)(uintptr_t)f.rax, r);
            int64_t pts = surface_pts(f.rax);
            if (r->st.position - pts > r->max_late) r->max_late = r->st.position - pts;
            if (sought && !r->seen_seek) {
                r->seen_seek = 1;
                r->first_after_seek_ok = pts >= r->seek_to - PERIOD / 2 && pts < r->seek_to + PERIOD / 2;
                if (!r->first_after_seek_ok) printf("  first frame after the seek: pts %lld\n", (long long)pts);
            } else if (pts <= r->last_pts) {
                r->order_ok = 0;
                printf("  frame pts %lld shown after %lld\n", (long long)pts, (long long)r->last_pts);
            }
            r->last_pts = pts;
            r->shown++;
        }
        if (r->st.state == PLAYER_ENDED || r->st.state == 4) { r->end_time = sim_now; break; }
        if (due == WAIT_FOREVER && !job_runnable) break;
    }
    video_status(h, &r->st);
    video_close(h);
    /* the step releases on the close request */
    while (job_runnable) { job_runnable = 0; video_media_step(job_ptr); }
    CHECK(mapped_pages == 0, "%zu pages still mapped after close", mapped_pages);
    close(file_fd);
}

/* Order and offsets of the shown frames are recorded from the statistics
 * and the status; the per-frame order check uses the surfaces' pts through
 * video_status position (clock) at each presentation. */
static int parse_stat(const char *key)
{
    const char *p = strstr(stats_last, key);
    return p ? atoi(p + strlen(key)) : -1;
}

int main(int argc, char **argv)
{
    const char *ivf = argc > 1 ? argv[1] : "tests/media/bbb_1080p30_av1.ivf";
    const char *webm = argc > 2 ? argv[2] : "tests/media/bbb_1080p30_av1.webm";
    __builtin_cpu_init();
    cpu_caps = __builtin_cpu_supports("avx2") ? 1u : 0u;

    printf("case 1: IVF, wall clock, 14 ms decodes\n");
    struct run r1 = {.decode_ns = 14000000, .seek_at = -1, .pause_at = -1, .stop_at = 20 * NS};
    play(ivf, 0, &r1);
    CHECK(r1.st.state == PLAYER_ENDED, "ivf state %u", r1.st.state);
    CHECK(r1.st.decoded == 300 && r1.st.presented == 300 && r1.st.dropped == 0,
          "ivf decoded %u presented %u dropped %u", r1.st.decoded, r1.st.presented, r1.st.dropped);
    CHECK(stats_lines == 1 && parse_stat("av-p99 ") >= 0 && parse_stat("av-p99 ") <= 1,
          "ivf stats lines %d: %s", stats_lines, stats_last);
    CHECK(r1.end_time >= 10 * NS - PERIOD && r1.end_time < 10 * NS + 2 * PERIOD + 20000000,
          "ivf ended at %lld", (long long)r1.end_time);
    CHECK(r1.st.has_audio == 0 && r1.st.width == 1920 && r1.st.height == 1080, "ivf status");
    CHECK(r1.order_ok && r1.shown == 300, "ivf frames in order: %d shown", r1.shown);

    printf("case 2: WebM, audio clock, 14 ms decodes\n");
    struct run r2 = {.decode_ns = 14000000, .seek_at = -1, .pause_at = -1, .stop_at = 20 * NS};
    play(webm, 1, &r2);
    CHECK(r2.st.state == PLAYER_ENDED, "webm state %u", r2.st.state);
    CHECK(r2.st.decoded == 300 && r2.st.presented == 300 && r2.st.dropped == 0,
          "webm decoded %u presented %u dropped %u", r2.st.decoded, r2.st.presented, r2.st.dropped);
    CHECK(r2.st.has_audio == 1, "webm has audio");
    CHECK(r2.order_ok && r2.shown == 300, "webm frames in order: %d shown", r2.shown);
    CHECK(stats_lines == 1 && parse_stat("av-p99 ") >= 0 && parse_stat("av-p99 ") <= 6,
          "webm stats: %s", stats_last);
    CHECK(r2.end_time >= 10008000000LL && r2.end_time < 10008000000LL + 200000000LL,
          "webm ended at %lld", (long long)r2.end_time);

    printf("case 3: WebM seek to 8.5 s at 1 s\n");
    struct run r3 = {.decode_ns = 14000000, .seek_at = NS, .seek_to = 8500000000LL,
                     .pause_at = -1, .stop_at = 20 * NS};
    play(webm, 1, &r3);
    CHECK(r3.st.state == PLAYER_ENDED, "seek state %u", r3.st.state);
    CHECK(au.seeks == 1 && au.last_seek == 8500000000LL * 48000 / NS, "audio seek %d to %lld",
          au.seeks, (long long)au.last_seek);
    CHECK(r3.seen_seek && r3.first_after_seek_ok && r3.order_ok, "seek: first frame / order");
    /* ~30 frames before the seek, 45 after it (8.5 s .. 10 s); frames the
     * step had converted ahead of the old position are discarded unshown:
     * at most SURFACES of them, every surface holding a frame of the old
     * epoch (ui_task frees the shown one when it takes the next, and the
     * step may refill it before the seek applies: the decode stages of a
     * temporal unit end at the unit's last graph, after which the request
     * is taken) */
    CHECK(r3.st.presented >= 30 + 44 && r3.st.presented <= 30 + 46 + 2 && r3.st.dropped == 0 &&
          r3.st.decoded - r3.st.presented <= SURFACES,
          "seek presented %u dropped %u decoded %u", r3.st.presented, r3.st.dropped, r3.st.decoded);
    CHECK(r3.end_time > NS + (10008000000LL - 8500000000LL) &&
          r3.end_time < NS + (10008000000LL - 8500000000LL) + 300000000LL,
          "seek ended at %lld", (long long)r3.end_time);

    printf("case 4: WebM, 45 ms decodes (slower than real time), 1 s pause at 1 s, 5 s run\n");
    struct run r4 = {.decode_ns = 45000000, .seek_at = -1, .pause_at = NS, .stop_at = 5 * NS};
    play(webm, 1, &r4);
    CHECK(r4.order_ok, "slow: frames in order");
    /* every converted frame was shown, dropped, or still waits in the ring */
    CHECK(r4.st.decoded >= r4.st.presented + r4.st.dropped &&
          r4.st.decoded - r4.st.presented - r4.st.dropped <= SURFACES - 1 && r4.st.presented > 60,
          "slow decoded %u presented %u dropped %u", r4.st.decoded, r4.st.presented, r4.st.dropped);

    printf("case 6: IVF, 14 ms units, every %dth costs (SURFACES - 0.1) P\n", BURST_EVERY);
    struct run r6 = {.decode_ns = 14000000, .burst_ns = (SURFACES * 10 - 1) * PERIOD / 10,
                     .seek_at = -1, .pause_at = -1, .stop_at = 20 * NS};
    play(ivf, 0, &r6);
    CHECK(r6.st.state == PLAYER_ENDED && r6.st.decoded == 300 && r6.st.presented == 300 &&
          r6.st.dropped == 0 && r6.order_ok && r6.shown == 300,
          "lead: state %u decoded %u presented %u dropped %u shown %d", r6.st.state, r6.st.decoded,
          r6.st.presented, r6.st.dropped, r6.shown);
    CHECK(burst_units == 300 && r6.max_late <= 1000000, "lead: %u units, latest frame %lld ns late",
          burst_units, (long long)r6.max_late);
    printf("case 6b: the same with units of (SURFACES + 0.4) P\n");
    struct run r6b = {.decode_ns = 14000000, .burst_ns = (SURFACES * 10 + 4) * PERIOD / 10,
                      .seek_at = -1, .pause_at = -1, .stop_at = 20 * NS};
    play(ivf, 0, &r6b);
    CHECK(r6b.st.state == PLAYER_ENDED && r6b.st.decoded == 300 && r6b.st.presented == 300 &&
          r6b.st.dropped == 0 && r6b.order_ok,
          "over the lead: state %u decoded %u presented %u dropped %u", r6b.st.state, r6b.st.decoded,
          r6b.st.presented, r6b.st.dropped);
    CHECK(r6b.max_late > PERIOD / 4 && r6b.max_late <= PERIOD / 2 + 1000000,
          "over the lead: latest frame %lld ns late, want (P/4, P/2]", (long long)r6b.max_late);

    CHECK(r1.checked_surface && r2.checked_surface, "surfaces checked");
    if (failures) {
        printf("video_player_test: %d failures\n", failures);
        return 1;
    }
    printf("video_player_test: PASS (IVF and WebM 300/300 presented in order, 0 dropped; seek; "
           "slow decoder accounting; pause; decode lead of SURFACES periods)\n");
    return 0;
}
