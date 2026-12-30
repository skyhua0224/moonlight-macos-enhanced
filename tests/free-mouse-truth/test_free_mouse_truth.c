#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "FreeMouseLivePointer.h"
static int failures = 0;
#define CHECK(cond, ...)                                              \
    do {                                                              \
        if (!(cond)) {                                                \
            failures++;                                               \
            printf("FAIL %s:%d: ", __FILE__, __LINE__);               \
            printf(__VA_ARGS__);                                      \
            printf("\n");                                             \
        }                                                             \
    } while (0)

static int near(double a, double b, double eps) { return fabs(a - b) <= eps; }

static void testLivePointerMap(void) {
    // A 400 x 300 view. One reading: the pointer was at global (350, 640) and at view (50, 60). Other readings follow
    // from the sign of the view's y axis.
    MLLivePointerMap m = MLLivePointerMapCalibrate(350, 640, 50, 60, false, 400, 300, 10.0);
    CHECK(m.valid, "calibrated");
    MLFreeMousePoint v;
    CHECK(MLLivePointerMapToView(&m, 350, 640, 10.0, 0.3, 2.0, &v) && near(v.x, 50, 1e-9) && near(v.y, 60, 1e-9), "same reading");
    CHECK(MLLivePointerMapToView(&m, 380, 600, 10.1, 0.3, 2.0, &v) && near(v.x, 80, 1e-9) && near(v.y, 100, 1e-9),
          "pointer moved right and down on the screen: x grows, y (up) grows by 40: got %f %f", v.x, v.y);
    MLLivePointerMap f = MLLivePointerMapCalibrate(350, 640, 50, 60, true, 400, 300, 10.0);
    CHECK(MLLivePointerMapToView(&f, 380, 600, 10.1, 0.3, 2.0, &v) && near(v.x, 80, 1e-9) && near(v.y, 20, 1e-9),
          "flipped view: y follows the screen: got %f", v.y);
    CHECK(!MLLivePointerMapToView(&m, 350, 640, 10.4, 0.3, 2.0, &v), "a map older than the limit is not used");
    CHECK(!MLLivePointerMapToView(&m, 350, 640, 9.9, 0.3, 2.0, &v), "a map from the future is not used");
    CHECK(!MLLivePointerMapToView(&m, 350 + 460, 640, 10.0, 0.3, 2.0, &v), "pointer outside the view");
    CHECK(MLLivePointerMapToView(&m, 350 + 351, 640, 10.0, 0.3, 2.0, &v), "within the tolerance outside the edge");
    m.valid = false;
    CHECK(!MLLivePointerMapToView(&m, 350, 640, 10.0, 0.3, 2.0, &v), "an invalid map is not used");
    MLLivePointerMap bad = MLLivePointerMapCalibrate(NAN, 0, 0, 0, false, 400, 300, 0.0);
    CHECK(!bad.valid, "non-finite readings do not calibrate");
    bad = MLLivePointerMapCalibrate(1, 1, 1, 1, false, 0, 300, 0.0);
    CHECK(!bad.valid, "an empty view does not calibrate");
}

int main(void) {
    testLivePointerMap();
    for (int lag = 0; lag <= 4; lag++) {
        MLPointerSampling state = {0};
        MLLivePointerMap map = MLLivePointerMapCalibrate(-1200, 600, 0, 0, false, 1000, 500, 1);
        MLFreeMousePoint point = {0};
        double previous = 0, last = 0;
        for (int tick = 0; tick < 1600; tick++) {
            double now = 1 + tick / 8000.0;
            if (!MLPointerReadDue(&state, now, true)) continue;
            CHECK(now - last >= .001 - 1e-12, "read too soon");
            last = now;
            double x = 100 + 2 * fmax(0, tick / 8 - lag);
            CHECK(MLLivePointerMapToView(&map, -1200 + x, 500, now, .3, 0, &point), "drag");
            CHECK(point.x >= previous && point.x == x, "one-way motion reversed or predicted");
            previous = point.x;
            CHECK(!MLPointerReadDue(&state, now, true), "AppKit duplicate");
        }
        CHECK(state.settleAt >= last + .004 && MLPointerReadDue(&state, state.settleAt, false), "tail");
        CHECK(MLLivePointerMapToView(&map, -702, 500, state.settleAt, .3, 0, &point) && point.x == 498, "final position");
        map = MLLivePointerMapCalibrate(80, 700, 0, 0, false, 400, 200, 2);
        CHECK(!MLLivePointerMapToView(&map, 481, 600, 2, .3, 0, &point), "outside resized view");
        CHECK(MLLivePointerMapToView(&map, 470, 600, 2, .3, 0, &point) && point.x == 390, "re-entry");
    }
    if (!failures) puts("free-mouse-truth: 0 reverse steps");
    return failures != 0;
}
