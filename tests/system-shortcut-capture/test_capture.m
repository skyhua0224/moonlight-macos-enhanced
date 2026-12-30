// Which real key events the system shortcut tap takes (#145). Includes the production MLSystemShortcutCapture.m, so the
// decision under test is the one the tap runs; events are real CGEvents, nothing is posted and no permission is needed.
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#include "MLSystemShortcutCapture.m"

// The tap asks only whether Accessibility is granted when it installs; the decision under test never does.
#pragma clang diagnostic ignored "-Wincomplete-implementation"
@implementation MLSystemGestureBlocker
+ (BOOL)isAccessibilityTrusted { return NO; }
@end

static int failures;

static CGEventRef keyEvent(int key, CGEventFlags flags) {
    CGEventRef e = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)key, true);
    CGEventSetFlags(e, flags);
    return e;
}

#if __has_include("MLSystemShortcutRules.h")
static BOOL captured(int key, CGEventFlags flags, const MLPassThroughKey *custom, size_t count) {
    MLShortcutTapState state = {0};
    for (size_t i = 0; i < count; i++) state.custom[i] = custom[i];
    state.customCount = count;
    CGEventRef e = keyEvent(key, flags);
    BOOL result = MLShouldCaptureKeyEvent(e, &state);
    CFRelease(e);
    return result;
}
typedef MLPassThroughKey Key;
#else
typedef struct { int64_t keyCode; uint64_t flags; } Key;
static BOOL captured(int key, CGEventFlags flags, const Key *custom, size_t count) {
    CGEventRef e = keyEvent(key, flags);
    BOOL result = MLShouldCaptureKeyEvent(e);
    CFRelease(e);
    return result;
}
#endif

static void expect(const char *name, BOOL got, BOOL want) {
    printf("%s: %s (captured=%d)\n", got == want ? "PASS" : "FAIL", name, got);
    if (got != want) failures++;
}

int main(void) { @autoreleasepool {
    const CGEventFlags opt = kCGEventFlagMaskAlternate, shift = kCGEventFlagMaskShift, cmd = kCGEventFlagMaskCommand,
                       ctrl = kCGEventFlagMaskControl, caps = kCGEventFlagMaskAlphaShift;
    MLShortcutTapState state = {0};
    CGEventRef chord = keyEvent(kVK_ANSI_C, ctrl);
    expect("capture Control+C down", MLShouldCaptureKeyEvent(chord, &state), YES);
    CGEventSetType(chord, kCGEventKeyUp);
    CGEventSetFlags(chord, 0);
    expect("capture C up after Control up", MLShouldCaptureKeyEvent(chord, &state), YES);
    CFRelease(chord);
    expect("Option+Tab is taken", captured(kVK_Tab, opt, NULL, 0), YES);
    expect("Option+Space is taken", captured(kVK_Space, opt, NULL, 0), YES);
    expect("Option+Space with Caps Lock on is taken", captured(kVK_Space, opt | caps, NULL, 0), YES);
    expect("plain Space is left alone", captured(kVK_Space, 0, NULL, 0), NO);
    expect("Shift+Space is left alone", captured(kVK_Space, shift, NULL, 0), NO);
    expect("Option+Shift+Space is left alone", captured(kVK_Space, opt | shift, NULL, 0), NO);
    expect("Option+A is left alone", captured(kVK_ANSI_A, opt, NULL, 0), NO);
    expect("Command+Space is taken", captured(kVK_Space, cmd, NULL, 0), YES);
    expect("Control+Space is taken", captured(kVK_Space, ctrl, NULL, 0), YES);
    expect("Command+Tab is taken", captured(kVK_Tab, cmd, NULL, 0), YES);
    expect("F3 is taken", captured(kVK_F3, 0, NULL, 0), YES);
    expect("Force Quit stays with macOS", captured(kVK_Escape, opt | cmd, NULL, 0), NO);
    expect("Lock Screen stays with macOS", captured(kVK_ANSI_Q, ctrl | cmd, NULL, 0), NO);
#if __has_include("MLSystemShortcutRules.h")
    const Key custom[] = {{kVK_ANSI_X, opt | shift}, {kVK_ANSI_K, opt}, {kVK_ANSI_Q, ctrl | cmd}, {kVK_Escape, opt | cmd}};
    expect("custom Option+Shift+X is taken", captured(kVK_ANSI_X, opt | shift, custom, 4), YES);
    expect("custom entry needs its exact modifiers: Option+X is not", captured(kVK_ANSI_X, opt, custom, 4), NO);
    expect("custom Option+K is taken, also with Caps Lock", captured(kVK_ANSI_K, opt | caps, custom, 4), YES);
    expect("custom key without the entry's key is not taken", captured(kVK_ANSI_J, opt, custom, 4), NO);
    expect("custom Lock Screen entry is still refused", captured(kVK_ANSI_Q, ctrl | cmd, custom, 4), NO);
    expect("custom Force Quit entry is still refused", captured(kVK_Escape, opt | cmd, custom, 4), NO);
    expect("an empty list takes nothing extra", captured(kVK_ANSI_X, opt | shift, custom, 0), NO);
#endif
    if (failures) { printf("%d case(s) failed\n", failures); return 1; }
    puts("all cases passed");
    return 0;
} }
