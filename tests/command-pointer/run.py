#!/usr/bin/env python3
"""Command held for the pointer: a click or scroll while a bare Command press is still deferred.

The stream controller keeps a bare Command edge from the host until the next key or the release decides what it was
(a standalone press opens Start; a chord may be translated). Pointer events carry no modifiers to the host, so before
this fix Command+click, Command+drag and Command+scroll reached the host without Win: Win+drag (move a window) and
Win+scroll (switch workspaces) on Linux tiling desktops, and Win+scroll in the Windows Magnifier, did nothing.

Runs the production controller methods (flagsChanged:, shouldDeferCommandModifierForShortcutHandlingWithEvent:,
resolveDeferredCommandModifierWithoutRemoteTapWithReason:event: and forwardDeferredCommandModifierForPointerEvent:
from StreamViewController+MouseCapture.m and StreamViewController+Input.m) and the production HIDSupport modifier methods (from HIDSupport.m) against
a recorder that stands in for LiSendKeyboardEventCtx. Needs clang and AppKit (macOS):

    python3 tests/command-pointer/run.py

Cases:
  click          left Command held, a click: Win goes down before the click, and up with the Command release.
  right-command  right Command held, a scroll: RightWin.
  twice          two pointer events in one hold: Win goes down once.
  no-flag        a pointer event that no longer carries Command: nothing is sent; the release is a standalone tap.
  key-first      Command already used by a key chord: a later pointer event sends nothing more.
  standalone     a bare press and release with no pointer event is still a standalone tap.
  input-off      a click while input is off (the click that captures the pointer) keeps the deferral; the next
                 click forwards Command once.
  roll           left Command held and forwarded, then right Command pressed and left released first: both
                 releases reach HIDSupport, nothing stays held, and the next bare tap is deferred again.
  windows-order  Command is the held LeftAlt in Windows key order: never deferred, so nothing to forward.
"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
hid = (root / 'Limelight/Input/HIDSupport.m').read_text()
views = root / 'Limelight/macOS/ViewControllers'
capture = (views / 'StreamViewController+MouseCapture.m').read_text()
internal = (views / 'StreamViewController_Internal.h').read_text()


def extract(source, signature):
    a = source.find(signature)
    if a < 0:
        raise SystemExit('not found: ' + signature)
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
))
hid_methods = '\n'.join(extract(hid, s) for s in (
    '- (BOOL)usesKeyboardCommandToControlCompatibility {',
    '- (BOOL)usesKeyboardLeftControlWinSwapCompatibility {',
    '- (BOOL)usesKeyboardOptionCommandSwapCompatibility {',
    '- (BOOL)usesKeyboardShortcutTranslationCompatibility {',
    '- (void)updateKeyboardPhysicalModifierStateFromEvent:',
    '- (BOOL)shouldApplyKeyboardShortcutTranslationForEvent:',
    '- (NSUInteger)desiredRemoteKeyboardModifierMaskForEvent:',
    '- (void)syncKeyboardModifierStateForEvent:',
    '- (void)beginDeferredShortcutTranslationCommandHoldForKeyCode:',
    '- (void)flagsChanged:',
))
relevant = extract(internal, 'static inline NSEventModifierFlags MLRelevantShortcutModifiers(')
capture += (views / 'StreamViewController+Input.m').read_text()
controller = '\n'.join(extract(capture, s) for s in (
    '- (void)resetKeyboardRouting {',
    '- (void)flagsChanged:(NSEvent *)event {',
    '- (BOOL)shouldDeferCommandModifierForShortcutHandlingWithEvent:',
    '- (void)resolveDeferredCommandModifierWithoutRemoteTapWithReason:',
    '- (void)forwardDeferredCommandModifierForPointerEvent:',
))

program = r'''#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#include "KeyboardRouting.h"

enum { KEY_ACTION_DOWN = 0x03, KEY_ACTION_UP = 0x04 };
enum { MODIFIER_SHIFT = 0x01, MODIFIER_CTRL = 0x02, MODIFIER_ALT = 0x04, MODIFIER_META = 0x08 };
enum { KeyboardCompatibilityModeStandard = 0, KeyboardCompatibilityModeCommandToControl = 1,
       KeyboardCompatibilityModeSwapLeftControlAndWin = 2, KeyboardCompatibilityModeShortcutTranslation = 3,
       KeyboardCompatibilityModeHybrid = 4, KeyboardCompatibilityModeSwapOptionAndCommand = 5 };
typedef id PML_INPUT_STREAM_CONTEXT;
typedef int KeyboardCompatibilityMode;
static NSMutableArray<NSString *> *packets;
static NSString *MLShortcutActionReleaseMouseCapture = @"releaseMouseCapture";
static int settingsMode;
#define HIDInputContext(support) (support)
#define HIDDispatchInput(support, ctx, block) (block)()
#define Log(...) ((void)0)

static void LiSendKeyboardEventCtx(PML_INPUT_STREAM_CONTEXT input, short key, char action, char modifiers) {
    [packets addObject:[NSString stringWithFormat:@"%s %02X mod=%02X", action == KEY_ACTION_DOWN ? "DOWN" : "UP  ",
                                                  key & 0xff, modifiers]];
}

''' + relevant + '\n' + statics + r'''

@interface SettingsClass : NSObject
+ (int)keyboardCompatibilityModeFor:(NSString *)key;
@end
@implementation SettingsClass
+ (int)keyboardCompatibilityModeFor:(NSString *)key { return settingsMode; }
@end
@interface CapsLockKeyEvent : NSObject
+ (NSEvent *)keyPressFrom:(NSEvent *)e;
@end
@implementation CapsLockKeyEvent
+ (NSEvent *)keyPressFrom:(NSEvent *)e { return nil; }
@end
@interface StreamShortcut : NSObject
@property BOOL modifierOnly;
@property NSEventModifierFlags modifierFlags;
@end
@implementation StreamShortcut
@end
@interface FakeHost : NSObject
@property NSString *uuid;
@end
@implementation FakeHost
@end
@interface FakeApp : NSObject
@property FakeHost *host;
@end
@implementation FakeApp
@end

static BOOL windows;
@interface MLDeckActivity : NSObject @end
@implementation MLDeckActivity
+ (BOOL)reportsWindowsWithHostUUID:(NSString *)uuid { return windows; }
@end
@interface FakeHID : NSObject
@property BOOL shouldSendInputEvents;
@property NSUInteger keyboardPhysicalModifierSourceMask;
@property NSUInteger keyboardRemoteModifierMask;
@property NSUInteger keyboardDeferredShortcutTranslationCommandMask;
@property int mode;
@end
@implementation FakeHID
- (KeyboardCompatibilityMode)keyboardCompatibilityMode { return self.mode; }
- (void)noteKeyboardCommandEdgeForEvent:(NSEvent *)event {}
- (void)releaseAllModifierKeys {}
''' + extract((root / 'Limelight/Input/HIDSupport+Scroll.m').read_text(), '- (void)maskPointerWinKey {') + r'''
- (void)endDeferredShortcutTranslationCommandHoldForKeyCode:(unsigned short)keyCode {
    [packets addObject:[NSString stringWithFormat:@"END %02X", keyCode]];
}
- (void)sendSyntheticRemoteModifierTapForKeyCode:(unsigned short)keyCode
         preferShortcutTranslationCommandMapping:(BOOL)prefer {
    [packets addObject:[NSString stringWithFormat:@"TAP %02X", keyCode]];
}
''' + hid_methods + r'''
@end

@interface TestStream : NSObject
@property FakeHID *hidSupport;
@property FakeApp *app;
@property BOOL deferredCommandModifierPendingForShortcutTranslation;
@property BOOL deferredCommandModifierForwardedAsHeld;
@property NSUInteger deferredCommandModifierDispatchToken;
@property NSEvent *deferredCommandModifierEvent;
@property BOOL commandModifierHeldForPointer;
@property NSMutableSet *heldKeyEquivalentCodes;
@property BOOL capsLockStateKnown;
@property BOOL capsLockLastState;
@property NSUInteger pendingOptionUncaptureToken;
@property uint64_t lastOptionUncaptureAtMs;
- (void)flagsChanged:(NSEvent *)event;
- (void)forwardDeferredCommandModifierForPointerEvent:(NSEvent *)event reason:(NSString *)reason;
- (void)resolveDeferredCommandModifierWithoutRemoteTapWithReason:(NSString *)reason event:(NSEvent *)event;
@end
@implementation TestStream
- (void)routeFlagsChangedToInputMethod:(NSEvent *)event {}
- (BOOL)usesDirectCapsLock { return NO; }
- (BOOL)onKeyboardEquivalent:(NSEvent *)event { return YES; }
- (StreamShortcut *)streamShortcutForAction:(NSString *)action { return nil; }
- (uint64_t)nowMs { return 0; }
- (void)suppressConnectionWarningsForSeconds:(double)seconds reason:(NSString *)reason {}
- (void)uncaptureMouseWithCode:(NSString *)code reason:(NSString *)reason {}
''' + controller + r'''
@end

static NSEvent *flagsEvent(unsigned short key, NSEventModifierFlags flags) {
    return [NSEvent keyEventWithType:NSEventTypeFlagsChanged location:NSZeroPoint modifierFlags:flags timestamp:1
                        windowNumber:0 context:nil characters:@"" charactersIgnoringModifiers:@"" isARepeat:NO
                             keyCode:key];
}
static NSEvent *click(NSEventModifierFlags flags) {
    return [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:NSZeroPoint modifierFlags:flags timestamp:1
                          windowNumber:0 context:nil eventNumber:0 clickCount:1 pressure:1];
}

static int failures;
static void expect(const char *name, BOOL ok, NSArray<NSString *> *want) {
    ok = ok && [packets isEqualToArray:want];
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

static TestStream *stream(int mode) {
    settingsMode = mode;
    TestStream *c = [TestStream new];
    c.hidSupport = [FakeHID new];
    c.hidSupport.shouldSendInputEvents = YES;
    c.hidSupport.mode = mode;
    c.app = [FakeApp new];
    c.app.host = [FakeHost new];
    c.app.host.uuid = @"host";
    return c;
}

int main(void) { @autoreleasepool {
    packets = [NSMutableArray array];
    const NSEventModifierFlags cmd = NSEventModifierFlagCommand;
    const NSEventModifierFlags L = cmd | NX_DEVICELCMDKEYMASK;
    const NSEventModifierFlags R = cmd | NX_DEVICERCMDKEYMASK;
    const NSEventModifierFlags LR = cmd | NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK;
    const int standard = KeyboardCompatibilityModeStandard;
    {
        TestStream *c = stream(standard);
        [c flagsChanged:flagsEvent(kVK_Command, L)];
        [c resetKeyboardRouting];
        [c forwardDeferredCommandModifierForPointerEvent:click(L) reason:@"scroll"];
        expect("reset cancels pending Command", !c.deferredCommandModifierEvent, @[]);
        windows = YES;
        [c flagsChanged:flagsEvent(kVK_Command, L)];
        [c forwardDeferredCommandModifierForPointerEvent:click(L) reason:@"left-down"];
        [c resetKeyboardRouting];
        expect("reset forgets pointer hold", !c.commandModifierHeldForPointer, @[@"DOWN 5B mod=08", @"DOWN E8 mod=08", @"UP   E8 mod=08"]);
        windows = NO;
    }
    for (int mode = KeyboardCompatibilityModeShortcutTranslation; mode <= KeyboardCompatibilityModeHybrid; mode++) {
        TestStream *c = stream(mode);
        [c flagsChanged:flagsEvent(kVK_Command, L)];
        [c forwardDeferredCommandModifierForPointerEvent:click(L) reason:@"left-down"];
        [c flagsChanged:flagsEvent(kVK_Command, 0)];
        expect("translated click uses Control", !c.commandModifierHeldForPointer,
               @[@"DOWN A2 mod=02", @"UP   A2 mod=00"]);
        [c flagsChanged:flagsEvent(kVK_Command, L)];
        [c forwardDeferredCommandModifierForPointerEvent:click(L) reason:@"scroll"];
        [c flagsChanged:flagsEvent(kVK_RightCommand, LR)];
        [c flagsChanged:flagsEvent(kVK_Command, R)];
        [c flagsChanged:flagsEvent(kVK_RightCommand, 0)];
        expect("translated roll keeps both sides mapped", !c.commandModifierHeldForPointer,
               @[@"DOWN A2 mod=02", @"DOWN A3 mod=02", @"UP   A2 mod=02", @"UP   A3 mod=00"]);
    }

    {
        TestStream *c = stream(standard);
        [c flagsChanged:flagsEvent(kVK_Command, L)];
        [c forwardDeferredCommandModifierForPointerEvent:click(L) reason:@"left-down"];
        [c flagsChanged:flagsEvent(kVK_Command, 0)];
        expect("click: Win down before the click, up with the Command release",
               c.hidSupport.keyboardRemoteModifierMask == 0 && !c.commandModifierHeldForPointer,
               @[@"DOWN 5B mod=08", @"UP   5B mod=00"]);
    }
    {
        TestStream *c = stream(standard);
        [c flagsChanged:flagsEvent(kVK_RightCommand, R)];
        [c forwardDeferredCommandModifierForPointerEvent:click(R) reason:@"scroll"];
        [c flagsChanged:flagsEvent(kVK_RightCommand, 0)];
        expect("right-command: RightWin", YES, @[@"DOWN 5C mod=08", @"UP   5C mod=00"]);
    }
    {
        TestStream *c = stream(standard);
        [c flagsChanged:flagsEvent(kVK_Command, L)];
        [c forwardDeferredCommandModifierForPointerEvent:click(L) reason:@"scroll"];
        [c forwardDeferredCommandModifierForPointerEvent:click(L) reason:@"scroll"];
        [c flagsChanged:flagsEvent(kVK_Command, 0)];
        expect("twice: Win goes down once per hold", YES, @[@"DOWN 5B mod=08", @"UP   5B mod=00"]);
    }
    {
        TestStream *c = stream(standard);
        [c flagsChanged:flagsEvent(kVK_Command, L)];
        [c forwardDeferredCommandModifierForPointerEvent:click(0) reason:@"left-down"];
        BOOL stillDeferred = c.deferredCommandModifierPendingForShortcutTranslation;
        [c flagsChanged:flagsEvent(kVK_Command, 0)];
        expect("no-flag: nothing forwarded, the release is a standalone tap", stillDeferred, @[@"TAP 37"]);
    }
    {
        TestStream *c = stream(standard);
        [c flagsChanged:flagsEvent(kVK_Command, L)];
        [c resolveDeferredCommandModifierWithoutRemoteTapWithReason:@"plain-keydown" event:flagsEvent(kVK_ANSI_A, L)];
        [c forwardDeferredCommandModifierForPointerEvent:click(L) reason:@"left-down"];
        [c flagsChanged:flagsEvent(kVK_Command, 0)];
        expect("key-first: a pointer event after a key chord sends nothing more", YES, @[]);
    }
    {
        TestStream *c = stream(standard);
        [c flagsChanged:flagsEvent(kVK_Command, L)];
        [c flagsChanged:flagsEvent(kVK_Command, 0)];
        expect("standalone: a bare tap is still a standalone tap", YES, @[@"TAP 37"]);
    }
    {
        TestStream *c = stream(standard);
        c.hidSupport.shouldSendInputEvents = NO;
        [c flagsChanged:flagsEvent(kVK_Command, L)];
        [c forwardDeferredCommandModifierForPointerEvent:click(L) reason:@"left-down"];
        BOOL kept = c.deferredCommandModifierPendingForShortcutTranslation && !c.commandModifierHeldForPointer;
        c.hidSupport.shouldSendInputEvents = YES;
        [c forwardDeferredCommandModifierForPointerEvent:click(L) reason:@"left-down"];
        [c flagsChanged:flagsEvent(kVK_Command, 0)];
        expect("input-off: the deferral survives a click with input off and forwards on the next click",
               kept && c.hidSupport.keyboardRemoteModifierMask == 0, @[@"DOWN 5B mod=08", @"UP   5B mod=00"]);
    }
    {
        TestStream *c = stream(standard);
        [c flagsChanged:flagsEvent(kVK_Command, L)];
        [c forwardDeferredCommandModifierForPointerEvent:click(L) reason:@"left-down"];
        [c flagsChanged:flagsEvent(kVK_RightCommand, LR)];
        [c flagsChanged:flagsEvent(kVK_Command, R)];
        [c flagsChanged:flagsEvent(kVK_RightCommand, 0)];
        BOOL clear = c.hidSupport.keyboardRemoteModifierMask == 0 && c.hidSupport.keyboardPhysicalModifierSourceMask == 0 &&
                     !c.commandModifierHeldForPointer && !c.deferredCommandModifierPendingForShortcutTranslation;
        expect("roll: both Command releases reach the host and nothing stays held", clear,
               @[@"DOWN 5B mod=08", @"DOWN 5C mod=08", @"UP   5B mod=08", @"UP   5C mod=00"]);
        [c flagsChanged:flagsEvent(kVK_Command, L)];
        [c flagsChanged:flagsEvent(kVK_Command, 0)];
        expect("roll: the next bare tap is deferred again", YES, @[@"TAP 37"]);
    }
    {
        TestStream *c = stream(KeyboardCompatibilityModeSwapOptionAndCommand);
        [c flagsChanged:flagsEvent(kVK_Command, L)];
        [c forwardDeferredCommandModifierForPointerEvent:click(L) reason:@"left-down"];
        [c flagsChanged:flagsEvent(kVK_Command, 0)];
        expect("windows-order: Command is the held LeftAlt, never deferred", YES,
               @[@"DOWN A4 mod=04", @"UP   A4 mod=00"]);
    }
    if (failures) { printf("%d case(s) failed\n", failures); return 1; }
    puts("all cases passed");
    return 0;
} }
'''

with tempfile.TemporaryDirectory(prefix='command-pointer-') as tmp:
    p = Path(tmp)
    (p / 'test.m').write_text(program)
    subprocess.run(['clang', '-fobjc-arc', '-Wno-unused-function', '-framework', 'AppKit', '-framework', 'Carbon',
                    '-I', str(root / 'Limelight/Input'), str(p / 'test.m'), '-o', str(p / 'test')], check=True)
    raise SystemExit(subprocess.run([str(p / 'test')]).returncode)
