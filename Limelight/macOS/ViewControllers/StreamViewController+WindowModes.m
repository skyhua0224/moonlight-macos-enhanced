//
//  StreamViewController+WindowModes.m
//  Moonlight for macOS
//

#import "StreamViewController_Internal.h"

@implementation StreamViewController (WindowModes)

- (BOOL)handleKeyboardTranslationForCurrentCloseEventAllowingLocalAction:(NSString *)allowedLocalAction {
    NSEvent *event = NSApp.currentEvent;
    if (event == nil || event.type != NSEventTypeKeyDown) {
        return NO;
    }

    if (allowedLocalAction.length > 0) {
        StreamShortcut *localShortcut = [self streamShortcutForAction:allowedLocalAction];
        if (localShortcut != nil && [self event:event matchesShortcut:localShortcut]) {
            Log(LOG_D, @"[diag] performClose preserved local shortcut action=%@ event=%@",
                allowedLocalAction,
                MLDisconnectEventSummary(event));
            return NO;
        }
    }

    KeyboardTranslationRule *rule = [self keyboardTranslationRuleMatchingEvent:event];
    if (rule == nil) {
        if (event.keyCode == kVK_ANSI_W) {
            Log(LOG_D, @"[diag] performClose saw W without translation match: %@", MLDisconnectEventSummary(event));
        }
        return NO;
    }

    if (rule.outputKind == KeyboardTranslationOutputKindLocalAction &&
        allowedLocalAction.length > 0 &&
        [rule.localAction isEqualToString:allowedLocalAction]) {
        return NO;
    }

    Log(LOG_I, @"[diag] performClose rerouted to keyboard translation: %@", MLDisconnectEventSummary(event));
    return [self handleKeyboardTranslationRuleForEvent:event];
}

- (void)prepareStreamWindowChromeForStreamingIfNeeded {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self prepareStreamWindowChromeForStreamingIfNeeded];
        });
        return;
    }
}

- (void)restoreStreamWindowChromeIfNeeded {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self restoreStreamWindowChromeIfNeeded];
        });
        return;
    }
}

- (void)enterBorderlessPresentationOptionsIfNeeded {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self enterBorderlessPresentationOptionsIfNeeded];
        });
        return;
    }
    if (!self.savedPresentationOptionsValid) {
        self.savedPresentationOptions = [NSApp presentationOptions];
        self.savedPresentationOptionsValid = YES;
    }

    NSApplicationPresentationOptions opts = [NSApp presentationOptions];
    NSScreen *screen = self.view.window.screen ?: [NSScreen mainScreen];
    if ([SettingsClass borderlessAvoidsNotchFor:self.app.host.uuid screen:screen]) {
        // The window stops below the notch; the menu bar fills the strip beside it.
        opts |= NSApplicationPresentationHideDock;
        opts &= ~NSApplicationPresentationHideMenuBar;
    } else {
        opts |= (NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar);
    }
    [NSApp setPresentationOptions:opts];
}

- (void)restorePresentationOptionsIfNeeded {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self restorePresentationOptionsIfNeeded];
        });
        return;
    }
    if (!self.savedPresentationOptionsValid) {
        return;
    }
    [NSApp setPresentationOptions:self.savedPresentationOptions];
    self.savedPresentationOptionsValid = NO;
}

- (NSApplicationPresentationOptions)window:(NSWindow *)window willUseFullScreenPresentationOptions:(NSApplicationPresentationOptions)proposedOptions {
    NSApplicationPresentationOptions options = proposedOptions;
    options &= ~(NSApplicationPresentationAutoHideDock | NSApplicationPresentationAutoHideMenuBar);
    options |= (NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar);
    return options;
}

- (IBAction)performClose:(id)sender {
    if ([self handleKeyboardTranslationForCurrentCloseEventAllowingLocalAction:KeyboardTranslationProfile.localActionShowDisconnectOptions]) {
        return;
    }

    Log(LOG_I, @"[diag] performClose invoked: sender=%@ event=%@",
        sender ? NSStringFromClass([sender class]) : @"(null)",
        MLDisconnectEventSummary(NSApp.currentEvent));
    if (self.disconnectConfirmation != nil) {
        NSEvent *event = NSApp.currentEvent;
        if (event.type != NSEventTypeKeyDown || !event.isARepeat) {
            Log(LOG_I, @"[diag] performClose while the disconnect options are up: disconnecting");
            [self.disconnectConfirmation chooseDisconnect];
        }
        return;
    }
    [self uncaptureMouseWithCode:@"MUC301" reason:@"perform-close"];
    if (self.reconnectInProgress || self.stopStreamInProgress) {
        self.pendingDisconnectSource = self.reconnectInProgress ? @"disconnect-while-reconnecting" : @"disconnect-while-stopping";
        [self performCloseStreamWindow:nil];
        return;
    }
    NSWindow *host = self.view.window;
    // apple-appkit-window-attached-sheet (Discussion). Leave other sheets on this window in charge.
    if (host == nil || host.attachedSheet != nil) {
        return;
    }

    NSAlert *alert = [[NSAlert alloc] init];
    
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = MLString(@"Disconnect Alert", @"Disconnect Alert");

    [alert addButtonWithTitle:MLString(@"Disconnect from Stream", @"Disconnect from Stream")];
    [alert addButtonWithTitle:MLString(@"Close and Quit App", @"Close and Quit App")];
    [alert addButtonWithTitle:MLString(@"Cancel", @"Cancel")];

    MLStreamDisconnectConfirmation *confirmation = [[MLStreamDisconnectConfirmation alloc] initWithAlert:alert host:host];
    self.disconnectConfirmation = confirmation;
    __weak typeof(self) weakSelf = self;
    [confirmation presentWithShortcutMatcher:^BOOL(NSEvent *event) {
        StreamViewController *controller = weakSelf;
        return [controller event:event
                 matchesShortcut:[controller streamShortcutForAction:MLShortcutActionShowDisconnectOptions]];
    } completion:^(NSModalResponse returnCode) {
        StreamViewController *controller = weakSelf;
        controller.disconnectConfirmation = nil;
        switch (returnCode) {
            case NSAlertFirstButtonReturn:
                controller.pendingDisconnectSource = @"disconnect-alert-confirmed";
                [controller performCloseStreamWindow:nil];
                break;
                
            case NSAlertSecondButtonReturn:
                [controller performCloseAndQuitApp:nil];
                break;

            default:
                [controller captureMouse];
                break;
        }
    }];
}

/// How long the stream window may stay on screen after the user asked to disconnect.
static const NSTimeInterval MLStreamDisconnectCloseDeadlineSeconds = 0.8;

- (IBAction)performCloseStreamWindow:(id)sender {
    [self.hidSupport releaseAllModifierKeys];
    NSString *disconnectSource = [self resolvedDisconnectSourceFromSender:sender];
    BOOL shouldCloseWindowImmediately = self.reconnectInProgress || self.stopStreamInProgress;
    Log(LOG_W, @"[diag] Disconnect requested: source=%@ sender=%@ captured=%d reconnect=%d stopInProgress=%d",
        disconnectSource,
        sender ? NSStringFromClass([sender class]) : @"(null)",
        self.isMouseCaptured ? 1 : 0,
        self.reconnectInProgress ? 1 : 0,
        self.stopStreamInProgress ? 1 : 0);
    [self logStreamHealthSummaryWithReason:[NSString stringWithFormat:@"disconnect-request:%@", disconnectSource]];
    [self cancelPendingReconnectForUserExitWithReason:disconnectSource];

    if (shouldCloseWindowImmediately) {
        [self beginStopStreamIfNeededWithReason:@"disconnect-from-stream"];
        NSWindow *w = self.view.window;
        Log(LOG_I, @"performCloseStreamWindow: immediate safe close (style=%llu level=%ld)",
            (unsigned long long)w.styleMask,
            (long)w.level);
        [self requestSafeCloseOfStreamWindow];
        return;
    }

    // In borderless/floating mode, relying on the responder chain can fail to close the window,
    // leaving the last frame stuck. Restore a normal window style and close explicitly.
    // Wait for stream stop to complete before closing window to avoid deadlock.
    __weak typeof(self) weakSelf = self;
    [self beginStopStreamIfNeededWithReason:@"disconnect-from-stream" completion:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }

        NSWindow *w = strongSelf.view.window;
        Log(LOG_I, @"performCloseStreamWindow: safe close (style=%llu level=%ld)", (unsigned long long)w.styleMask, (long)w.level);
        [strongSelf requestSafeCloseOfStreamWindow];
    }];

    // The stop can wait for a long time: a start that is stuck (a connection that is not up, a sheet or alert that
    // holds the main thread) keeps the connection teardown from finishing, and the window would stay on screen with
    // a disconnect that does nothing. The user's disconnect must end the session on screen within a second, so the
    // window is closed by then whether or not the stop has finished (the stop goes on in the background, as it does
    // for a second disconnect request, which takes the immediate path above).
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MLStreamDisconnectCloseDeadlineSeconds * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        NSWindow *w = strongSelf.view.window;
        if (strongSelf == nil || w == nil || !w.isVisible) {
            return;
        }
        Log(LOG_W, @"[diag] Disconnect still waiting for the stop after %.1fs: closing the stream window now",
            MLStreamDisconnectCloseDeadlineSeconds);
        [strongSelf requestSafeCloseOfStreamWindow];
    });
}

- (IBAction)performCloseAndQuitApp:(id)sender {
    [self.hidSupport releaseAllModifierKeys];
    [self markUserInitiatedDisconnectAndSuppressWarningsForSeconds:5.0 reason:@"close-and-quit"];
    [self cancelPendingReconnectForUserExitWithReason:@"close-and-quit"];

    // First stop the stream, then quit app, then close window and terminate
    __weak typeof(self) weakSelf = self;
    [self beginStopStreamIfNeededWithReason:@"close-and-quit" completion:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }

        // Quit the remote app
        [strongSelf.delegate quitApp:strongSelf.app completion:^(BOOL success) {
            dispatch_async(dispatch_get_main_queue(), ^{
                // Close window and terminate regardless of quit success
                NSWindow *w = strongSelf.view.window;
                if (w) {
                    [strongSelf restorePresentationOptionsIfNeeded];
                    [w close];
                }
            });
        }];
    }];
}

- (IBAction)resizeWindowToActualResulution:(id)sender {
    CGFloat screenScale = [NSScreen mainScreen].backingScaleFactor;
    CGFloat width = (CGFloat)[self.class getResolution].width / screenScale;
    CGFloat height = (CGFloat)[self.class getResolution].height / screenScale;
    [self.view.window setContentSize:NSMakeSize(width, height)];
}


#pragma mark - Helpers

- (void)enableMenuItems:(BOOL)enable {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self enableMenuItems:enable];
        });
        return;
    }

    NSMenu *mainMenu = [NSApplication sharedApplication].mainMenu;
    if (!mainMenu) {
        return;
    }
    NSMenuItem *appMenuItem = [mainMenu itemWithTag:1000];
    NSMenu *appMenu = appMenuItem.submenu;
    if (!appMenu) {
        return;
    }
    appMenu.autoenablesItems = enable;
    NSMenuItem *terminateItem = [self itemWithMenu:appMenu andAction:@selector(terminate:)];
    if (terminateItem) {
        terminateItem.enabled = enable;
    }
}

- (NSString *)displayModeDebugName:(NSInteger)displayMode {
    switch (displayMode) {
        case 1:
            return @"fullscreen";
        case 2:
            return @"borderless";
        default:
            return @"windowed";
    }
}

- (void)logCurrentWindowStateWithContext:(NSString *)context {
    NSWindow *window = self.view.window;
    NSString *screenFrame = window.screen ? NSStringFromRect(window.screen.frame) : @"(nil)";
    NSString *windowFrame = window ? NSStringFromRect(window.frame) : @"(nil)";
    Log(LOG_I, @"[diag] %@: window=%p class=%@ canBecomeKey=%d key=%d main=%d visible=%d occlusion=%lu fullscreen=%d borderless=%d style=%llu level=%ld pending=%ld screenFrame=%@ windowFrame=%@",
        context ?: @"window-state",
        window,
        NSStringFromClass(window.class),
        window.canBecomeKeyWindow ? 1 : 0,
        window.isKeyWindow ? 1 : 0,
        window.isMainWindow ? 1 : 0,
        window.isVisible ? 1 : 0,
        window ? (unsigned long)window.occlusionState : 0,
        [self isWindowFullscreen] ? 1 : 0,
        [self isWindowBorderlessMode] ? 1 : 0,
        window ? (unsigned long long)window.styleMask : 0,
        window ? (long)window.level : 0,
        (long)self.pendingWindowMode,
        screenFrame,
        windowFrame);
}

- (void)applyStartupDisplayMode:(NSInteger)displayMode {
    NSWindow *window = self.view.window;
    if (!window) {
        Log(LOG_W, @"[diag] Startup display mode skipped: window is nil");
        return;
    }

    NSString *modeName = [self displayModeDebugName:displayMode];
    Log(LOG_I, @"[diag] Startup display mode apply begin: mode=%ld (%@)",
        (long)displayMode,
        modeName);
    [self logCurrentWindowStateWithContext:@"startup-display-before"];

    if (displayMode == 1) {
        if (!(window.styleMask & NSWindowStyleMaskFullScreen)) {
            Log(LOG_I, @"[diag] Startup display mode requesting fullscreen toggle");
            [window toggleFullScreen:self];
        } else {
            Log(LOG_I, @"[diag] Startup display mode already fullscreen");
        }
    } else if (displayMode == 2) {
        Log(LOG_I, @"[diag] Startup display mode requesting borderless transition");
        [self switchToBorderlessMode:nil];
    } else {
        if (window.styleMask & NSWindowStyleMaskFullScreen) {
            Log(LOG_I, @"[diag] Startup display mode requesting exit from fullscreen");
            [window toggleFullScreen:self];
        } else {
            Log(LOG_I, @"[diag] Startup display mode stays windowed");
        }
    }

    [self logCurrentWindowStateWithContext:@"startup-display-after-request"];
}

- (void)applyWindowedMode {
    NSWindow *window = self.view.window;
    Log(LOG_I, @"[diag] applyWindowedMode begin");
    [self logCurrentWindowStateWithContext:@"apply-windowed-begin"];
    [self restorePresentationOptionsIfNeeded];

    if (self.savedContentAspectRatioValid) {
        if (!self.freeWindowActive) {
            @try {
                window.contentAspectRatio = self.savedContentAspectRatio;
            } @catch (NSException *exception) {
                // ignore
            }
        }
        self.savedContentAspectRatioValid = NO;
    }

    BOOL wasBorderless = (window.styleMask & NSWindowStyleMaskBorderless) != 0;

    NSWindowStyleMask newMask = window.styleMask;
    newMask &= ~NSWindowStyleMaskBorderless;
    newMask |= (NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable);
    [window setStyleMask:newMask];
    [window setLevel:NSNormalWindowLevel];

    [window.contentView setNeedsLayout:YES];
    [self.view setNeedsLayout:YES];
    [window makeFirstResponder:self];
    
    // Restore a reasonable frame. When leaving borderless, don't keep a fullscreen-sized window
    // (it looks like "real fullscreen" and can confuse the responder chain).
    struct Resolution res = [self.class getResolution];
    CGFloat aspectRatio = (res.height > 0) ? ((CGFloat)res.width / (CGFloat)res.height) : (16.0 / 9.0);

    if (self.freeWindowActive) {
        [self restoreFreeWindowFrame];
    } else if (wasBorderless) {
        NSScreen *screen = window.screen ?: [NSScreen mainScreen];
        NSRect visible = screen ? screen.visibleFrame : window.frame;
        
        CGFloat targetW = MIN(1280.0, visible.size.width * 0.9);
        CGFloat targetH = targetW / aspectRatio;
        
        if (targetH > visible.size.height * 0.9) {
            targetH = visible.size.height * 0.9;
            targetW = targetH * aspectRatio;
        }

        NSRect target = NSMakeRect(
            NSMidX(visible) - targetW / 2.0,
            NSMidY(visible) - targetH / 2.0,
            targetW,
            targetH
        );
        [window setFrame:target display:YES animate:YES];
    } else {
        CGFloat w = 1280.0;
        CGFloat h = w / aspectRatio;
        [window moonlight_centerWindowOnFirstRunWithSize:CGSizeMake(w, h)];
    }
    
    [self captureMouse];
    [self requestStreamMenuEntrypointsVisibilityUpdate];

    // If AppKit was mid-transition, try again on next runloop to restore the titlebar control center.
    dispatch_async(dispatch_get_main_queue(), ^{
        [self requestStreamMenuEntrypointsVisibilityUpdate];
    });
    [self logCurrentWindowStateWithContext:@"apply-windowed-end"];
}

- (void)switchToWindowedMode:(id)sender {
    NSWindow *window = self.view.window;
    Log(LOG_I, @"[diag] switchToWindowedMode requested");
    [self logCurrentWindowStateWithContext:@"switch-windowed-begin"];
    if (window.styleMask & NSWindowStyleMaskFullScreen) {
        self.pendingWindowMode = PendingWindowModeWindowed;
        Log(LOG_I, @"[diag] switchToWindowedMode toggling fullscreen off before apply");
        [window toggleFullScreen:self];
        return;
    }
    
    [self applyWindowedMode];
}

- (void)switchToFullscreenMode:(id)sender {
    NSWindow *window = self.view.window;
    Log(LOG_I, @"[diag] switchToFullscreenMode requested");
    [self logCurrentWindowStateWithContext:@"switch-fullscreen-begin"];
    // NSWindowStyleMaskBorderless is 0, so we must check for equality
    if (window.styleMask == NSWindowStyleMaskBorderless) {
        [self restorePresentationOptionsIfNeeded];

        if (self.savedContentAspectRatioValid) {
            if (!self.freeWindowActive) {
                @try {
                    window.contentAspectRatio = self.savedContentAspectRatio;
                } @catch (NSException *exception) {
                    // ignore
                }
            }
            self.savedContentAspectRatioValid = NO;
        }

        window.styleMask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
        window.level = NSNormalWindowLevel;
    }
    
    if ((window.styleMask & NSWindowStyleMaskFullScreen) == 0) {
        Log(LOG_I, @"[diag] switchToFullscreenMode toggling fullscreen on");
        [window toggleFullScreen:self];
    } else {
        Log(LOG_I, @"[diag] switchToFullscreenMode no-op: already fullscreen");
    }
}

/// The frame a borderless stream window covers: the whole screen, or the part below
/// the notch when the profile keeps the picture out of it.
- (NSRect)borderlessFrameForScreen:(NSScreen *)screen {
    NSRect frame = screen.frame;
    if ([SettingsClass borderlessAvoidsNotchFor:self.app.host.uuid screen:screen]) {
        frame.size.height -= screen.safeAreaInsets.top;
    }
    return frame;
}

- (void)applyBorderlessMode {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow *window = self.view.window;
        if (!window) {
            Log(LOG_W, @"[diag] applyBorderlessMode skipped: window is nil");
            return;
        }
        Log(LOG_I, @"[diag] applyBorderlessMode begin");
        [self logCurrentWindowStateWithContext:@"apply-borderless-begin"];

        // Ensure we are not in fullscreen before applying borderless
        if (window.styleMask & NSWindowStyleMaskFullScreen) {
             Log(LOG_I, @"[diag] applyBorderlessMode toggling fullscreen off first");
             [window toggleFullScreen:self];
             return;
        }

        [self enterBorderlessPresentationOptionsIfNeeded];

        // Borderless should cover the full screen frame. If the stream window has a fixed
        // contentAspectRatio (e.g., 16:9), AppKit will refuse a 16:10 screen-sized frame and
        // we end up with a visible blank strip. Temporarily set the aspect ratio to the screen.
        NSScreen *screen = window.screen ?: [NSScreen mainScreen];
        NSRect screenFrame = screen ? [self borderlessFrameForScreen:screen] : window.frame;
        if (!self.savedContentAspectRatioValid) {
            self.savedContentAspectRatio = window.contentAspectRatio;
            self.savedContentAspectRatioValid = YES;
        }
        @try {
            if (screenFrame.size.width > 0 && screenFrame.size.height > 0) {
                window.contentAspectRatio = screenFrame.size;
            }
        } @catch (NSException *exception) {
            // ignore
        }

        // Titlebar accessories can cause AppKit assertions when switching to borderless.
        [self removeMenuTitlebarAccessoryFromWindowIfNeeded];

        NSWindowStyleMask newMask = window.styleMask;
        newMask &= ~(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable);
        newMask |= NSWindowStyleMaskBorderless;
        [window setStyleMask:newMask];
        // Using NSMainMenuWindowLevel + 1 to ensure it covers the menu bar area
        [window setLevel:NSMainMenuWindowLevel + 1];

        NSRect targetFrame = screenFrame;
        [window setFrame:targetFrame display:YES];

        // Some configurations (space transitions / Stage Manager / presentationOptions updates)
        // can cause the first setFrame to be adjusted. Re-apply shortly after to eliminate
        // a persistent bottom gap.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSWindow *w = self.view.window;
            if (!w) {
                return;
            }
            NSScreen *s = w.screen ?: [NSScreen mainScreen];
            NSRect tf = s ? [self borderlessFrameForScreen:s] : w.frame;
            [w setFrame:tf display:YES];
            [w.contentView setNeedsLayout:YES];
            [self.view setNeedsLayout:YES];
        });

        // Force a layout pass after styleMask/frame changes to avoid transient blank bars.
        [window.contentView setNeedsLayout:YES];
        [self.view setNeedsLayout:YES];

        // Ensure our overlay/menu buttons don't steal key focus (which breaks key equivalents).
        if (self.menuTitlebarButton && [self.menuTitlebarButton respondsToSelector:@selector(setRefusesFirstResponder:)]) {
            self.menuTitlebarButton.refusesFirstResponder = YES;
        }
        [window makeFirstResponder:self];

        [self captureMouse];
        [self requestStreamMenuEntrypointsVisibilityUpdate];
        [self logCurrentWindowStateWithContext:@"apply-borderless-end"];
    });
}

- (void)switchToBorderlessMode:(id)sender {
    NSWindow *window = self.view.window;
    Log(LOG_I, @"[diag] switchToBorderlessMode requested");
    [self logCurrentWindowStateWithContext:@"switch-borderless-begin"];
    if (window.styleMask & NSWindowStyleMaskFullScreen) {
        self.pendingWindowMode = PendingWindowModeBorderless;
        Log(LOG_I, @"[diag] switchToBorderlessMode toggling fullscreen off before apply");
        [window toggleFullScreen:self];
        return;
    }
    
    [self applyBorderlessMode];
}

- (BOOL)isWindowInCurrentSpace {
    // Same answer as an on-screen window-list lookup without scanning every
    // window during input: minimized or hidden windows are not visible.
    NSWindow *window = self.view.window;
    return window != nil && window.isOnActiveSpace && window.isVisible;
}

- (BOOL)isWindowFullscreen {
    return [self.view.window styleMask] & NSWindowStyleMaskFullScreen;
}

- (BOOL)isOurWindowTheWindowInNotiifcation:(NSNotification *)note {
    return ((NSWindow *)note.object) == self.view.window;
}

- (NSMenuItem *)itemWithMenu:(NSMenu *)menu andAction:(SEL)action {
    return [menu itemAtIndex:[menu indexOfItemWithTarget:nil andAction:action]];
}


- (void)disallowDisplaySleep {
    if (self.powerAssertionID != 0) {
        return;
    }
    
    CFStringRef reasonForActivity= CFSTR("Moonlight streaming");
    
    IOPMAssertionID assertionID;
    IOReturn success = IOPMAssertionCreateWithName(kIOPMAssertionTypeNoDisplaySleep, kIOPMAssertionLevelOn, reasonForActivity, &assertionID);
    
    if (success == kIOReturnSuccess) {
        self.powerAssertionID = assertionID;
    } else {
        self.powerAssertionID = 0;
    }
}

- (void)allowDisplaySleep {
    if (self.powerAssertionID != 0) {
        IOPMAssertionRelease(self.powerAssertionID);
        self.powerAssertionID = 0;
    }
}

- (void)prepareStreamWindowForSafeClose:(NSWindow *)window {
    if (!window) {
        return;
    }

    [self restoreStreamWindowChromeIfNeeded];
    [self restorePresentationOptionsIfNeeded];

    [self teardownStreamMenuEntrypointsForClosingWindow:window];

    if ((window.styleMask & NSWindowStyleMaskTitled) == 0 || [self isWindowBorderlessMode]) {
        NSWindowStyleMask mask = window.styleMask;
        mask &= ~NSWindowStyleMaskBorderless;
        mask |= (NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable);
        @try {
            [window setStyleMask:mask];
            [window setLevel:NSNormalWindowLevel];
        } @catch (NSException *exception) {
            // ignore
        }
    }
}

- (void)teardownStreamMenuEntrypointsForClosingWindow:(NSWindow *)window {
    [self.edgeMenuAutoCollapseTimer invalidate];
    self.edgeMenuAutoCollapseTimer = nil;
    [self stopEdgeMenuFrameWatchdog];
    self.edgeMenuButtonTrackingArea = nil;
    [self.edgeMenuButton removeFromSuperview];
    self.edgeMenuButton = nil;
    self.edgeMenuTemporaryReleaseActive = NO;
    self.edgeMenuDragging = NO;
    self.edgeMenuMenuVisible = NO;
    self.edgeMenuPointerInside = NO;
}

- (void)requestSafeCloseOfStreamWindow {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.hidSupport releaseAllModifierKeys];
        [self uncaptureMouseWithCode:@"MUC302" reason:@"request-safe-close-window"];

        NSWindow *window = self.view.window;
        // The stop completion and the 0.8s deadline can both arrive during
        // one Space animation. AppKit may already have cleared the fullscreen
        // style bit. Only the exit continuation owns the close at this point.
        if (!window || self.pendingCloseWindowAfterFullscreenExit) {
            return;
        }

        // An explicit retry supersedes the previous timeout.
        self.closeOnLateFullscreenExitWindow = nil;
        window.ignoresMouseEvents = YES;
        window.alphaValue = 0.0;
        [self teardownStreamMenuEntrypointsForClosingWindow:window];

        if ([self isWindowFullscreen] || self.fullscreenTransitionInProgress) {
            self.pendingCloseWindowAfterFullscreenExit = YES;
            // An exit failure can be retried on the very same window.
            NSUInteger token = ++self.fullscreenCloseToken;
            // Do not depend exclusively on didExit. A lost notification must
            // not strand a transparent, mouse-inert client in Mission Control.
            __weak NSWindow *closingWindow = window;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
                           dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) owner = weakSelf;
                NSWindow *target = closingWindow;
                if (!owner.pendingCloseWindowAfterFullscreenExit || owner.fullscreenCloseToken != token || !target ||
                    target.contentViewController != owner || owner.presentationWindowController.window != target) {
                    return;
                }
                if (owner.fullscreenTransitionInProgress || (target.styleMask & NSWindowStyleMaskFullScreen)) {
                    // A stuck Space must remain interactive, never force a
                    // second toggle or close a window mid-transition.
                    [owner recoverFullscreenClose:target timedOut:YES];
                    return;
                }
                owner.pendingCloseWindowAfterFullscreenExit = NO;
                owner.fullscreenTransitionInProgress = NO;
                [owner prepareStreamWindowForSafeClose:target];
                [target close];
            });
            if (!self.fullscreenTransitionInProgress) {
                [window toggleFullScreen:self];
            }
            return;
        }

        [self prepareStreamWindowForSafeClose:window];
        [window close];
    });
}

- (void)closeWindowFromMainQueueWithMessage:(NSString *)message {
    [self.hidSupport releaseAllModifierKeys];
    
    dispatch_async(dispatch_get_main_queue(), ^{
        [self tearDownControllerSupportOnMainThreadIfNeeded];
        [self uncaptureMouseWithCode:@"MUC303" reason:@"close-window-from-main-queue"];

        if (message != nil) {
            self.reconnectInProgress = NO;
            [self hideReconnectOverlay];
            // The stream did not start. Back to the host list at once, with the reason there: the window used to stay
            // open with an error overlay that the loading overlay covered, and the user watched "handshake in
            // progress" until they closed the window themselves.
            [StreamFailureNotice showWithTitle:MLString(@"Connection Failed", nil)
                                       message:message
                                   buttonTitle:MLString(@"OK", @"OK")];
            [self beginStopStreamIfNeededWithReason:@"start-failed"];
            [self requestSafeCloseOfStreamWindow];
        } else {
            [self.delegate appDidQuit:self.app];
            [self requestSafeCloseOfStreamWindow];
        }
    });
}

- (void)windowDidChangeScreen:(NSNotification *)note {
    if ([self isOurWindowTheWindowInNotiifcation:note]) [self.streamMan.connection.renderer resetDisplayTiming];
}

- (void)windowDidFailToExitFullScreen:(NSWindow *)window {
    [self recoverFullscreenClose:window timedOut:NO];
}

// macos-windowdidfailtoenterfullscreen-1230: no didEnter will continue the close.
- (void)windowDidFailToEnterFullScreen:(NSWindow *)window {
    if (!window || window.contentViewController != self || self.presentationWindowController.window != window) return;
    self.fullscreenTransitionInProgress = NO;
    if (!self.pendingCloseWindowAfterFullscreenExit && self.closeOnLateFullscreenExitWindow != window) return;
    self.pendingCloseWindowAfterFullscreenExit = NO;
    self.closeOnLateFullscreenExitWindow = nil;
    [self prepareStreamWindowForSafeClose:window];
    [window close];
}

- (void)recoverFullscreenClose:(NSWindow *)window timedOut:(BOOL)timedOut {
    if (!window || window.contentViewController != self || self.presentationWindowController.window != window) return;
    if (!timedOut) self.fullscreenTransitionInProgress = NO;
    // A timeout still permits didExit to finish the close. A real failure
    // cancels that intent, even if AppKit reports it after the timeout.
    self.closeOnLateFullscreenExitWindow = timedOut ? window : nil;
    if (self.pendingCloseWindowAfterFullscreenExit) {
        // A failed native Space transition must never leave an invisible window.
        self.pendingCloseWindowAfterFullscreenExit = NO;
        window.ignoresMouseEvents = NO;
        window.alphaValue = 1.0;
        [window makeKeyAndOrderFront:nil];
        Log(LOG_W, @"[window] Fullscreen exit %@ while closing; window restored for retry",
            timedOut ? @"timed out" : @"failed");
    }
}

- (void)windowWillEnterFullScreen:(NSNotification *)notification {
    if ([self isOurWindowTheWindowInNotiifcation:notification]) {
        self.fullscreenTransitionInProgress = YES;
        [self logCurrentWindowStateWithContext:@"window-will-enter-fullscreen"];
    }
}

- (void)windowWillExitFullScreen:(NSNotification *)notification {
    if ([self isOurWindowTheWindowInNotiifcation:notification]) {
        self.fullscreenTransitionInProgress = YES;
        [self logCurrentWindowStateWithContext:@"window-will-exit-fullscreen"];
    }
}

@end
