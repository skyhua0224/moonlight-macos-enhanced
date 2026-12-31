#!/usr/bin/env python3
"""Several pads on the HID driver (#139): does each physical pad get its own player number, its own arrival with its real
type, and its own state packets?

Before, every HID pad wrote into one Controller and the driver sent as player 0 with the active mask 1 and no arrival at all, so
a second pad, or the DualSense GameController carries as player 0, shared one host pad with the first.

Extracts the real code from Limelight/Input/HIDSupport.m (the Xbox value region, the pad slot methods, sendControllerEvent, the
value callback and the removal callback) into a recorder class, feeds it the value streams of fake devices and records what
would have been sent to the host.

  python3 tests/hid-pad-identity/run.py [--root <tree>]
Needs macOS (IOKit headers for the element types).
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("--root", default=str(Path(__file__).resolve().parents[2]))
args = parser.parse_args()
root = Path(args.root)


def extract_block(source, signature):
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
facts_begin = region.index("static xbox_descriptor_facts HIDXboxDescriptorFacts")
facts_end = region.index("static const char *HIDXboxFamilyName")
region = region[:facts_begin] + region[facts_end:]
region = region.replace("IOHIDElementGetLogicalMin(element)", "fakeMin(element)").replace("IOHIDElementGetLogicalMax(element)", "fakeMax(element)")
region = region.replace("CFAbsoluteTimeGetCurrent()", "gNow")

methods = []
settings = root / 'Limelight/Input/HIDSupport+SteamSettings.m'
methods.append(extract_block(settings.read_text(), '- (BOOL)needsSteamSettings:'))
rumble = (root / 'Limelight/Input/HIDSupport+Rumble.m').read_text()
methods.append(extract_block(rumble, '- (void)routeRumbleForPlayer:'))
for signature in ("- (void)markHIDGamepadReportSeen", "- (HIDPadSlot *)padSlotForDevice:", "- (HIDPadSlot *)takePadSlotForDevice:",
                  "- (void)runWithPadSlot:", "- (BOOL)assignPlayerForPad:", "- (unsigned)hidActiveMaskFor:", "- (void)sendControllerEvent {",
                  "- (void)setGamepadMouseModeActive:", "- (void)retirePadSlot:", "- (void)resetSteamPad:", "- (void)describeSteamPad:"):
    methods.append(extract_block(hid, signature))
methods_text = "\n\n".join(methods)
methods_text = methods_text.replace("IOHIDDeviceGetProperty(device, CFSTR(kIOHIDSerialNumberKey))", "fakeSerial(device)")
methods_text = methods_text.replace("CFAbsoluteTimeGetCurrent()", "gNow")

family_fn = extract_block(hid, "static int HIDPadFamilyOfDevice(")
value_cb = extract_block(hid, "void myHIDCallback(")
value_cb = value_cb.replace("IOHIDValueGetElement(value)", "fakeValueElement(value)").replace("IOHIDElementGetUsagePage(elem)", "fakePage(elem)")
value_cb = value_cb.replace("IOHIDElementGetUsage(elem)", "fakeUsage(elem)").replace("IOHIDValueGetIntegerValue(value)", "fakeValueInt(value)")
removal_cb = extract_block(hid, "void myHIDDeviceRemovalCallback(")
steam_fns = extract_block(hid, "static void HIDSendSteamExtras(") + "\n" + extract_block(hid, "static void HIDHandleSteamReport(")
steam_fns = steam_fns.replace("CFAbsoluteTimeGetCurrent()", "gNow")

harness = r'''
#import <Foundation/Foundation.h>
#import <IOKit/hid/IOHIDLib.h>
#import <stdatomic.h>
#import <execinfo.h>
#import <signal.h>
#import "XboxHIDLayout.h"
#import "SteamHIDLayout.h"
#import "PadIdentity.h"
#import "DS5PadPresence.h"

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
       DOWN_FLAG = 1 << 13, LEFT_FLAG = 1 << 14, RIGHT_FLAG = 1 << 15, TOUCHPAD_FLAG = 1 << 16,
       PADDLE1_FLAG = 1 << 17, PADDLE2_FLAG = 1 << 18, PADDLE3_FLAG = 1 << 19, PADDLE4_FLAG = 1 << 20 };
#define LI_CCAP_ANALOG_TRIGGERS 0x01
#define LI_CCAP_RUMBLE 0x02
#define LI_CCAP_TOUCHPAD 0x08
#define LI_CCAP_ACCEL 0x10
#define LI_CCAP_GYRO 0x20
#define LI_TOUCH_EVENT_DOWN 1
#define LI_TOUCH_EVENT_UP 2
#define LI_TOUCH_EVENT_MOVE 3
#define LI_MOTION_TYPE_ACCEL 1
#define LI_MOTION_TYPE_GYRO 2
#define CONTROLLER_SHORTCUT_LEFT_TRIGGER_MARKER (1u << 30)
#define CONTROLLER_SHORTCUT_RIGHT_TRIGGER_MARKER (1u << 31)
static uint32_t ControllerShortcutProtocolMask(uint64_t v) { return (uint32_t)v; }
static uint64_t ControllerShortcutRouteConsumed(uint64_t routing) { (void)routing; return 0; }
static uint64_t ControllerShortcutRouteReplay(uint64_t routing) { (void)routing; return 0; }
static BOOL ControllerShortcutRouteTouchpad(uint64_t routing) { (void)routing; return NO; }

typedef struct { int tracking; int consumed; int blockedUntilRelease; double began; } ControllerMenuGesture;
typedef void *PML_INPUT_STREAM_CONTEXT;

// What was sent to the host.
typedef struct { int player; unsigned mask; unsigned type; unsigned buttons; unsigned caps; } Arrival;
typedef struct { int player; unsigned mask; int buttons; int lt, rt, lx, ly, rx, ry; } State;
static Arrival gArrivals[64]; static int gArrivalCount;
static State gStates[256]; static int gStateCount;
void LiSendControllerArrivalEventCtx(PML_INPUT_STREAM_CONTEXT ctx, uint8_t player, uint16_t mask, uint8_t type, uint32_t buttons, uint16_t caps) {
    (void)ctx; gArrivals[gArrivalCount++] = (Arrival){player, mask, type, buttons, caps};
}
int LiSendMultiControllerEventCtx(PML_INPUT_STREAM_CONTEXT ctx, short player, short mask, int buttons, unsigned char lt, unsigned char rt,
                                  short lx, short ly, short rx, short ry) {
    (void)ctx; gStates[gStateCount++] = (State){player, (unsigned)(unsigned short)mask, buttons, lt, rt, lx, ly, rx, ry}; return 0;
}

typedef struct { int player, event; unsigned pointer; float x, y; } Touch;
typedef struct { int player, type; float x, y, z; } Motion;
static Touch gTouches[64]; static int gTouchCount;
static Motion gMotions[64]; static int gMotionCount;
int LiSendControllerTouchEventCtx(PML_INPUT_STREAM_CONTEXT ctx, uint8_t player, uint8_t event, uint32_t pointer, float x, float y, float pressure) {
    (void)ctx; (void)pressure; gTouches[gTouchCount++] = (Touch){player, event, pointer, x, y}; return 0;
}
int LiSendControllerMotionEventCtx(PML_INPUT_STREAM_CONTEXT ctx, uint8_t player, uint8_t type, float x, float y, float z) {
    (void)ctx; gMotions[gMotionCount++] = (Motion){player, type, x, y, z}; return 0;
}
static NSInteger gVirtualType, gMotionMode;
@interface SettingsClass : NSObject
@end
@implementation SettingsClass
+ (NSInteger)controllerVirtualTypeFor:(NSString *)key { (void)key; return gVirtualType; }
+ (NSInteger)controllerMotionModeFor:(NSString *)key { (void)key; return gMotionMode; }
+ (NSDictionary<NSString *, NSNumber *> *)dualSenseClientValuesFor:(NSString *)key { (void)key; return @{@"gyroSensitivity": @1.0}; }
@end
@interface FakeHost : NSObject
@property (nonatomic, copy) NSString *uuid;
@end
@implementation FakeHost
@end

#define BUTTON_ACTION_RELEASE 8
#define BUTTON_LEFT 1
#define BUTTON_RIGHT 3
static NSString *const HIDMouseModeToggledNotification = @"HIDMouseModeToggled";
int LiSendMouseButtonEventCtx(PML_INPUT_STREAM_CONTEXT ctx, char action, int button) { (void)ctx; (void)action; (void)button; return 0; }

// Devices and elements the code under test reads.
typedef struct { unsigned vid, pid; xbox_descriptor_facts facts; const char *serial; } FakeDevice;
typedef struct { long long min, max; uint32_t page, usage; } FakeElement;
typedef struct { FakeElement *element; long value; } FakeValue;
static UInt16 usbIdFromDevice(IOHIDDeviceRef device, NSString *key) {
    FakeDevice *d = (FakeDevice *)device;
    return [key isEqualToString:@kIOHIDVendorIDKey] ? d->vid : d->pid;
}
static BOOL isNintendo(IOHIDDeviceRef d) { return usbIdFromDevice(d, @kIOHIDVendorIDKey) == 0x057E && usbIdFromDevice(d, @kIOHIDProductIDKey) == 0x2009; }
static BOOL isXbox(IOHIDDeviceRef d) {
    return usbIdFromDevice(d, @kIOHIDVendorIDKey) == 0x045E && (usbIdFromDevice(d, @kIOHIDProductIDKey) == 0x02FD || usbIdFromDevice(d, @kIOHIDProductIDKey) == 0x0B13);
}
static BOOL isKingKong(IOHIDDeviceRef d) { return usbIdFromDevice(d, @kIOHIDVendorIDKey) == 0x045E && usbIdFromDevice(d, @kIOHIDProductIDKey) == 0x02e0; }
static BOOL isSteamController(IOHIDDeviceRef d) { return steam_is_controller(usbIdFromDevice(d, @kIOHIDVendorIDKey), usbIdFromDevice(d, @kIOHIDProductIDKey)); }
static BOOL isPS4(IOHIDDeviceRef d) {
    return usbIdFromDevice(d, @kIOHIDVendorIDKey) == 0x054C && (usbIdFromDevice(d, @kIOHIDProductIDKey) == 0x09CC || usbIdFromDevice(d, @kIOHIDProductIDKey) == 0x05c4);
}
static long long fakeMin(IOHIDElementRef e) { return ((FakeElement *)e)->min; }
static long long fakeMax(IOHIDElementRef e) { return ((FakeElement *)e)->max; }
static uint32_t fakePage(IOHIDElementRef e) { return ((FakeElement *)e)->page; }
static uint32_t fakeUsage(IOHIDElementRef e) { return ((FakeElement *)e)->usage; }
static IOHIDElementRef fakeValueElement(IOHIDValueRef v) { return (IOHIDElementRef)((FakeValue *)v)->element; }
static long fakeValueInt(IOHIDValueRef v) { return ((FakeValue *)v)->value; }
static CFTypeRef fakeSerial(IOHIDDeviceRef device) {
    FakeDevice *d = (FakeDevice *)device;
    return d->serial == NULL ? NULL : (CFTypeRef)CFStringCreateWithCString(kCFAllocatorDefault, d->serial, kCFStringEncodingUTF8);   // leaked: a test
}
static xbox_descriptor_facts HIDXboxDescriptorFacts(IOHIDDeviceRef device) { return ((FakeDevice *)device)->facts; }
static void HIDLogFirstValue(IOHIDDeviceRef device, uint32_t page, uint32_t usage, CFIndex value) { (void)device; (void)page; (void)usage; (void)value; }
static NSString *HIDDeviceHexProperty(IOHIDDeviceRef device, CFStringRef key) { (void)device; (void)key; return @"?"; }
static PML_INPUT_STREAM_CONTEXT HIDInputContext(id support) { (void)support; return (PML_INPUT_STREAM_CONTEXT)1; }
static BOOL HIDValidateInputContext(PML_INPUT_STREAM_CONTEXT ctx, const char *op) { (void)op; return ctx != NULL; }
static void HIDDispatchInput(id support, PML_INPUT_STREAM_CONTEXT ctx, dispatch_block_t block) { (void)support; (void)ctx; block(); }

FAMILY_FN_HERE

static unsigned gButtonUnion, gPhysicalUnion;

@interface Controller : NSObject
@property(nonatomic) int playerIndex, lastButtonFlags;
@property(nonatomic) unsigned char lastLeftTrigger, lastRightTrigger;
@property(nonatomic) short lastLeftStickX, lastLeftStickY, lastRightStickX, lastRightStickY;
@property(nonatomic) BOOL isMouseMode;
@property(nonatomic) int lastMouseModeButtonFlags, trackpadMouseButton;
@property(nonatomic) BOOL primaryTouchActive, secondaryTouchActive;
@property(nonatomic) float trackpadMouseAccumulatedX, trackpadMouseAccumulatedY, trackpadScrollAccumulatedY;
@property(nonatomic) ControllerMenuGesture menuGesture;
@end
@implementation Controller
@end

@interface HIDPadSlot : NSObject
@property (nonatomic) uintptr_t device;
@property (nonatomic, strong) Controller *controller;
@property (nonatomic) int player;
@property (nonatomic) BOOL announced;
@property (nonatomic) BOOL reportSeen;
@property (nonatomic) uint32_t physicalButtons;
@property (nonatomic) int family;
@property (nonatomic, copy) NSString *memoryKey;
// Steam Controller only.
@property (nonatomic) BOOL steamExtras;      // announced with a touchpad, and motion when it is on
@property (nonatomic) steam_state steamState;
@property (nonatomic, strong) dispatch_source_t steamRumbleTimer;
@property (nonatomic, strong) NSObject *steamWrite;
@property (nonatomic) unsigned steamTouches; // bit 0 left trackpad, bit 1 right one: contacts the host holds
@property (nonatomic) unsigned short gyroRateHz;
@property (nonatomic) unsigned short accelRateHz;
@property (nonatomic) CFAbsoluteTime lastGyroSent;
@property (nonatomic) CFAbsoluteTime lastAccelSent;
@property (nonatomic) BOOL gyroMoving;       // the last rotation rate sent was not zero
@end
@implementation HIDPadSlot
@end

@interface HIDSupport : NSObject
@property (nonatomic) void *inputContext;
@property (nonatomic) BOOL steamSleeping;
- (BOOL)needsSteamSettings:(HIDPadSlot *)slot;
@property (nonatomic, strong) NSMutableArray<HIDPadSlot *> *padSlots;
@property (nonatomic, strong) HIDPadSlot *currentPad;
@property (nonatomic, strong) Controller *controller;
@property (atomic) NSPoint mouseStick;
@property (nonatomic, weak) Controller *mouseOwner, *menuOwner;
@property (nonatomic) uint32_t controllerShortcutPhysicalButtons;
@property (nonatomic) NSInteger controllerDriver;
@property (atomic) BOOL hidGamepadReportSeen;
@property (atomic) BOOL inputDiagnosticsEnabled;
@property (atomic) NSUInteger hidInputValueCount;
@property (atomic) NSInteger hidGamepadDeviceCount;
@property (nonatomic) BOOL shouldSendInputEvents;
@property (nonatomic, copy) void (^hidTakesPadHandler)(void);
@property (nonatomic, copy) int (^hidPadReserveHandler)(NSString *memoryKey);
@property (nonatomic, copy) void (^hidPadReleaseHandler)(int player);
@property (nonatomic, copy) unsigned (^hidActiveMaskProvider)(void);
@property (nonatomic, strong) NSTimer *gamepadMenuTimer;
@property (nonatomic) BOOL gamepadMenuPressed;
@property (nonatomic, strong) FakeHost *host;
@property (nonatomic) float steamGyroSensitivity;
@property (nonatomic) int legacyWrites;
@property (nonatomic) HIDPadSlot *rumbleTarget;
- (void)routeRumbleForPlayer:(unsigned short)player low:(UInt16)low high:(UInt16)high;
- (void)sendSteamSettings;
- (void)retirePadSlot:(HIDPadSlot *)gone;
- (void)resetSteamPad:(HIDPadSlot *)pad;
- (void)describeSteamPad:(HIDPadSlot *)pad wireType:(unsigned *)wireType buttons:(uint32_t *)buttons capabilities:(uint16_t *)capabilities;
- (uint64_t)evaluateControllerShortcuts;
- (void)traceHIDControllerSend:(const char *)kind player:(int)player mask:(int)mask;
- (void)updateButtonFlags:(int)flag state:(BOOL)set;
- (xbox_stick_shaping)xboxStickShapingForRightStick:(BOOL)right;
- (HIDPadSlot *)padSlotForDevice:(IOHIDDeviceRef)device;
- (void)runWithPadSlot:(HIDPadSlot *)slot body:(void (^)(void))body;
- (BOOL)assignPlayerForPad:(HIDPadSlot *)pad;
- (unsigned)hidActiveMaskFor:(HIDPadSlot *)slot;
- (HIDPadSlot *)takePadSlotForDevice:(IOHIDDeviceRef)device;
- (void)markHIDGamepadReportSeen;
- (void)sendControllerEvent;
- (void)setGamepadMouseModeActive:(BOOL)active;
@end

@implementation HIDSupport
- (void)rumbleLowFreqMotor:(UInt16)low highFreqMotor:(UInt16)high { (void)low; (void)high; self.legacyWrites++; }
- (void)rumbleSteamPad:(HIDPadSlot *)slot low:(UInt16)low high:(UInt16)high { (void)low; (void)high; self.rumbleTarget = slot; }
- (void)sendSteamSettings {}
- (uint64_t)evaluateControllerShortcuts { return 0; }
- (void)traceHIDControllerSend:(const char *)kind player:(int)player mask:(int)mask { (void)kind; (void)player; (void)mask; }
- (void)updateButtonFlags:(int)flag state:(BOOL)set {
    if (set) self.controller.lastButtonFlags |= flag; else self.controller.lastButtonFlags &= ~flag;
    if (set) gButtonUnion |= (unsigned)self.controller.lastButtonFlags;   // what was down together on the way
    gPhysicalUnion |= self.controllerShortcutPhysicalButtons;
}
- (xbox_stick_shaping)xboxStickShapingForRightStick:(BOOL)right { (void)right; return xbox_stick_shaping_default(); }
''' + methods_text + r'''
@end

''' + region + "\n" + value_cb + "\n" + removal_cb + "\n" + steam_fns + r'''

static void crashHandler(int sig) {
    (void)sig;
    void *frames[48];
    int n = backtrace(frames, 48);
    backtrace_symbols_fd(frames, n, 2);
    _exit(3);
}

static int failures = 0;
#define CHECK(cond) do { if (!(cond)) { printf("    FAIL: %s (line %d)\n", #cond, __LINE__); failures++; } } while (0)

// The pad numbers GameController already holds (bit n = player n), shared with the HID driver as in ControllerSupport.
static unsigned gAssigned;
static int gReleased[16]; static int gReleasedCount;

static FakeDevice seriesA, seriesB;
static HIDSupport *fresh(unsigned assigned) {
    gArrivalCount = 0; gStateCount = 0; gReleasedCount = 0;
    gAssigned = assigned;
    gLog = [NSMutableArray array];
    HIDXboxForgetDevice((IOHIDDeviceRef)&seriesA);
    HIDXboxForgetDevice((IOHIDDeviceRef)&seriesB);
    HIDSupport *s = [[HIDSupport alloc] init];
    s.controller = [[Controller alloc] init];
    s.padSlots = [NSMutableArray array];
    s.shouldSendInputEvents = YES;
    s.hidPadReserveHandler = ^int(NSString *key) {
        (void)key;
        const int n = ds5_pad_choose_number(gAssigned, -1);
        if (n >= 0) gAssigned |= (1u << n);
        return n;
    };
    s.hidPadReleaseHandler = ^(int player) { gAssigned &= ~(1u << player); gReleased[gReleasedCount++] = player; };
    s.hidActiveMaskProvider = ^unsigned { return ds5_pad_active_mask(gAssigned); };
    return s;
}

// The descriptors the Xbox Series X|S (15 buttons) and the Xbox One S in Windows mode (10 buttons, Rx/Ry) declare.
static FakeDevice seriesA = {0x045E, 0x0B13, {15, false, false}, "SERIES-A"};
static FakeDevice seriesB = {0x045E, 0x0B13, {15, false, false}, "SERIES-B"};
static FakeDevice ps4 = {0x054C, 0x09CC, {0, false, false}, NULL};
static FakeDevice dualsense = {0x054C, 0x0CE6, {0, false, false}, NULL};
static FakeElement bit = {0, 1, kHIDPage_Button, 1};
static FakeElement stick = {0, 65535, kHIDPage_GenericDesktop, 0x30};

static void deliver(HIDSupport *s, FakeDevice *d, FakeElement *e, uint32_t page, uint32_t usage, long raw) {
    FakeElement element = *e;
    element.page = page;
    element.usage = usage;
    FakeValue value = {&element, raw};
    myHIDCallback((__bridge void *)s, 0, (void *)d, (IOHIDValueRef)&value);
}
static void press(HIDSupport *s, FakeDevice *d, uint32_t usage, long down) { deliver(s, d, &bit, kHIDPage_Button, usage, down); }
static State lastStateOf(int player) {
    for (int i = gStateCount - 1; i >= 0; i--) if (gStates[i].player == player) return gStates[i];
    State none = {-1, 0, 0, 0, 0, 0, 0, 0, 0};
    return none;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    if (getenv("DEBUG_TRACE")) signal(SIGSEGV, crashHandler);
    @autoreleasepool {
        printf("An Xbox pad alone:\n");
        HIDSupport *s = fresh(0);
        press(s, &seriesA, 1, 1);   // A
        CHECK(gArrivalCount == 1);
        CHECK(gArrivals[0].player == 0 && gArrivals[0].type == LI_CTYPE_XBOX_FOR_TEST && gArrivals[0].mask == 0x1);
        CHECK((gArrivals[0].caps & LI_CCAP_ANALOG_TRIGGERS) && (gArrivals[0].caps & LI_CCAP_RUMBLE));
        CHECK(gStateCount >= 1 && gStates[gStateCount - 1].player == 0 && (gStates[gStateCount - 1].buttons & A_FLAG));
        press(s, &seriesA, 1, 0);
        CHECK(gArrivalCount == 1);   // announced once

        printf("The same pad, a DualSense already holding player 0 through GameController:\n");
        s = fresh(0x1);
        press(s, &seriesA, 1, 1);
        CHECK(gArrivalCount == 1);
        CHECK(gArrivals[0].player == 1 && gArrivals[0].type == LI_CTYPE_XBOX_FOR_TEST);   // an Xbox pad, never a PlayStation pad
        CHECK(gArrivals[0].mask == 0x3);                                                  // the DualSense's bit stays set
        CHECK(lastStateOf(1).player == 1 && (lastStateOf(1).buttons & A_FLAG));
        CHECK(lastStateOf(0).player == -1);                                               // nothing is sent as the DualSense's player
        for (int i = 0; i < gStateCount; i++) CHECK(gStates[i].player != 0);
        CHECK(gStates[gStateCount - 1].mask == 0x3);

        printf("A DualSense that shows up as an HID device is not the HID driver's pad:\n");
        s = fresh(0x1);
        deliver(s, &dualsense, &stick, kHIDPage_GenericDesktop, 0x30, 40000);
        press(s, &dualsense, 1, 1);
        CHECK(gArrivalCount == 0 && gStateCount == 0 && s.padSlots.count == 0);

        printf("Two Xbox pads:\n");
        s = fresh(0);
        press(s, &seriesA, 1, 1);          // A on pad A
        press(s, &seriesB, 2, 1);          // B on pad B
        CHECK(gArrivalCount == 2);
        CHECK(gArrivals[0].player == 0 && gArrivals[1].player == 1);
        CHECK(gArrivals[0].type == LI_CTYPE_XBOX_FOR_TEST && gArrivals[1].type == LI_CTYPE_XBOX_FOR_TEST);
        CHECK(gArrivals[1].mask == 0x3);
        if (getenv("DEBUG_STATES")) for (int i = 0; i < gStateCount; i++) printf("      state %d: player=%d mask=0x%x buttons=0x%x\n", i, gStates[i].player, gStates[i].mask, gStates[i].buttons);
        CHECK((lastStateOf(0).buttons & (A_FLAG | B_FLAG)) == A_FLAG);    // pad B's B button is not pad A's
        CHECK((lastStateOf(1).buttons & (A_FLAG | B_FLAG)) == B_FLAG);
        deliver(s, &seriesB, &stick, kHIDPage_GenericDesktop, 0x30, 65535);   // pad B's left stick
        deliver(s, &seriesB, &stick, kHIDPage_GenericDesktop, 0x31, 32768);
        CHECK(lastStateOf(1).lx == 32767 && lastStateOf(0).lx == 0);
        CHECK(s.padSlots.count == 2);
        // A pad that has said nothing sends nothing, whatever the other does.
        s = fresh(0);
        press(s, &seriesA, 1, 1);
        CHECK(gArrivalCount == 1 && gStates[gStateCount - 1].player == 0);
        for (int i = 0; i < gStateCount; i++) CHECK(gStates[i].player == 0);

        printf("A pad that goes away frees its own number and nothing else:\n");
        s = fresh(0);
        press(s, &seriesA, 1, 1);
        press(s, &seriesB, 2, 1);
        int before = gStateCount;
        myHIDDeviceRemovalCallback((__bridge void *)s, 0, NULL, (IOHIDDeviceRef)&seriesB);
        CHECK(gReleasedCount == 1 && gReleased[0] == 1);
        CHECK(gStateCount == before + 1);
        CHECK(gStates[gStateCount - 1].player == 1 && gStates[gStateCount - 1].mask == 0x1 && gStates[gStateCount - 1].buttons == 0);
        CHECK(s.padSlots.count == 1 && s.hidGamepadReportSeen);
        press(s, &seriesA, 1, 0);
        CHECK(lastStateOf(0).player == 0 && gStates[gStateCount - 1].mask == 0x1);
        // The pad comes back: it is announced again, under the free number.
        press(s, &seriesB, 2, 1);
        CHECK(gArrivalCount == 3 && gArrivals[2].player == 1 && gArrivals[2].type == LI_CTYPE_XBOX_FOR_TEST);
        myHIDDeviceRemovalCallback((__bridge void *)s, 0, NULL, (IOHIDDeviceRef)&seriesA);
        myHIDDeviceRemovalCallback((__bridge void *)s, 0, NULL, (IOHIDDeviceRef)&seriesB);
        CHECK(!s.hidGamepadReportSeen && gAssigned == 0);

        printf("Pads of other makes announce what they are:\n");
        s = fresh(0);
        press(s, &seriesA, 1, 1);
        {
            // A DualShock 4 reaches the driver as reports; the slot carries it the same way.
            HIDPadSlot *slot = [s padSlotForDevice:(IOHIDDeviceRef)&ps4];
            CHECK(slot != nil && slot.family == PAD_FAMILY_PLAYSTATION);
            [s runWithPadSlot:slot body:^{ [s markHIDGamepadReportSeen]; [s sendControllerEvent]; }];
            CHECK(gArrivalCount == 2 && gArrivals[1].player == 1 && gArrivals[1].type == LI_CTYPE_PS_FOR_TEST && gArrivals[0].type == LI_CTYPE_XBOX_FOR_TEST);
        }

        printf("A pad GameController carries takes no number from the HID driver:\n");
        s = fresh(0);
        s.controllerDriver = 1;
        press(s, &seriesA, 1, 1);
        CHECK(gAssigned == 0 && gArrivalCount == 0 && gStateCount == 0);
        [s routeRumbleForPlayer:0 low:1 high:2];
        CHECK(s.legacyWrites == 1 && !s.rumbleTarget);
        [s routeRumbleForPlayer:1 low:1 high:2];
        CHECK(s.legacyWrites == 1 && !s.rumbleTarget);

        printf("Gamepad-mouse mode, two pads:\n");
        s = fresh(0);
        press(s, &seriesA, 1, 1);
        press(s, &seriesB, 2, 1);
        deliver(s, &seriesA, &stick, kHIDPage_GenericDesktop, 0x32, 65535);   // pad A's right stick, held
        deliver(s, &seriesA, &stick, kHIDPage_GenericDesktop, 0x35, 32768);
        before = gStateCount;
        s.menuOwner = s.padSlots.firstObject.controller;
        [s setGamepadMouseModeActive:YES];
        CHECK(gStateCount == before + 2);                                      // both pads let go
        for (int player = 0; player < 2; player++) {
            State released = lastStateOf(player);
            CHECK(released.player == player && released.buttons == 0 && released.rx == 0 && released.mask == 0x3);
        }
        press(s, &seriesB, 2, 0);
        CHECK(s.mouseStick.x == 32767);
        before = gStateCount;
        myHIDDeviceRemovalCallback((__bridge void *)s, 0, NULL, (IOHIDDeviceRef)&seriesA);
        State removal = {0, 2, 0, 0, 0, 0, 0, 0, 0};
        CHECK(gStateCount == before + 1 && memcmp(&gStates[before], &removal, sizeof(removal)) == 0);
        CHECK(s.mouseStick.x == 0);

        printf("Steam Controller, host type Automatic, then DualShock 4, through a puck:\n");
        {
            static FakeDevice puck = {.vid = 0x28DE, .pid = 0x1304};
            void (^report)(HIDSupport *, const uint8_t *, CFIndex) = ^(HIDSupport *target, const uint8_t *bytes, CFIndex length) {
                HIDPadSlot *slot = [target padSlotForDevice:(IOHIDDeviceRef)&puck];
                [target runWithPadSlot:slot body:^{ HIDHandleSteamReport(target, (IOHIDDeviceRef)&puck, bytes, length); }];
            };
            uint8_t state[46] = {0x42, 0, 0x81};                                  // A and R4
            state[5] = 0x02;                                                      // left trackpad touched
            state[43] = 0x10;                                                     // gyro y 4096
            s = fresh(0);
            gVirtualType = 0; gTouchCount = gMotionCount = 0; gNow = 100;
            report(s, state, sizeof(state));
            CHECK(gArrivalCount == 1 && gArrivals[0].type == 0 && gArrivals[0].caps == (LI_CCAP_ANALOG_TRIGGERS | LI_CCAP_RUMBLE));
            CHECK(gStateCount == 1 && gStates[0].buttons == (A_FLAG | PADDLE1_FLAG));
            CHECK(gTouchCount == 0 && gMotionCount == 0);
            report(s, state, sizeof(state));
            CHECK(gStateCount == 1);                                              // nothing changed, nothing sent

            const uint8_t gone[2] = {0x79, 1};
            report(s, gone, 2);
            CHECK(gAssigned == 0 && gStateCount == 2 && gStates[1].buttons == 0 && gStates[1].mask == 0 && !s.hidGamepadReportSeen);
            CHECK(!s.padSlots.firstObject.physicalButtons && !s.padSlots.firstObject.controller.lastButtonFlags);
            report(s, gone, 2);
            CHECK(gStateCount == 2 && gReleasedCount == 1);

            gVirtualType = 2;
            report(s, state, sizeof(state));
            CHECK(gArrivalCount == 2 && gArrivals[1].type == LI_CTYPE_PS_FOR_TEST);
            CHECK(gArrivals[1].caps == (LI_CCAP_ANALOG_TRIGGERS | LI_CCAP_RUMBLE | LI_CCAP_TOUCHPAD | LI_CCAP_ACCEL | LI_CCAP_GYRO));
            CHECK(gTouchCount == 1 && gTouches[0].event == LI_TOUCH_EVENT_DOWN && gTouches[0].pointer == 0 && gTouches[0].x == 0.25f);
            CHECK(gMotionCount == 0);                                             // the host has not asked
            HIDPadSlot *slot = [s padSlotForDevice:(IOHIDDeviceRef)&puck];
            slot.gyroRateHz = 100;
            report(s, state, sizeof(state));
            CHECK(gMotionCount == 1 && gMotions[0].type == LI_MOTION_TYPE_GYRO && gMotions[0].z == -250.0f);
            report(s, state, sizeof(state));
            CHECK(gMotionCount == 1 && gTouchCount == 1);                         // within the host's rate, finger still
            gNow += 0.01;
            report(s, state, sizeof(state));
            CHECK(gMotionCount == 2);
            s.shouldSendInputEvents = NO;
            report(s, state, sizeof(state));
            report(s, state, sizeof(state));
            CHECK(gMotionCount == 3 && gMotions[2].z == 0.0f);                    // a pause stops the rotation, once
            CHECK(gTouchCount == 2 && gTouches[1].event == LI_TOUCH_EVENT_UP);
            s.shouldSendInputEvents = YES;
            press(s, &seriesA, 1, 1);
            [s routeRumbleForPlayer:1 low:1 high:2];
            CHECK(s.legacyWrites == 1 && !s.rumbleTarget);
            [s routeRumbleForPlayer:0 low:3 high:4];
            CHECK(s.legacyWrites == 1 && s.rumbleTarget == slot);
            s.rumbleTarget = nil;
            report(s, gone, 2);
            [s routeRumbleForPlayer:0 low:5 high:6];
            CHECK(s.legacyWrites == 1 && !s.rumbleTarget);
        }

        s = fresh(0);
        FakeDevice usb = {.vid = 0x28DE, .pid = 0x1302};
        FakeDevice receiver = {.vid = 0x28DE, .pid = 0x1305};
        HIDPadSlot *direct = [s padSlotForDevice:(IOHIDDeviceRef)&usb];
        HIDPadSlot *wireless = [s padSlotForDevice:(IOHIDDeviceRef)&receiver];
        {
            CHECK(![s needsSteamSettings:direct]);
            s.inputContext = (__bridge void *)s;
            CHECK([s needsSteamSettings:direct] && ![s needsSteamSettings:wireless]);
            wireless.reportSeen = YES;
            CHECK([s needsSteamSettings:wireless]);
            s.steamSleeping = YES;
            CHECK(![s needsSteamSettings:direct] && ![s needsSteamSettings:wireless]);
            s.steamSleeping = NO;
            CHECK([s needsSteamSettings:direct]);
            s.controllerDriver = 1;
            CHECK(![s needsSteamSettings:direct]);
        }

        printf("Two Steam Controllers, and a report that swaps buttons:\n");
        {
            static FakeDevice first = {.vid = 0x28DE, .pid = 0x1303, .serial = "S1"}, second = {.vid = 0x28DE, .pid = 0x1303, .serial = "S2"};
            void (^report)(HIDSupport *, FakeDevice *, uint32_t) = ^(HIDSupport *target, FakeDevice *device, uint32_t buttons) {
                uint8_t bytes[46] = {0x45, 0, (uint8_t)buttons, (uint8_t)(buttons >> 8), (uint8_t)(buttons >> 16), (uint8_t)(buttons >> 24)};
                const uint8_t *data = bytes;
                HIDPadSlot *slot = [target padSlotForDevice:(IOHIDDeviceRef)device];
                [target runWithPadSlot:slot body:^{ HIDHandleSteamReport(target, (IOHIDDeviceRef)device, data, 46); }];
            };
            s = fresh(0);
            report(s, &first, STEAM_BUTTON_A);
            report(s, &second, 0);
            report(s, &first, 0);
            CHECK(lastStateOf(0).buttons == 0);                                   // the other pad did not hide the release

            // View, Menu and RB, then View, Menu and LB: LB and RB were never down together.
            report(s, &first, STEAM_BUTTON_BACK | STEAM_BUTTON_START | STEAM_BUTTON_RB);
            gButtonUnion = 0; gPhysicalUnion = 0;
            report(s, &first, STEAM_BUTTON_BACK | STEAM_BUTTON_START | STEAM_BUTTON_LB);
            CHECK((gButtonUnion & (LB_FLAG | RB_FLAG)) == LB_FLAG);
            CHECK(gPhysicalUnion == (BACK_FLAG | PLAY_FLAG | LB_FLAG));
        }

        printf(failures ? "FAIL: %d check(s) failed\n" : "PASS: hid pad identity\n", failures);
    }
    return failures ? 1 : 0;
}
'''
harness = harness.replace("FAMILY_FN_HERE", family_fn)
harness = harness.replace("LI_CTYPE_XBOX_FOR_TEST", "1").replace("LI_CTYPE_PS_FOR_TEST", "2")

with tempfile.TemporaryDirectory() as tmp:
    out = Path(tmp) / "hid-pad-identity"
    source = Path(tmp) / "harness.m"
    source.write_text(harness)
    compile_cmd = ["xcrun", "clang", "-fobjc-arc", "-Wno-objc-method-access", "-Wno-deprecated-declarations", "-Wno-unused-function", "-I",
                   str(root / "Limelight/Input"), "-framework", "Foundation", "-framework", "IOKit", "-o", str(out), str(source)]
    compile_cmd[2:2] = os.environ.get("HARNESS_FLAGS", "").split()
    built = subprocess.run(compile_cmd, capture_output=True, text=True)
    if built.returncode != 0:
        sys.stdout.write(built.stderr)
        sys.exit(2)
    if os.environ.get("KEEP_BIN"):
        shutil.copy(out, os.environ["KEEP_BIN"])
    sys.exit(subprocess.run([str(out)]).returncode)
