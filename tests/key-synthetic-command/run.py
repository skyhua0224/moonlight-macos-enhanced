#!/usr/bin/env python3
"""Synthetic Command chords (#144): a key event that carries the Command flag with no Command flagsChanged edge.

Runs the production HIDSupport keyboard methods (extracted from Limelight/Input/HIDSupport.m, so the test cannot drift
from the code) against a recorder that stands in for LiSendKeyboardEventCtx. Needs clang and AppKit (macOS):

    python3 tests/key-synthetic-command/run.py          # the cases below, with constructed events
    python3 tests/key-synthetic-command/run.py --live   # real CGEvents, by hand (see below); not part of CI

--live posts Command+C as two CGEvents carrying the flag and no modifier key, with CGEventPostToPid to this test's own
process only (nothing reaches another app or changes the system modifier state), receives them through local NSEvent
monitors the way the stream window does, feeds them to the production HIDSupport methods and prints what the host would
get. Needs a logged-in session and Accessibility for the terminal or ssh process that posts.

Cases:
  synthetic        another app posts Command+C as two key events with the flag and no Command edge: the host must see
                   Win down, C down, C up, Win up, and nothing held afterwards.
  synthetic-xlate  the same under shortcut translation (Command becomes Control): Ctrl down, C, Ctrl up.
  real-hold        a real Command press (its edge reaches the controller first) held over two chords: Win stays down
                   from the press to the release, exactly as before.
  real-late-edge   a real keyboard, Command released before the key up: the release comes with the key up as before.
  windows-order    Command is the held LeftAlt in Windows key order: a real edge, unchanged.
"""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
hid = (root / 'Limelight/Input/HIDSupport.m').read_text()


def extract(source, signature, optional=False):
    a = source.find(signature)
    if a < 0:
        if optional:
            return ''
        raise SystemExit('not found in HIDSupport.m: ' + signature)
    i = source.index('{', a) + 1
    depth = 1
    while depth:
        if source[i] == '{':
            depth += 1
        elif source[i] == '}':
            depth -= 1
        i += 1
    return source[a:i]


statics = '\n'.join(extract(hid, s) for s in (
    'static HIDKeyboardPhysicalModifierMask HIDPhysicalModifierMaskForKeyCode(',
    'static NSEventModifierFlags HIDModifierFlagForKeyCode(',
    'static NSEventModifierFlags HIDDeviceModifierMaskForKeyCode(',
    'static BOOL HIDEventCarriesDeviceModifierState(',
    'static HIDKeyboardPhysicalModifierMask HIDEffectivePhysicalModifierMaskForEvent(',
    'static BOOL HIDIsModifierKeyCode(',
    'static char HIDRemoteModifierFlagsToGenericFlags(',
    'static inline uint32_t HIDPackKeyPair(',
    'static inline short HIDKeyPairKeyCode(',
    'static inline char HIDKeyPairFlags(',
))
methods = '\n'.join(extract(hid, s, optional=opt) for s, opt in (
    ('- (BOOL)usesKeyboardCommandToControlCompatibility {', False),
    ('- (BOOL)usesKeyboardLeftControlWinSwapCompatibility {', False),
    ('- (BOOL)usesKeyboardOptionCommandSwapCompatibility {', False),
    ('- (BOOL)usesKeyboardShortcutTranslationCompatibility {', False),
    ('- (void)updateKeyboardPhysicalModifierStateFromEvent:', False),
    ('- (BOOL)shouldApplyKeyboardShortcutTranslationForEvent:', False),
    ('- (NSUInteger)desiredRemoteKeyboardModifierMaskForEvent:', False),
    ('- (void)syncKeyboardModifierStateForEvent:', False),
    ('- (void)flagsChanged:', False),
    ('- (void)keyDown:', False),
    ('- (void)keyUp:', False),
    ('- (char)translatedModifierFlagsForEvent:', False),
    ('- (void)noteKeyboardCommandEdgeForEvent:', True),
    ('- (BOOL)eventCarriesCommandWithoutPhysicalEdge:', True),
))
note_defined = '- (void)noteKeyboardCommandEdgeForEvent:' in methods

program = r'''#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#include <assert.h>
#include "KeyboardRouting.h"

enum { KEY_ACTION_DOWN = 0x03, KEY_ACTION_UP = 0x04 };
enum { MODIFIER_SHIFT = 0x01, MODIFIER_CTRL = 0x02, MODIFIER_ALT = 0x04, MODIFIER_META = 0x08 };
enum { KeyboardCompatibilityModeStandard = 0, KeyboardCompatibilityModeCommandToControl = 1,
       KeyboardCompatibilityModeSwapLeftControlAndWin = 2, KeyboardCompatibilityModeShortcutTranslation = 3,
       KeyboardCompatibilityModeHybrid = 4, KeyboardCompatibilityModeSwapOptionAndCommand = 5 };
typedef id PML_INPUT_STREAM_CONTEXT;
typedef int KeyboardCompatibilityMode;
static NSMutableArray<NSString *> *packets;
#define HIDInputContext(support) (support)
#define HIDValidateInputContext(ctx, operation) ((ctx) != nil)
#define HIDDispatchInput(support, ctx, block) (block)()
#define Log(...) ((void)0)
#define SS_KBE_FLAG_NON_NORMALIZED 0x01

static void record(short key, char action, char modifiers) {
    [packets addObject:[NSString stringWithFormat:@"%s %02X mod=%02X", action == KEY_ACTION_DOWN ? "DOWN" : "UP  ",
                                                  key & 0xff, modifiers]];
}
static void LiSendKeyboardEventCtx(PML_INPUT_STREAM_CONTEXT input, short key, char action, char modifiers) {
    record(key, action, modifiers);
}
static void LiSendKeyboardEvent2Ctx(PML_INPUT_STREAM_CONTEXT input, short key, char action, char modifiers, char flags) {
    record(key, action, modifiers);
}

''' + statics + r'''

@interface FakeHID : NSObject {
    NSMutableDictionary<NSNumber *, NSNumber *> *_pressedKeyPairs;
    NSLock *_pressedKeyPairsLock;
}
@property BOOL shouldSendInputEvents;
@property NSUInteger keyboardPhysicalModifierSourceMask;
@property NSUInteger keyboardRemoteModifierMask;
@property NSUInteger keyboardDeferredShortcutTranslationCommandMask;
@property BOOL keyboardCommandEdgeHeld;
@property int mode;
@end
@implementation FakeHID
- (instancetype)init {
    self = [super init];
    _pressedKeyPairs = [NSMutableDictionary dictionary];
    _pressedKeyPairsLock = [NSLock new];
    self.shouldSendInputEvents = YES;
    return self;
}
- (KeyboardCompatibilityMode)keyboardCompatibilityMode { return self.mode; }
- (uint32_t)keyPairForMacKeyCode:(unsigned short)macKeyCode {
    short vk = macKeyCode == kVK_ANSI_C ? 0x43 : macKeyCode == kVK_ANSI_V ? 0x56 : macKeyCode == kVK_Tab ? 0x09 : 0;
    return HIDPackKeyPair((short)(0x8000 | vk), 0);
}
''' + methods + ('' if note_defined else r'''
- (void)noteKeyboardCommandEdgeForEvent:(NSEvent *)event {}
''') + r'''
@end

static NSEvent *flagsEvent(unsigned short key, NSEventModifierFlags flags) {
    return [NSEvent keyEventWithType:NSEventTypeFlagsChanged location:NSZeroPoint modifierFlags:flags timestamp:1
                        windowNumber:0 context:nil characters:@"" charactersIgnoringModifiers:@"" isARepeat:NO
                             keyCode:key];
}
static NSEvent *keyEvent(NSEventType type, unsigned short key, NSEventModifierFlags flags) {
    return [NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:flags timestamp:1 windowNumber:0
                             context:nil characters:@"c" charactersIgnoringModifiers:@"c" isARepeat:NO keyCode:key];
}

static int failures;
static void expect(const char *name, NSArray<NSString *> *want) {
    BOOL ok = [packets isEqualToArray:want];
    printf("%s: %s\n", ok ? "PASS" : "FAIL", name);
    if (!ok) {
        failures++;
        printf("  want:\n");
        for (NSString *s in want) printf("    %s\n", s.UTF8String);
        printf("  got:\n");
        for (NSString *s in packets) printf("    %s\n", s.UTF8String);
    }
    packets = [NSMutableArray array];
}

// What the stream controller does with a Command edge: the local monitor reports it to the keyboard adapter first,
// then the deferral logic keeps it from the host until a key or the release decides.
static void controllerCommandEdge(FakeHID *h, NSEvent *e, BOOL forwardToHost) {
    [h noteKeyboardCommandEdgeForEvent:e];
    if (forwardToHost) [h flagsChanged:e];
}

int main(void) { @autoreleasepool {
    packets = [NSMutableArray array];
    const NSEventModifierFlags cmd = NSEventModifierFlagCommand;

    for (int alt = 0; alt <= 1; alt++) {
        FakeHID *h = [FakeHID new];
        unsigned short mod = alt ? kVK_Option : kVK_Control, key = alt ? kVK_Tab : kVK_ANSI_C;
        NSEventModifierFlags flags = alt ? NSEventModifierFlagOption : NSEventModifierFlagControl;
        [h flagsChanged:flagsEvent(mod, flags)];
        [h keyDown:keyEvent(NSEventTypeKeyDown, key, flags)];
        [h flagsChanged:flagsEvent(mod, 0)];
        [h keyUp:keyEvent(NSEventTypeKeyUp, key, flags)];
        expect(alt ? "late Tab up cannot restore Alt" : "late C up cannot restore Control",
               alt ? @[@"DOWN A4 mod=04", @"DOWN 09 mod=04", @"UP   A4 mod=00", @"UP   09 mod=00"]
                   : @[@"DOWN A2 mod=02", @"DOWN 43 mod=02", @"UP   A2 mod=00", @"UP   43 mod=00"]);
    }
    {   // synthetic: a flag with no edge, both events carry it.
        FakeHID *h = [FakeHID new];
        [h keyDown:keyEvent(NSEventTypeKeyDown, kVK_ANSI_C, cmd)];
        [h keyUp:keyEvent(NSEventTypeKeyUp, kVK_ANSI_C, cmd)];
        expect("synthetic Command+C leaves nothing held on the host",
               @[@"DOWN 5B mod=08", @"DOWN 43 mod=08", @"UP   43 mod=08", @"UP   5B mod=00"]);
        if (h.keyboardRemoteModifierMask != 0) { puts("FAIL: host modifier state not cleared"); failures++; }
    }
    {   // synthetic, key up without the flag.
        FakeHID *h = [FakeHID new];
        [h keyDown:keyEvent(NSEventTypeKeyDown, kVK_ANSI_C, cmd)];
        [h keyUp:keyEvent(NSEventTypeKeyUp, kVK_ANSI_C, 0)];
        expect("synthetic Command+C whose key up has no flag",
               @[@"DOWN 5B mod=08", @"DOWN 43 mod=08", @"UP   5B mod=00", @"UP   43 mod=00"]);
        if (h.keyboardRemoteModifierMask != 0) { puts("FAIL: host modifier state not cleared"); failures++; }
    }
    {   // synthetic, two chords in a row.
        FakeHID *h = [FakeHID new];
        for (int i = 0; i < 2; i++) {
            [h keyDown:keyEvent(NSEventTypeKeyDown, kVK_ANSI_C, cmd)];
            [h keyUp:keyEvent(NSEventTypeKeyUp, kVK_ANSI_C, cmd)];
        }
        expect("two synthetic chords are each balanced",
               @[@"DOWN 5B mod=08", @"DOWN 43 mod=08", @"UP   43 mod=08", @"UP   5B mod=00",
                 @"DOWN 5B mod=08", @"DOWN 43 mod=08", @"UP   43 mod=08", @"UP   5B mod=00"]);
    }
    {   // synthetic under shortcut translation: Command becomes Control for the chord.
        FakeHID *h = [FakeHID new];
        h.mode = KeyboardCompatibilityModeShortcutTranslation;
        [h keyDown:keyEvent(NSEventTypeKeyDown, kVK_ANSI_C, cmd)];
        [h keyUp:keyEvent(NSEventTypeKeyUp, kVK_ANSI_C, cmd)];
        expect("synthetic Command+C under shortcut translation sends Ctrl+C and releases Ctrl",
               @[@"DOWN A2 mod=02", @"DOWN 43 mod=02", @"UP   43 mod=02", @"UP   A2 mod=00"]);
    }
    {   // real keyboard: edge first (deferred, not forwarded), two chords while held, then the release.
        FakeHID *h = [FakeHID new];
        controllerCommandEdge(h, flagsEvent(kVK_Command, cmd), NO);
        [h keyDown:keyEvent(NSEventTypeKeyDown, kVK_ANSI_C, cmd)];
        [h keyUp:keyEvent(NSEventTypeKeyUp, kVK_ANSI_C, cmd)];
        [h keyDown:keyEvent(NSEventTypeKeyDown, kVK_ANSI_V, cmd)];
        [h keyUp:keyEvent(NSEventTypeKeyUp, kVK_ANSI_V, cmd)];
        controllerCommandEdge(h, flagsEvent(kVK_Command, 0), YES);
        expect("real Command held over two chords keeps Win down until the release",
               @[@"DOWN 5B mod=08", @"DOWN 43 mod=08", @"UP   43 mod=08", @"DOWN 56 mod=08", @"UP   56 mod=08",
                 @"UP   5B mod=00"]);
    }
    {   // real keyboard, Command released before the key up (fast chord).
        FakeHID *h = [FakeHID new];
        controllerCommandEdge(h, flagsEvent(kVK_Command, cmd), NO);
        [h keyDown:keyEvent(NSEventTypeKeyDown, kVK_ANSI_C, cmd)];
        controllerCommandEdge(h, flagsEvent(kVK_Command, 0), YES);
        [h keyUp:keyEvent(NSEventTypeKeyUp, kVK_ANSI_C, 0)];
        expect("real Command released before the key up",
               @[@"DOWN 5B mod=08", @"DOWN 43 mod=08", @"UP   5B mod=00", @"UP   43 mod=00"]);
    }
    {   // real keyboard, a following synthetic chord must not be mistaken for the real hold after release.
        FakeHID *h = [FakeHID new];
        controllerCommandEdge(h, flagsEvent(kVK_Command, cmd), NO);
        [h keyDown:keyEvent(NSEventTypeKeyDown, kVK_ANSI_C, cmd)];
        [h keyUp:keyEvent(NSEventTypeKeyUp, kVK_ANSI_C, cmd)];
        controllerCommandEdge(h, flagsEvent(kVK_Command, 0), YES);
        packets = [NSMutableArray array];
        [h keyDown:keyEvent(NSEventTypeKeyDown, kVK_ANSI_C, cmd)];
        [h keyUp:keyEvent(NSEventTypeKeyUp, kVK_ANSI_C, cmd)];
        expect("a synthetic chord after a real release is balanced again",
               @[@"DOWN 5B mod=08", @"DOWN 43 mod=08", @"UP   43 mod=08", @"UP   5B mod=00"]);
    }
    {   // Windows key order: Command is the held LeftAlt, forwarded straight away as a real edge.
        FakeHID *h = [FakeHID new];
        h.mode = KeyboardCompatibilityModeSwapOptionAndCommand;
        controllerCommandEdge(h, flagsEvent(kVK_Command, cmd), YES);
        [h keyDown:keyEvent(NSEventTypeKeyDown, kVK_Tab, cmd)];
        [h keyUp:keyEvent(NSEventTypeKeyUp, kVK_Tab, cmd)];
        controllerCommandEdge(h, flagsEvent(kVK_Command, 0), YES);
        expect("Windows key order keeps LeftAlt held across the chord",
               @[@"DOWN A4 mod=04", @"DOWN 09 mod=04", @"UP   09 mod=04", @"UP   A4 mod=00"]);
    }
    if (failures) { printf("%d case(s) failed\n", failures); return 1; }
    puts("all cases passed");
    return 0;
} }
'''

head = program[:program.index('static NSEvent *flagsEvent(')]
live_main = r'''
#import <ApplicationServices/ApplicationServices.h>
int main(void) { @autoreleasepool {
    packets = [NSMutableArray array];
    NSApplication *app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(-3000, -3000, 100, 100)
                                                    styleMask:NSWindowStyleMaskBorderless
                                                      backing:NSBackingStoreBuffered defer:NO];
    [window orderFrontRegardless];
    [window makeKeyWindow];
    FakeHID *hid = [FakeHID new];
    __block int flagsEvents = 0;
    [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged)
                                          handler:^NSEvent *(NSEvent *e) {
        printf("received %s keyCode=%d flags=0x%lx\n", e.type == NSEventTypeKeyDown ? "keyDown" : e.type == NSEventTypeKeyUp ? "keyUp" : "flagsChanged",
               e.keyCode, (unsigned long)e.modifierFlags);
        if (e.type == NSEventTypeFlagsChanged) { flagsEvents++; [hid noteKeyboardCommandEdgeForEvent:e]; }
        else if (e.type == NSEventTypeKeyDown) [hid keyDown:e];
        else [hid keyUp:e];
        return nil;
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        for (int down = 1; down >= 0; down--) {
            CGEventRef e = CGEventCreateKeyboardEvent(source, kVK_ANSI_C, down);
            CGEventSetFlags(e, kCGEventFlagMaskCommand);
            CGEventPostToPid(getpid(), e);
            CFRelease(e);
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        printf("Command flagsChanged events received: %d\n", flagsEvents);
        printf("what the host gets:\n");
        for (NSString *p in packets) printf("  %s\n", p.UTF8String);
        BOOL balanced = hid.keyboardRemoteModifierMask == 0;
        printf("%s: host modifier state after the chord is %s\n", balanced ? "PASS" : "FAIL", balanced ? "clear" : "STUCK (Win held)");
        exit(balanced ? 0 : 1);
    });
    [app run];
} }
'''
if '--live' in sys.argv:
    program = head + live_main

with tempfile.TemporaryDirectory(prefix='key-synth-') as tmp:
    p = Path(tmp)
    (p / 'test.m').write_text(program)
    subprocess.run(['clang', '-fobjc-arc', '-Wno-unused-function', '-framework', 'AppKit', '-framework', 'Carbon', '-framework', 'ApplicationServices',
                    '-I', str(root / 'Limelight/Input'), str(p / 'test.m'), '-o', str(p / 'test')], check=True)
    raise SystemExit(subprocess.run([str(p / 'test')]).returncode)
