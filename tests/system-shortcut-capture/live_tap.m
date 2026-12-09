// Live check of the real tap (not part of CI): installs MLSystemShortcutCapture with the user's pass-through list, posts
// real CGEvents at the HID level and reports which ones the stream (this process) receives instead of the system.
// Needs a logged-in session and Accessibility for the process that runs it (an ssh session on the lab Mac has it).
// Posted keys are Option+Space, Shift+Option+Space and Option+K: harmless in whatever app is in front when not taken.
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#include "MLSystemShortcutCapture.m"

#pragma clang diagnostic ignored "-Wincomplete-implementation"
@implementation MLSystemGestureBlocker
+ (BOOL)isAccessibilityTrusted { return AXIsProcessTrusted(); }
@end

int main(int argc, char **argv) { @autoreleasepool {
    NSApplication *app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
    MLSystemShortcutCapture *capture = [[MLSystemShortcutCapture alloc] init];
    BOOL installed = [capture installWithReason:@"live-test"];
    printf("tap installed=%d\n", installed);
    if (!installed) return 2;
#if __has_include("MLSystemShortcutRules.h")
    MLPassThroughKey keys[] = {{kVK_ANSI_K, kCGEventFlagMaskAlternate}};
    [capture setPassThroughKeys:keys count:1];
#endif
    __block NSMutableArray<NSString *> *received = [NSMutableArray array];
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        [received addObject:[NSString stringWithFormat:@"key=%d flags=0x%lx", e.keyCode, (unsigned long)(e.modifierFlags & 0xFFFF0000)]];
        return nil;
    }];
    static struct { int key; CGEventFlags flags; const char *name; } posts[] = {
        {kVK_Space, kCGEventFlagMaskAlternate, "Option+Space"},
        {kVK_Space, kCGEventFlagMaskAlternate | kCGEventFlagMaskShift, "Shift+Option+Space"},
        {kVK_ANSI_K, kCGEventFlagMaskAlternate, "Option+K (custom)"},
    };
    for (int i = 0; i < 3; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (500 + i * 400) * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
            for (int down = 1; down >= 0; down--) {
                CGEventRef e = CGEventCreateKeyboardEvent(source, (CGKeyCode)posts[i].key, down);
                CGEventSetFlags(e, posts[i].flags);
                CGEventPost(kCGHIDEventTap, e);
                CFRelease(e);
            }
            printf("posted %s\n", posts[i].name); fflush(stdout);
        });
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        printf("this process received %lu key down(s):\n", (unsigned long)received.count);
        for (NSString *s in received) printf("  %s\n", s.UTF8String);
        [capture removeWithReason:@"live-test-done"];
        // A posted event that carries modifier flags leaves them set in the system's modifier state (measured on the lab
        // Mac): give every modifier key back so the session is as it was.
        CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        const int modifierKeys[] = {kVK_Command, kVK_RightCommand, kVK_Shift, kVK_RightShift, kVK_Option, kVK_RightOption,
                                    kVK_Control, kVK_RightControl};
        for (size_t i = 0; i < sizeof(modifierKeys) / sizeof(modifierKeys[0]); i++) {
            CGEventRef up = CGEventCreateKeyboardEvent(source, (CGKeyCode)modifierKeys[i], false);
            CGEventSetFlags(up, 0);
            CGEventPost(kCGHIDEventTap, up);
            CFRelease(up);
            usleep(50000);
        }
        printf("modifier state after: 0x%lx\n", (unsigned long)([NSEvent modifierFlags] & 0xFFFF0000));
        exit(0);
    });
    [app run];
} }
