#pragma once

#import "StreamViewController.h"

@class KeyboardTranslationRule;

@interface StreamViewController (KeyboardRouting)
- (KeyboardTranslationRule *)keyboardTranslationRuleMatchingEvent:(NSEvent *)event;
- (BOOL)performKeyboardTranslationLocalAction:(NSString *)action;
- (BOOL)handleKeyboardTranslationRuleForEvent:(NSEvent *)event;
- (BOOL)handleOverlayShortcutForEvent:(NSEvent *)event route:(NSString *)route;
- (BOOL)handleReleaseMouseCaptureKeyShortcutForEvent:(NSEvent *)event route:(NSString *)route;
- (BOOL)shouldDeferCommandModifierForShortcutHandlingWithEvent:(NSEvent *)event;
- (void)resolveDeferredCommandModifierWithoutRemoteTapWithReason:(NSString *)reason event:(NSEvent *)event;
- (void)configureKeyboardRouting;
- (BOOL)forwardCapturedKeyDown:(NSEvent *)event;
- (void)forwardDeferredCommandModifierForPointerEvent:(NSEvent *)event reason:(NSString *)reason;
@end
