#import <Foundation/Foundation.h>
#include <stdatomic.h>

static const unsigned pollCount = 10000;
static _Atomic unsigned liveProbes[2];

@interface Probe : NSObject
- (instancetype)initForEvents:(BOOL)useEvents;
@end

@implementation Probe {
    BOOL _useEvents;
}

- (instancetype)initForEvents:(BOOL)useEvents {
    self = [super init];
    if (self) {
        _useEvents = useEvents;
        ++liveProbes[_useEvents];
    }
    return self;
}

- (void)dealloc {
    --liveProbes[_useEvents];
    [super dealloc];
}
@end

// Keep the production cancellation loop but skip sleeping between polls.
@interface FakeThread : NSObject
+ (void)sleepForTimeInterval:(NSTimeInterval)time;
@end

@implementation FakeThread
+ (void)sleepForTimeInterval:(NSTimeInterval)time {}
@end

@interface MLHostPathSignals : NSObject
+ (instancetype)shared;
- (void)start;
- (NSInteger)generation;
@end

@implementation MLHostPathSignals
+ (instancetype)shared { return nil; }
- (void)start {}
- (NSInteger)generation { return 0; }
@end

@interface MLNetworkQuiet : NSObject
+ (BOOL)isQuiet;
@end

@implementation MLNetworkQuiet
+ (BOOL)isQuiet { return NO; }
@end

@interface Worker : NSOperation
@property (nonatomic) BOOL useEvents;
@property (nonatomic, readonly) unsigned pollsCompleted;
@property (nonatomic, readonly) unsigned peakRetainedFromPriorPolls;
@end

@implementation Worker
- (void)simulatePoll {
    unsigned retained = liveProbes[self.useEvents];
    _peakRetainedFromPriorPolls = MAX(_peakRetainedFromPriorPolls, retained);
    [[[Probe alloc] initForEvents:self.useEvents] autorelease];
    if (++_pollsCompleted == pollCount) {
        [self cancel];
    }
}

// Model temporary objects from endpoint processing and from event responses.
- (void)discoverHost {
    if (!self.useEvents) {
        [self simulatePoll];
    }
}

- (BOOL)fsEventsEnabled { return self.useEvents; }

- (BOOL)longPollEvents {
    [self simulatePoll];
    return YES;
}

- (NSTimeInterval)backoffInterval { return 0.1; }

#define NSThread FakeThread
__MAIN__
#undef NSThread
@end

static BOOL RunPolls(NSOperationQueue *queue, BOOL useEvents) {
    Worker *worker = [Worker new];
    worker.useEvents = useEvents;
    [queue addOperation:worker];
    [worker waitUntilFinished];

    printf("%-16s cycles=%u peak-retained-from-prior-polls=%u\n",
           useEvents ? "event long poll" : "discovery round",
           worker.pollsCompleted, worker.peakRetainedFromPriorPolls);
    BOOL passed = worker.pollsCompleted == pollCount &&
                  worker.peakRetainedFromPriorPolls == 0;
    [worker release];
    return passed;
}

int main(void) {
    @autoreleasepool {
        NSOperationQueue *queue = [NSOperationQueue new];
        BOOL discoveryPassed = RunPolls(queue, NO);
        BOOL eventsPassed = RunPolls(queue, YES);
        [queue release];

        BOOL passed = discoveryPassed && eventsPassed;
        puts(passed ? "PASS" : "FAIL");
        return passed ? 0 : 1;
    }
}
