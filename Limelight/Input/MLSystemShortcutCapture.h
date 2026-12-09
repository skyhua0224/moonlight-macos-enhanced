//
//  MLSystemShortcutCapture.h
//  Moonlight for macOS
//
//  Keeps macOS from acting on its own keyboard shortcuts (⌘Tab, ⌘`, ⌘Space,
//  ⌃Space, ⌥Space, ⌃arrows, screenshots, function keys, plus the keys the
//  user added) while the stream has the
//  keyboard, and hands those key events to the app so they reach the host.
//

#import <Cocoa/Cocoa.h>
#import "MLSystemShortcutRules.h"

NS_ASSUME_NONNULL_BEGIN

@interface MLSystemShortcutCapture : NSObject

/// YES while the event tap is installed.
@property (nonatomic, readonly) BOOL installed;

/// Installs the tap on the main run loop. Returns NO (and logs) when Accessibility
/// permission is missing or the tap cannot be created.
- (BOOL)installWithReason:(NSString *)reason;

/// Replaces the custom pass-through keys (key code plus exact modifiers) the tap takes in addition to the system
/// shortcuts. Does nothing while no tap is installed; install, then set. Main thread.
- (void)setPassThroughKeys:(const MLPassThroughKey *)keys count:(NSUInteger)count;

/// Removes the tap immediately. Safe to call when nothing is installed.
- (void)removeWithReason:(NSString *)reason;

@end

NS_ASSUME_NONNULL_END
