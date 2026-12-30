#ifndef MLPresentationClock_h
#define MLPresentationClock_h

#include <stdbool.h>
#include <stdint.h>
#include <math.h>

// A real timestamp on this display rules out estimation, even during a later
// burst of dropped frames. Only distinct, visible source frames reach here.
typedef struct {
    unsigned long epoch;
    unsigned zeros;
    bool reliable;
    uint64_t firstCompletionMs;
} MLPresentationClock;

static inline void MLResetPresentationClock(MLPresentationClock *clock) {
    *clock = (MLPresentationClock){.epoch = clock->epoch + 1};
}

// macos-presentedtime-1230: zero may mean dropped. Wait for three consecutive
// GPU-confirmed zero callbacks before using callback time for the HUD.
static inline double MLPresentationSample(MLPresentationClock *clock, unsigned long epoch,
                                          double presented, bool completed, double callback) {
    if (epoch != clock->epoch) return 0;
    if (presented > 0 && isfinite(presented)) {
        clock->reliable = true;
        clock->zeros = 0;
        return presented;
    }
    if (!completed || presented != 0 || clock->reliable) {
        clock->zeros = 0;
        return 0;
    }
    if (clock->zeros < 3) clock->zeros++;
    return clock->zeros == 3 ? callback : 0;
}

#endif
