#import "MLDrawableTiming.h"
#include <assert.h>

// Drive the actual two-handler join without a display or GPU submission.
@interface FakeFrame : NSObject
@property(nonatomic) CFTimeInterval presentedTime;
@property(nonatomic) MTLCommandBufferStatus status;
@property(nonatomic, copy) MTLDrawablePresentedHandler presented;
@property(nonatomic, copy) MTLCommandBufferHandler completed;
@end
@implementation FakeFrame
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)handler { self.presented = handler; }
- (void)addCompletedHandler:(MTLCommandBufferHandler)handler { self.completed = handler; }
@end

int main(void) { @autoreleasepool {
    for (int flags = 0; flags < 8; flags++) {
        FakeFrame *f = [FakeFrame new];
        f.presentedTime = flags & 1 ? 7 : 0;
        f.status = flags & 2 ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError;
        __block int samples = 0, ready = 0;
        __block BOOL success = NO;
        MLObserveDrawable((id)f, (id)f, f, YES, ^(double time, BOOL ok, double callback) {
            assert(time == (flags & 1 ? 7 : 0) && callback > 0);
            samples++;
            success = ok;
        }, ^{ ready++; });
        if (flags & 4) {
            f.presented((id)f);
            assert(samples == (flags & 1));
            f.completed((id)f);
        } else {
            f.completed((id)f);
            assert(!samples);
            f.presented((id)f);
        }
        assert(samples == 1 && ready == !!(flags & 2));
        if (!f.presentedTime) assert(success == ready);
    }
    puts("PASS: both callback orders, valid and missing timestamps, GPU success and failure");
} }
