#!/usr/bin/env python3
"""Gamepad-as-mouse with two pads: the pad that does not hold the mouse sends nothing, but a release on it must not be lost,
or the button is sent as held once the mouse is given up. Runs the production -updateButtonFlags:state: (macOS, clang)."""
from pathlib import Path
import subprocess
import tempfile

source = (Path(__file__).resolve().parents[2] / 'Limelight/Input/HIDSupport.m').read_text()
start = source.index('- (void)updateButtonFlags:')
end = source.index('{', start) + 1
depth = 1
while depth:
    depth += {'{': 1, '}': -1}.get(source[end], 0)
    end += 1

program = r'''#import <Foundation/Foundation.h>
#include <assert.h>
enum { PLAY_FLAG = 0x10, BACK_FLAG = 0x20, LB_FLAG = 0x100, RB_FLAG = 0x200, A_FLAG = 0x1000, B_FLAG = 0x2000 };
enum { BUTTON_ACTION_PRESS = 7, BUTTON_ACTION_RELEASE = 8, BUTTON_LEFT = 1, BUTTON_RIGHT = 3 };
typedef void *PML_INPUT_STREAM_CONTEXT;
typedef struct { BOOL consumed; } Gesture;
#define ControllerShortcutProtocolMask(consumed) 0
#define ControllerShortcutRouteConsumed(route) 0
static int clicks;
#define HIDInputContext(s) ((void *)1)
#define HIDDispatchInput(s, ctx, block) block()
#define LiSendMouseButtonEventCtx(ctx, action, button) (clicks++)
static NSString *const HIDGamepadQuitNotification = @"quit";
@interface Controller : NSObject
@property BOOL isMouseMode;
@property int lastButtonFlags, lastMouseModeButtonFlags;
@property Gesture menuGesture;
@end
@implementation Controller
@end
@interface HIDSupport : NSObject
@property Controller *controller, *mouseOwner, *menuOwner;
@property uint32_t controllerShortcutPhysicalButtons;
@property BOOL gamepadMenuPressed;
@property id controllerShortcutHandler;
- (void)updateButtonFlags:(int)flag state:(BOOL)set;
@end
@implementation HIDSupport
- (uint64_t)evaluateControllerShortcuts { return 0; }
- (void)updateGamepadMenuGesture {}
''' + source[start:end] + r'''
@end
int main(void) { @autoreleasepool {
    HIDSupport *hid = [HIDSupport new];
    Controller *mouse = [Controller new], *other = [Controller new];
    hid.controller = other;
    [hid updateButtonFlags:B_FLAG state:YES];
    assert(other.lastButtonFlags == B_FLAG);
    mouse.isMouseMode = other.isMouseMode = YES;
    hid.mouseOwner = mouse;
    [hid updateButtonFlags:B_FLAG state:NO];
    assert(other.lastButtonFlags == 0 && clicks == 0);
    [hid updateButtonFlags:A_FLAG state:YES];   // still held: stays true, clicks nothing
    assert(other.lastButtonFlags == A_FLAG && clicks == 0);
    hid.controller = mouse;
    [hid updateButtonFlags:A_FLAG state:YES];
    assert(clicks == 1 && mouse.lastButtonFlags == 0);
    puts("mouse mode buttons ok");
} }
'''
with tempfile.TemporaryDirectory() as temp:
    binary = Path(temp) / 'buttons'
    subprocess.run(['clang', '-fobjc-arc', '-framework', 'Foundation', '-x', 'objective-c', '-', '-o', binary],
                   input=program, text=True, check=True)
    subprocess.run([binary], check=True)
