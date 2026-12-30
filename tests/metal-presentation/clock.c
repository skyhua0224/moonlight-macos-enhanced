#include "MLPresentationClock.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    MLPresentationClock c = {0};
    MLResetPresentationClock(&c);
    unsigned long epoch = c.epoch;
    assert(!MLPresentationSample(&c, epoch, 0, true, 1));
    assert(!MLPresentationSample(&c, epoch, 0, true, 2));
    assert(!MLPresentationSample(&c, epoch, 0, false, 3));
    assert(!MLPresentationSample(&c, epoch, 0, true, 4));
    assert(!MLPresentationSample(&c, epoch, 0, true, 5));
    assert(MLPresentationSample(&c, epoch, 0, true, 6) == 6);
    assert(MLPresentationSample(&c, epoch, 0, true, 7) == 7);
    assert(MLPresentationSample(&c, epoch, 7.5, true, 8) == 7.5);
    for (int i = 0; i < 8; i++) assert(!MLPresentationSample(&c, epoch, 0, true, 9+i));
    MLResetPresentationClock(&c);
    assert(!MLPresentationSample(&c, epoch, 17, true, 18));
    for (int i = 0; i < 3; i++) assert(!MLPresentationSample(&c, epoch, 0, true, 19+i));
    assert(!MLPresentationSample(&c, c.epoch, 0, true, 22));
    assert(!MLPresentationSample(&c, c.epoch, 0, true, 23));
    assert(MLPresentationSample(&c, c.epoch, 0, true, 24) == 24);
    puts("PASS: failed GPU, persistent zero, real timestamps, display change, stale callbacks");
}
