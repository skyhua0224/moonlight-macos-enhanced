#!/usr/bin/env python3
"""Command held for the pointer: a click or scroll while a bare Command press is still deferred.

The stream controller keeps a bare Command edge from the host until the next key or the release decides what it was
(a standalone press opens Start; a chord may be translated). Pointer events carry no modifiers to the host, so before
this fix Command+click, Command+drag and Command+scroll reached the host without Win: Win+drag (move a window) and
Win+scroll (switch workspaces) on Linux tiling desktops, and Win+scroll in the Windows Magnifier, did nothing.

Runs the production forwardDeferredCommandModifierForPointerEvent: (extracted from
StreamViewController+MouseCapture.m) and the production HIDSupport modifier methods (from HIDSupport.m) against a
recorder that stands in for LiSendKeyboardEventCtx. Needs clang and AppKit (macOS):

    python3 tests/command-pointer/run.py

Cases:
  click         left Command held, a click: Win goes down before the click, and up with the Command release.
  right-command right Command held, a scroll: RightWin.
  twice         two pointer events in one hold: Win goes down once.
  no-flag       a pointer event that no longer carries Command: nothing is sent, the deferral stays.
  resolved      Command already used by a key chord: a later pointer event sends nothing more.
  standalone    a bare press and release with no pointer event is left to the existing standalone path.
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
    '- (void)flagsChanged:',
))
relevant = extract(internal, 'static inline NSEventModifierFlags MLRelevantShortcutModifiers(')
forward = extract(capture, '- (void)forwardDeferredCommandModifierForPointerEvent:')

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
#define HIDInputContext(support) (support)
#define HIDDispatchInput(support, ctx, block) (block)()
#define Log(...) ((void)0)

static void LiSendKeyboardEventCtx(PML_INPUT_STREAM_CONTEXT input, short key, char action, char modifiers) {
    [packets addObject:[NSString stringWithFormat:@"%s %02X mod=%02X", action == KEY_ACTION_DOWN ? "DOWN" : "UP  ",
                                                  key & 0xff, modifiers]];
}

''' + relevant + '\n' + statics + r'''

@interface FakeHID : NSObject
@property BOOL shouldSendInputEvents;
@property NSUInteger keyboardPhysicalModifierSourceMask;
@property NSUInteger keyboardRemoteModifierMask;
@property NSUInteger keyboardDeferredShortcutTranslationCommandMask;
@property int mode;
@end
@implementation FakeHID
- (KeyboardCompatibilityMode)keyboardCompatibilityMode { return self.mode; }
''' + hid_methods + r'''
@end

// The controller state the method reads and writes, with the production method.
@interface TestStream : NSObject
@property FakeHID *hidSupport;
@property BOOL deferredCommandModifierPendingForShortcutTranslation;
@property BOOL deferredCommandModifierForwardedAsHeld;
@property NSUInteger deferredCommandModifierDispatchToken;
@property NSEvent *deferredCommandModifierEvent;
@end
@implementation TestStream
''' + forward + r'''
// What flagsChanged does with a bare Command press (deferred) and with its release once nothing is pending.
- (void)commandDown:(NSEvent *)e {
    self.deferredCommandModifierPendingForShortcutTranslation = YES;
    self.deferredCommandModifierEvent = e;
}
- (BOOL)commandUp:(NSEvent *)e {
    if (self.deferredCommandModifierPendingForShortcutTranslation) {
        self.deferredCommandModifierPendingForShortcutTranslation = NO;
        self.deferredCommandModifierEvent = nil;
        return NO;  // left to the standalone path
    }
    [self.hidSupport flagsChanged:e];
    return YES;
}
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

static TestStream *stream(void) {
    TestStream *c = [TestStream new];
    c.hidSupport = [FakeHID new];
    c.hidSupport.shouldSendInputEvents = YES;
    return c;
}

int main(void) { @autoreleasepool {
    packets = [NSMutableArray array];
    const NSEventModifierFlags cmd = NSEventModifierFlagCommand;
    const NSEventModifierFlags leftCmd = cmd | NX_DEVICELCMDKEYMASK;
    const NSEventModifierFlags rightCmd = cmd | NX_DEVICERCMDKEYMASK;

    {
        TestStream *c = stream();
        [c commandDown:flagsEvent(kVK_Command, leftCmd)];
        [c forwardDeferredCommandModifierForPointerEvent:click(leftCmd) reason:@"left-down"];
        BOOL resolved = !c.deferredCommandModifierPendingForShortcutTranslation && c.deferredCommandModifierEvent == nil;
        BOOL normalRelease = [c commandUp:flagsEvent(kVK_Command, 0)];
        expect("click: Win down before the click, up with the Command release",
               resolved && normalRelease && c.hidSupport.keyboardRemoteModifierMask == 0,
               @[@"DOWN 5B mod=08", @"UP   5B mod=00"]);
    }
    {
        TestStream *c = stream();
        [c commandDown:flagsEvent(kVK_RightCommand, rightCmd)];
        [c forwardDeferredCommandModifierForPointerEvent:click(rightCmd) reason:@"scroll"];
        [c commandUp:flagsEvent(kVK_RightCommand, 0)];
        expect("right-command: RightWin", YES, @[@"DOWN 5C mod=08", @"UP   5C mod=00"]);
    }
    {
        TestStream *c = stream();
        [c commandDown:flagsEvent(kVK_Command, leftCmd)];
        [c forwardDeferredCommandModifierForPointerEvent:click(leftCmd) reason:@"scroll"];
        [c forwardDeferredCommandModifierForPointerEvent:click(leftCmd) reason:@"scroll"];
        [c commandUp:flagsEvent(kVK_Command, 0)];
        expect("twice: Win goes down once per hold", YES, @[@"DOWN 5B mod=08", @"UP   5B mod=00"]);
    }
    {
        TestStream *c = stream();
        [c commandDown:flagsEvent(kVK_Command, leftCmd)];
        [c forwardDeferredCommandModifierForPointerEvent:click(0) reason:@"left-down"];
        expect("no-flag: nothing sent, still deferred", c.deferredCommandModifierPendingForShortcutTranslation, @[]);
    }
    {
        TestStream *c = stream();
        [c commandDown:flagsEvent(kVK_Command, leftCmd)];
        c.deferredCommandModifierPendingForShortcutTranslation = NO;  // a key chord resolved it
        c.deferredCommandModifierEvent = nil;
        [c forwardDeferredCommandModifierForPointerEvent:click(leftCmd) reason:@"left-down"];
        expect("resolved: a pointer event after a key chord sends nothing more", YES, @[]);
    }
    {
        TestStream *c = stream();
        [c commandDown:flagsEvent(kVK_Command, leftCmd)];
        BOOL normalRelease = [c commandUp:flagsEvent(kVK_Command, 0)];
        expect("standalone: a bare tap is left to the standalone path", !normalRelease, @[]);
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
