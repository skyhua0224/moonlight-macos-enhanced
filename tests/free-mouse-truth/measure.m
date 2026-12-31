// Read-only Quartz sampling cost. Run via run.sh with MEASURE=1 on macOS.
#import <CoreGraphics/CoreGraphics.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include "FreeMouseLivePointer.h"

static int compare(const void *a, const void *b) {
    double delta = *(const double *)a - *(const double *)b;
    return (delta > 0) - (delta < 0);
}

int main(void) {
    MLPointerSampling sample = {0};
    double timings[2000];
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    clock_t cpu = clock();
    for (int i = 0; i < 2000; ++i) {
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        while (!MLPointerReadDue(&sample, now * 1e-9, true)) {
            usleep((useconds_t)((sample.nextReadNs - now + 999) / 1000));
            now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        }
        CGEventRef event = CGEventCreate(NULL);
        if (!event) return 1;
        CGPoint point = CGEventGetLocation(event);
        CFRelease(event);
        if (!isfinite(point.x) || !isfinite(point.y)) return 1;
        timings[i] = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - now) / 1000.0;
    }
    double seconds = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) * 1e-9;
    double used = (double)(clock() - cpu) / CLOCKS_PER_SEC;
    qsort(timings, 2000, sizeof(double), compare);
    printf("Quartz n=2000 %.1f Hz CPU %.3f s / %.3f s (%.2f%% core) read us p50 %.2f p99 %.2f\n",
           2000 / seconds, used, seconds, 100 * used / seconds, timings[1000], timings[1980]);
}
