#ifndef MLDrawableTiming_h
#define MLDrawableTiming_h

#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

// The two handlers may run in either order. Keep only scalar results between
// them, never a drawable or a command buffer. Real timestamps need no wait.
static inline void MLObserveDrawable(id<MTLDrawable> drawable, id<MTLCommandBuffer> commands,
                                     NSObject *owner, BOOL probe,
                                     void (^sample)(double, BOOL, double), void (^ready)(void)) {
    __weak NSObject *weakOwner = owner;
    __block BOOL finished = NO, succeeded = NO;
    __block double zeroAt = 0;
    if (probe) {
        [commands addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
            NSObject *lock = weakOwner;
            if (!lock) return;
            @synchronized (lock) {
                finished = YES;
                succeeded = buffer.status == MTLCommandBufferStatusCompleted;
                if (succeeded) ready();
                if (zeroAt > 0) sample(0, succeeded, zeroAt);
            }
        }];
    }
    [drawable addPresentedHandler:^(id<MTLDrawable> frame) {
        NSObject *lock = weakOwner;
        if (!lock) return;
        double now = CACurrentMediaTime();
        @synchronized (lock) {
            if (frame.presentedTime == 0 && probe && !finished) zeroAt = now;
            else sample(frame.presentedTime, succeeded, now);
        }
    }];
}
#endif
