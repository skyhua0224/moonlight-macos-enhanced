//
//  CoreHIDSilence.h
//  Moonlight for macOS
//
//  AppKit motion also detects missing CoreHID deliveries.
//  CoreHID delivers nothing, without any error, when Input Monitoring is not allowed for this build (the shipped
//  builds are ad-hoc signed, so the permission belongs to one build), when no device it carries is in use (a
//  built-in trackpad is not carried), or when no device matched.
//  (Sources: macos-apple-corehid-20261116, macos-apple-nsevent-mousemoved-20261116,
//  macos-apple-tn3127-requirements-20261119.)
//

#ifndef CoreHIDSilence_h
#define CoreHIDSilence_h

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

enum {
    // The AppKit motion has to go on this long with no CoreHID motion before CoreHID counts as silent. CoreHID
    // reports a move within a few ms of AppKit seeing it, so a working CoreHID never gets near this.
    MLCoreHIDSilenceGraceMs = 250,
    // ...and be at least this many events, so a single stray event never decides.
    MLCoreHIDSilenceMinAppKitMoves = 8,
    // A pause longer than this ends a burst of motion; the next move starts a new one.
    MLCoreHIDSilenceBurstGapMs = 400,
};

typedef struct {
    // CoreHID has delivered motion since the driver started.
    bool delivered;
    // The verdict: CoreHID is not carrying the motion that AppKit sees.
    bool silent;
    uint32_t burstMoves;
    uint64_t burstStartMs;
    uint64_t lastMoveMs;
} MLCoreHIDSilence;

static inline void MLCoreHIDSilenceReset(MLCoreHIDSilence *state) {
    memset(state, 0, sizeof(*state));
}

// CoreHID delivered motion: it works, whatever was decided before.
static inline void MLCoreHIDSilenceNoteDelivery(MLCoreHIDSilence *state) {
    state->delivered = true;
    state->silent = false;
    state->burstMoves = 0;
}

// Returns true once when sustained AppKit movement establishes silence.
static inline bool MLCoreHIDSilenceNoteAppKitMove(MLCoreHIDSilence *state, uint64_t nowMs) {
    if (state->delivered || state->silent) {
        return false;
    }

    if (state->burstMoves == 0 || nowMs < state->lastMoveMs ||
        nowMs - state->lastMoveMs > MLCoreHIDSilenceBurstGapMs) {
        state->burstStartMs = nowMs;
        state->burstMoves = 0;
    }
    state->lastMoveMs = nowMs;
    state->burstMoves += 1;

    if (state->burstMoves >= MLCoreHIDSilenceMinAppKitMoves &&
        nowMs - state->burstStartMs >= MLCoreHIDSilenceGraceMs) {
        state->silent = true;
        return true;
    }
    return false;
}

#endif /* CoreHIDSilence_h */
