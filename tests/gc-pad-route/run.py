#!/usr/bin/env python3
"""Which GameController pads does ControllerSupport take while the stream runs with the HID driver ("DualSense-only")?

Extracts the real pad-classification methods from Limelight/Input/ControllerSupport.m (the same way tests/capslock does) into
a recorder class, feeds it real GCXboxGamepad / GCDualSenseGamepad objects wrapped in fake controllers, and runs the
1 s pad scan for a number of ticks. It prints the log lines the scan writes and the tick at which a pad was attached.

  python3 tests/gc-pad-route/run.py [--root <tree>]    (--root points at another checkout, e.g. the baseline, to run the same cases there)
Needs macOS (GameController framework). Issue #139: with the HID driver and no DualSense, an Xbox pad over Bluetooth LE that
IOHIDManager cannot parse was dropped by both paths ("DualSense-only=1 ... 0 assigned").
"""
import argparse
import subprocess
import sys
import tempfile
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("--root", default=str(Path(__file__).resolve().parents[2]))
args = parser.parse_args()
root = Path(args.root)


def extract_method(source, signature):
    a = source.index(signature)
    i = source.index("{", a) + 1
    depth = 1
    while depth:
        if source[i] == "{":
            depth += 1
        elif source[i] == "}":
            depth -= 1
        i += 1
    return source[a:i]


src = (root / "Limelight/Input/ControllerSupport.m").read_text()
methods = []
for signature in ("+(bool) isSupportedGamepad:", "- (BOOL)isDualSenseGCController:", "- (BOOL)acceptsGCController:",
                  "- (void)considerHIDFallbackForGCController:", "- (void)releaseHIDFallbackPadsToHIDDriver", "- (void)warnIfHIDSilentForGCController:",
                  "- (Controller *)limeControllerForGC:",
                  "- (void)scanForControllers:"):
    if signature in src:
        methods.append(extract_method(src, signature))
family_fn = extract_method(src, "static pad_family ControllerPadFamily(").replace("GCController *controller", "FakePad *controller")
body = "\n\n".join(methods)
body = body.replace("[GCController controllers]", "self.fakeList")
body = body.replace("CFAbsoluteTimeGetCurrent()", "gFakeNow")
body = body.replace("_rawHID.hasDevice ? 1u : 0u", "0u").replace("_rawHID.hasDevice ? 1 : 0", "0")
# the scan reaches the timer only to read its argument; attachGCController:via: is recorded below
body = body.replace("#if", "//#if")
body = body.replace("ds5_pad_active_mask((unsigned)_controllerNumbers)", "ds5_pad_active_mask((unsigned)_controllerNumbers)")

harness = r'''
#import <Foundation/Foundation.h>
#import <GameController/GameController.h>
#import "DS5PadPresence.h"
#import "PadIdentity.h"

typedef enum { LOG_D, LOG_I, LOG_W, LOG_E } LogLevel;
static NSMutableArray<NSString *> *gLog;
static CFAbsoluteTime gFakeNow;   // one scan = one second
void Log(LogLevel level, NSString *fmt, ...) {
    va_list args; va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    [gLog addObject:[NSString stringWithFormat:@"%s %@", level == LOG_W ? "WARN" : "INFO", line]];
}

@interface Controller : NSObject
@property(nonatomic, strong) id gamepad;
@property(nonatomic) NSInteger playerIndex;
@property(nonatomic) BOOL controllerAnnounced;
@property(nonatomic) BOOL hasSentGamepadState;
@end
@implementation Controller
@end

// What GCController exposes to the code under test.
@interface FakePad : NSObject
@property(nonatomic, strong) id extendedGamepad;
@property(nonatomic, strong) id gamepad;
@property(nonatomic, copy) NSString *vendorName;
@property(nonatomic, copy) NSString *productCategory;
@end
@implementation FakePad
@end

// What the release path talks to besides GameController: the host packet and the stream context.
typedef void *PML_INPUT_STREAM_CONTEXT;
static int gRemovalPackets;
static int gRemovalPlayer = -1;
static int gRemovalMask = -1;
static PML_INPUT_STREAM_CONTEXT ControllerInputContext(id support) { return (PML_INPUT_STREAM_CONTEXT)0x1; }
static BOOL LiInputContextIsInitialized(PML_INPUT_STREAM_CONTEXT ctx) { return ctx != NULL; }
static void LiSendMultiControllerEventCtx(PML_INPUT_STREAM_CONTEXT ctx, unsigned short player, unsigned short mask, int buttons, unsigned char lt,
                                          unsigned char rt, short lx, short ly, short rx, short ry) {
    gRemovalPackets++;
    gRemovalPlayer = player;
    gRemovalMask = mask;
}

@protocol FakePresenceDelegate <NSObject>
- (void)gamepadPresenceChanged;
@end

@interface ControllerSupport : NSObject {
    char _controllerNumbers;
    NSLock *_controllerStreamLock;
    id<FakePresenceDelegate> _presenceDelegate;
    BOOL _dualSenseOnly;
    NSHashTable<GCController *> *_hidFallbackPads;
    NSMapTable<GCController *, NSNumber *> *_unclaimedScans;
    NSMapTable<GCController *, NSNumber *> *_firstListedAt;
    NSHashTable<GCController *> *_hidSilenceWarned;
    NSMutableDictionary *_controllers;
    NSUInteger _lastScanSignature;
    CFAbsoluteTime _lastScanLog;
}
@property(nonatomic, copy) BOOL (^hidReportSeenProvider)(void);
@property(nonatomic, copy) NSUInteger (^hidInputCountProvider)(void);
@property(nonatomic, copy) NSString * (^hidDiagnosticProvider)(void);
@property(nonatomic, strong) NSArray *fakeList;
@property(nonatomic, strong) NSMutableArray<NSString *> *attached;
@property(nonatomic) int unregisterCalls;
@property(nonatomic) int hapticsCleanups;
@property(nonatomic) int presenceChanges;
- (instancetype)initDualSenseOnly:(BOOL)only;
- (void)releaseHIDFallbackPadsToHIDDriver;
- (void)preassignPlayer0;
- (NSUInteger)assignedCount;
+ (bool)isSupportedGamepad:(id)controller;
- (BOOL)isDualSenseGCController:(id)controller;
- (void)scanForControllers:(NSTimer *)timer;
@end

@implementation ControllerSupport
- (instancetype)initDualSenseOnly:(BOOL)only {
    self = [super init];
    _dualSenseOnly = only;
    _controllers = [NSMutableDictionary dictionary];
    _controllerStreamLock = [[NSLock alloc] init];
    self.attached = [NSMutableArray array];
    return self;
}
- (NSUInteger)assignedCount { return _controllers.count; }
- (void)unregisterControllerCallbacks:(id)controller { self.unregisterCalls++; }
- (void)cleanupControllerHaptics:(id)controller { self.hapticsCleanups++; }
- (void)updateAutoOnScreenControlMode {}
- (void)gamepadPresenceChanged { self.presenceChanges++; }
- (void)setPresenceToSelf { _presenceDelegate = (id)self; }
- (void)preassignPlayer0 {   // another pad (a DualSense through GameController) already holds player 0
    Controller *other = [[Controller alloc] init];
    other.playerIndex = 0;
    _controllers[@0] = other;
    _controllerNumbers |= 1;
}
- (void)setAnnouncedForPlayer:(NSInteger)player {
    ((Controller *)_controllers[@(player)]).controllerAnnounced = YES;
}
- (void)attachGCController:(GCController *)controller via:(NSString *)via {
    if (![self acceptsGCController:controller]) return;   // the real method starts the same way
    if ([self limeControllerForGC:controller] != nil) return;
    Controller *lime = [[Controller alloc] init];
    lime.gamepad = controller;
    lime.playerIndex = (NSInteger)_controllers.count;
    _controllers[@(lime.playerIndex)] = lime;
    _controllerNumbers |= (1 << lime.playerIndex);
    [self.attached addObject:via];
}

''' + body + r'''
@end

static FakePad *pad(Class gamepadClass, NSString *vendor, NSString *category) {
    FakePad *p = [[FakePad alloc] init];
    p.extendedGamepad = [[gamepadClass alloc] init];
    p.vendorName = vendor;
    p.productCategory = category;
    return p;
}

static int failures = 0;
#define CHECK(cond) do { if (!(cond)) { printf("    FAIL: %s\n", #cond); failures++; } } while (0)

// Runs `ticks` scans; hidSeenFrom is the first tick at which the HID driver has parsed a report (0 = never).
// hidInputsFrom is the first tick at which IOHIDManager delivered any input value or report at all (0 = never); a pad
// the HID driver cannot parse is typically silent for the parser (hidSeenFrom 0) yet may still deliver values.
static int run(const char *title, BOOL dualSenseOnly, FakePad *p, int ticks, int hidSeenFrom, int hidInputsFrom) {
    gLog = [NSMutableArray array];
    ControllerSupport *cs = [[ControllerSupport alloc] initDualSenseOnly:dualSenseOnly];
    __block int tick = 0;
    cs.hidReportSeenProvider = ^BOOL{ return hidSeenFrom > 0 && tick >= hidSeenFrom; };
    cs.hidInputCountProvider = ^NSUInteger{ return hidInputsFrom > 0 && tick >= hidInputsFrom ? 50 : 0; };
    cs.hidDiagnosticProvider = ^NSString *{ return @"HID side: test"; };
    cs.fakeList = @[p];
    int attachedAt = 0;
    for (tick = 1; tick <= ticks; tick++) {
        gFakeNow = 1000.0 + tick;
        [cs scanForControllers:nil];
        if (attachedAt == 0 && cs.attached.count > 0) attachedAt = tick;
    }
    printf("  %s\n    pad: %s / %s, DualSense-only=%d, HID report seen from tick %d, HID input from tick %d -> %s\n", title, p.vendorName.UTF8String,
           p.productCategory.UTF8String, dualSenseOnly, hidSeenFrom, hidInputsFrom,
           attachedAt ? [NSString stringWithFormat:@"attached at tick %d via %@", attachedAt, cs.attached.firstObject].UTF8String
                      : "not attached by GameController");
    for (NSString *line in gLog) printf("      log: %s\n", line.UTF8String);
    return attachedAt;
}

// The HID driver parses its first value at tick `hidFrom`: it calls the release first (what HIDSupport's handler does), then its
// gate opens (the provider turns YES). Returns the support object after `ticks` scans.
static ControllerSupport *runHandoff(const char *title, FakePad *p, int ticks, int hidFrom, NSInteger announcedPlayer, BOOL player0Taken) {
    gLog = [NSMutableArray array];
    gRemovalPackets = 0;
    gRemovalPlayer = -1;
    gRemovalMask = -1;
    ControllerSupport *cs = [[ControllerSupport alloc] initDualSenseOnly:YES];
    [cs setPresenceToSelf];
    if (player0Taken) [cs preassignPlayer0];
    __block int tick = 0;
    cs.hidReportSeenProvider = ^BOOL{ return tick >= hidFrom; };
    cs.hidInputCountProvider = ^NSUInteger{ return tick >= hidFrom ? 50 : 0; };
    cs.hidDiagnosticProvider = ^NSString *{ return @"HID side: test"; };
    cs.fakeList = @[p];
    for (tick = 1; tick <= ticks; tick++) {
        gFakeNow = 1000.0 + tick;
        if (tick == hidFrom) {
            if (announcedPlayer >= 0) [cs setAnnouncedForPlayer:announcedPlayer];
            [cs releaseHIDFallbackPadsToHIDDriver];
        }
        [cs scanForControllers:nil];
    }
    printf("  %s\n    attached %lu time(s), assigned now %lu, released callbacks %d, removal packets %d\n", title, (unsigned long)cs.attached.count,
           (unsigned long)[cs assignedCount], cs.unregisterCalls, gRemovalPackets);
    for (NSString *line in gLog) printf("      log: %s\n", line.UTF8String);
    return cs;
}

FAMILY_FN_HERE

int main(void) {
    @autoreleasepool {
        FakePad *xbox = pad([GCXboxGamepad class], @"Xbox Wireless Controller", @"Xbox One");
        FakePad *ds5 = pad([GCDualSenseGamepad class], @"DualSense Wireless Controller", @"DualSense");
        // The make of a pad is what its arrival announces (#139): an Xbox pad is never a PlayStation pad, a DualSense never
        // an Xbox pad, whatever the session declared; a pad of unknown make follows the declared type.
        printf("Pad make for the arrival:\n");
        CHECK(ControllerPadFamily(xbox) == PAD_FAMILY_XBOX);
        CHECK(ControllerPadFamily(ds5) == PAD_FAMILY_PLAYSTATION);
        CHECK(ControllerPadFamily(pad([GCDualShockGamepad class], @"Wireless Controller", @"DualShock 4")) == PAD_FAMILY_PLAYSTATION);
        CHECK(ControllerPadFamily(pad([NSObject class], @"Xbox Wireless Controller", @"Xbox 360")) == PAD_FAMILY_XBOX);
        CHECK(ControllerPadFamily(pad([NSObject class], @"8BitDo", @"Switch Pro Controller")) == PAD_FAMILY_NINTENDO);
        CHECK(ControllerPadFamily(pad([NSObject class], @"Generic", @"Gamepad")) == PAD_FAMILY_UNKNOWN);
        CHECK(pad_wire_type(ControllerPadFamily(xbox), PAD_WIRE_PLAYSTATION) == PAD_WIRE_XBOX);          // session declared ds5
        CHECK(pad_wire_type(ControllerPadFamily(ds5), PAD_WIRE_XBOX) == PAD_WIRE_PLAYSTATION);           // session declared x360
        CHECK(pad_wire_type(ControllerPadFamily(pad([NSObject class], @"Generic", @"Gamepad")), PAD_WIRE_PLAYSTATION) == PAD_WIRE_PLAYSTATION);
        printf("HID driver, no DualSense (the default):\n");
        int a = run(@"1. Xbox pad the HID driver cannot parse".UTF8String, YES, xbox, 8, 0, 0);
        CHECK(a >= 1 && a <= 5);                 // taken by GameController after a few scans
        int b = run("2. Xbox pad the HID driver does parse", YES, xbox, 8, 1, 1);
        CHECK(b == 0);                           // the HID path owns it: not attached twice
        int c = run("3. Xbox pad, HID report appears at tick 3 (idle pad, then used)", YES, xbox, 8, 3, 3);
        CHECK(c == 0);
        int d = run("4. DualSense", YES, ds5, 14, 0, 0);
        CHECK(d == 1);                           // unchanged: always through GameController
        // #139 diagnostics: the silence warning names the pad and carries the HID side's state, once, after
        // DS5_HID_SILENCE_WARN_SECONDS; not for a pad the HID side delivers for, not for a DualSense, not for the system driver.
        printf("Silence warning:\n");
        int silent = 0;
        run("6. Xbox pad, IOHIDManager delivers nothing for 14 s", YES, xbox, 14, 0, 0);
        for (NSString *line in gLog) if ([line containsString:@"[hid-silent]"]) silent++;
        CHECK(silent == 1);                      // once, not every scan
        CHECK([[gLog componentsJoinedByString:@"\n"] containsString:@"vendor=Xbox Wireless Controller category=Xbox One"]);
        CHECK([[gLog componentsJoinedByString:@"\n"] containsString:@"HID side: test"]);
        run("7. Xbox pad, values arrive but no parser carries them", YES, xbox, 14, 0, 2);
        silent = 0; for (NSString *line in gLog) if ([line containsString:@"[hid-silent]"]) silent++;
        CHECK(silent == 0);
        run("8. DualSense, HID silent (it never uses the HID driver)", YES, ds5, 14, 0, 0);
        silent = 0; for (NSString *line in gLog) if ([line containsString:@"[hid-silent]"]) silent++;
        CHECK(silent == 0);
        run("9. Xbox pad with the system driver", NO, xbox, 14, 0, 0);
        silent = 0; for (NSString *line in gLog) if ([line containsString:@"[hid-silent]"]) silent++;
        CHECK(silent == 0);
        run("10. Xbox pad silent for only 5 s", YES, xbox, 5, 0, 0);
        silent = 0; for (NSString *line in gLog) if ([line containsString:@"[hid-silent]"]) silent++;
        CHECK(silent == 0);
        // #139: an idle Xbox pad is taken by GameController after three silent scans (tick 4); the HID driver then parses its
        // first value (tick 8). The pad must end up with the HID driver only, and must not be taken again.
        printf("Handoff to the HID driver:\n");
        ControllerSupport *h1 = runHandoff("11. fallback took the pad at tick 4, the HID driver delivers from tick 8", xbox, 16, 8, -1, NO);
        CHECK(h1.attached.count == 1);           // taken once, never again
        CHECK([h1 assignedCount] == 0);          // released
        CHECK(h1.unregisterCalls == 1);
        CHECK(h1.hapticsCleanups == 1);
        CHECK(gRemovalPackets == 0);             // never announced: nothing to free on the host
        CHECK([[gLog componentsJoinedByString:@"\n"] containsString:@"releasing GameController pad"]);
        ControllerSupport *h2 = runHandoff("12. the HID driver delivers before the fallback fires", xbox, 16, 2, -1, NO);
        CHECK(h2.attached.count == 0);
        CHECK(h2.unregisterCalls == 0);
        CHECK(gRemovalPackets == 0);
        // The pad got another number (player 0 is held by a DualSense): that number is freed on the host.
        ControllerSupport *h3 = runHandoff("13. same, but the pad is player 1", xbox, 16, 8, 1, YES);
        CHECK(h3.unregisterCalls == 1);
        CHECK(gRemovalPackets == 1 && gRemovalPlayer == 1 && gRemovalMask == 1);   // player 1's bit cleared, player 0 kept
        CHECK([h3 assignedCount] == 1);          // the other pad is untouched
        // The fallback had announced the pad as player 0. The HID driver announces its pad under a number of its own (it no
        // longer sends as player 0), so the fallback's pad is freed on the host, player 0 included.
        ControllerSupport *h4 = runHandoff("14. the fallback had announced the pad as player 0", xbox, 16, 8, 0, NO);
        CHECK(h4.unregisterCalls == 1);
        CHECK(gRemovalPackets == 1 && gRemovalPlayer == 0 && gRemovalMask == 0);
        printf("System controller driver (MFi):\n");
        int e = run("5. Xbox pad", NO, xbox, 14, 0, 0);
        CHECK(e == 1);                           // unchanged: every supported pad at once
        printf(failures ? "FAIL: %d check(s) failed\n" : "PASS: pad routing\n", failures);
    }
    return failures ? 1 : 0;
}
'''
harness = harness.replace('FAMILY_FN_HERE', family_fn)
harness = harness.replace('@"1. Xbox pad the HID driver cannot parse".UTF8String', '"1. Xbox pad the HID driver cannot parse"')
harness = harness.replace("run(@\"1.", "run(\"1.")

with tempfile.TemporaryDirectory() as tmp:
    out = Path(tmp) / "gc-pad-route"
    source = Path(tmp) / "harness.m"
    source.write_text(harness)
    compile_cmd = ["xcrun", "clang", "-fobjc-arc", "-Wno-objc-method-access", "-Wno-deprecated-declarations", "-I",
                   str(root / "Limelight/Input"), "-framework", "Foundation", "-framework", "GameController", "-o", str(out), str(source)]
    built = subprocess.run(compile_cmd, capture_output=True, text=True)
    if built.returncode != 0:
        sys.stdout.write(built.stderr)
        sys.exit(2)
    sys.exit(subprocess.run([str(out)]).returncode)
