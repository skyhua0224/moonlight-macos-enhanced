#!/usr/bin/env python3
"""Xbox-family pads as HID values (#139): what does the HID driver do with the values IOHIDManager delivers?

Extracts the real code from Limelight/Input/HIDSupport.m (the Xbox region between its two marker comments, plus
markHIDGamepadReportSeen) into a recorder class, feeds it the value stream of a pad per layout, and checks:
  * the send gate (hidGamepadReportSeen) opens on the first value of a decoded control, and not on a value nothing decodes
    (a battery level); the hidTakesPadHandler runs before the gate opens, once;
  * every control of the 15-button layout (Xbox Series X|S, Xbox One S Linux mode) and of the 10-button layout (Xbox One S
    Windows mode) sets the protocol flag it is named for, and the usages that are no button set nothing;
  * triggers are scaled from their 0..1023 range (the old code kept the low byte), sticks from 0..65535, the hat releases the
    previous direction;
  * the log carries one line per control change naming the decoded control and the raw usage, for the first minute of a pad's
    input (or whenever input diagnostics are on), and a stick sweep does not write a line per report.

  python3 tests/xbox-hid-values/run.py [--root <tree>]
Needs macOS (IOKit headers for the element types).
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


hid = (root / "Limelight/Input/HIDSupport.m").read_text()
begin = hid.index("// ---- Xbox-family pads as HID values (#139)")
end = hid.index("// ---- HID delivery diagnostics (#139)")
region = hid[begin:end]
# The two places that touch a real IOHIDDevice/IOHIDElement are replaced by what the test can fake.
facts_begin = region.index("static xbox_descriptor_facts HIDXboxDescriptorFacts")
facts_end = region.index("static const char *HIDXboxFamilyName")
region = region[:facts_begin] + region[facts_end:]
region = region.replace("usbIdFromDevice(", "fakeUsbId(")
region = region.replace("IOHIDElementGetLogicalMin(element)", "fakeMin(element)").replace("IOHIDElementGetLogicalMax(element)", "fakeMax(element)")
region = region.replace("CFAbsoluteTimeGetCurrent()", "gNow")
mark = extract_method(hid, "- (void)markHIDGamepadReportSeen")

harness = r'''
#import <Foundation/Foundation.h>
#import <IOKit/hid/IOHIDLib.h>
#import <math.h>
#import "XboxHIDLayout.h"

typedef enum { LOG_D, LOG_I, LOG_W, LOG_E } LogLevel;
static NSMutableArray<NSString *> *gLog;
static CFAbsoluteTime gNow = 1000.0;
void Log(LogLevel level, NSString *fmt, ...) {
    va_list args; va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    [gLog addObject:line];
}

enum { A_FLAG = 1 << 0, B_FLAG = 1 << 1, X_FLAG = 1 << 2, Y_FLAG = 1 << 3, LB_FLAG = 1 << 4, RB_FLAG = 1 << 5, BACK_FLAG = 1 << 6,
       PLAY_FLAG = 1 << 7, SPECIAL_FLAG = 1 << 8, MISC_FLAG = 1 << 9, LS_CLK_FLAG = 1 << 10, RS_CLK_FLAG = 1 << 11, UP_FLAG = 1 << 12,
       DOWN_FLAG = 1 << 13, LEFT_FLAG = 1 << 14, RIGHT_FLAG = 1 << 15 };

// What the code under test reads from a device and an element.
typedef struct { unsigned vid, pid; xbox_descriptor_facts facts; } FakeDevice;
typedef struct { long long min, max; } FakeElement;
static unsigned fakeUsbId(IOHIDDeviceRef device, NSString *key) {
    FakeDevice *d = (FakeDevice *)device;
    return [key isEqualToString:@kIOHIDVendorIDKey] ? d->vid : d->pid;
}
static long long fakeMin(IOHIDElementRef e) { return ((FakeElement *)e)->min; }
static long long fakeMax(IOHIDElementRef e) { return ((FakeElement *)e)->max; }
static xbox_descriptor_facts HIDXboxDescriptorFacts(IOHIDDeviceRef device) { return ((FakeDevice *)device)->facts; }

@interface FakeController : NSObject
@property(nonatomic) short lastLeftStickX, lastLeftStickY, lastRightStickX, lastRightStickY;
@property(nonatomic) unsigned char lastLeftTrigger, lastRightTrigger;
@end
@implementation FakeController
@end

@interface HIDPadSlot : NSObject
@property(nonatomic) BOOL reportSeen;
@end
@implementation HIDPadSlot
@end

@interface HIDSupport : NSObject
@property(nonatomic, strong) FakeController *controller;
@property(nonatomic, strong) HIDPadSlot *currentPad;
@property(nonatomic) NSInteger controllerDriver;
@property(atomic) BOOL hidGamepadReportSeen;
@property(atomic) BOOL inputDiagnosticsEnabled;
@property(nonatomic, copy) void (^hidTakesPadHandler)(void);
@property(nonatomic) int flags;
- (void)markHIDGamepadReportSeen;
- (void)updateButtonFlags:(int)flag state:(BOOL)set;
- (xbox_stick_shaping)xboxStickShapingForRightStick:(BOOL)right;
- (BOOL)assignPlayerForPad:(HIDPadSlot *)pad;
@end

@implementation HIDSupport
- (void)updateButtonFlags:(int)flag state:(BOOL)set {
    if (set) self.flags |= flag; else self.flags &= ~flag;
}
- (xbox_stick_shaping)xboxStickShapingForRightStick:(BOOL)right {
    (void)right;
    return xbox_stick_shaping_default();
}
- (BOOL)assignPlayerForPad:(HIDPadSlot *)pad { (void)pad; return YES; }
''' + mark + r'''
@end

''' + region + r'''

static int failures = 0;
#define CHECK(cond) do { if (!(cond)) { printf("    FAIL: %s (line %d)\n", #cond, __LINE__); failures++; } } while (0)

static FakeDevice series = {0x045E, 0x0B13, {15, false, false}};      // Xbox Series X|S over Bluetooth LE
static FakeDevice windowsMode = {0x045E, 0x02E0, {10, true, true}};    // Xbox One S, 10 buttons, Rx/Ry
static FakeDevice kingkong = {0x045E, 0x02E0, {15, false, false}};     // told apart by the caller, fixed layout

static HIDSupport *fresh(void) {
    HIDXboxForgetDevice((IOHIDDeviceRef)&series);
    HIDXboxForgetDevice((IOHIDDeviceRef)&windowsMode);
    HIDXboxForgetDevice((IOHIDDeviceRef)&kingkong);
    gLog = [NSMutableArray array];
    HIDSupport *s = [[HIDSupport alloc] init];
    s.controller = [[FakeController alloc] init];
    return s;
}
static int logCount(NSString *needle) {
    int n = 0;
    for (NSString *line in gLog) if ([line containsString:needle]) n++;
    return n;
}
static void value(HIDSupport *s, FakeDevice *d, FakeElement *e, uint32_t page, uint32_t usage, long raw, BOOL kingKong) {
    HIDHandleXboxFamilyValue(s, (IOHIDDeviceRef)d, (IOHIDElementRef)e, page, usage, raw, kingKong);
}
static BOOL near(int a, int b, int tolerance) { return abs(a - b) <= tolerance; }
static FakeElement bit = {0, 1};
static FakeElement stick = {0, 65535};
static FakeElement trigger = {0, 1023};
static FakeElement hat = {1, 8};

// Presses and releases one button usage; returns the flag mask while it was down.
static int pressed(HIDSupport *s, FakeDevice *d, uint32_t page, uint32_t usage, BOOL kingKong) {
    int before = s.flags;
    value(s, d, &bit, page, usage, 1, kingKong);
    int during = s.flags & ~before;
    value(s, d, &bit, page, usage, 0, kingKong);
    CHECK(s.flags == before);
    return during;
}

int main(void) {
    @autoreleasepool {
        printf("The send gate:\n");
        HIDSupport *s = fresh();
        __block int handlerRuns = 0;
        __block BOOL seenWhenHandlerRan = YES;
        __weak HIDSupport *weakS = s;
        s.hidTakesPadHandler = ^{ handlerRuns++; seenWhenHandlerRan = weakS.hidGamepadReportSeen; };
        value(s, &series, &bit, 0x06, 0x20, 80, NO);              // a battery level: nothing decodes it
        CHECK(!s.hidGamepadReportSeen && handlerRuns == 0);
        value(s, &series, &bit, kHIDPage_Button, 3, 1, NO);       // usage 3 is no button of this pad
        CHECK(!s.hidGamepadReportSeen && handlerRuns == 0);
        value(s, &series, &bit, kHIDPage_Button, 1, 1, NO);       // A
        CHECK(s.hidGamepadReportSeen);
        CHECK(handlerRuns == 1 && !seenWhenHandlerRan);           // the handler (GameController lets go) ran before the gate opened
        value(s, &series, &bit, kHIDPage_Button, 2, 1, NO);
        CHECK(handlerRuns == 1);                                  // only on the transition
        CHECK(logCount(@"layout: buttons=wide(15) axes=z-rz+sim-triggers") == 1);
        CHECK(logCount(@"the HID driver carries this pad") == 1);

        printf("15-button layout (Series X|S, Xbox One S Linux mode):\n");
        s = fresh();
        CHECK(pressed(s, &series, kHIDPage_Button, 1, NO) == A_FLAG);
        CHECK(pressed(s, &series, kHIDPage_Button, 2, NO) == B_FLAG);
        CHECK(pressed(s, &series, kHIDPage_Button, 4, NO) == X_FLAG);
        CHECK(pressed(s, &series, kHIDPage_Button, 5, NO) == Y_FLAG);
        CHECK(pressed(s, &series, kHIDPage_Button, 7, NO) == LB_FLAG);
        CHECK(pressed(s, &series, kHIDPage_Button, 8, NO) == RB_FLAG);
        CHECK(pressed(s, &series, kHIDPage_Button, 11, NO) == BACK_FLAG);      // View
        CHECK(pressed(s, &series, kHIDPage_Button, 12, NO) == PLAY_FLAG);      // Menu
        CHECK(pressed(s, &series, kHIDPage_Button, 13, NO) == SPECIAL_FLAG);   // Guide
        CHECK(pressed(s, &series, kHIDPage_Button, 14, NO) == LS_CLK_FLAG);
        CHECK(pressed(s, &series, kHIDPage_Button, 15, NO) == RS_CLK_FLAG);
        CHECK(pressed(s, &series, kHIDPage_Consumer, 0xB2, NO) == MISC_FLAG);  // Share
        CHECK(pressed(s, &series, kHIDPage_Consumer, 0x224, NO) == BACK_FLAG); // AC Back
        CHECK(pressed(s, &series, kHIDPage_Consumer, 0x223, NO) == SPECIAL_FLAG);
        CHECK(pressed(s, &series, kHIDPage_Button, 3, NO) == 0);
        CHECK(pressed(s, &series, kHIDPage_Button, 6, NO) == 0);
        CHECK(pressed(s, &series, kHIDPage_Button, 9, NO) == 0);
        CHECK(pressed(s, &series, kHIDPage_Button, 10, NO) == 0);
        CHECK(logCount(@"xbox A down (page=0x9 usage=0x1 raw=1)") == 1);
        CHECK(logCount(@"xbox Guide down (page=0x9 usage=0xd raw=1)") == 1);
        CHECK(logCount(@"xbox Share down (page=0xc usage=0xb2 raw=1)") == 1);
        CHECK(logCount(@"xbox A up") == 1);
        value(s, &series, &bit, kHIDPage_Button, 1, 1, NO);
        value(s, &series, &bit, kHIDPage_Button, 1, 1, NO);   // a repeated value is no new press and no new line
        CHECK(logCount(@"xbox A down") == 2);

        printf("10-button layout (Xbox One S Windows mode):\n");
        s = fresh();
        CHECK(pressed(s, &windowsMode, kHIDPage_Button, 1, NO) == A_FLAG);
        CHECK(pressed(s, &windowsMode, kHIDPage_Button, 2, NO) == B_FLAG);
        CHECK(pressed(s, &windowsMode, kHIDPage_Button, 3, NO) == X_FLAG);
        CHECK(pressed(s, &windowsMode, kHIDPage_Button, 4, NO) == Y_FLAG);
        CHECK(pressed(s, &windowsMode, kHIDPage_Button, 5, NO) == LB_FLAG);
        CHECK(pressed(s, &windowsMode, kHIDPage_Button, 6, NO) == RB_FLAG);
        CHECK(pressed(s, &windowsMode, kHIDPage_Button, 7, NO) == BACK_FLAG);
        CHECK(pressed(s, &windowsMode, kHIDPage_Button, 8, NO) == PLAY_FLAG);
        CHECK(pressed(s, &windowsMode, kHIDPage_Button, 9, NO) == LS_CLK_FLAG);
        CHECK(pressed(s, &windowsMode, kHIDPage_Button, 10, NO) == RS_CLK_FLAG);
        CHECK(pressed(s, &windowsMode, kHIDPage_GenericDesktop, 0x85, NO) == SPECIAL_FLAG);   // Sys Main Menu
        CHECK(pressed(s, &windowsMode, kHIDPage_Button, 13, NO) == 0);
        CHECK(logCount(@"layout: buttons=compact(10) axes=rx-ry+z-rz-triggers") == 1);
        // Axes of this layout: Rx/Ry are the right stick, Z/Rz the triggers.
        value(s, &windowsMode, &stick, kHIDPage_GenericDesktop, 0x33, 65535, NO);
        value(s, &windowsMode, &stick, kHIDPage_GenericDesktop, 0x34, 0, NO);
        // Right stick pushed to its up-right corner (Rx maximum, Ry minimum = up): on the circle, not at 32767 on both axes.
        CHECK(near(s.controller.lastRightStickX, 23170, 1) && near(s.controller.lastRightStickY, 23170, 1));
        value(s, &windowsMode, &trigger, kHIDPage_GenericDesktop, 0x32, 1023, NO);
        value(s, &windowsMode, &trigger, kHIDPage_GenericDesktop, 0x35, 512, NO);
        CHECK(s.controller.lastLeftTrigger == 255 && s.controller.lastRightTrigger == 128);

        printf("Axes of the 15-button layout:\n");
        s = fresh();
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_X, 0, NO);
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_Y, 0, NO);
        CHECK(near(s.controller.lastLeftStickX, -23170, 1) && near(s.controller.lastLeftStickY, 23170, 1));   // up is high in the protocol, corner on the circle
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_X, 32768, NO);
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_Y, 32768, NO);
        CHECK(s.controller.lastLeftStickX == 0 && s.controller.lastLeftStickY == 0);
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_Z, 65535, NO);
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_Rz, 65535, NO);
        CHECK(near(s.controller.lastRightStickX, 23170, 1) && near(s.controller.lastRightStickY, -23170, 1));
        value(s, &series, &trigger, kHIDPage_Simulation, 0xC5, 1023, NO);
        value(s, &series, &trigger, kHIDPage_Simulation, 0xC4, 512, NO);
        CHECK(s.controller.lastLeftTrigger == 255);
        CHECK(s.controller.lastRightTrigger == 128);               // a plain cast of 512 to a byte is 0
        value(s, &series, &trigger, kHIDPage_Simulation, 0xC4, 0, NO);
        CHECK(s.controller.lastRightTrigger == 0);
        CHECK(logCount(@"xbox LT = 255 (page=0x2 usage=0xc5 raw=1023 range=0..1023)") == 1);

        printf("Sticks (#139): no drift at rest, round range, both layouts:\n");
        s = fresh();
        // A stick at rest reads a few hundred counts off the middle of 0..65535: nothing of it may reach the host.
        const int jitter[] = {0, 1, -1, 300, -300, 900, -900, 1300, -1300};   // x and y together stay inside 0.06 of travel (1966 counts)
        for (size_t i = 0; i < sizeof jitter / sizeof jitter[0]; i++) {
            value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_X, 32768 + jitter[i], NO);
            value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_Y, 32768 - jitter[i], NO);
            value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_Z, 32768 - jitter[i], NO);
            value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_Rz, 32768 + jitter[i], NO);
            CHECK(s.controller.lastLeftStickX == 0 && s.controller.lastLeftStickY == 0);
            CHECK(s.controller.lastRightStickX == 0 && s.controller.lastRightStickY == 0);
        }
        // A diagonal that sits on a square range's corner and one on the circle come out the same size.
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_X, 65535, NO);
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_Y, 65535, NO);
        CHECK(near(s.controller.lastLeftStickX, 23170, 1) && near(s.controller.lastLeftStickY, -23170, 1));
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_X, 32768 + 23170, NO);
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_Y, 32768 + 23170, NO);
        CHECK(near(s.controller.lastLeftStickX, 23170, 1) && near(s.controller.lastLeftStickY, -23170, 1));
        // Each stick is its own: moving the right one leaves the left one alone.
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_X, 32768, NO);
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_Y, 32768, NO);
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_Rz, 32768, NO);
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_Z, 65535, NO);
        CHECK(s.controller.lastLeftStickX == 0 && s.controller.lastLeftStickY == 0 && s.controller.lastRightStickX == 32767);
        // The Windows-mode layout shapes its Rx/Ry stick the same way.
        s = fresh();
        value(s, &windowsMode, &stick, kHIDPage_GenericDesktop, 0x33, 32768 + 800, NO);
        value(s, &windowsMode, &stick, kHIDPage_GenericDesktop, 0x34, 32768 - 800, NO);
        CHECK(s.controller.lastRightStickX == 0 && s.controller.lastRightStickY == 0);

        printf("Hat switch:\n");
        s = fresh();
        value(s, &series, &hat, kHIDPage_GenericDesktop, kHIDUsage_GD_Hatswitch, 1, NO);
        CHECK((s.flags & (UP_FLAG | RIGHT_FLAG | DOWN_FLAG | LEFT_FLAG)) == UP_FLAG);
        value(s, &series, &hat, kHIDPage_GenericDesktop, kHIDUsage_GD_Hatswitch, 2, NO);
        CHECK((s.flags & (UP_FLAG | RIGHT_FLAG | DOWN_FLAG | LEFT_FLAG)) == (UP_FLAG | RIGHT_FLAG));
        value(s, &series, &hat, kHIDPage_GenericDesktop, kHIDUsage_GD_Hatswitch, 3, NO);
        CHECK((s.flags & (UP_FLAG | RIGHT_FLAG | DOWN_FLAG | LEFT_FLAG)) == RIGHT_FLAG);   // up is released, not left stuck
        value(s, &series, &hat, kHIDPage_GenericDesktop, kHIDUsage_GD_Hatswitch, 7, NO);
        CHECK((s.flags & (UP_FLAG | RIGHT_FLAG | DOWN_FLAG | LEFT_FLAG)) == LEFT_FLAG);
        value(s, &series, &hat, kHIDPage_GenericDesktop, kHIDUsage_GD_Hatswitch, 0, NO);
        CHECK((s.flags & (UP_FLAG | RIGHT_FLAG | DOWN_FLAG | LEFT_FLAG)) == 0);
        CHECK(logCount(@"xbox dpad up right") == 1 && logCount(@"xbox dpad neutral") == 1);

        printf("KingKong keeps its fixed layout:\n");
        s = fresh();
        CHECK(pressed(s, &kingkong, kHIDPage_Button, 3, YES) == X_FLAG);            // the 10-button layout, whatever the descriptor says
        CHECK(pressed(s, &kingkong, kHIDPage_Button, 133, YES) == SPECIAL_FLAG);
        value(s, &kingkong, &trigger, kHIDPage_GenericDesktop, 0x32, 1023, YES);
        value(s, &kingkong, &stick, kHIDPage_GenericDesktop, 0x33, 0, YES);
        CHECK(s.controller.lastLeftTrigger == 255 && s.controller.lastRightStickX == -32767);
        CHECK(s.hidGamepadReportSeen);
        CHECK(logCount(@"kingkong vid=0x045e pid=0x02e0 layout: buttons=compact(10) axes=rx-ry+z-rz-triggers") == 1 && logCount(@"(fixed for this model)") == 1);

        printf("The log:\n");
        s = fresh();
        gNow = 5000.0;
        value(s, &series, &bit, kHIDPage_Button, 1, 1, NO);
        gNow = 5030.0;
        value(s, &series, &bit, kHIDPage_Button, 1, 0, NO);
        CHECK(logCount(@"xbox A up") == 1);                       // within the first minute
        gNow = 5100.0;
        value(s, &series, &bit, kHIDPage_Button, 2, 1, NO);
        CHECK(logCount(@"xbox B down") == 0);                     // later: silent...
        s.inputDiagnosticsEnabled = YES;
        value(s, &series, &bit, kHIDPage_Button, 2, 0, NO);
        value(s, &series, &bit, kHIDPage_Button, 2, 1, NO);
        CHECK(logCount(@"xbox B down") == 1);                     // ...unless input diagnostics are on
        // A stick sweep of 400 reports writes a handful of lines.
        s = fresh();
        gNow = 6000.0;
        for (int i = 0; i <= 400; i++) value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_X, 32768 + i * 80, NO);
        int lines = logCount(@"xbox left-stick-x");
        printf("    stick sweep: %d lines for 401 reports\n", lines);
        CHECK(lines >= 3 && lines <= 12);
        value(s, &series, &stick, kHIDPage_GenericDesktop, kHIDUsage_GD_X, 32768, NO);
        CHECK(logCount(@"xbox left-stick-x = 0") == 2);          // the first report (32768) and the return to rest

        printf("Removal:\n");
        s = fresh();
        value(s, &series, &bit, kHIDPage_Button, 1, 1, NO);
        HIDXboxForgetDevice((IOHIDDeviceRef)&series);
        gLog = [NSMutableArray array];
        value(s, &series, &bit, kHIDPage_Button, 1, 1, NO);
        CHECK(logCount(@"layout:") == 1);                        // read again when the device comes back

        printf(failures ? "FAIL: %d check(s) failed\n" : "PASS: xbox hid values\n", failures);
    }
    return failures ? 1 : 0;
}
'''

with tempfile.TemporaryDirectory() as tmp:
    out = Path(tmp) / "xbox-hid-values"
    source = Path(tmp) / "harness.m"
    source.write_text(harness)
    compile_cmd = ["xcrun", "clang", "-fobjc-arc", "-Wno-objc-method-access", "-Wno-deprecated-declarations", "-I",
                   str(root / "Limelight/Input"), "-framework", "Foundation", "-framework", "IOKit", "-o", str(out), str(source)]
    built = subprocess.run(compile_cmd, capture_output=True, text=True)
    if built.returncode != 0:
        sys.stdout.write(built.stderr)
        sys.exit(2)
    sys.exit(subprocess.run([str(out)]).returncode)
