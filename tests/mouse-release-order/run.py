#!/usr/bin/env python3
"""Mouse button release order and GCMouse side buttons (#141).

Runs the production HIDSupport methods (extracted from Limelight/Input/HIDSupport+Pointer.m and the dispatch helper from
HIDSupport_Internal.h, so the test cannot drift from the code) against recorders. Needs clang and the GameController
framework (macOS):

    python3 tests/mouse-release-order/run.py [source-root]

Cases:
  release-behind-press   a press waits on a backed-up input queue when everything is released (input paused, capture
                         dropped): the host must see press then release, so the button ends up released.
  release-when-paused    the release is sent although input is no longer enabled: the press went out, so must the release.
  gcmouse-aux-buttons    a mouse with none, one or two side buttons registers without an exception, and each side
                         button that exists still sends X1 / X2.
"""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parents[2]
pointer = (root / 'Limelight/Input/HIDSupport+Pointer.m').read_text()
internal = (root / 'Limelight/Input/HIDSupport_Internal.h').read_text()


def extract(source, signature):
    a = source.index(signature)
    i = source.index('{', a) + 1
    depth = 1
    while depth:
        if source[i] == '{':
            depth += 1
        elif source[i] == '}':
            depth -= 1
        i += 1
    return source[a:i]


# Reconnect replaces HIDSupport: the touch runtime that carries the video size to it must be rebuilt, and torn down
# while the old stream can still take its releases.
reconnect = extract((root / 'Limelight/macOS/ViewControllers/StreamViewController+Diagnostics.m').read_text(),
                    '- (void)attemptReconnectWithReason:')
if not -1 < reconnect.find('[self tearDownDirectTouchInput]') < reconnect.find('streamMan stopStream'):
    raise SystemExit('FAIL reconnect keeps the touch runtime of the replaced input object')

methods = '\n'.join(extract(pointer, s) for s in (
    '- (void)invalidatePendingFreeMouseMotion',
    '- (void)setFreeMousePointerActive:',
    '- (void)invalidateFreeMouseLivePointerMap',
    '- (BOOL)readFreeMouseAt:',
    '- (void)updateFreeMouseVideoSize:',
    '- (BOOL)absoluteMousePayloadForViewPoint:',
    '- (void)dispatchPendingCoalescedAbsolutePointerPosition',
    '- (void)sendCoalescedAbsoluteMousePositionForViewPoint:',
    '- (void)sendAbsoluteMousePositionForViewPoint:',
    '- (void)sendMouseButton:',
    '- (void)releaseAllPressedMouseButtons {',
    '- (void)mouseDown:(NSEvent *)event withButton:(int)button {',
    '- (void)mouseUp:(NSEvent *)event withButton:(int)button {',
    '- (void)sendControllerMouseButton:',
    '-(void)registerMouseCallbacks:(GCMouse *)mouse',
))
helpers = '\n'.join((
    extract((root / 'Limelight/Input/MLTouchCore.m').read_text(), 'CGRect MLTouchVideoRect('),
    extract(pointer, 'static BOOL HIDReadGlobalPointerLocation'),
    extract(pointer, 'static NSMapTable<GCMouse *, HIDSupport *> *HIDGCMouseCallbackOwners(void)'),
    extract(internal, 'static inline CGFloat HIDAbsoluteMouseReferencePrecisionScale'),
    extract(internal, 'static inline BOOL HIDAbsoluteMousePositionForViewPoint'),
    extract(internal, 'static inline void HIDDispatchInput('),
    extract(internal, 'static inline uint32_t HIDMouseButtonBitForButton('),
))

program = r'''#import <Cocoa/Cocoa.h>
#include "FreeMouseLivePointer.h"
#define HIDInvalidateCoreHIDFreeMouseAbsoluteSync(s) ((void)0)
#import <GameController/GameController.h>
#include <assert.h>
#include <unistd.h>

enum { BUTTON_LEFT = 1, BUTTON_MIDDLE = 2, BUTTON_RIGHT = 3, BUTTON_X1 = 4, BUTTON_X2 = 5 };
enum { BUTTON_ACTION_PRESS = 0x07, BUTTON_ACTION_RELEASE = 0x08 };
typedef struct FakeConnection { int unused; } *PML_CONNECTION_CONTEXT;
typedef struct FakeInputContext { PML_CONNECTION_CONTEXT connectionContext; } *PML_INPUT_STREAM_CONTEXT;
#define LOG_I 0
#define Log(...) ((void)0)
@class HIDSupport;

static NSMutableArray<NSString *> *sent;
static NSLock *sentLock;
static PML_CONNECTION_CONTEXT threadContext;
static PML_CONNECTION_CONTEXT LiGetThreadConnectionContext(void) { return threadContext; }
static void LiSetThreadConnectionContext(PML_CONNECTION_CONTEXT c) { threadContext = c; }
static void LiSendMouseButtonEventCtx(PML_INPUT_STREAM_CONTEXT ctx, char action, int button) {
    [sentLock lock];
    [sent addObject:[NSString stringWithFormat:@"%s %d", action == BUTTON_ACTION_PRESS ? "PRESS  " : "RELEASE", button]];
    [sentLock unlock];
}

static uint64_t arrived;
static uint64_t LiGetMillis(void) { return 0; }
static void LiSendMousePositionEventCtx(PML_INPUT_STREAM_CONTEXT ctx, short x, short y, short w, short h) {
    arrived = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    [sentLock lock];
    [sent addObject:[NSString stringWithFormat:@"%d,%d/%d,%d", x, y, w, h]];
    [sentLock unlock];
}

@interface SettingsClass : NSObject
+ (BOOL)swapMouseButtonsFor:(NSString *)uuid;
@end
@implementation SettingsClass
+ (BOOL)swapMouseButtonsFor:(NSString *)uuid { return NO; }
@end

@interface FakeHost : NSObject
@property NSString *uuid;
@end
@implementation FakeHost
@end

@interface FakeTouchpad : NSObject
@end
@implementation FakeTouchpad
- (BOOL)shouldSuppressPointerMotion { return NO; }
- (BOOL)consumeMouseButton:(int)button pressed:(BOOL)pressed { return NO; }
@end

static struct FakeInputContext fakeInput;
static inline PML_INPUT_STREAM_CONTEXT HIDInputContext(id support) { return &fakeInput; }
#define HIDValidateInputContext(ctx, operation) ((ctx) != NULL)

@interface HIDSupport : NSObject
@property dispatch_queue_t inputQueue;
@property NSObject *inputDiagnosticsLock;
@property BOOL inputDiagnosticsEnabled;
@property NSUInteger inputDiagnosticsAbsoluteDuplicateSkips;
@property (nonatomic) short lastAbsolutePointerHostX;
@property (nonatomic) short lastAbsolutePointerHostY;
@property (nonatomic) short lastAbsolutePointerReferenceWidth;
@property (nonatomic) short lastAbsolutePointerReferenceHeight;
@property (nonatomic) uint64_t lastAbsolutePointerAtMs;
@property (nonatomic, copy) NSString *lastAbsolutePointerSource;
@property CGSize freeMouseVideoSize;
@property uint64_t freeMouseGeneration;
@property NSObject *freeMousePointerLock;
@property (atomic) BOOL pendingCoalescedAbsolutePointerValid;
@property (nonatomic) short pendingCoalescedAbsolutePointerHostX;
@property (nonatomic) short pendingCoalescedAbsolutePointerHostY;
@property (nonatomic) short pendingCoalescedAbsolutePointerReferenceWidth;
@property (nonatomic) short pendingCoalescedAbsolutePointerReferenceHeight;
@property (nonatomic, copy) NSString *pendingCoalescedAbsolutePointerSource;

@property BOOL shouldSendInputEvents;
@property uint32_t pressedMouseButtonsMask;
@property BOOL useGCMouse, freeMouseSamplingActive;
@property (copy) void (^gcPointerModifierHandler)(void);
@property FakeHost *host;
@property FakeTouchpad *precisionTouchpad;
@property (copy) BOOL (^directTouchGCMouseButtonGate)(int, BOOL, NSTimeInterval);
@property double mouseDeltaX;
@property double mouseDeltaY;
- (void)recordMouseButtonDiagnosticsAction:(NSString *)action button:(int)button mask:(uint32_t)mask synthetic:(BOOL)synthetic;
- (void)handleGCMouseScrollValueY:(float)value;
- (void)releaseAllPressedMouseButtons;
- (void)mouseDown:(NSEvent *)event withButton:(int)button;
- (void)registerMouseCallbacks:(GCMouse *)mouse;
@end
''' + helpers + r'''

@implementation HIDSupport { MLPointerSampling _sampling; MLLivePointerMap _map; }
- (MLLivePointerMap *)freeMouseLivePointerMapState { return &_map; }
- (MLPointerSampling *)freeMouseSamplingState { return &_sampling; }
- (instancetype)init {
    self = [super init];
    _inputQueue = dispatch_queue_create("test.input", DISPATCH_QUEUE_SERIAL);
    _freeMousePointerLock = [NSObject new];
    _inputDiagnosticsLock = [NSObject new];
    _host = [FakeHost new];
    _precisionTouchpad = [FakeTouchpad new];
    _shouldSendInputEvents = YES;
    return self;
}
- (void)recordMouseButtonDiagnosticsAction:(NSString *)action button:(int)button mask:(uint32_t)mask synthetic:(BOOL)synthetic {}
- (void)handleGCMouseScrollValueY:(float)value {}
- (void)recordAbsoluteInputDiagnosticsFrom:(NSString *)tag x:(short)x y:(short)y width:(short)w height:(short)h {
    self.lastAbsolutePointerHostX = x;
    self.lastAbsolutePointerHostY = y;
    self.lastAbsolutePointerReferenceWidth = w;
    self.lastAbsolutePointerReferenceHeight = h;
}
''' + methods + r'''
@end

@interface FakeButton : NSObject
@property (copy) void (^pressedChangedHandler)(id button, float value, BOOL pressed);
@end
@implementation FakeButton
@end
@interface FakeMouseInput : NSObject
@property (copy) id mouseMovedHandler;
@property FakeButton *leftButton, *middleButton, *rightButton;
@property NSArray<FakeButton *> *auxiliaryButtons;
@property id scroll;
@end
@implementation FakeMouseInput
- (instancetype)initWithAuxiliaryButtons:(NSArray<FakeButton *> *)aux {
    self = [super init];
    _leftButton = [FakeButton new]; _middleButton = [FakeButton new]; _rightButton = [FakeButton new];
    _auxiliaryButtons = aux;
    return self;
}
@end
@interface FakeMouse : NSObject
@property FakeMouseInput *mouseInput;
@end
@implementation FakeMouse
@end

static int failures;
static void expect(const char *name, BOOL ok, NSString *detail) {
    printf("%s: %s\n", ok ? "PASS" : "FAIL", name);
    if (!ok) { failures++; printf("  %s\n", detail.UTF8String); }
}
static NSString *drainSent(HIDSupport *hid) {
    dispatch_sync(hid.inputQueue, ^{});
    [sentLock lock];
    NSString *joined = [sent componentsJoinedByString:@" | "];
    [sent removeAllObjects];
    [sentLock unlock];
    return joined;
}

static int compareTime(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

int main(void) { @autoreleasepool {
    sent = [NSMutableArray array];
    sentLock = [NSLock new];
    if (getenv("MEASURE")) {
        HIDSupport *hid = [HIDSupport new];
        [hid setFreeMousePointerActive:YES];
        CGPoint pos;
        assert(HIDReadGlobalPointerLocation(&pos));
        uint64_t elapsed[1000];
        for (int i = 0; i < 1000; ++i) {
            // Move the fixture origin, never the system cursor.
            usleep(1000);
            double now = NSProcessInfo.processInfo.systemUptime;
            *[hid freeMouseLivePointerMapState] = MLLivePointerMapCalibrate(pos.x, pos.y, 100 + i, 500, NO, 1600, 1000, now);
            uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            @synchronized (hid.freeMousePointerLock) { assert([hid readFreeMouseAt:now motion:YES]); }
            dispatch_sync(hid.inputQueue, ^{});
            assert(arrived >= start);
            elapsed[i] = arrived - start;
        }
        drainSent(hid);
        qsort(elapsed, 1000, sizeof(uint64_t), compareTime);
        printf("Quartz trigger to input recorder n=1000 us p50 %.2f p99 %.2f\n", elapsed[500]/1000., elapsed[990]/1000.);
    }
    {
        HIDSupport *hid = [HIDSupport new];
        NSSize size = NSMakeSize(100, 100);
        dispatch_suspend(hid.inputQueue);
        for (int i = 1; i <= 3; ++i) {
            [hid sendCoalescedAbsoluteMousePositionForViewPoint:NSMakePoint(i, 50) referenceSize:size
                                                 clampToBounds:YES sourceTag:@"motion"];
            if (i == 3) [hid sendAbsoluteMousePositionForViewPoint:NSMakePoint(30, 50) referenceSize:size clampToBounds:YES];
            else [hid sendMouseButton:1 pressed:i == 1 syncedToViewPoint:NSMakePoint(i * 10, 50)
                        referenceSize:size clampToBounds:YES];
        }
        [hid sendCoalescedAbsoluteMousePositionForViewPoint:NSMakePoint(40, 50) referenceSize:size
                                             clampToBounds:YES sourceTag:@"motion"];
        dispatch_resume(hid.inputQueue);
        NSString *order = drainSent(hid);
        expect("movement cannot cross buttons or sync",
               [order isEqualToString:@"80,400/800,800 | PRESS   1 | 160,400/800,800 | RELEASE 1 | 240,400/800,800 | 320,400/800,800"], order);
    }
    {
        HIDSupport *hid = [HIDSupport new];
        [hid updateFreeMouseVideoSize:CGSizeMake(1920, 1080) stretch:NO];
        NSSize size = NSMakeSize(1600, 1000);
        [hid sendAbsoluteMousePositionForViewPoint:NSMakePoint(0, 950) referenceSize:size clampToBounds:YES];
        // Re-entry sync precedes capture.
        [hid setFreeMousePointerActive:YES];
        [hid sendMouseButton:1 pressed:YES syncedToViewPoint:NSMakePoint(1600, 50) referenceSize:size clampToBounds:YES];
        NSString *order = drainSent(hid);
        expect("letterbox corners", [order isEqualToString:@"0,0/12800,7200 | 12799,7199/12800,7200 | PRESS   1"], order);
        size = NSMakeSize(1800, 900);
        [hid sendMouseButton:1 pressed:NO syncedToViewPoint:NSMakePoint(100, 900) referenceSize:size clampToBounds:YES];
        [hid sendCoalescedAbsoluteMousePositionForViewPoint:NSMakePoint(1700, 0) referenceSize:size
                                             clampToBounds:YES sourceTag:@"motion"];
        order = drainSent(hid);
        expect("pillarbox corners", [order isEqualToString:@"0,0/12800,7200 | RELEASE 1 | 12799,7199/12800,7200"], order);
        [hid updateFreeMouseVideoSize:CGSizeMake(1920, 1080) stretch:YES];
        [hid sendAbsoluteMousePositionForViewPoint:NSMakePoint(100, 900) referenceSize:size clampToBounds:YES];
        order = drainSent(hid);
        expect("stretched picture", [order isEqualToString:@"800,0/14400,7200"], order);
    }
    {   // A press is still queued behind a backed-up queue when everything is released.
        HIDSupport *hid = [HIDSupport new];
        dispatch_semaphore_t gate = dispatch_semaphore_create(0);
        dispatch_async(hid.inputQueue, ^{ dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER); });
        [hid mouseDown:nil withButton:BUTTON_LEFT];
        [hid releaseAllPressedMouseButtons];
        dispatch_semaphore_signal(gate);
        NSString *order = drainSent(hid);
        expect("release-behind-press: the host sees press, then release", [order isEqualToString:@"PRESS   1 | RELEASE 1"],
               [NSString stringWithFormat:@"host saw: %@", order]);
        expect("release-behind-press: nothing is left marked as pressed", hid.pressedMouseButtonsMask == 0, @"mask not cleared");
    }
    {   // Input already off: the press went out earlier, so the release must too.
        HIDSupport *hid = [HIDSupport new];
        [hid mouseDown:nil withButton:BUTTON_RIGHT];
        [hid mouseDown:nil withButton:BUTTON_X1];
        drainSent(hid);
        hid.shouldSendInputEvents = NO;
        [hid releaseAllPressedMouseButtons];
        NSString *order = drainSent(hid);
        expect("release-when-paused: right and X1 are released although input is off",
               [order isEqualToString:@"RELEASE 3 | RELEASE 4"], [NSString stringWithFormat:@"host saw: %@", order]);
    }
    {   // Nothing pressed: nothing is sent.
        HIDSupport *hid = [HIDSupport new];
        [hid releaseAllPressedMouseButtons];
        expect("nothing pressed sends nothing", [drainSent(hid) isEqualToString:@""], @"sent something");
    }
    for (NSNumber *count in @[@0, @1, @2]) {   // GCMouse side buttons
        HIDSupport *hid = [HIDSupport new];
        hid.useGCMouse = YES;
        NSMutableArray<FakeButton *> *aux = [NSMutableArray array];
        for (int i = 0; i < count.intValue; i++) [aux addObject:[FakeButton new]];
        FakeMouse *mouse = [FakeMouse new];
        mouse.mouseInput = [[FakeMouseInput alloc] initWithAuxiliaryButtons:aux];
        BOOL raised = NO;
        NSString *why = @"";
        @try { [hid registerMouseCallbacks:(GCMouse *)mouse]; }
        @catch (NSException *e) { raised = YES; why = [NSString stringWithFormat:@"%@: %@", e.name, e.reason]; }
        NSString *name = [NSString stringWithFormat:@"gcmouse-aux-buttons: a mouse with %d side button(s) registers", count.intValue];
        expect(name.UTF8String, !raised, why);
        if (raised) continue;
        dispatch_semaphore_t gate = dispatch_semaphore_create(0);
        dispatch_async(hid.inputQueue, ^{
            dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER);
            [sent addObject:@"MODIFIER"];
        });
        FakeButton *left = mouse.mouseInput.leftButton;
        left.pressedChangedHandler(left, 1, YES);
        left.pressedChangedHandler(left, 0, NO);
        dispatch_semaphore_signal(gate);
        NSString *order = drainSent(hid);
        expect("GC buttons follow queued modifiers", [order isEqual:@"MODIFIER | PRESS   1 | RELEASE 1"], order);
        __weak HIDSupport *target = hid;
        hid.gcPointerModifierHandler = ^{ dispatch_async(target.inputQueue, ^{ [sent addObject:@"COMMAND"]; }); };
        left.pressedChangedHandler(left, 1, YES);
        hid.shouldSendInputEvents = NO;
        [hid releaseAllPressedMouseButtons];
        order = drainSent(hid);
        expect("a held Command goes before a GC press, which release-all lets go",
               [order isEqual:@"COMMAND | PRESS   1 | RELEASE 1"], order);
        hid.shouldSendInputEvents = YES;
        hid.gcPointerModifierHandler = nil;
        for (int i = 0; i < count.intValue; i++) {
            aux[i].pressedChangedHandler(aux[i], 1, YES);
            aux[i].pressedChangedHandler(aux[i], 0, NO);
        }
        NSString *got = drainSent(hid);
        NSString *want = count.intValue == 0 ? @"" : count.intValue == 1 ? @"PRESS   4 | RELEASE 4"
                                                                         : @"PRESS   4 | RELEASE 4 | PRESS   5 | RELEASE 5";
        NSString *name2 = [NSString stringWithFormat:@"gcmouse-aux-buttons: %d side button(s) still send X1/X2", count.intValue];
        hid.shouldSendInputEvents = YES;
        expect(name2.UTF8String, [got isEqualToString:want], [NSString stringWithFormat:@"host saw: %@", got]);
    }
    if (failures) { printf("%d case(s) failed\n", failures); return 1; }
    puts("all cases passed");
    return 0;
} }
'''

with tempfile.TemporaryDirectory(prefix='mouse-release-') as tmp:
    p = Path(tmp)
    (p / 'test.m').write_text(program)
    subprocess.run(['clang', '-I', str(root / 'Limelight/Input'), '-fobjc-arc', '-Wno-unused-function', '-Wno-incomplete-implementation',
                    '-framework', 'Foundation', '-framework', 'GameController', '-framework', 'AppKit', '-framework', 'CoreGraphics',
                    str(p / 'test.m'), '-o', str(p / 'test')], check=True)
    raise SystemExit(subprocess.run([str(p / 'test')]).returncode)
