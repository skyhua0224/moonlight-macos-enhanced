//
//  FreeMouseLivePointer.h
//
//  The system pointer, read from a thread that is not the main thread, in the stream view's coordinates. Plain C, so
//  tests/free-mouse-truth can run it.
//
//  AppKit maps the view origin to global coordinates. No two moving pointer samples are paired.
//    viewX = cgX + ax
//    viewY = ySign * cgY + by      (ySign is -1 for a view whose y axis points up, +1 for a flipped view)
//

#ifndef MLFreeMouseLivePointer_h
#define MLFreeMouseLivePointer_h

#include <math.h>
#include <stdbool.h>

#include <stddef.h>
#include <stdint.h>

typedef struct { double x, y; } MLFreeMousePoint;

// At most one Quartz read per millisecond, including a final read after the device stops.
typedef struct {
    uint64_t nextReadNs;
    double settleAt;
} MLPointerSampling;

static inline bool MLPointerReadDue(MLPointerSampling *state, double now, bool motion) {
    if (motion) state->settleAt = now + 0.004;
    uint64_t ns = (uint64_t)llround(now * 1e9);
    if (ns < state->nextReadNs) return false;
    state->nextReadNs = ns + 1000000;
    return true;
}

typedef struct {
    bool valid;
    double ax;
    double by;
    double ySign;
    double width;      // the view's size, in points
    double height;
    double stamp;      // when it was calibrated (seconds, any monotonic clock)
} MLLivePointerMap;

/// Calibrates the map: the pointer was at (cgX, cgY) in global coordinates and at (viewX, viewY) in the view, at the
/// same instant.
static inline MLLivePointerMap MLLivePointerMapCalibrate(double cgX, double cgY, double viewX, double viewY,
                                                         bool viewFlipped, double width, double height,
                                                         double stampSeconds) {
    MLLivePointerMap map = {false, 0.0, 0.0, viewFlipped ? 1.0 : -1.0, width, height, stampSeconds};
    if (!isfinite(cgX) || !isfinite(cgY) || !isfinite(viewX) || !isfinite(viewY) ||
        !isfinite(width) || !isfinite(height) || width <= 0.0 || height <= 0.0) {
        return map;
    }
    map.ax = viewX - cgX;
    map.by = viewY - map.ySign * cgY;
    map.valid = true;
    return map;
}

/// The view position of a pointer read at (cgX, cgY). False when the map is missing, older than maxAge seconds (the
/// view may have moved since), or the pointer is more than `tolerance` points outside the view.
static inline bool MLLivePointerMapToView(const MLLivePointerMap *map, double cgX, double cgY, double nowSeconds,
                                          double maxAgeSeconds, double tolerance, MLFreeMousePoint *out) {
    if (map == NULL || !map->valid || !isfinite(cgX) || !isfinite(cgY)) {
        return false;
    }
    double age = nowSeconds - map->stamp;
    if (!(age >= 0.0 && age <= maxAgeSeconds)) {
        return false;
    }
    MLFreeMousePoint view = {cgX + map->ax, map->ySign * cgY + map->by};
    if (view.x < -tolerance || view.y < -tolerance ||
        view.x > map->width + tolerance || view.y > map->height + tolerance) {
        return false;
    }
    if (out != NULL) {
        *out = view;
    }
    return true;
}

#endif /* MLFreeMouseLivePointer_h */
