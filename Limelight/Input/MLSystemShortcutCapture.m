//
//  MLSystemShortcutCapture.m
//  Moonlight for macOS
//

#import "MLSystemShortcutCapture.h"
#import "MLSystemGestureBlocker.h"
#import "MLSystemShortcutRules.h"
#import "Logger.h"
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>

typedef struct {
    CFMachPortRef tap;
    uint64_t captured;
    uint64_t reenabled;
    BOOL loggedFirstCapture;
    // The user's custom pass-through keys. Set and read on the main run loop, where the tap runs.
    MLPassThroughKey custom[ML_PASS_THROUGH_KEY_CAPACITY];
    size_t customCount;
    BOOL capturedDown[128];
} MLShortcutTapState;

_Static_assert(MLKeyFlagShift == kCGEventFlagMaskShift && MLKeyFlagControl == kCGEventFlagMaskControl &&
               MLKeyFlagOption == kCGEventFlagMaskAlternate && MLKeyFlagCommand == kCGEventFlagMaskCommand &&
               MLKeyFlagFunction == kCGEventFlagMaskSecondaryFn, "tap flag bits");
_Static_assert(MLKeyCodeSpace == kVK_Space && MLKeyCodeEscape == kVK_Escape && MLKeyCodeQ == kVK_ANSI_Q, "key codes");

static BOOL MLIsFunctionKeyCode(int64_t keyCode) {
    switch (keyCode) {
        case kVK_F1: case kVK_F2: case kVK_F3: case kVK_F4: case kVK_F5:
        case kVK_F6: case kVK_F7: case kVK_F8: case kVK_F9: case kVK_F10:
        case kVK_F11: case kVK_F12: case kVK_F13: case kVK_F14: case kVK_F15:
        case kVK_F16: case kVK_F17: case kVK_F18: case kVK_F19: case kVK_F20:
            return YES;
        default:
            return NO;
    }
}

// What the tap takes is decided in MLSystemShortcutRules.h: Command or Control chords, function keys, Option+Space/Tab and the
// user's pass-through keys. Force Quit and Lock Screen stay with macOS.
static BOOL MLShouldCaptureKeyEvent(CGEventRef event, MLShortcutTapState *state) {
    int64_t keyCode = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    BOOL capture = MLShouldCaptureSystemShortcut(CGEventGetFlags(event), keyCode, MLIsFunctionKeyCode(keyCode),
                                                 state->custom, state->customCount);
    if (keyCode < 0 || keyCode >= 128) return capture;
    // Keep the up on the same delivery path when the modifier is released first.
    if (CGEventGetType(event) == kCGEventKeyUp) {
        capture = state->capturedDown[keyCode];
        state->capturedDown[keyCode] = NO;
    } else if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) {
        capture = state->capturedDown[keyCode];
    } else {
        state->capturedDown[keyCode] = capture;
    }
    return capture;
}

static CGEventRef MLSystemShortcutTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *userInfo) {
    (void)proxy;
    MLShortcutTapState *state = (MLShortcutTapState *)userInfo;
    if (state == NULL) {
        return event;
    }

    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        state->reenabled++;
        if (state->tap != NULL) {
            CGEventTapEnable(state->tap, true);
        }
        Log(LOG_W, @"[keyboard] system shortcut tap was disabled by %@, re-enabled (count=%llu)",
            type == kCGEventTapDisabledByTimeout ? @"timeout" : @"user input", state->reenabled);
        return event;
    }

    if ((type != kCGEventKeyDown && type != kCGEventKeyUp) || !MLShouldCaptureKeyEvent(event, state)) {
        return event;
    }

    // macOS acts on these before the app sees them; drop them here and queue the
    // same event in the app, where it takes the normal path to the host.
    NSEvent *appEvent = [NSEvent eventWithCGEvent:event];
    if (appEvent == nil) {
        return event;
    }
    [NSApp postEvent:appEvent atStart:NO];

    state->captured++;
    if (!state->loggedFirstCapture && type == kCGEventKeyDown) {
        state->loggedFirstCapture = YES;
        Log(LOG_I, @"[keyboard] first system shortcut captured keyCode=%lld flags=0x%llx",
            CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode), (unsigned long long)CGEventGetFlags(event));
    }
    return NULL;
}

@implementation MLSystemShortcutCapture {
    MLShortcutTapState *_state;
    CFRunLoopSourceRef _source;
}

- (BOOL)installed {
    return _state != NULL;
}

- (BOOL)installWithReason:(NSString *)reason {
    if (_state != NULL) {
        return YES;
    }
    if (![MLSystemGestureBlocker isAccessibilityTrusted]) {
        Log(LOG_I, @"[keyboard] system shortcut tap not installed reason=%@ accessibility=0", reason);
        return NO;
    }

    MLShortcutTapState *state = calloc(1, sizeof(MLShortcutTapState));
    if (state == NULL) {
        return NO;
    }
    CFMachPortRef tap = CGEventTapCreate(kCGHIDEventTap,
                                         kCGHeadInsertEventTap,
                                         kCGEventTapOptionDefault,
                                         CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp),
                                         MLSystemShortcutTapCallback,
                                         state);
    if (tap == NULL) {
        free(state);
        Log(LOG_W, @"[keyboard] system shortcut tap could not be created reason=%@", reason);
        return NO;
    }
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    if (source == NULL) {
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        free(state);
        return NO;
    }
    state->tap = tap;
    CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    _state = state;
    _source = source;
    Log(LOG_I, @"[keyboard] system shortcut tap installed reason=%@", reason);
    return YES;
}

- (void)setPassThroughKeys:(const MLPassThroughKey *)keys count:(NSUInteger)count {
    MLShortcutTapState *state = _state;
    if (state == NULL) {
        return;
    }
    size_t kept = 0;
    for (NSUInteger i = 0; i < count && kept < ML_PASS_THROUGH_KEY_CAPACITY; i++) {
        state->custom[kept].keyCode = keys[i].keyCode;
        state->custom[kept].flags = keys[i].flags & MLKeyFlagRelevant;
        kept++;
    }
    state->customCount = kept;
}

- (void)removeWithReason:(NSString *)reason {
    MLShortcutTapState *state = _state;
    if (state == NULL) {
        return;
    }
    _state = NULL;
    CGEventTapEnable(state->tap, false);
    if (_source != NULL) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), _source, kCFRunLoopCommonModes);
        CFRelease(_source);
        _source = NULL;
    }
    CFMachPortInvalidate(state->tap);
    CFRelease(state->tap);
    Log(LOG_I, @"[keyboard] system shortcut tap removed reason=%@ captured=%llu reenabled=%llu",
        reason, state->captured, state->reenabled);
    free(state);
}

- (void)dealloc {
    [self removeWithReason:@"dealloc"];
}

@end
