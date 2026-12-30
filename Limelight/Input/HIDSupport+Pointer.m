//
//  HIDSupport+Pointer.m
//  Moonlight for macOS
//
//  Created by Michael Kenny on 26/12/17.
//  Copyright © 2017 Moonlight Stream. All rights reserved.
//
#import "HIDSupport_Internal.h"

static CGFloat const HIDGCMouseRelativeSpeedDivisor = 2.5;

// GCMouse instances are shared across streams. A previous support instance may
// finish tearing down after another one has replaced its callbacks.
static NSMapTable<GCMouse *, HIDSupport *> *HIDGCMouseCallbackOwners(void) {
    static NSMapTable<GCMouse *, HIDSupport *> *owners;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        owners = [NSMapTable weakToWeakObjectsMapTable];
    });
    return owners;
}

static inline BOOL HIDAbsoluteMousePayloadForEvent(NSEvent *event,
                                                   BOOL clampToBounds,
                                                   short *hostX,
                                                   short *hostY,
                                                   short *referenceWidth,
                                                   short *referenceHeight) {
    NSPoint viewPoint;
    NSSize referenceSize;
    if (!HIDAbsoluteMouseReferenceForEvent(event, &viewPoint, &referenceSize)) {
        return NO;
    }

    return HIDAbsoluteMousePositionForViewPoint(viewPoint,
                                                referenceSize,
                                                clampToBounds,
                                                hostX,
                                                hostY,
                                                referenceWidth,
                                                referenceHeight);
}

@implementation HIDSupport (Pointer)

- (void)suppressRelativeMouseMotionForMilliseconds:(uint64_t)durationMs {
    if (durationMs == 0) {
        self.suppressRelativeMouseUntilMs = 0;
        return;
    }
    self.suppressRelativeMouseUntilMs = LiGetMillis() + durationMs;
}

- (void)setFreeMousePointerActive:(BOOL)active {
    @synchronized (self.freeMousePointerLock) {
        self.freeMousePointerActive = active;
        if (!active) [self invalidateFreeMouseLivePointerMap];
    }
}

// macos-apple-cgevent-init-source-20261119, macos-apple-cgevent-location-20261119
static BOOL HIDReadGlobalPointerLocation(CGPoint *location) {
    CGEventRef event = CGEventCreate(NULL);
    if (event == NULL) {
        return NO;
    }
    *location = CGEventGetLocation(event);
    CFRelease(event);
    return YES;
}

- (void)updateFreeMouseMapWithGlobalOrigin:(CGPoint)origin size:(NSSize)size flipped:(BOOL)flipped {
    @synchronized (self.freeMousePointerLock) {
        *[self freeMouseLivePointerMapState] = MLLivePointerMapCalibrate(origin.x, origin.y, 0, 0, flipped,
            size.width, size.height, NSProcessInfo.processInfo.systemUptime);
    }
}

- (void)invalidateFreeMouseLivePointerMap {
    @synchronized (self.freeMousePointerLock) {
        HIDInvalidateCoreHIDFreeMouseAbsoluteSync(self);
        [self freeMouseLivePointerMapState]->valid = false;
        [self freeMouseSamplingState]->settleAt = 0;
    }
}

// The read and enqueue share a lock so that neither thread can publish an older sample last.
- (BOOL)readFreeMouseAt:(double)now motion:(BOOL)motion {
    MLLivePointerMap *map = [self freeMouseLivePointerMapState];
    if (!map->valid || (motion && now - map->stamp > 0.3)) return NO;
    if (!MLPointerReadDue([self freeMouseSamplingState], now, motion)) return YES;
    CGPoint location;
    if (!HIDReadGlobalPointerLocation(&location)) {
        if (!NSThread.isMainThread) return NO;
        location = NSEvent.mouseLocation;
        location.y = NSMaxY(NSScreen.screens.firstObject.frame) - location.y;
    }
    MLFreeMousePoint view;
    if (MLLivePointerMapToView(map, location.x, location.y, now, motion ? 0.3 : INFINITY,
                               self.pressedMouseButtonsMask ? INFINITY : 0, &view)) {
        [self sendCoalescedAbsoluteMousePositionForViewPoint:NSMakePoint(view.x, view.y)
                                               referenceSize:NSMakeSize(map->width, map->height)
                                               clampToBounds:YES sourceTag:@"livePointer"];
    }
    return YES;
}

// Keep just one wakeup outstanding even with a high polling rate. Quartz can trail the last report.
- (void)scheduleFreeMouseTailAfter:(double)delay {
    self.freeMouseTailScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), self.inputQueue, ^{
        __strong typeof(weakSelf) owner = weakSelf;
        if (!owner) return;
        @synchronized (owner.freeMousePointerLock) {
            owner.freeMouseTailScheduled = NO;
            double due = [owner freeMouseSamplingState]->settleAt;
            if (!due || !owner.shouldSendInputEvents || !owner.freeMousePointerActive) return;
            double now = NSProcessInfo.processInfo.systemUptime;
            if (now < due) {
                [owner scheduleFreeMouseTailAfter:due - now];
            } else {
                [owner readFreeMouseAt:now motion:NO];
            }
        }
    });
}

- (BOOL)sampleFreeMouseMotion {
    @synchronized (self.freeMousePointerLock) {
        if (!self.freeMousePointerActive || !self.shouldSendInputEvents ||
            [self.precisionTouchpad shouldSuppressPointerMotion]) return YES;
        double now = NSProcessInfo.processInfo.systemUptime;
        BOOL sampled = [self readFreeMouseAt:now motion:YES];
        if (sampled && !self.freeMouseTailScheduled) {
            [self scheduleFreeMouseTailAfter:[self freeMouseSamplingState]->settleAt - now];
        }
        return sampled;
    }
}

- (void)dispatchPendingCoalescedAbsolutePointerPosition {
    __block short hostX = 0;
    __block short hostY = 0;
    __block short referenceWidth = 0;
    __block short referenceHeight = 0;
    __block NSString *source = nil;
    __block BOOL hasPending = NO;

    @synchronized (self.inputDiagnosticsLock) {
        if (self.pendingCoalescedAbsolutePointerValid) {
            hostX = self.pendingCoalescedAbsolutePointerHostX;
            hostY = self.pendingCoalescedAbsolutePointerHostY;
            referenceWidth = self.pendingCoalescedAbsolutePointerReferenceWidth;
            referenceHeight = self.pendingCoalescedAbsolutePointerReferenceHeight;
            source = [self.pendingCoalescedAbsolutePointerSource copy];
            self.pendingCoalescedAbsolutePointerValid = NO;
            hasPending = YES;
        } else {
            self.pendingCoalescedAbsolutePointerDispatch = NO;
        }
    }

    if (!hasPending) {
        return;
    }

    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    if (HIDValidateInputContext(inputCtx, "dispatchPendingCoalescedAbsolutePointerPosition") &&
        self.shouldSendInputEvents) {
        if (source.length > 0) {
            [self recordAbsoluteInputDiagnosticsFrom:source
                                                   x:hostX
                                                   y:hostY
                                               width:referenceWidth
                                              height:referenceHeight];
        }
        LiSendMousePositionEventCtx(inputCtx, hostX, hostY, referenceWidth, referenceHeight);
    }

    BOOL shouldScheduleNext = NO;
    @synchronized (self.inputDiagnosticsLock) {
        self.pendingCoalescedAbsolutePointerDispatch = NO;
        if (self.pendingCoalescedAbsolutePointerValid) {
            self.pendingCoalescedAbsolutePointerDispatch = YES;
            shouldScheduleNext = YES;
        }
    }

    if (shouldScheduleNext) {
        PML_CONNECTION_CONTEXT connCtx = inputCtx != NULL ? inputCtx->connectionContext : NULL;
        dispatch_async(self.inputQueue, ^{
            if (connCtx != NULL) {
                LiSetThreadConnectionContext(connCtx);
            }
            [self dispatchPendingCoalescedAbsolutePointerPosition];
        });
    }
}

- (void)sendCoalescedAbsoluteMousePositionForViewPoint:(NSPoint)viewPoint
                                         referenceSize:(NSSize)referenceSize
                                         clampToBounds:(BOOL)clampToBounds
                                             sourceTag:(NSString *)sourceTag {
    if ([self.precisionTouchpad shouldSuppressPointerMotion]) {
        return;
    }

    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    if (!HIDValidateInputContext(inputCtx, "sendCoalescedAbsoluteMousePosition")) {
        return;
    }

    short hostX = 0;
    short hostY = 0;
    short referenceWidth = 0;
    short referenceHeight = 0;
    if (!HIDAbsoluteMousePositionForViewPoint(viewPoint,
                                              referenceSize,
                                              clampToBounds,
                                              &hostX,
                                              &hostY,
                                              &referenceWidth,
                                              &referenceHeight)) {
        return;
    }

    BOOL shouldSchedule = NO;
    BOOL isDuplicate = NO;
    @synchronized (self.inputDiagnosticsLock) {
        BOOL matchesLastKnown = hostX == self.lastAbsolutePointerHostX &&
                                hostY == self.lastAbsolutePointerHostY &&
                                referenceWidth == self.lastAbsolutePointerReferenceWidth &&
                                referenceHeight == self.lastAbsolutePointerReferenceHeight;
        BOOL matchesPending = self.pendingCoalescedAbsolutePointerValid &&
                              hostX == self.pendingCoalescedAbsolutePointerHostX &&
                              hostY == self.pendingCoalescedAbsolutePointerHostY &&
                              referenceWidth == self.pendingCoalescedAbsolutePointerReferenceWidth &&
                              referenceHeight == self.pendingCoalescedAbsolutePointerReferenceHeight;
        if (matchesLastKnown || matchesPending) {
            isDuplicate = YES;
            if (self.inputDiagnosticsEnabled) {
                self.inputDiagnosticsAbsoluteDuplicateSkips += 1;
            }
        } else {
            self.lastAbsolutePointerHostX = hostX;
            self.lastAbsolutePointerHostY = hostY;
            self.lastAbsolutePointerReferenceWidth = referenceWidth;
            self.lastAbsolutePointerReferenceHeight = referenceHeight;
            self.lastAbsolutePointerAtMs = LiGetMillis();
            self.lastAbsolutePointerSource = [sourceTag copy];
            self.pendingCoalescedAbsolutePointerHostX = hostX;
            self.pendingCoalescedAbsolutePointerHostY = hostY;
            self.pendingCoalescedAbsolutePointerReferenceWidth = referenceWidth;
            self.pendingCoalescedAbsolutePointerReferenceHeight = referenceHeight;
            self.pendingCoalescedAbsolutePointerSource = [sourceTag copy];
            self.pendingCoalescedAbsolutePointerValid = YES;
            if (!self.pendingCoalescedAbsolutePointerDispatch) {
                self.pendingCoalescedAbsolutePointerDispatch = YES;
                shouldSchedule = YES;
            }
        }
    }

    if (isDuplicate || !shouldSchedule) {
        return;
    }

    PML_CONNECTION_CONTEXT connCtx = inputCtx->connectionContext;
    dispatch_async(self.inputQueue, ^{
        if (connCtx != NULL) {
            LiSetThreadConnectionContext(connCtx);
        }
        [self dispatchPendingCoalescedAbsolutePointerPosition];
    });
}

-(void)registerMouseCallbacks:(GCMouse *)mouse API_AVAILABLE(macos(11.0)) {
    NSMapTable<GCMouse *, HIDSupport *> *owners = HIDGCMouseCallbackOwners();
    @synchronized (owners) {
        [owners setObject:self forKey:mouse];
        if (self.useGCMouse) {
            mouse.mouseInput.mouseMovedHandler = ^(GCMouseInput * _Nonnull mouse, float deltaX, float deltaY) {
                self.mouseDeltaX += deltaX;
                self.mouseDeltaY -= deltaY;
            };
        
            mouse.mouseInput.leftButton.pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
                if ([self.precisionTouchpad consumeMouseButton:BUTTON_LEFT pressed:pressed]) {
                    return;
                }
                if (self.directTouchGCMouseButtonGate != nil &&
                    self.directTouchGCMouseButtonGate(BUTTON_LEFT, pressed, NSProcessInfo.processInfo.systemUptime)) {
                    return;
                }
                if (self.shouldSendInputEvents) {
                    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
                    if (!inputCtx) {
                        return;
                    }
                    LiSendMouseButtonEventCtx(inputCtx, pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, BUTTON_LEFT);
                }
            };
            mouse.mouseInput.middleButton.pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
                if (self.directTouchGCMouseButtonGate != nil &&
                    self.directTouchGCMouseButtonGate(BUTTON_MIDDLE, pressed, NSProcessInfo.processInfo.systemUptime)) {
                    return;
                }
                if (self.shouldSendInputEvents) {
                    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
                    if (!inputCtx) {
                        return;
                    }
                    LiSendMouseButtonEventCtx(inputCtx, pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, BUTTON_MIDDLE);
                }
            };
            mouse.mouseInput.rightButton.pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
                if ([self.precisionTouchpad consumeMouseButton:BUTTON_RIGHT pressed:pressed]) {
                    return;
                }
                if (self.directTouchGCMouseButtonGate != nil &&
                    self.directTouchGCMouseButtonGate(BUTTON_RIGHT, pressed, NSProcessInfo.processInfo.systemUptime)) {
                    return;
                }
                if (self.shouldSendInputEvents) {
                    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
                    if (!inputCtx) {
                        return;
                    }
                    LiSendMouseButtonEventCtx(inputCtx, pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, BUTTON_RIGHT);
                }
            };
        
            // A mouse can report fewer than two auxiliary buttons (or none): index only what is there (#141).
            NSArray<GCControllerButtonInput *> *auxiliaryButtons = mouse.mouseInput.auxiliaryButtons;
            if (auxiliaryButtons.count > 0) {
                auxiliaryButtons[0].pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
                    if (self.directTouchGCMouseButtonGate != nil &&
                        self.directTouchGCMouseButtonGate(BUTTON_X1, pressed, NSProcessInfo.processInfo.systemUptime)) {
                        return;
                    }
                    if (self.shouldSendInputEvents) {
                        PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
                        if (!inputCtx) {
                            return;
                        }
                        LiSendMouseButtonEventCtx(inputCtx, pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, BUTTON_X1);
                    }
                };
            }
            if (auxiliaryButtons.count > 1) {
                auxiliaryButtons[1].pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
                    if (self.directTouchGCMouseButtonGate != nil &&
                        self.directTouchGCMouseButtonGate(BUTTON_X2, pressed, NSProcessInfo.processInfo.systemUptime)) {
                        return;
                    }
                    if (self.shouldSendInputEvents) {
                        PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
                        if (!inputCtx) {
                            return;
                        }
                        LiSendMouseButtonEventCtx(inputCtx, pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, BUTTON_X2);
                    }
                };
            }
        } else {
            mouse.mouseInput.mouseMovedHandler = nil;
            mouse.mouseInput.leftButton.pressedChangedHandler = nil;
            mouse.mouseInput.middleButton.pressedChangedHandler = nil;
            mouse.mouseInput.rightButton.pressedChangedHandler = nil;
            for (GCControllerButtonInput *auxButton in mouse.mouseInput.auxiliaryButtons) {
                auxButton.pressedChangedHandler = nil;
            }
        }

        if (mouse.mouseInput.scroll != nil) {
            if (self.useGCMouse) {
                mouse.mouseInput.scroll.valueChangedHandler = nil;
                mouse.mouseInput.scroll.yAxis.valueChangedHandler = ^(GCControllerAxisInput * _Nonnull axis, float value) {
                    (void)axis;
                    [self handleGCMouseScrollValueY:value];
                };
            } else {
                mouse.mouseInput.scroll.valueChangedHandler = nil;
                mouse.mouseInput.scroll.yAxis.valueChangedHandler = nil;
            }
        }
    }
}

-(void)unregisterMouseCallbacks:(GCMouse*)mouse API_AVAILABLE(macos(11.0)) {
    NSMapTable<GCMouse *, HIDSupport *> *owners = HIDGCMouseCallbackOwners();
    @synchronized (owners) {
        if ([owners objectForKey:mouse] != self) {
            return;
        }
        [owners removeObjectForKey:mouse];
        mouse.mouseInput.mouseMovedHandler = nil;
    
        mouse.mouseInput.leftButton.pressedChangedHandler = nil;
        mouse.mouseInput.middleButton.pressedChangedHandler = nil;
        mouse.mouseInput.rightButton.pressedChangedHandler = nil;
    
        for (GCControllerButtonInput* auxButton in mouse.mouseInput.auxiliaryButtons) {
            auxButton.pressedChangedHandler = nil;
        }

        if (mouse.mouseInput.scroll != nil) {
            mouse.mouseInput.scroll.valueChangedHandler = nil;
            mouse.mouseInput.scroll.yAxis.valueChangedHandler = nil;
        }
    }
}

static CVReturn displayLinkOutputCallback(CVDisplayLinkRef displayLink,
                                          const CVTimeStamp *now,
                                          const CVTimeStamp *vsyncTime,
                                          CVOptionFlags flagsIn,
                                          CVOptionFlags *flagsOut,
                                          void *displayLinkContext)
{
    HIDSupport *me = (__bridge HIDSupport *)displayLinkContext;
    if (me == nil) {
        return kCVReturnError;
    }

    CGFloat deltaX, deltaY;
    deltaX = me.mouseDeltaX;
    deltaY = me.mouseDeltaY;
    if (deltaX != 0 || deltaY != 0) {
        me.mouseDeltaX = 0;
        me.mouseDeltaY = 0;
        if (me.shouldSendInputEvents) {
            PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(me);
            if (!inputCtx) {
                return kCVReturnSuccess;
            }
            NSInteger touchscreenMode = [SettingsClass touchscreenModeFor:me.host.uuid];
            BOOL useAbsolutePointerPath = HIDShouldUseAbsolutePointerPath(me, touchscreenMode);
            if (!useAbsolutePointerPath && ![[SettingsClass mouseModeFor:me.host.uuid] isEqualToString:@"remote"]) {
                BOOL suppressed = HIDShouldSuppressRelativeMouse(me);
                if (suppressed) {
                    [me recordRelativeInputDiagnosticsFrom:@"gcMouse"
                                                 rawDeltaX:deltaX
                                                 rawDeltaY:deltaY
                                                sentDeltaX:0
                                                sentDeltaY:0
                                                suppressed:YES];
                    return kCVReturnSuccess;
                }
                CGFloat normalizedDeltaX = deltaX / HIDGCMouseRelativeSpeedDivisor;
                CGFloat normalizedDeltaY = deltaY / HIDGCMouseRelativeSpeedDivisor;
                CGFloat sensitivity = HIDPointerSensitivityForHost(me.host);
                short moveX = HIDScaledRelativeDelta(normalizedDeltaX, sensitivity);
                short moveY = HIDScaledRelativeDelta(normalizedDeltaY, sensitivity);
                [me recordRelativeInputDiagnosticsFrom:@"gcMouse"
                                             rawDeltaX:deltaX
                                             rawDeltaY:deltaY
                                            sentDeltaX:moveX
                                            sentDeltaY:moveY
                                            suppressed:NO];
                HIDDispatchInput(me, inputCtx, ^{
                    LiSendMouseMoveEventCtx(inputCtx, moveX, moveY);
                });
                [SettingsClass updateMouseInputRuntimeStatusFor:me.host.uuid
                                                    summaryKey:@"Mouse Runtime Path GameController Active"
                                                     detailKey:@"Mouse Runtime Detail GameController Active"];
            }
        }
    }
    
    // Mouse Emulation Movement
    if (me.controller.isMouseMode && me.shouldSendInputEvents) {
        PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(me);
        if (!inputCtx) {
            return kCVReturnSuccess;
        }
        short rx = me.controller.lastRightStickX;
        short ry = me.controller.lastRightStickY;
        short deadzone = 4000;
        float sensitivity = 15.0f; // Approx match to Qt/ControllerSupport
        
        if (abs(rx) > deadzone || abs(ry) > deadzone) {
            float dx = (float)(abs(rx) > deadzone ? rx : 0) / 32767.0f * sensitivity;
            float dy = (float)(abs(ry) > deadzone ? ry : 0) / 32767.0f * sensitivity;
            
            // Invert Y? Usually stick Y is up=negative or positive depending on driver.
            // HID usage: Y min is top (-32768), max is bottom (32767).
            // Mouse move: +Y is down.
            // So +StickY should be +MouseY.
            // ControllerSupport uses -dy. Let's try direct map first.
            // ControllerSupport: dy = -dy * sens.
            // Let's use -dy for now.
            
            short moveX = (short)dx;
            short moveY = (short)dy; // Try positive first based on HID mapping logic above (MIN(-(val), ...)) inverted already?
            
            // Wait, updateButtonFlags logic:
            // kHIDUsage_GD_Y: self.controller.lastLeftStickY = MIN(-(intValue - 32768), 32767);
            // It inverts it. So Up is Positive?
            // Standard XInput: Up is Positive.
            // Mouse Move: +Y is Down.
            // So Up (+Stick) -> Up (-Mouse).
            // So we need to invert Y.
            
            moveY = (short)(-dy);
            
            [me recordRelativeInputDiagnosticsFrom:@"controllerMouse"
                                         rawDeltaX:dx
                                         rawDeltaY:-dy
                                        sentDeltaX:moveX
                                        sentDeltaY:moveY
                                        suppressed:NO];
            if (moveX != 0 || moveY != 0) {
                HIDDispatchInput(me, inputCtx, ^{
                    LiSendMouseMoveEventCtx(inputCtx, moveX, moveY);
                });
            }
        }
    }

    return kCVReturnSuccess;
}

- (BOOL)initializeDisplayLink
{
    NSNumber *screenNumber = [[NSScreen mainScreen] deviceDescription][@"NSScreenNumber"];

    CGDirectDisplayID displayId = [screenNumber unsignedIntValue];
    CVDisplayLinkRef displayLink;
    CVReturn status = CVDisplayLinkCreateWithCGDisplay(displayId, &displayLink);
    if (status != kCVReturnSuccess) {
        Log(LOG_E, @"Failed to create CVDisplayLink: %d", status);
        return NO;
    }
    self.displayLink = displayLink;
    
    __weak typeof(self) weakSelf = self;
    status = CVDisplayLinkSetOutputCallback(self.displayLink, displayLinkOutputCallback, (__bridge void * _Nullable)(weakSelf));
    if (status != kCVReturnSuccess) {
        Log(LOG_E, @"CVDisplayLinkSetOutputCallback() failed: %d", status);
        return NO;
    }
    
    status = CVDisplayLinkStart(self.displayLink);
    if (status != kCVReturnSuccess) {
        Log(LOG_E, @"CVDisplayLinkStart() failed: %d", status);
        return NO;
    }
    
    return YES;
}


- (BOOL)hasPressedMouseButtons {
    return self.pressedMouseButtonsMask != 0;
}

- (void)releaseAllPressedMouseButtons {
    uint32_t pressedMask = self.pressedMouseButtonsMask;
    if (pressedMask == 0) {
        return;
    }

    self.pressedMouseButtonsMask = 0;

    // A press that was sent is sent whether or not input is still enabled, so its release is too: a release skipped
    // here would leave the button down on the host (#141).
    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    if (!HIDValidateInputContext(inputCtx, "releaseAllPressedMouseButtons")) {
        return;
    }

    static const int buttons[] = {
        BUTTON_LEFT,
        BUTTON_MIDDLE,
        BUTTON_RIGHT,
        BUTTON_X1,
        BUTTON_X2,
    };

    // The press was queued on the input queue and may still be waiting there: a release sent from this thread would
    // pass it and the press would then land last, so the release goes through the same queue, behind it (#141).
    HIDDispatchInput(self, inputCtx, ^{
        for (NSUInteger index = 0; index < sizeof(buttons) / sizeof(buttons[0]); index++) {
            int button = buttons[index];
            if ((pressedMask & HIDMouseButtonBitForButton(button)) != 0) {
                LiSendMouseButtonEventCtx(inputCtx, BUTTON_ACTION_RELEASE, button);
            }
        }
    });
    for (NSUInteger index = 0; index < sizeof(buttons) / sizeof(buttons[0]); index++) {
        int button = buttons[index];
        if ((pressedMask & HIDMouseButtonBitForButton(button)) == 0) {
            continue;
        }
        [self recordMouseButtonDiagnosticsAction:@"release"
                                          button:button
                                            mask:self.pressedMouseButtonsMask
                                       synthetic:YES];
    }
}

- (void)mouseDown:(NSEvent *)event withButton:(int)button {
    if (self.useGCMouse) {
        return;
    }
    
    if ([SettingsClass swapMouseButtonsFor:self.host.uuid]) {
        if (button == BUTTON_LEFT) {
            button = BUTTON_RIGHT;
        } else if (button == BUTTON_RIGHT) {
            button = BUTTON_LEFT;
        }
    }
    
    if (!self.shouldSendInputEvents) {
        return;
    }

    if ([self.precisionTouchpad consumeMouseButton:button pressed:YES]) {
        return;
    }

    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    if (!HIDValidateInputContext(inputCtx, "mouseDown")) {
        return;
    }

    self.pressedMouseButtonsMask |= HIDMouseButtonBitForButton(button);
    [self recordMouseButtonDiagnosticsAction:@"press"
                                      button:button
                                        mask:self.pressedMouseButtonsMask
                                   synthetic:NO];
    HIDDispatchInput(self, inputCtx, ^{
        LiSendMouseButtonEventCtx(inputCtx, BUTTON_ACTION_PRESS, button);
    });
}

- (void)mouseUp:(NSEvent *)event withButton:(int)button {
    if (self.useGCMouse) {
        return;
    }
    
    if ([SettingsClass swapMouseButtonsFor:self.host.uuid]) {
        if (button == BUTTON_LEFT) {
            button = BUTTON_RIGHT;
        } else if (button == BUTTON_RIGHT) {
            button = BUTTON_LEFT;
        }
    }
    
    if ([self.precisionTouchpad consumeMouseButton:button pressed:NO]) {
        return;
    }

    if (self.shouldSendInputEvents) {
        PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
        if (HIDValidateInputContext(inputCtx, "mouseUp")) {
            HIDDispatchInput(self, inputCtx, ^{
                LiSendMouseButtonEventCtx(inputCtx, BUTTON_ACTION_RELEASE, button);
            });
        }
    }

    self.pressedMouseButtonsMask &= ~HIDMouseButtonBitForButton(button);
    [self recordMouseButtonDiagnosticsAction:@"release"
                                      button:button
                                        mask:self.pressedMouseButtonsMask
                                   synthetic:NO];
}

- (void)mouseMoved:(NSEvent *)event {
    if (!self.shouldSendInputEvents) {
        return;
    }

    if ([self.precisionTouchpad shouldSuppressPointerMotion]) {
        return;
    }

    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    if (!HIDValidateInputContext(inputCtx, "mouseMoved")) {
        return;
    }

    NSInteger touchscreenMode = [SettingsClass touchscreenModeFor:self.host.uuid];
    BOOL useAbsolutePointerPath = HIDShouldUseAbsolutePointerPath(self, touchscreenMode);

    if ([[SettingsClass mouseModeFor:self.host.uuid] isEqualToString:@"remote"]) {
        if (HIDShouldUseCoreHIDFreeMouseAbsoluteSync(self)) {
            BOOL silent;
            @synchronized (self.freeMousePointerLock) {
                silent = MLCoreHIDSilenceNoteAppKitMove([self coreHIDSilenceState], LiGetMillis());
            }
            if (silent) [self markCoreHIDMouseSilent];
        }
        [self sampleFreeMouseMotion];
        return;
    }
    if (self.useGCMouse && !useAbsolutePointerPath) return;
    if (useAbsolutePointerPath) {
        short hostX = 0;
        short hostY = 0;
        short referenceWidth = 0;
        short referenceHeight = 0;
        if (!HIDAbsoluteMousePayloadForEvent(event,
                                             YES,
                                             &hostX,
                                             &hostY,
                                             &referenceWidth,
                                             &referenceHeight)) {
            return;
        }
        [self recordAbsoluteInputDiagnosticsFrom:@"mouseMoved"
                                               x:hostX
                                               y:hostY
                                           width:referenceWidth
                                          height:referenceHeight];
        if (!self.coreHIDMouseRuntimeFailed) {
            // While CoreHID is marked failed the status keeps the reason it was recorded with.
            [SettingsClass updateMouseInputRuntimeStatusFor:self.host.uuid
                                                summaryKey:@"Mouse Runtime Path Absolute Active"
                                                 detailKey:@"Mouse Runtime Detail Absolute Active"];
        }
        HIDDispatchInput(self, inputCtx, ^{
            LiSendMousePositionEventCtx(inputCtx, hostX, hostY, referenceWidth, referenceHeight);
        });
    } else {
        if (self.useCoreHIDMouse &&
            self.coreHIDMouseDriver != nil &&
            self.coreHIDMouseDriver.secondsSinceLastMovementEvent < 0.25) {
            return;
        }
        [SettingsClass updateMouseInputRuntimeStatusFor:self.host.uuid
                                            summaryKey:@"Mouse Runtime Path AppKit Active"
                                             detailKey:@"Mouse Runtime Detail AppKit Active"];
        [self dispatchRelativeMouseDeltaX:event.deltaX
                                   deltaY:event.deltaY
                                sourceTag:@"mouseMoved"];
    }
}

- (void)sendAbsoluteMousePositionForViewPoint:(NSPoint)viewPoint
                                referenceSize:(NSSize)referenceSize
                                clampToBounds:(BOOL)clampToBounds {
    if ([self.precisionTouchpad shouldSuppressPointerMotion]) {
        return;
    }

    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    if (!HIDValidateInputContext(inputCtx, "sendAbsoluteMousePosition")) {
        return;
    }

    short hostX = 0;
    short hostY = 0;
    short referenceWidth = 0;
    short referenceHeight = 0;
    if (!HIDAbsoluteMousePositionForViewPoint(viewPoint,
                                              referenceSize,
                                              clampToBounds,
                                              &hostX,
                                              &hostY,
                                              &referenceWidth,
                                              &referenceHeight)) {
        return;
    }

    if (hostX == self.lastAbsolutePointerHostX &&
        hostY == self.lastAbsolutePointerHostY &&
        referenceWidth == self.lastAbsolutePointerReferenceWidth &&
        referenceHeight == self.lastAbsolutePointerReferenceHeight) {
        if (self.inputDiagnosticsEnabled) {
            @synchronized (self.inputDiagnosticsLock) {
                self.inputDiagnosticsAbsoluteDuplicateSkips += 1;
            }
        }
        return;
    }

    [self recordAbsoluteInputDiagnosticsFrom:@"sendAbsoluteMousePosition"
                                           x:hostX
                                           y:hostY
                                       width:referenceWidth
                                      height:referenceHeight];
    HIDDispatchInput(self, inputCtx, ^{
        LiSendMousePositionEventCtx(inputCtx, hostX, hostY, referenceWidth, referenceHeight);
    });
}

- (void)sendMouseButton:(int)button
                pressed:(BOOL)pressed
      syncedToViewPoint:(NSPoint)viewPoint
          referenceSize:(NSSize)referenceSize
          clampToBounds:(BOOL)clampToBounds {
    if (self.useGCMouse) {
        return;
    }

    if ([SettingsClass swapMouseButtonsFor:self.host.uuid]) {
        if (button == BUTTON_LEFT) {
            button = BUTTON_RIGHT;
        } else if (button == BUTTON_RIGHT) {
            button = BUTTON_LEFT;
        }
    }

    if (!self.shouldSendInputEvents) {
        return;
    }

    if ([self.precisionTouchpad consumeMouseButton:button pressed:pressed]) {
        return;
    }

    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    if (!HIDValidateInputContext(inputCtx, pressed ? "sendMouseButtonPressSynced" : "sendMouseButtonReleaseSynced")) {
        return;
    }

    short hostX = 0;
    short hostY = 0;
    short referenceWidth = 0;
    short referenceHeight = 0;
    BOOL shouldSendAbsolute = HIDAbsoluteMousePositionForViewPoint(viewPoint,
                                                                   referenceSize,
                                                                   clampToBounds,
                                                                   &hostX,
                                                                   &hostY,
                                                                   &referenceWidth,
                                                                   &referenceHeight);
    if (shouldSendAbsolute &&
        hostX == self.lastAbsolutePointerHostX &&
        hostY == self.lastAbsolutePointerHostY &&
        referenceWidth == self.lastAbsolutePointerReferenceWidth &&
        referenceHeight == self.lastAbsolutePointerReferenceHeight) {
        if (self.inputDiagnosticsEnabled) {
            @synchronized (self.inputDiagnosticsLock) {
                self.inputDiagnosticsAbsoluteDuplicateSkips += 1;
            }
        }
        shouldSendAbsolute = NO;
    }

    if (pressed) {
        self.pressedMouseButtonsMask |= HIDMouseButtonBitForButton(button);
        [self recordMouseButtonDiagnosticsAction:@"press"
                                          button:button
                                            mask:self.pressedMouseButtonsMask
                                       synthetic:NO];
    }

    if (shouldSendAbsolute) {
        [self recordAbsoluteInputDiagnosticsFrom:@"sendAbsoluteMouseButtonSync"
                                               x:hostX
                                               y:hostY
                                           width:referenceWidth
                                          height:referenceHeight];
    }

    HIDDispatchInput(self, inputCtx, ^{
        if (shouldSendAbsolute) {
            LiSendMousePositionEventCtx(inputCtx, hostX, hostY, referenceWidth, referenceHeight);
        }
        LiSendMouseButtonEventCtx(inputCtx,
                                  pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE,
                                  button);
    });

    if (!pressed) {
        self.pressedMouseButtonsMask &= ~HIDMouseButtonBitForButton(button);
        [self recordMouseButtonDiagnosticsAction:@"release"
                                          button:button
                                            mask:self.pressedMouseButtonsMask
                                       synthetic:NO];
    }
}

- (BOOL)absoluteMousePayloadForViewPoint:(NSPoint)viewPoint
                           referenceSize:(NSSize)referenceSize
                           clampToBounds:(BOOL)clampToBounds
                                   hostX:(short *)hostX
                                   hostY:(short *)hostY
                          referenceWidth:(short *)referenceWidth
                         referenceHeight:(short *)referenceHeight {
    return HIDAbsoluteMousePositionForViewPoint(viewPoint,
                                                referenceSize,
                                                clampToBounds,
                                                hostX,
                                                hostY,
                                                referenceWidth,
                                                referenceHeight);
}


@end

@implementation HIDSupport (PrecisionTouchpad)

- (void)setUpPrecisionTouchpad {
    MLPrecisionTouchpad *touchpad = [[MLPrecisionTouchpad alloc] init];
    __weak HIDSupport *weakSelf = self;
    touchpad.dispatchHandler = ^(void (^work)(PML_INPUT_STREAM_CONTEXT ctx)) {
        HIDSupport *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(strongSelf);
        if (!HIDValidateInputContext(inputCtx, "precisionTouchpad")) {
            return;
        }
        HIDDispatchInput(strongSelf, inputCtx, ^{
            work(inputCtx);
        });
    };
    touchpad.featureFlagsProvider = ^uint32_t{
        HIDSupport *strongSelf = weakSelf;
        PML_INPUT_STREAM_CONTEXT inputCtx = strongSelf != nil ? (PML_INPUT_STREAM_CONTEXT)strongSelf.inputContext : NULL;
        if (inputCtx == NULL || inputCtx->connectionContext == NULL) {
            return 0;
        }
        return LiGetHostFeatureFlagsCtx(inputCtx->connectionContext);
    };
    self.precisionTouchpad = touchpad;
    [self refreshPrecisionTouchpadConfiguration];
}

- (void)refreshPrecisionTouchpadConfiguration {
    MLPrecisionTouchpadMode mode = MLPrecisionTouchpadModeOff;
    if (self.host.uuid != nil) {
        NSInteger stored = [SettingsClass hostPrecisionTouchpadModeFor:self.host.uuid];
        mode = (stored == MLPrecisionTouchpadModeBlock || stored == MLPrecisionTouchpadModeBoth)
            ? (MLPrecisionTouchpadMode)stored : MLPrecisionTouchpadModeOff;
    }
    self.precisionTouchpad.mode = mode;
}

- (void)handleTrackpadTouchesEvent:(NSEvent *)event inView:(NSView *)view {
    if (!self.shouldSendInputEvents) {
        [self.precisionTouchpad reset];
        return;
    }
    [self.precisionTouchpad handleTouchesEvent:event inView:view];
}

@end
