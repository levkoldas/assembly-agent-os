/*
 * Host unit test for lib/input/mt_contact.asm.
 *
 * The same state machine runs in the guest driver, so these assertions cover
 * frame atomicity, overflow rejection, slot reuse, tap/drag/pinch events,
 * sampling budgets and loss reset without QEMU.
 */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define MT_SLOTS 16
#define MT_HISTORY 8
#define MT_SIZE 920

typedef struct {
    int32_t slot_min, slot_max;
    int32_t min_x, max_x, min_y, max_y;
    int32_t min_tid, max_tid;
} MtConfig;

typedef struct {
    int32_t tid;
    int32_t x, y;
    int32_t px, py;
    int32_t ptid;
    uint8_t pressed;
    uint8_t pend;
    uint8_t active;
    uint8_t posvalid;
    uint8_t seen;
    uint8_t pad[3];
} MtContact;

typedef struct {
    uint32_t kind;
    uint32_t slot;
    int32_t tid;
    int32_t x, y;
    int32_t x2, y2;
    int32_t ratio;
    uint64_t time;
    uint64_t seq;
} MtEvent;

typedef struct {
    uint32_t slot;
    int32_t x, y;
    uint32_t pad;
    uint64_t t;
} MtSample;

enum {
    MT_EV_SYN = 0, MT_EV_KEY = 1, MT_EV_ABS = 3,
    MT_SYN_REPORT = 0, MT_SYN_DROPPED = 3,
    MT_ABS_MT_SLOT = 0x2F, MT_ABS_MT_POSITION_X = 0x35,
    MT_ABS_MT_POSITION_Y = 0x36, MT_ABS_MT_TRACKING_ID = 0x39,
    MT_BTN_TOOL_PEN = 0x140, MT_BTN_TOUCH = 0x14A
};
enum {
    MT_EVENT_IGNORED = 0, MT_EVENT_ACCEPTED = 1, MT_EVENT_OVERFLOW = 2
};
enum {
    MT_GESTURE_NONE = 0, MT_GESTURE_TAP = 1, MT_GESTURE_DRAG_BEGIN = 2,
    MT_GESTURE_DRAG_MOVE = 3, MT_GESTURE_DRAG_END = 4,
    MT_GESTURE_PINCH_BEGIN = 5, MT_GESTURE_PINCH_UPDATE = 6,
    MT_GESTURE_PINCH_END = 7, MT_GESTURE_CANCEL = 8
};

extern int mt_contact_config(void *state, const MtConfig *cfg);
extern void mt_contact_reset(void *state);
extern uint32_t mt_contact_event(void *state, uint32_t type, uint32_t code,
                                 int32_t value);
extern uint32_t mt_contact_sync(void *state, uint64_t now_ns);
extern uint32_t mt_contact_lost(void *state, uint64_t now_ns);
extern uint32_t mt_contact_count(void *state);
extern uint32_t mt_contact_get(void *state, uint32_t slot, MtContact *out);
extern uint32_t mt_contact_event_copy(void *state, MtEvent *out);
extern uint32_t mt_contact_history_get(void *state, uint32_t index,
                                       MtSample *out);
extern uint64_t mt_point_distance2(int32_t x0, int32_t y0, int32_t x1,
                                   int32_t y1);

static unsigned failures;
#define CHECK(c, m) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", (m)); failures++; } } while (0)
#define CHECK_EQ(a, b, m) do { \
    long long _a = (long long)(a), _b = (long long)(b); \
    if (_a != _b) { fprintf(stderr, "FAIL: %s: %lld != %lld\n", (m), _a, _b); failures++; } \
} while (0)

static uint8_t state[MT_SIZE] __attribute__((aligned(16)));

static const MtConfig cfg_default = {
    .slot_min = 0, .slot_max = 10,
    .min_x = 0, .max_x = 0x7FFF, .min_y = 0, .max_y = 0x7FFF,
    .min_tid = 0, .max_tid = 10
};

static void reset(void) {
    CHECK(mt_contact_config(state, &cfg_default) == 1, "config accepted");
    mt_contact_reset(state);
}

static uint32_t abs_ev(uint32_t code, int32_t value) {
    return mt_contact_event(state, MT_EV_ABS, code, value);
}
static uint32_t key_ev(uint32_t code, int32_t value) {
    return mt_contact_event(state, MT_EV_KEY, code, value);
}
static uint32_t sync_at(uint64_t ns) { return mt_contact_sync(state, ns); }

static MtEvent last_event(void) {
    MtEvent e;
    memset(&e, 0, sizeof e);
    mt_contact_event_copy(state, &e);
    return e;
}

static void begin(int slot, int tid, int x, int y) {
    CHECK(abs_ev(MT_ABS_MT_SLOT, slot) == MT_EVENT_ACCEPTED, "slot select");
    CHECK(abs_ev(MT_ABS_MT_TRACKING_ID, tid) == MT_EVENT_ACCEPTED, "tracking id");
    CHECK(abs_ev(MT_ABS_MT_POSITION_X, x) == MT_EVENT_ACCEPTED, "position x");
    CHECK(abs_ev(MT_ABS_MT_POSITION_Y, y) == MT_EVENT_ACCEPTED, "position y");
}
static void move_to(int slot, int x, int y) {
    CHECK(abs_ev(MT_ABS_MT_SLOT, slot) == MT_EVENT_ACCEPTED, "slot select");
    CHECK(abs_ev(MT_ABS_MT_POSITION_X, x) == MT_EVENT_ACCEPTED, "position x");
    CHECK(abs_ev(MT_ABS_MT_POSITION_Y, y) == MT_EVENT_ACCEPTED, "position y");
}
static void end_slot(int slot) {
    CHECK(abs_ev(MT_ABS_MT_SLOT, slot) == MT_EVENT_ACCEPTED, "slot select");
    CHECK(abs_ev(MT_ABS_MT_TRACKING_ID, -1) == MT_EVENT_ACCEPTED, "tracking end");
}

static void test_config_and_overflow(void) {
    MtContact c;
    reset();
    CHECK_EQ(mt_contact_count(state), 0, "fresh count");
    /* pending updates are frame-local */
    begin(10, 7, 100, 200);
    CHECK_EQ(mt_contact_count(state), 0, "not committed before sync");
    CHECK_EQ(sync_at(1000000), MT_GESTURE_NONE, "first contact starts candidate");
    CHECK_EQ(mt_contact_count(state), 1, "committed count");
    CHECK_EQ(mt_contact_get(state, 10, &c), 1, "slot 10 active");
    CHECK_EQ(c.tid, 7, "tracking identity");
    CHECK_EQ(c.x, 100, "x committed");
    CHECK_EQ(c.y, 200, "y committed");
    CHECK_EQ(c.posvalid, 1, "position valid");

    /* an illegal slot must not disturb active contacts, and the following
     * tracking-id/position events must not fall through to another slot */
    CHECK_EQ(abs_ev(MT_ABS_MT_SLOT, 11), MT_EVENT_OVERFLOW, "slot overflow");
    CHECK_EQ(abs_ev(MT_ABS_MT_TRACKING_ID, 99), MT_EVENT_OVERFLOW,
             "bad-slot tracking rejected");
    CHECK_EQ(abs_ev(MT_ABS_MT_POSITION_X, 1234), MT_EVENT_OVERFLOW,
             "bad-slot x rejected");
    CHECK_EQ(abs_ev(MT_ABS_MT_POSITION_Y, 4321), MT_EVENT_OVERFLOW,
             "bad-slot y rejected");
    CHECK_EQ(sync_at(1500000), MT_GESTURE_NONE, "bad slot frame");
    CHECK_EQ(abs_ev(MT_ABS_MT_SLOT, -1), MT_EVENT_OVERFLOW, "negative slot");
    CHECK_EQ(mt_contact_count(state), 1, "overflow keeps contacts");
    CHECK_EQ(mt_contact_get(state, 10, &c), 1, "contact still present");
    CHECK_EQ(c.tid, 7, "overflow did not replace identity");
    CHECK_EQ(c.x, 100, "overflow did not move contact");

    /* pending position is invisible until the report boundary */
    move_to(10, 150, 250);
    CHECK_EQ(mt_contact_get(state, 10, &c), 1, "still active");
    CHECK_EQ(c.x, 100, "pending x not published");
    CHECK_EQ(sync_at(2000000), MT_GESTURE_NONE, "sub-slop move");
    CHECK_EQ(mt_contact_get(state, 10, &c), 1, "active after sync");
    CHECK_EQ(c.x, 150, "x published at sync");
    CHECK_EQ(c.y, 250, "y published at sync");

    /* BTN_TOUCH marks the contact pressed on the next commit */
    CHECK_EQ(key_ev(MT_BTN_TOUCH, 1), MT_EVENT_ACCEPTED, "btn touch down");
    CHECK_EQ(sync_at(3000000), MT_GESTURE_NONE, "button frame");
    CHECK_EQ(mt_contact_get(state, 10, &c), 1, "active");
    CHECK_EQ(c.pressed, 1, "pressed state");
    CHECK_EQ(key_ev(MT_BTN_TOUCH, 0), MT_EVENT_ACCEPTED, "btn touch up");
    CHECK_EQ(sync_at(4000000), MT_GESTURE_NONE, "button up frame");
    CHECK_EQ(c.pressed, 1, "cached struct copy, not re-read");

    MtConfig bad = cfg_default;
    bad.slot_max = 20;
    CHECK_EQ(mt_contact_config(state, &bad), 0, "slot capacity rejected");
    bad = cfg_default;
    bad.min_x = 100;
    bad.max_x = 50;
    CHECK_EQ(mt_contact_config(state, &bad), 0, "degenerate axis rejected");
}

static void test_tap_and_hold(void) {
    MtEvent e;
    reset();
    begin(0, 1, 1000, 2000);
    CHECK_EQ(sync_at(10000000), MT_GESTURE_NONE, "candidate start");
    CHECK_EQ(key_ev(MT_BTN_TOUCH, 1), MT_EVENT_ACCEPTED, "touch down");
    CHECK_EQ(sync_at(15000000), MT_GESTURE_NONE, "touch frame");
    end_slot(0);
    CHECK_EQ(sync_at(60000000), MT_GESTURE_TAP, "tap within budget");
    e = last_event();
    CHECK_EQ(e.kind, MT_GESTURE_TAP, "tap record");
    CHECK_EQ(e.slot, 0, "tap slot");
    CHECK_EQ(e.tid, 1, "tap tid");
    CHECK_EQ(e.x, 1000, "tap origin x");
    CHECK_EQ(e.y, 2000, "tap origin y");
    CHECK_EQ(e.x2, 1000, "tap release x");
    CHECK_EQ(e.time, 60000000, "tap time");
    CHECK_EQ(mt_contact_count(state), 0, "tap released");

    reset();
    begin(0, 2, 10, 20);
    CHECK_EQ(sync_at(0), MT_GESTURE_NONE, "hold start");
    end_slot(0);
    CHECK_EQ(sync_at(300000000), MT_GESTURE_CANCEL, "hold exceeds tap budget");
    e = last_event();
    CHECK_EQ(e.kind, MT_GESTURE_CANCEL, "hold cancel record");
}

static void test_drag_history(void) {
    MtEvent e;
    MtSample s;
    reset();
    begin(0, 4, 1000, 1000);
    CHECK_EQ(sync_at(0), MT_GESTURE_NONE, "drag candidate");
    move_to(0, 1200, 1000);
    CHECK_EQ(sync_at(20000000), MT_GESTURE_DRAG_BEGIN, "drag crosses slop");
    e = last_event();
    CHECK_EQ(e.x, 1000, "drag origin x");
    CHECK_EQ(e.y, 1000, "drag origin y");
    CHECK_EQ(e.x2, 1200, "drag current x");
    CHECK_EQ(e.y2, 1000, "drag current y");

    move_to(0, 1300, 1010);
    CHECK_EQ(sync_at(40000000), MT_GESTURE_DRAG_MOVE, "drag move");
    e = last_event();
    CHECK_EQ(e.x, 1300, "move x");
    CHECK_EQ(e.y, 1010, "move y");
    CHECK_EQ(e.x2, 100, "move delta x");
    CHECK_EQ(e.y2, 10, "move delta y");

    /* inside the sampling floor: no event, no history entry */
    move_to(0, 1350, 1010);
    CHECK_EQ(sync_at(45000000), MT_GESTURE_NONE, "sample budget suppresses");
    CHECK_EQ(mt_contact_history_get(state, 2, &s), 0, "history not grown");

    /* history stays bounded over a long drag */
    for (int i = 0; i < 20; i++) {
        move_to(0, 1400 + i * 100, 1000 + i * 50);
        uint32_t k = sync_at(60000000 + (uint64_t)(i + 1) * 10000000);
        CHECK_EQ(k, MT_GESTURE_DRAG_MOVE, "continued move");
    }
    for (int i = 0; i < MT_HISTORY; i++)
        CHECK_EQ(mt_contact_history_get(state, i, &s), 1, "history present");
    CHECK_EQ(mt_contact_history_get(state, MT_HISTORY, &s), 0, "history capped");
    CHECK_EQ(mt_contact_history_get(state, 0, &s), 1, "oldest present");
    {
        MtSample prev = s;
        for (int i = 1; i < MT_HISTORY; i++) {
            MtSample cur;
            CHECK_EQ(mt_contact_history_get(state, i, &cur), 1, "history index");
            CHECK(cur.t > prev.t, "history ordered by time");
            prev = cur;
        }
    }

    end_slot(0);
    CHECK_EQ(sync_at(300000000), MT_GESTURE_DRAG_END, "drag end");
    e = last_event();
    CHECK_EQ(e.kind, MT_GESTURE_DRAG_END, "drag end record");
    CHECK_EQ(e.x, 3300, "drag end x");
    CHECK_EQ(e.x2, 2300, "drag total dx");
    CHECK_EQ(e.y2, 950, "drag total dy");
    CHECK_EQ(mt_contact_count(state), 0, "drag released");
}

static void test_slot_reuse_cancel(void) {
    MtEvent e;
    MtContact c;
    reset();
    begin(0, 10, 1000, 1000);
    CHECK_EQ(sync_at(0), MT_GESTURE_NONE, "candidate");
    move_to(0, 1200, 1000);
    CHECK_EQ(sync_at(20000000), MT_GESTURE_DRAG_BEGIN, "drag");

    /* same slot, new tracking id: old contact ends, new one starts, gesture
     * must be cancelled rather than teleported. */
    CHECK_EQ(abs_ev(MT_ABS_MT_TRACKING_ID, 11), MT_EVENT_ACCEPTED, "reuse id");
    CHECK_EQ(abs_ev(MT_ABS_MT_POSITION_X, 5000), MT_EVENT_ACCEPTED, "reuse x");
    CHECK_EQ(abs_ev(MT_ABS_MT_POSITION_Y, 5000), MT_EVENT_ACCEPTED, "reuse y");
    CHECK_EQ(sync_at(40000000), MT_GESTURE_CANCEL, "reuse cancels");
    e = last_event();
    CHECK_EQ(e.kind, MT_GESTURE_CANCEL, "cancel record");
    CHECK_EQ(mt_contact_count(state), 1, "replacement contact active");
    CHECK_EQ(mt_contact_get(state, 0, &c), 1, "slot active");
    CHECK_EQ(c.tid, 11, "new identity");
    CHECK_EQ(c.x, 5000, "new position");
}

static void test_pinch(void) {
    MtEvent e;
    reset();
    begin(0, 0, 1000, 1000);
    begin(1, 1, 2000, 1000);
    CHECK_EQ(sync_at(0), MT_GESTURE_PINCH_BEGIN, "pinch begin");
    e = last_event();
    CHECK_EQ(e.kind, MT_GESTURE_PINCH_BEGIN, "pinch begin record");
    CHECK_EQ(e.ratio, 65536, "initial ratio");
    CHECK_EQ(e.x, 1500, "centre x");
    CHECK_EQ(e.y, 1000, "centre y");
    CHECK_EQ(e.x2, 2000, "second contact x");

    move_to(1, 3000, 1000);
    CHECK_EQ(sync_at(20000000), MT_GESTURE_PINCH_UPDATE, "pinch update");
    e = last_event();
    CHECK_EQ(e.ratio, 131072, "doubled distance ratio");
    CHECK_EQ(e.x, 2000, "updated centre x");
    CHECK_EQ(e.x2, 3000, "updated second x");

    /* below the ratio step: no update */
    move_to(1, 3002, 1000);
    CHECK_EQ(sync_at(40000000), MT_GESTURE_NONE, "ratio step suppresses");

    end_slot(1);
    CHECK_EQ(sync_at(50000000), MT_GESTURE_PINCH_END, "pinch ends at one contact");
    e = last_event();
    CHECK_EQ(e.kind, MT_GESTURE_PINCH_END, "pinch end record");
    CHECK_EQ(e.ratio, 131072, "final emitted ratio");
    CHECK_EQ(mt_contact_count(state), 1, "one contact remains");
    CHECK_EQ(sync_at(60000000), MT_GESTURE_NONE, "blocked does not drag");

    end_slot(0);
    CHECK_EQ(sync_at(70000000), MT_GESTURE_NONE, "all released");
    CHECK_EQ(mt_contact_count(state), 0, "all contacts gone");

    /* a third contact blocks gestures until the surface is clear */
    begin(0, 20, 100, 100);
    begin(1, 21, 200, 200);
    begin(2, 22, 300, 300);
    CHECK_EQ(sync_at(80000000), MT_GESTURE_NONE, "three contacts block");
    end_slot(0);
    end_slot(1);
    end_slot(2);
    CHECK_EQ(sync_at(90000000), MT_GESTURE_NONE, "cleared");
}

static void test_loss_and_clamp(void) {
    MtEvent e;
    MtContact c;
    uint32_t flags;
    reset();
    begin(0, 5, 100, 100);
    CHECK_EQ(sync_at(0), MT_GESTURE_NONE, "start");
    move_to(0, 400, 100);
    CHECK_EQ(sync_at(20000000), MT_GESTURE_DRAG_BEGIN, "drag");
    CHECK_EQ(key_ev(MT_BTN_TOUCH, 1), MT_EVENT_ACCEPTED, "touch");
    CHECK_EQ(sync_at(30000000), MT_GESTURE_NONE, "touch frame");
    CHECK_EQ(mt_contact_lost(state, 40000000), MT_GESTURE_CANCEL, "loss cancels");
    e = last_event();
    CHECK_EQ(e.kind, MT_GESTURE_CANCEL, "loss event");
    CHECK_EQ(e.slot, 0, "loss slot");
    CHECK_EQ(mt_contact_count(state), 0, "loss clears contacts");

    /* reset preserves configuration and clears loss counters */
    mt_contact_reset(state);
    CHECK_EQ(mt_contact_count(state), 0, "reset count");

    /* positions clamp to the advertised axis range */
    begin(0, 9, 40000, 500);
    CHECK_EQ(sync_at(50000000), MT_GESTURE_NONE, "clamp commit");
    CHECK_EQ(mt_contact_get(state, 0, &c), 1, "clamp contact");
    CHECK_EQ(c.tid, 9, "clamp tid");
    CHECK_EQ(c.x, 32767, "x clamped");
    CHECK_EQ(c.y, 500, "y kept");
    CHECK_EQ(c.posvalid, 1, "clamp pos valid");

    /* pen reports pressed state as well */
    CHECK_EQ(key_ev(MT_BTN_TOOL_PEN, 1), MT_EVENT_ACCEPTED, "pen down");
    CHECK_EQ(sync_at(60000000), MT_GESTURE_NONE, "pen frame");
    CHECK_EQ(mt_contact_get(state, 0, &c), 1, "pen contact");
    CHECK_EQ(c.pressed, 1, "pen pressed");

    (void)flags;
}

int main(void) {
    CHECK_EQ(mt_point_distance2(0, 0, 3, 4), 25, "distance2");
    CHECK_EQ(mt_point_distance2(-2, -3, 1, 1), 25, "signed distance2");
    test_config_and_overflow();
    test_tap_and_hold();
    test_drag_history();
    test_slot_reuse_cancel();
    test_pinch();
    test_loss_and_clamp();
    if (failures) {
        fprintf(stderr, "mt_contact_test: %u failures\n", failures);
        return 1;
    }
    puts("mt_contact_test: PASS");
    return 0;
}
