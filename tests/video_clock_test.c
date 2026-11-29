/* video_clock_test - the video presentation policy (lib/media/av_sync.asm).
 *
 * 1. avsync_pick against an independent C transcription of the rule in
 *    lib/media/av_sync.inc on 200000 random frame sets (pts spread around
 *    the clock, duplicates, n = 0..12, beyond the player's 10-surface ring,
 *    periods 1 ns .. 100 ms), comparing the chosen index and every action
 *    byte.
 * 2. Known answers at the exact boundaries (pts = c + P/2 and one ns
 *    beyond, late frames: the newest due one is shown) and the tie rule.
 * 3. avsync_next_due against its definition (now + clamp(pts - clock, 1, 2P);
 *    now + P/4 without a frame) on known answers and 200000 random inputs.
 * 4. Playback simulation: a 30 fps stream (P = 33333333 ns), the decoder
 *    keeping up to three frames ahead in a 4-surface ring, a clock lagging
 *    the wall time by up to one 256-frame audio period (5.33 ms), 200 runs
 *    at random start phases.  With ticks from avsync_next_due every frame
 *    is shown exactly once, in order, none dropped, |pts - clock| <= 5.33 ms
 *    at every presentation.  The same runs with a free-running tick every P
 *    must show drops (the defect the phase lock removes).  Then a decoder
 *    stall of 6 periods: frames overtaken by a newer due frame are dropped
 *    and counted, every other frame is shown in order.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { AVS_KEEP = 0, AVS_SHOW = 1, AVS_DROP = 2 };

int avsync_pick(const int64_t *pts, uint32_t n, int64_t clock, int64_t period, uint8_t *action);
int64_t avsync_next_due(int64_t pts, int64_t clock, int64_t now, int64_t period);

static int failures;
#define CHECK(c, ...) do { if (!(c)) { failures++; if (failures < 20) { printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } } while (0)

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint64_t next_u64(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}

static int ref_pick(const int64_t *pts, uint32_t n, int64_t c, int64_t p, uint8_t *act)
{
    int best = -1;
    for (uint32_t i = 0; i < n; i++) {
        if (pts[i] > c + p / 2) act[i] = AVS_KEEP;
        else {
            act[i] = AVS_DROP;
            if (best < 0 || pts[i] > pts[best]) best = (int)i;
        }
    }
    if (best >= 0) act[best] = AVS_SHOW;
    return best;
}

static void random_picks(void)
{
    for (int t = 0; t < 200000; t++) {
        int64_t pts[12];
        uint8_t a[16], b[16];
        uint32_t n = (uint32_t)(next_u64() % 13);
        int64_t p = (t & 1) ? 33333333 : (int64_t)(next_u64() % 100000000) + 1;
        int64_t c = (int64_t)(next_u64() % 20000000000ull) - 1000000000;
        for (uint32_t i = 0; i < n; i++) {
            if (i && next_u64() % 4 == 0) pts[i] = pts[next_u64() % i];
            else pts[i] = c + (int64_t)(next_u64() % (uint64_t)(6 * p + 1)) - 3 * p;
        }
        memset(a, 0xEE, sizeof a);
        memset(b, 0xEE, sizeof b);
        int ra = avsync_pick(pts, n, c, p, a);
        int rb = ref_pick(pts, n, c, p, b);
        CHECK(ra == rb && !memcmp(a, b, n), "random case %d: n %u got %d want %d", t, n, ra, rb);
        for (uint32_t i = n; i < 16; i++) CHECK(a[i] == 0xEE, "action written past n");
    }
}

static void boundaries(void)
{
    const int64_t c = 1000000000, p = 33333333;
    int64_t pts[6] = {c - p, c - p - 1, c + p / 2, c + p / 2 + 1, c + p / 2, c};
    uint8_t a[6];
    int r = avsync_pick(pts, 6, c, p, a);
    CHECK(r == 2, "boundary pick %d", r);
    CHECK(a[0] == AVS_DROP && a[1] == AVS_DROP && a[2] == AVS_SHOW && a[3] == AVS_KEEP &&
          a[4] == AVS_DROP && a[5] == AVS_DROP, "boundary actions %d %d %d %d %d %d",
          a[0], a[1], a[2], a[3], a[4], a[5]);
    int64_t early[2] = {c + p, c + 2 * p};
    r = avsync_pick(early, 2, c, p, a);
    CHECK(r == -1 && a[0] == AVS_KEEP && a[1] == AVS_KEEP, "early frames kept");
    int64_t late[2] = {c - 2 * p, c - p - 1};
    r = avsync_pick(late, 2, c, p, a);
    CHECK(r == 1 && a[0] == AVS_DROP && a[1] == AVS_SHOW, "the newest late frame is shown");
    r = avsync_pick(NULL, 0, c, p, a);
    CHECK(r == -1, "empty set");
}

static void ticks(void)
{
    const int64_t P = 33333333, NONE = INT64_MIN;
    CHECK(avsync_next_due(1000 + 20000000, 1000, 5000, P) == 5000 + 20000000, "time to pts");
    CHECK(avsync_next_due(1000 + 50000000, 1000, 5000, P) == 5000 + 50000000, "within 2P");
    CHECK(avsync_next_due(1000 + 90000000, 1000, 5000, P) == 5000 + 2 * P, "clamped to 2P");
    CHECK(avsync_next_due(900, 1000, 5000, P) == 5001, "already due: next ns");
    CHECK(avsync_next_due(NONE, 1000, 5000, P) == 5000 + P / 4, "starved: P/4");
    for (int t = 0; t < 200000; t++) {
        int64_t p = (int64_t)(next_u64() % 100000000) + 1;
        int64_t clock = (int64_t)(next_u64() % (1ull << 40));
        int64_t now = (int64_t)(next_u64() % (1ull << 50));
        int64_t pts = clock + (int64_t)(next_u64() % (uint64_t)(6 * p)) - 2 * p;
        int64_t d = pts - clock;
        int64_t want = now + (d > 2 * p ? 2 * p : d < 1 ? 1 : d);
        int64_t r = avsync_next_due(pts, clock, now, p);
        CHECK(r == want, "next due pts %lld clock %lld now %lld p %lld -> %lld", (long long)pts,
              (long long)clock, (long long)now, (long long)p, (long long)r);
    }
}

/* Surface ring simulation of apps/video_player.asm's ui side. */
struct sim {
    int64_t pts[4];
    int ready[4];
    int64_t next_frame;   /* next frame index the decoder produces */
    int64_t shown;        /* last shown frame index, -1 none */
    int shown_slot;
    int presented, dropped;
    int64_t max_early, max_late;
};

static void sim_decode(struct sim *s, int64_t frames, int64_t p)
{
    for (int k = 0; k < 4 && s->next_frame < frames; k++) {
        if (s->ready[k] || k == s->shown_slot) continue;
        s->pts[k] = s->next_frame * p;
        s->ready[k] = 1;
        s->next_frame++;
    }
}

static void sim_tick(struct sim *s, int64_t clock, int64_t p)
{
    int64_t pts[4];
    uint8_t act[4];
    int map[4], n = 0;
    for (int k = 0; k < 4; k++)
        if (s->ready[k]) { map[n] = k; pts[n++] = s->pts[k]; }
    int r = avsync_pick(pts, (uint32_t)n, clock, p, act);
    for (int i = 0; i < n; i++) {
        int k = map[i];
        if (act[i] == AVS_DROP) { s->ready[k] = 0; s->dropped++; }
        if (act[i] == AVS_SHOW) {
            int64_t idx = s->pts[k] / p;
            CHECK(idx > s->shown, "frame %lld shown after %lld", (long long)idx, (long long)s->shown);
            s->shown = idx;
            s->ready[k] = 0;
            s->shown_slot = k;
            s->presented++;
            int64_t d = s->pts[k] - clock;
            if (d > s->max_early) s->max_early = d;
            if (-d > s->max_late) s->max_late = -d;
        }
    }
    (void)r;
}

static int64_t earliest_ready(const struct sim *s)
{
    int64_t best = INT64_MIN;
    for (int k = 0; k < 4; k++)
        if (s->ready[k] && (best == INT64_MIN || s->pts[k] < best)) best = s->pts[k];
    return best;
}

/* One 300-frame playback whose clock starts at wall time `start` and then
 * lags the wall time by a fresh uniform [0, 5.33 ms) on every tick (the
 * audio clock advances per 256-frame period), never below 0.  locked: the
 * first tick at start (preroll complete), then ticks from avsync_next_due;
 * else a free-running tick at every multiple of P, unrelated to start. */
static struct sim playback(int locked, int64_t start, int64_t stall_at)
{
    const int64_t p = 33333333, frames = 300;
    struct sim s = {.shown = -1, .shown_slot = -1};
    int64_t now = locked ? start : 0, stall_from = -1;
    sim_decode(&s, frames, p);
    while (s.shown < frames - 1 && now < start + frames * p * 2) {
        int64_t clock = now - start - (int64_t)(next_u64() % 5333334);
        if (clock < 0) clock = 0;
        sim_tick(&s, clock, p);
        if (s.next_frame >= stall_at && stall_from < 0) stall_from = now;
        if (stall_from < 0 || now - stall_from >= 6 * p) sim_decode(&s, frames, p);
        now = locked ? avsync_next_due(earliest_ready(&s), clock, now, p) : now + p;
    }
    return s;
}

static void simulate(void)
{
    const int64_t p = 33333333;
    int free_drops = 0;
    for (int run = 0; run < 200; run++) {
        int64_t phase = (int64_t)(next_u64() % (uint64_t)p);
        struct sim s = playback(1, phase, INT64_MAX);
        CHECK(s.presented == 300 && s.dropped == 0, "locked run %d: presented %d dropped %d", run,
              s.presented, s.dropped);
        CHECK(s.max_early <= 5333334 && s.max_late <= 5333334, "locked run %d: early %lld late %lld",
              run, (long long)s.max_early, (long long)s.max_late);
        struct sim f = playback(0, phase, INT64_MAX);
        free_drops += f.dropped;
    }
    /* The free-running schedule at the content rate skips frames whenever
     * its phase sits on the c + P/2 edge (the reason the tick is locked). */
    CHECK(free_drops > 0, "free-running ticks never dropped a frame");
    printf("video_clock_test: free-running ticks dropped %d of 60000 frames, phase-locked 0\n",
           free_drops);
    /* The decoder stalls for 6 periods after frame 100 (3 frames buffered):
     * frames overtaken by a newer due frame are dropped and counted, the
     * rest shown in order. */
    struct sim s = playback(1, 0, 100);
    CHECK(s.presented + s.dropped == 300 && s.dropped > 0 && s.dropped <= 3,
          "stall: presented %d dropped %d", s.presented, s.dropped);
    (void)p;
}

int main(void)
{
    random_picks();
    boundaries();
    ticks();
    simulate();
    if (failures) {
        printf("video_clock_test: %d failures\n", failures);
        return 1;
    }
    printf("video_clock_test: PASS (200000 random picks, boundaries, 200000 next-due, 200 playback runs, stall)\n");
    return 0;
}
