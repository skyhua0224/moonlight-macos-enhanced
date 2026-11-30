#import <Foundation/Foundation.h>
#include <assert.h>
#include <malloc/malloc.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>

typedef void *PML_CONNECTION_CONTEXT;
typedef void *PDECODE_UNIT;
typedef struct { int marker; } LI_DS5_OUTPUT_EXTENSION;
#define DR_OK 0
typedef enum { LOG_D, LOG_I, LOG_W, LOG_E } LogLevel;

static PML_CONNECTION_CONTEXT ThreadContext;
static PML_CONNECTION_CONTEXT LiGetThreadConnectionContext(void) { return ThreadContext; }
static uint64_t LiGetMillis(void) { return 0; }

static NSUInteger PersistedLines;
static BOOL LoggerIsInputDiagnosticsEnabled(void) { return NO; }
static BOOL LoggerWouldLog(LogLevel level) { return YES; }
static void LoggerPersistMessage(LogLevel level, NSString *message) { PersistedLines++; }
static void LogMessage(LogLevel level, NSString *message) { PersistedLines++; }

// The renderer and the stream view controller autorelease objects while they
// handle a frame or an event, as the production ones do.
@interface VideoDecoderRenderer : NSObject
- (int)submitDecodeUnit:(PDECODE_UNIT)decodeUnit;
@end
@implementation VideoDecoderRenderer
- (int)submitDecodeUnit:(PDECODE_UNIT)decodeUnit {
    return [NSString stringWithFormat:@"frame %p", decodeUnit].length > 0 ? DR_OK : -1;
}
@end

@protocol ConnectionCallbacks <NSObject>
- (void)connectionStatusUpdate:(int)status;
- (void)ds5OutputExtension:(const LI_DS5_OUTPUT_EXTENSION *)output;
@end
@interface Callbacks : NSObject <ConnectionCallbacks>
@property NSUInteger statusUpdates;
@property NSUInteger ds5Outputs;
@end
@implementation Callbacks
- (void)connectionStatusUpdate:(int)status {
    if ([NSString stringWithFormat:@"status %d", status].length > 0) {
        self.statusUpdates++;
    }
}
- (void)ds5OutputExtension:(const LI_DS5_OUTPUT_EXTENSION *)output {
    assert(output->marker == 42);
    if ([NSString stringWithFormat:@"DualSense output marker %d", output->marker].length > 0) {
        self.ds5Outputs++;
    }
}
@end

@interface Connection : NSObject { @public
    os_unfair_lock _stateLock;
    VideoDecoderRenderer *_renderer;
    id<ConnectionCallbacks> _callbacks;
}
@end
@implementation Connection
- (instancetype)init {
    if ((self = [super init])) {
        _stateLock = OS_UNFAIR_LOCK_INIT;
        _renderer = [VideoDecoderRenderer new];
        _callbacks = [Callbacks new];
    }
    return self;
}
@end

// PRODUCTION_CODE

static size_t HeapInUse(void) {
    malloc_statistics_t stats;
    malloc_zone_statistics(NULL, &stats);
    return stats.size_in_use;
}

typedef struct {
    void (*call)(void);
    size_t growth;
} StreamThreadRun;

// Calls the callback on a plain pthread, like moonlight-common-c's threads, and
// measures the heap before the thread exits and drains anything left over.
static void *StreamThread(void *arg) {
    StreamThreadRun *run = arg;
    for (int i = 0; i < 1000; i++) {
        run->call();
    }
    size_t before = HeapInUse();
    for (int i = 0; i < 100000; i++) {
        run->call();
    }
    size_t after = HeapInUse();
    run->growth = after > before ? after - before : 0;
    return NULL;
}

static size_t GrowthOnStreamThread(void (*call)(void)) {
    StreamThreadRun run = { call, 0 };
    pthread_t thread;
    assert(pthread_create(&thread, NULL, StreamThread, &run) == 0);
    assert(pthread_join(thread, NULL) == 0);
    return run.growth;
}

static void CallLookup(void) { (void)CurrentConnection(); }
static void CallSubmitDecodeUnit(void) { assert(DrSubmitDecodeUnit((PDECODE_UNIT)0x10) == DR_OK); }
static void CallStatusUpdate(void) { ClConnectionStatusUpdate(1); }
static void CallLogMessage(void) { ClLogMessage("stream log %d\n", 42); }

static void CallDs5OutputExtension(void) {
    const LI_DS5_OUTPUT_EXTENSION output = { 42 };
    ClDs5OutputExtension(&output);
}

int main(void) {
    static int contextA, contextB;
    __weak Connection *weakA;
    __weak Connection *weakB;
    @autoreleasepool {
        Connection *a = [Connection new];
        Connection *b = [Connection new];
        weakA = a;
        weakB = b;
        RegisterConnection(&contextA, a);
        RegisterConnection(&contextB, b);
        assert(ConnectionForContext(&contextA) == a);
        assert(ConnectionForContext(&contextB) == b);
        assert(ConnectionForContext(NULL) == nil);
        UnregisterConnection(&contextA);
        assert(ConnectionForContext(&contextA) == nil);
        assert(ConnectionForContext(&contextB) == b);
    }
    assert(weakA == nil);

    ThreadContext = &contextB;
    const size_t limit = 1024 * 1024;
    struct { const char *name; void (*call)(void); } cases[] = {
        { "connection lookup", CallLookup },
        { "video decode unit", CallSubmitDecodeUnit },
        { "connection status update", CallStatusUpdate },
        { "common-c log message", CallLogMessage },
        { "DualSense output extension", CallDs5OutputExtension },
    };
    int failures = 0;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        size_t growth = GrowthOnStreamThread(cases[i].call);
        printf("%-26s heap growth over 100000 calls: %zu bytes\n", cases[i].name, growth);
        if (growth >= limit) {
            failures++;
        }
    }
    @autoreleasepool {
        assert(weakB != nil);
        Callbacks *callbacks = (Callbacks *)ConnectionGetCallbacksSnapshot(weakB);
        ClDs5OutputExtension(NULL);
        assert(callbacks.statusUpdates == 101000);
        assert(callbacks.ds5Outputs == 101000);
        assert(PersistedLines == 101000);
        UnregisterConnection(&contextB);
    }
    assert(weakB == nil);
    if (failures > 0) {
        fprintf(stderr, "FAIL: %d callback(s) kept autoreleased objects on a stream thread\n", failures);
        return 1;
    }
    printf("PASS\n");
    return 0;
}
