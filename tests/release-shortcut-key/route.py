#!/usr/bin/env python3
"""The stream window's answer to a release-mouse shortcut made of modifiers plus a key (#131).

Runs the production StreamViewController methods (extracted from StreamViewController+MouseCapture.m and +MenuUI.m, and
MLRelevantShortcutModifiers from StreamViewController_Internal.h) against recorders: the chord must release the host's
modifiers and give the mouse back once, stay off the host, ignore other keys and modifiers alone, and swallow a held
key. macOS only.
"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
views = root / 'Limelight/macOS/ViewControllers'


def extract(source, signature):
    a = source.index(signature)
    i = source.index('{', a) + 1
    depth = 1
    while depth:
        if source[i] == '{':
            depth += 1
        elif source[i] == '}':
            depth -= 1
        i += 1
    return source[a:i]


capture = (views / 'StreamViewController+MouseCapture.m').read_text()
menu = (views / 'StreamViewController+MenuUI.m').read_text()
internal = (views / 'StreamViewController_Internal.h').read_text()
methods = '\n'.join((
    extract(capture, '- (BOOL)handleReleaseMouseCaptureKeyShortcutForEvent:'),
    extract(menu, '- (BOOL)event:(NSEvent *)event matchesShortcut:'),
))
relevant = extract(internal, 'static inline NSEventModifierFlags MLRelevantShortcutModifiers(')

program = r'''#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#define LOG_I 0
#define Log(...) ((void)0)
''' + relevant + r'''
@interface StreamShortcut : NSObject
@property NSInteger keyCode;
@property NSEventModifierFlags modifierFlags;
@property BOOL modifierOnly;
@end
@implementation StreamShortcut
+ (NSInteger)noKeyCode { return -1; }
@end
static NSString *MLShortcutActionReleaseMouseCapture = @"releaseMouseCapture";

@interface RecordingHID : NSObject
@property int releasedModifiers;
- (void)releaseAllModifierKeys;
@end
@implementation RecordingHID
- (void)releaseAllModifierKeys { self.releasedModifiers++; }
@end

@interface StreamViewController : NSObject
@property RecordingHID *hidSupport;
@property NSUInteger pendingOptionUncaptureToken;
@property uint64_t lastOptionUncaptureAtMs;
@property StreamShortcut *releaseShortcut;
@property(strong) NSMutableArray<NSString *> *uncaptured;
@end
@implementation StreamViewController
- (StreamShortcut *)streamShortcutForAction:(NSString *)action { return self.releaseShortcut; }
- (void)resolveDeferredCommandModifierWithoutRemoteTapWithReason:(NSString *)reason event:(NSEvent *)event {}
- (uint64_t)nowMs { return 42; }
- (void)suppressConnectionWarningsForSeconds:(double)seconds reason:(NSString *)reason {}
- (void)uncaptureMouseWithCode:(NSString *)code reason:(NSString *)reason {
    [self.uncaptured addObject:[NSString stringWithFormat:@"%@/%@", code, reason]];
}
''' + methods + r'''
@end

static NSEvent *key(NSEventType type, unsigned short code, NSEventModifierFlags flags, BOOL repeat) {
    return [NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:flags timestamp:0 windowNumber:0
                             context:nil characters:@"z" charactersIgnoringModifiers:@"z" isARepeat:repeat keyCode:code];
}
static StreamViewController *controller(StreamShortcut *shortcut) {
    StreamViewController *c = [StreamViewController new];
    c.hidSupport = [RecordingHID new];
    c.releaseShortcut = shortcut;
    c.uncaptured = [NSMutableArray array];
    return c;
}
static int failures;
static void check(const char *name, BOOL ok) {
    printf("%s: %s\n", ok ? "PASS" : "FAIL", name);
    if (!ok) failures++;
}

int main(void) { @autoreleasepool {
    const NSEventModifierFlags chord = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagShift;
    StreamShortcut *keyed = [StreamShortcut new];
    keyed.keyCode = kVK_ANSI_Z; keyed.modifierFlags = chord;
    StreamShortcut *modifiersOnly = [StreamShortcut new];
    modifiersOnly.keyCode = -1; modifiersOnly.modifierFlags = NSEventModifierFlagControl | NSEventModifierFlagOption;
    modifiersOnly.modifierOnly = YES;

    StreamViewController *c = controller(keyed);
    BOOL handled = [c handleReleaseMouseCaptureKeyShortcutForEvent:key(NSEventTypeKeyDown, kVK_ANSI_Z, chord, NO) route:@"test"];
    check("Ctrl+Option+Shift+Z is taken and releases the mouse once",
          handled && c.uncaptured.count == 1 && [c.uncaptured[0] hasPrefix:@"MUC109/"]);
    check("the host's held modifiers are released", c.hidSupport.releasedModifiers == 1);
    check("the pending modifier-only release is cancelled", c.pendingOptionUncaptureToken == 1);

    handled = [c handleReleaseMouseCaptureKeyShortcutForEvent:key(NSEventTypeKeyDown, kVK_ANSI_Z, chord, YES) route:@"test"];
    check("a held key is swallowed without releasing again", handled && c.uncaptured.count == 1);

    c = controller(keyed);
    check("another key is left alone",
          ![c handleReleaseMouseCaptureKeyShortcutForEvent:key(NSEventTypeKeyDown, kVK_ANSI_X, chord, NO) route:@"test"] && c.uncaptured.count == 0);
    check("the key with other modifiers is left alone",
          ![c handleReleaseMouseCaptureKeyShortcutForEvent:key(NSEventTypeKeyDown, kVK_ANSI_Z, NSEventModifierFlagControl | NSEventModifierFlagOption, NO) route:@"test"]
              && c.uncaptured.count == 0);
    check("Caps Lock on does not change the match",
          [c handleReleaseMouseCaptureKeyShortcutForEvent:key(NSEventTypeKeyDown, kVK_ANSI_Z, chord | NSEventModifierFlagCapsLock, NO) route:@"test"]
              && c.uncaptured.count == 1);

    c = controller(modifiersOnly);
    check("the default (modifiers only) never answers a key",
          ![c handleReleaseMouseCaptureKeyShortcutForEvent:key(NSEventTypeKeyDown, kVK_ANSI_Z, NSEventModifierFlagControl | NSEventModifierFlagOption, NO) route:@"test"]
              && c.uncaptured.count == 0 && c.hidSupport.releasedModifiers == 0);
    if (failures) { printf("%d case(s) failed\n", failures); return 1; }
    puts("all cases passed");
    return 0;
} }
'''
with tempfile.TemporaryDirectory(prefix='release-route-') as tmp:
    p = Path(tmp)
    (p / 'test.m').write_text(program)
    subprocess.run(['clang', '-fobjc-arc', '-Wno-unused-function', '-framework', 'AppKit', '-framework', 'Carbon',
                    str(p / 'test.m'), '-o', str(p / 'test')], check=True)
    raise SystemExit(subprocess.run([str(p / 'test')]).returncode)
