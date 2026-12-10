//
//  ControllerSupport.m
//  Moonlight
//
//  Created by Cameron Gutman on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "ControllerSupport.h"
#import "Controller.h"

#import "OnScreenControls.h"

#import "DataManager.h"
#import "HIDSupport.h"
#import "Ds5HapticsAudioRenderer.h"
#import "Ds5BluetoothAudioRenderer.h"
#import "MLDualSenseTouchpad.h"
#import "PadIdentity.h"
#include "../../modules/controller-feedback/ControllerFeedbackEnvelope.h"
#include "Limelight.h"
#include "Limelight-internal.h"
#include "ControllerShortcutAdapter.h"
#include "../../core/interaction/ds5-core/include/alkaidlab/ds5_core/ds5_core.h"
#import "DS5RawHIDBridge.h"
#import "DS5MotionMapping.h"
#import "DS5OutputMapping.h"
#include "DS5PadPresence.h"
#import "DS5ButtonMerge.h"
#import "DS5BluetoothPolicy.h"
#import "DS5RumbleScheduler.h"
#import "DS5IrPlayback.h"
#import "DS5PadTwin.h"

@import GameController;
@import AudioToolbox;
@import CoreHaptics;

#import <math.h>
#import <os/lock.h>

@interface ControllerSupport (DS5CoreRouting)
- (AlkDs5Core *)ds5CoreForPlayer:(NSUInteger)player;
- (AlkDs5Error)withDS5CoreForPlayer:(NSUInteger)player call:(AlkDs5Error (NS_NOESCAPE ^)(AlkDs5Core *core))call;
- (NSString *)rawHIDIdentityForPlayer:(NSUInteger)player;
- (void)writeDualSenseFeedback:(unsigned short)controllerNumber
                         flag0:(uint8_t)flag0 flag1:(uint8_t)flag1 flag2:(uint8_t)flag2
                        update:(void (^)(AlkDs5Feedback *feedback))update;
@end

// Foundation controller-arrival extension: unlike LI_CCAP_DS5_HAPTICS_PCM,
// this bit identifies a DualSense even when no physical audio endpoint exists.
// The host keeps older clients on the legacy PS fallback when this bit is absent.
static const uint16_t LI_CCAP_DUALSENSE_IDENTITY = 0x0400;

static inline PML_INPUT_STREAM_CONTEXT ControllerInputContext(ControllerSupport *support) {
    PML_INPUT_STREAM_CONTEXT ctx = (PML_INPUT_STREAM_CONTEXT)support.inputContext;
    if (ctx != NULL && ctx->connectionContext != NULL) {
        LiSetThreadConnectionContext(ctx->connectionContext);
    }
    return ctx;
}

// The make of a GameController pad: its profile class first (the class is what GameController itself knows), then the
// names it reports.
static pad_family ControllerPadFamily(GCController *controller) {
    if (controller == nil) return PAD_FAMILY_UNKNOWN;
    GCExtendedGamepad *extended = controller.extendedGamepad;
    if ([extended isKindOfClass:[GCDualSenseGamepad class]] || [extended isKindOfClass:[GCDualShockGamepad class]]) {
        return PAD_FAMILY_PLAYSTATION;
    }
    if ([extended isKindOfClass:[GCXboxGamepad class]]) return PAD_FAMILY_XBOX;
    return pad_family_from_names(controller.productCategory.UTF8String, controller.vendorName.UTF8String);
}

static short ApplyStickCalibration(short rawX, short rawY, CGFloat deadzone,
                                   CGFloat centerX, CGFloat centerY, CGFloat gain) {
    float x = (float)rawX / 32767.0f - (float)centerX;
    float y = (float)rawY / 32767.0f - (float)centerY;
    float magnitude = sqrtf(x * x + y * y);
    float threshold = fminf(0.30f, fmaxf(0.0f, (float)deadzone));
    if (magnitude <= threshold) {
        return 0;
    }

    // Radial deadzone preserves direction and remaps the remaining travel to
    // the full range, matching SDL's calibrated axis semantics.
    float remappedMagnitude = (magnitude - threshold) / (1.0f - threshold);
    remappedMagnitude = fminf(1.0f, fmaxf(0.0f, remappedMagnitude));
    if (magnitude > 0.0001f) {
        x = (x / magnitude) * remappedMagnitude;
        y = (y / magnitude) * remappedMagnitude;
    }
    float calibratedGain = fminf(2.0f, fmaxf(0.25f, (float)gain));
    x = fminf(1.0f, fmaxf(-1.0f, x * calibratedGain));
    y = fminf(1.0f, fmaxf(-1.0f, y * calibratedGain));
    return (short)lrintf(x * 32767.0f);
}

static short ApplyStickCalibrationY(short rawX, short rawY, CGFloat deadzone,
                                    CGFloat centerX, CGFloat centerY, CGFloat gain) {
    float x = (float)rawX / 32767.0f - (float)centerX;
    float y = (float)rawY / 32767.0f - (float)centerY;
    float magnitude = sqrtf(x * x + y * y);
    float threshold = fminf(0.30f, fmaxf(0.0f, (float)deadzone));
    if (magnitude <= threshold) {
        return 0;
    }
    float remappedMagnitude = (magnitude - threshold) / (1.0f - threshold);
    remappedMagnitude = fminf(1.0f, fmaxf(0.0f, remappedMagnitude));
    if (magnitude > 0.0001f) {
        y = (y / magnitude) * remappedMagnitude;
    }
    float calibratedGain = fminf(2.0f, fmaxf(0.25f, (float)gain));
    return (short)lrintf(fminf(1.0f, fmaxf(-1.0f, y * calibratedGain)) * 32767.0f);
}

typedef struct { float v[3]; } DS5Vec3;

static BOOL ControllerIsFeedbackTarget(ControllerSupport *support, unsigned short number) {
    return support.controllerFeedbackTarget < 0 || support.controllerFeedbackTarget == number;
}

static void ResetControllerTrackpadMouseState(Controller *controller) {
    controller.primaryTouchActive = NO;
    controller.secondaryTouchActive = NO;
    controller.lastPrimaryTouchX = 0.0f;
    controller.lastPrimaryTouchY = 0.0f;
    controller.lastSecondaryTouchX = 0.0f;
    controller.lastSecondaryTouchY = 0.0f;
    controller.trackpadMouseAccumulatedX = 0.0f;
    controller.trackpadMouseAccumulatedY = 0.0f;
    controller.trackpadScrollAccumulatedY = 0.0f;
    controller.trackpadScrollAccumulatedX = 0.0f;
    controller.trackpadMouseButton = 0;
    controller.trackpadGesture = (ControllerTrackpadGesture){0};
    controller.trackpadFlushPending = NO;
    controller.legacyTouchSnapshotPending = NO;
    controller.trackpadGestureGeneration++;
    controller.trackpadTouchBegan = 0;
    controller.trackpadTouchEnded = 0;
    controller.trackpadLastTapEnded = 0;
    controller.trackpadRepeatedTapCandidate = NO;
    controller.trackpadPhysicalClickConsumed = NO;
    controller.trackpadClickMovementSuppressedUntil = 0;
}

static void LogControllerMappingDiagnostics(Controller *controller,
                                            uint8_t controllerType,
                                            uint32_t supportedButtonFlags,
                                            uint16_t capabilities,
                                            ControllerSupport *support) {
    NSDictionary *mapping = @{
        @"schema": @"ds5-mapping-v1",
        @"player": @(controller.playerIndex),
        @"controllerType": @(controllerType),
        @"buttonFlags": @(supportedButtonFlags),
        @"capabilities": @(capabilities),
        @"buttons": @{
            @"south": @"A/Cross",
            @"east": @"B/Circle",
            @"west": @"X/Square",
            @"north": @"Y/Triangle",
            @"leftShoulder": @"L1",
            @"rightShoulder": @"R1",
            @"menu": @"Options",
            @"back": @"Create",
            @"guide": @"PS",
            @"touchpadButton": @"Touchpad"
        },
        @"dpad": @"8-way-hat",
        @"triggers": @{
            @"encoding": @"analog-uint8",
            @"digitalThreshold": @30
        },
        @"sticks": @{
            @"encoding": @"signed-int16",
            @"range": @[@(-32768), @32767]
        },
        @"touchpad": @{
            @"native": @"Foundation controller-touch",
            @"mouseMode": @"single-finger-relative-pointer-two-finger-high-res-scroll",
            @"secondaryClick": @"two-finger-touchpad-click"
        },
        @"settings": @{
            @"deadzone": @(support.gamepadDeadzone),
            @"hapticsMode": @(support.controllerHapticsMode),
            @"motionMode": @(support.controllerMotionMode),
            @"feedbackTarget": @(support.controllerFeedbackTarget),
            @"virtualType": @(support.controllerVirtualType),
            @"declaredGamepad": support.clientGamepad ?: @"",
            @"leftCalibration": @{
                @"centerX": @(support.controllerLeftCenterX),
                @"centerY": @(support.controllerLeftCenterY),
                @"gain": @(support.controllerLeftGain)
            },
            @"rightCalibration": @{
                @"centerX": @(support.controllerRightCenterX),
                @"centerY": @(support.controllerRightCenterY),
                @"gain": @(support.controllerRightGain)
            },
            @"outputPath": @"Foundation authored PCM; GameController RMS fallback; USB physical PCM backend capability-gated"
        }
    };
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:mapping options:0 error:&error];
    NSString *json = data != nil ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    Log(LOG_I, @"[controller-mapping] %@", json ?: [NSString stringWithFormat:@"{\"error\":\"%@\"}", error]);
}

static GCControllerTouchpad *PhysicalControllerTouchpadForSurface(GCController *controller,
                                                                  GCControllerDirectionPad *surface) {
    for (GCControllerTouchpad *touchpad in controller.physicalInputProfile.allTouchpads) {
        if (surface != nil && touchpad.touchSurface == surface) return touchpad;
    }
    return nil;
}

static BOOL ControllerTouchpadUsesMouse(ControllerSupport *support, Controller *controller) {
    return controller.isMouseMode || (controller.hasTouchpadModeOverride
        ? controller.touchpadMouseMode : !support.nativeTouchpadEnabled);
}

static uint32_t ControllerShortcutPhysicalButtons(GCExtendedGamepad *pad) {
    if (pad == nil) return 0;
    GCControllerButtonInput *touch = [pad isKindOfClass:GCDualSenseGamepad.class] ? [(GCDualSenseGamepad *)pad touchpadButton] :
        ([pad isKindOfClass:GCDualShockGamepad.class] ? [(GCDualShockGamepad *)pad touchpadButton] : nil);
    return (touch.pressed ? TOUCHPAD_FLAG : 0) |
        (pad.leftTrigger.value >= 30.0f / 255.0f ? CONTROLLER_SHORTCUT_LEFT_TRIGGER_MARKER : 0) |
        (pad.rightTrigger.value >= 30.0f / 255.0f ? CONTROLLER_SHORTCUT_RIGHT_TRIGGER_MARKER : 0) | (pad.buttonOptions.pressed ? BACK_FLAG : 0) | (pad.buttonMenu.pressed ? PLAY_FLAG : 0) |
        (pad.leftThumbstickButton.pressed ? LS_CLK_FLAG : 0) | (pad.rightThumbstickButton.pressed ? RS_CLK_FLAG : 0) |
        (pad.leftShoulder.pressed ? LB_FLAG : 0) | (pad.rightShoulder.pressed ? RB_FLAG : 0) |
        (pad.buttonA.pressed ? A_FLAG : 0) | (pad.buttonB.pressed ? B_FLAG : 0) |
        (pad.buttonX.pressed ? X_FLAG : 0) | (pad.buttonY.pressed ? Y_FLAG : 0) |
        (pad.dpad.up.pressed ? UP_FLAG : 0) | (pad.dpad.down.pressed ? DOWN_FLAG : 0) |
        (pad.dpad.left.pressed ? LEFT_FLAG : 0) | (pad.dpad.right.pressed ? RIGHT_FLAG : 0);
}

static void UpdateControllerTrackpadTap(ControllerSupport *support, Controller *controller,
                                        unsigned previousContacts, ControllerTrackpadGesture state) {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (previousContacts == 0 && state.contacts != 0) {
        controller.trackpadTouchBegan = now;
        controller.trackpadPhysicalClickConsumed = controller.trackpadMouseButton != 0;
        unsigned finger = state.contacts == 2 ? 1 : 0;
        float dx = state.x[finger] - controller.trackpadLastTapX;
        float dy = state.y[finger] - controller.trackpadLastTapY;
        controller.trackpadRepeatedTapCandidate = controller.trackpadLastTapEnded > 0 &&
            now - controller.trackpadLastTapEnded <= NSEvent.doubleClickInterval &&
            dx * dx + dy * dy <= 0.0025f;
    }
    if (previousContacts != 0 && state.contacts == 0) {
        controller.trackpadTouchEnded = now;
        BOOL tap = controller.trackpadTouchBegan > 0 &&
            now - controller.trackpadTouchBegan <= 0.35 &&
            state.maximumTravelSquared <= 0.000225f &&
            !state.scrollMotionStarted &&
            !controller.trackpadPhysicalClickConsumed;
        PML_INPUT_STREAM_CONTEXT input = ControllerInputContext(support);
        if (tap && support.shouldSendInputEvents && input != NULL) {
            int button = state.maximumContacts == 2 ? BUTTON_RIGHT : BUTTON_LEFT;
            LiSendMouseButtonEventCtx(input, BUTTON_ACTION_PRESS, button);
            LiSendMouseButtonEventCtx(input, BUTTON_ACTION_RELEASE, button);
            unsigned finger = previousContacts == 2 ? 1 : 0;
            controller.trackpadLastTapEnded = button == BUTTON_LEFT ? now : 0;
            controller.trackpadLastTapX = state.x[finger];
            controller.trackpadLastTapY = state.y[finger];
        } else {
            controller.trackpadLastTapEnded = 0;
        }
        controller.trackpadTouchBegan = 0;
        controller.trackpadRepeatedTapCandidate = NO;
    }
}

static void FlushControllerTrackpad(ControllerSupport *support, Controller *controller) {
    PML_INPUT_STREAM_CONTEXT ctx = ControllerInputContext(support);
    ControllerTrackpadGesture state = controller.trackpadGesture;
    ControllerTrackpadDelta delta = ControllerTrackpadConsume(&state);
    controller.trackpadGesture = state;
    if (ctx == NULL || !support.shouldSendInputEvents || !ControllerTouchpadUsesMouse(support, controller)) {
        controller.trackpadMouseAccumulatedX = controller.trackpadMouseAccumulatedY = 0;
        controller.trackpadScrollAccumulatedX = controller.trackpadScrollAccumulatedY = 0;
        return;
    }
    if (NSProcessInfo.processInfo.systemUptime < controller.trackpadClickMovementSuppressedUntil) return;
    if (!delta.scroll && controller.trackpadRepeatedTapCandidate &&
        state.maximumTravelSquared <= 0.000225f) return;
    if (delta.scroll) {
        float scale = 2400.0f * fminf(4.0f, fmaxf(0.1f, (float)support.gamepadTrackpadScrollSpeed));
        id preference = [[NSUserDefaults standardUserDefaults] objectForKey:@"com.apple.swipescrolldirection"];
        BOOL natural = preference == nil || [preference boolValue];
        BOOL inverted = natural != support.gamepadTrackpadReverseScroll;
        controller.trackpadScrollAccumulatedY += (inverted ? delta.dy : -delta.dy) * scale;
        controller.trackpadScrollAccumulatedX += (inverted ? -delta.dx : delta.dx) * scale;
        short horizontal = (short)controller.trackpadScrollAccumulatedX;
        short vertical = (short)controller.trackpadScrollAccumulatedY;
        if (horizontal) {
            LiSendHighResHScrollEventCtx(ctx, horizontal);
            controller.trackpadScrollAccumulatedX -= horizontal;
        }
        if (vertical) {
            LiSendHighResScrollEventCtx(ctx, vertical);
            controller.trackpadScrollAccumulatedY -= vertical;
        }
    } else {
        float scale = 1200.0f * fminf(4.0f, fmaxf(0.1f, (float)support.gamepadTrackpadPointerSensitivity));
        controller.trackpadMouseAccumulatedX += delta.dx * scale;
        controller.trackpadMouseAccumulatedY += delta.dy * scale;
        short dx = (short)controller.trackpadMouseAccumulatedX;
        short dy = (short)controller.trackpadMouseAccumulatedY;
        if (dx || dy) {
            LiSendMouseMoveEventCtx(ctx, dx, dy);
            controller.trackpadMouseAccumulatedX -= dx;
            controller.trackpadMouseAccumulatedY -= dy;
        }
    }
}

static BOOL SendControllerTouchWithContact(ControllerSupport *support, Controller *controller,
                                           uint32_t pointerId, BOOL active,
                                           float x, float y, BOOL hasContact) {
    if (controller != nil) {
        AlkDs5TouchObservation touch = {
            .struct_size = sizeof(touch), .abi = ALK_DS5_CORE_ABI_VERSION,
            .device_index = 0, .sequence = (uint64_t)controller.playerIndex + 1u,
            .contact_id = (uint8_t)(pointerId & 1u), .active = hasContact ? 1u : 0u,
            .x = (uint16_t)fminf(1919.0f, fmaxf(0.0f, x * 1920.0f)),
            .y = (uint16_t)fminf(1079.0f, fmaxf(0.0f, y * 1080.0f)), .pressure = 0};
        (void)[support withDS5CoreForPlayer:(NSUInteger)controller.playerIndex call:^AlkDs5Error(AlkDs5Core *core) { return alk_ds5_core_submit_touch(core, &touch); }];
    }
    if (controller != nil && [support.dualSenseTouchpad claimsTouchpad]) {
        // Windows precision touchpad: no controller touch events, no pointer or scroll output.
        if (support.shouldSendInputEvents) {
            [support.dualSenseTouchpad setContact:(pointerId & 1u) active:hasContact x:x y:y player:controller.playerIndex];
        }
        return hasContact;
    }
    PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(support);
    if (controller == nil || !support.shouldSendInputEvents || inputCtx == NULL) {
        return active;
    }

    // GameController reports DualSense touchpad axes as a normalized direction
    // pad. Sunshine expects normalized top-left origin coordinates.
    float normalizedX = fminf(1.0f, fmaxf(0.0f, (x + 1.0f) * 0.5f));
    float normalizedY = fminf(1.0f, fmaxf(0.0f, (1.0f - y) * 0.5f));

    // GameController exposes each DualSense contact as a direction pad. In
    // mouse mode, turn the contact position deltas into relative pointer or
    // high-resolution scroll events. Native controller-touch events remain
    // unchanged while controller mode is active.
    if (ControllerTouchpadUsesMouse(support, controller)) {
        ControllerTrackpadGesture state = controller.trackpadGesture;
        unsigned previousContacts = state.contacts;
        BOOL transitioned = ControllerTrackpadUpdate(&state, pointerId & 1u, hasContact, normalizedX, normalizedY);
        controller.trackpadGesture = state;
        UpdateControllerTrackpadTap(support, controller, previousContacts, state);
        if (transitioned) {
            controller.trackpadMouseAccumulatedX = controller.trackpadMouseAccumulatedY = 0;
            controller.trackpadScrollAccumulatedX = controller.trackpadScrollAccumulatedY = 0;
        }
        if (state.scrollGesture) {
            // GC delivers contacts separately on the main handler queue.
            // Consume their final centroid once per callback batch, avoiding
            // equal-and-opposite half-report scroll events.
            if (!controller.trackpadFlushPending) {
                controller.trackpadFlushPending = YES;
                NSUInteger generation = controller.trackpadGestureGeneration;
                __weak ControllerSupport *weakSupport = support;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (controller.trackpadGestureGeneration != generation) return;
                    controller.trackpadFlushPending = NO;
                    ControllerSupport *currentSupport = weakSupport;
                    if (currentSupport != nil) FlushControllerTrackpad(currentSupport, controller);
                });
            }
        } else {
            FlushControllerTrackpad(support, controller);
        }
        return hasContact;
    }
    if (hasContact) {
        if (pointerId & 1U) { controller.lastSecondaryTouchX = normalizedX; controller.lastSecondaryTouchY = normalizedY; }
        else { controller.lastPrimaryTouchX = normalizedX; controller.lastPrimaryTouchY = normalizedY; }
    }
    uint8_t eventType;
    if (hasContact && !active) {
        eventType = LI_TOUCH_EVENT_DOWN;
    } else if (hasContact && active) {
        eventType = LI_TOUCH_EVENT_MOVE;
    } else if (!hasContact && active) {
        eventType = LI_TOUCH_EVENT_UP;
    } else {
        return active;
    }

    int result = LiSendControllerTouchEventCtx(inputCtx, (uint8_t)controller.playerIndex, eventType,
                                  pointerId, normalizedX, normalizedY, hasContact ? 1.0f : 0.0f);
    if (eventType != LI_TOUCH_EVENT_MOVE)
        Log(LOG_I, @"[controller-touch] Host event player=%d contact=%u kind=%u result=%d", controller.playerIndex, pointerId, eventType, result);
    return hasContact;
}

static BOOL SendControllerTouch(ControllerSupport *support, Controller *controller,
                                uint32_t pointerId, BOOL active, float x, float y) {
    BOOL hasContact = fabsf(x) > 0.001f || fabsf(y) > 0.001f;
    return SendControllerTouchWithContact(support, controller, pointerId, active,
                                          x, y, hasContact);
}

static void QueueControllerTouchSnapshot(ControllerSupport *support, Controller *controller,
                                         GCControllerDirectionPad *primary,
                                         GCControllerDirectionPad *secondary) {
    if (controller.legacyTouchSnapshotPending) return;
    controller.legacyTouchSnapshotPending = YES;
    NSUInteger generation = controller.trackpadGestureGeneration;
    __weak ControllerSupport *weakSupport = support;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (controller.trackpadGestureGeneration != generation) return;
        controller.legacyTouchSnapshotPending = NO;
        ControllerSupport *current = weakSupport;
        if (current == nil) return;
        float x[2] = {primary.xAxis.value, secondary.xAxis.value};
        float y[2] = {primary.yAxis.value, secondary.yAxis.value};
        BOOL touching[2] = {fabsf(x[0]) > 0.001f || fabsf(y[0]) > 0.001f,
                            fabsf(x[1]) > 0.001f || fabsf(y[1]) > 0.001f};
        if ([current.dualSenseTouchpad claimsTouchpad]) {
            if (current.shouldSendInputEvents) {
                for (NSUInteger finger = 0; finger < 2; finger++) {
                    [current.dualSenseTouchpad setContact:finger active:touching[finger]
                                                        x:x[finger] y:y[finger] player:controller.playerIndex];
                }
            }
            return;
        }
        if (ControllerTouchpadUsesMouse(current, controller)) {
            // Axis handlers can fire between the X and Y resets on release.
            // Sample the complete profile after that batch, then update both
            // contacts before deriving any cursor or scroll displacement.
            ControllerTrackpadGesture state = controller.trackpadGesture;
            unsigned previousContacts = state.contacts;
            BOOL changed = NO;
            for (unsigned i = 0; i < 2; i++) {
                changed |= ControllerTrackpadUpdate(&state, i, touching[i],
                    fminf(1, fmaxf(0, (x[i] + 1) * 0.5f)),
                    fminf(1, fmaxf(0, (1 - y[i]) * 0.5f)));
            }
            controller.trackpadGesture = state;
            controller.primaryTouchActive = touching[0];
            controller.secondaryTouchActive = touching[1];
            UpdateControllerTrackpadTap(current, controller, previousContacts, state);
            if (changed) {
                controller.trackpadMouseAccumulatedX = controller.trackpadMouseAccumulatedY = 0;
                controller.trackpadScrollAccumulatedX = controller.trackpadScrollAccumulatedY = 0;
            }
            FlushControllerTrackpad(current, controller);
        } else {
            controller.primaryTouchActive = SendControllerTouch(current, controller,
                controller.playerIndex * 2, controller.primaryTouchActive, x[0], y[0]);
            controller.secondaryTouchActive = SendControllerTouch(current, controller,
                controller.playerIndex * 2 + 1, controller.secondaryTouchActive, x[1], y[1]);
        }
    });
}

static void RegisterPhysicalTouchpad(ControllerSupport *support, Controller *controller,
                                     GCControllerTouchpad *touchpad, BOOL secondary) {
    touchpad.reportsAbsoluteTouchSurfaceValues = YES;
    GCControllerTouchpadHandler down = ^(GCControllerTouchpad *pad, float x, float y, float button, BOOL pressed) {
        (void)pad; (void)button; (void)pressed;
        BOOL active = secondary ? controller.secondaryTouchActive : controller.primaryTouchActive;
        BOOL current = SendControllerTouchWithContact(support, controller, controller.playerIndex * 2 + (secondary ? 1 : 0), active, x, y, YES);
        if (secondary) controller.secondaryTouchActive = current; else controller.primaryTouchActive = current;
    };
    touchpad.touchDown = down;
    touchpad.touchMoved = down;
    touchpad.touchUp = ^(GCControllerTouchpad *pad, float x, float y, float button, BOOL pressed) {
        (void)pad; (void)button; (void)pressed;
        BOOL active = secondary ? controller.secondaryTouchActive : controller.primaryTouchActive;
        BOOL current = SendControllerTouchWithContact(support, controller, controller.playerIndex * 2 + (secondary ? 1 : 0), active, x, y, NO);
        if (secondary) controller.secondaryTouchActive = current; else controller.primaryTouchActive = current;
    };
}

enum ButtonDebouncerState {
    BDS_none,
    BDS_initialPress,
    BDS_down,
    BDS_replicatedPress,
    BDS_chord
};

@interface ButtonDebouncer : NSObject
@property (nonatomic) unsigned int button;
@property (nonatomic, strong) GCControllerButtonInput *input;
@property (nonatomic, strong) ControllerSupport *support;
@property (nonatomic) unsigned int chordButton;

@property (nonatomic, weak) ButtonDebouncer *other;

@property (nonatomic) enum ButtonDebouncerState state;
@property (nonatomic, strong) NSDate *buttonDownTime;
@property (nonatomic, strong) NSTimer *buttonDebounceTimer;
@property (nonatomic, strong) NSTimer *replicatedButtonTimeTimer;

@end

@implementation ButtonDebouncer

- (instancetype)initWithButton:(unsigned int)button input:(GCControllerButtonInput *)input controllerSupport:(ControllerSupport *)support chordButton:(unsigned int)chordButton {
    self = [super init];
    if (self) {
        self.button = button;
        self.input = input;
        self.support = support;
        self.chordButton = chordButton;
    }
    return self;
}

- (void)handlePress:(Controller *)controller pressedButtons:(int)pressedButtons {
    if (controller.lastButtonFlags & self.button) {
        if (self.state == BDS_none) {

            // If we are 2nd button and 1st button is in initialPress state, then:
            //   turn on chord button
            //   put 1st and 2nd buttons into special chord state
            if (self.other.state == BDS_initialPress) {

                [self transitionToChordState];
                [self.other transitionToChordState];

                [self updateLastButtonFlagsForChordState:controller];
            } else {

                self.state = BDS_initialPress;
                self.buttonDownTime = [[NSDate alloc] init];
                controller.lastButtonFlags &= ~self.button;

                [self.buttonDebounceTimer invalidate];
                self.buttonDebounceTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:NO block:^(NSTimer * _Nonnull timer) {
                    [self initialPressTimeout:controller];
                }];
            }
        } else if (self.state == BDS_initialPress) {
            controller.lastButtonFlags &= ~self.button;
        } else if (self.state == BDS_chord) {
            [self updateLastButtonFlagsForChordState:controller];
        }
    }
}

- (void)handleRelease:(Controller *)controller releasedButtons:(int)releasedButtons {
    if (releasedButtons & self.button) {

        if (self.state == BDS_down && !self.input.pressed) {
            self.state = BDS_none;

        } else if (self.state == BDS_initialPress && !self.input.pressed) {

            controller.lastButtonFlags |= self.button;
            [self.support updateFinished:controller];

            self.state = BDS_replicatedPress;

            NSTimeInterval pressDuration = -[self.buttonDownTime timeIntervalSinceNow];

            [self.buttonDebounceTimer invalidate];
            [self.replicatedButtonTimeTimer invalidate];
            self.replicatedButtonTimeTimer = [NSTimer scheduledTimerWithTimeInterval:pressDuration repeats:NO block:^(NSTimer * _Nonnull timer) {

                controller.lastButtonFlags &= ~self.button;
                [self.support updateFinished:controller];

                self.state = BDS_none;
            }];

        } else if (self.state == BDS_chord && !self.input.pressed) {
            if (self.other.state == BDS_chord && !self.other.input.pressed) {

                controller.lastButtonFlags &= ~self.chordButton;

                [self transitionToNoneState];
                [self.other transitionToNoneState];
            } else if (self.other.state == BDS_chord && self.other.input.pressed) {

                [self updateLastButtonFlagsForChordState:controller];
            }
        }
    }
}

- (void)initialPressTimeout:(Controller *)controller {
    if (self.state == BDS_initialPress) {
        if (self.input.pressed) {
            self.state = BDS_down;
            controller.lastButtonFlags |= self.button;
            [self.support updateFinished:controller];
        }
    }
}

- (void)transitionToChordState {
    self.state = BDS_chord;
}

- (void)transitionToNoneState {
    self.state = BDS_none;
}

- (void)updateLastButtonFlagsForChordState:(Controller *)controller {
    controller.lastButtonFlags |= self.chordButton;

    controller.lastButtonFlags &= ~self.button;
    controller.lastButtonFlags &= ~self.other.button;
}

@end

#if TARGET_OS_IPHONE
static const double MOUSE_SPEED_DIVISOR = 2.5;
#endif

@implementation ControllerSupport {
    id _controllerConnectObserver;
    id _controllerDisconnectObserver;
#if TARGET_OS_IPHONE
    id _mouseConnectObserver;
    id _mouseDisconnectObserver;
    id _keyboardConnectObserver;
    id _keyboardDisconnectObserver;
#endif

    NSLock *_controllerStreamLock;
    NSMutableDictionary *_controllers;
    id<InputPresenceDelegate> _presenceDelegate;

#if TARGET_OS_IPHONE
    float accumulatedDeltaX;
    float accumulatedDeltaY;
    float accumulatedScrollY;
#endif

    OnScreenControls *_osc;

    // This controller object is shared between on-screen controls
    // and player 0
    Controller *_player0osc;

#define EMULATING_SELECT     0x1
#define EMULATING_SPECIAL    0x2

    bool _oscEnabled;
    char _controllerNumbers;
    bool _multiController;
    BOOL _gamepadMouseModeEnabled;
    BOOL _gamepadMouseModeLongPressMenuEnabled;
    bool _isMouseModeActive;
    NSDate *_startPressTime;
    float _accumulatedMouseX;
    float _accumulatedMouseY;
    NSTimer *_mouseTimer;

    NSMutableDictionary<NSNumber * /* key flag */, NSMutableDictionary<NSNumber * /* player index */, ButtonDebouncer *> *> *_debouncers;
    Ds5HapticsAudioRenderer *_ds5HapticsAudioRenderer;
    Ds5BluetoothAudioRenderer *_ds5BluetoothAudioRenderer;
    DS5RawHIDBridge *_rawHID;
    NSString *_rawHIDIdentity[16];
    // Raw devices that are the Bluetooth twin of a USB device of the same pad: no player, no input (DS5PadTwin.h).
    NSMutableDictionary<NSString *, NSNumber *> *_rawTwinIgnored;
    // The pad address each raw device reported in feature 0x09 (twelve hex digits); two devices with one address are one pad.
    NSMutableDictionary<NSString *, NSString *> *_rawAddressKey;
    os_unfair_lock _ds5CoreLock;
    CFAbsoluteTime _diagRawChangedAt;
    CFAbsoluteTime _diagLastLog;
    uint64_t _diagRawButtons;
    uint8_t _diagRawSticks[4];
    double _diagLagSum;
    double _diagLagMax;
    uint32_t _diagLagCount;
    double _diagRawGyroPeak;
    double _diagGCGyroPeak;
    uint8_t _diagRawBatterySteps;
    uint8_t _diagRawCharging;
    uint8_t _diagGCBatteryPercent;
    AlkDs5Feedback _lastDS5Feedback[16];
    BOOL _hasDS5Feedback[16];
    NSObject *_hapticsMailboxLock;
    BOOL _hapticsDrainScheduled;
    // Analysed haptics (IR v2): every frame of the stream in order, played with no tick lost (DS5IrPlayback.h).
    // Guarded by _hapticsMailboxLock.
    DS5IrPlayback _irPlayback[16];
    double _irWakeAt[16];
    CFAbsoluteTime _irStatsLast;
    // Every host rumble value waits here in order (a ring per player), so a pulse is never merged into its stop.
    struct { unsigned short low, high; BOOL direct; } _rumbleEvents[16][32];
    unsigned _rumbleEventCount[16];
    BOOL _rumbleDrainScheduled;
    DS5RumbleScheduler _rumbleSched[16];
    unsigned _rumbleTimerGeneration[16];
    unsigned _rumbleDropped, _rumbleWindowReceived;
    CFAbsoluteTime _rumbleLastLog;
    id _touchpadSettingsObserver;
    id _dualSensePrecisionObserver;
    MLDualSenseTouchpad *_dualSenseTouchpad;
    NSTimer *_controllerMaintenanceTimer;
    NSTimer *_controllerScanTimer;
    BOOL _dualSenseOnly;
    // Non-DualSense pads GameController took because the HID driver did not (#139), and how many scans each has waited.
    NSHashTable<GCController *> *_hidFallbackPads;
    NSMapTable<GCController *, NSNumber *> *_unclaimedScans;
    NSMapTable<GCController *, NSNumber *> *_firstListedAt;
    NSHashTable<GCController *> *_hidSilenceWarned;
    NSUInteger _lastScanSignature;
    CFAbsoluteTime _lastScanLog;
    NSUInteger _maintenanceTicks;
    AlkDs5Core *_ds5Core[16];
    uint64_t _ds5Sequence[16];
    // Motion: rates the host asked for, the raw source's pacing, and the per-second sample counts the
    // automatic source choice and the [ds5-diag] line use. Guarded by _ds5CoreLock.
    DS5ImuCalibration _imuCalibration[16];
    unsigned short _motionGyroRate[16];
    unsigned short _motionAccelRate[16];
    double _rawLastGyroSent[16];
    double _rawLastAccelSent[16];
    double _motionWindowStart;
    unsigned _rawImuWindow, _gcMotionWindow, _gyroSentWindow;
    unsigned _rawImuRate, _gcMotionRate, _gyroSentRate;
    DS5MotionSource _motionSourceEffective;
    // The [ds5-motion] line: the strongest raw sample of the last second beside what was sent, and the latest
    // GameController sample with its mapping. Raw fields are guarded by _ds5CoreLock; the GC ones are written
    // from the motion handler and only read for this log.
    double _motionLogLast;
    double _motionLogIdleLast;
    double _mlRawPeak;
    int16_t _mlRawGyro[3], _mlRawAccel[3];
    float _mlWireGyro[3], _mlWireAccel[3], _mlCalGyro[3];
    double _mlGCRot[3], _mlGCAcc[3];
    float _mlGCProto[3];
    BOOL _mlGCValid;
    // Headset and microphone facts last sent to the host (0x5516).
    struct { BOOL valid; uint8_t headset, microphone, muted; CFAbsoluteTime sentAt; } _sentJack[16];
    // Who writes the player LEDs: 0 nobody yet, 1 GameController (playerIndex), 2 raw output report.
    int _playerLEDWriter[16];
    // The pattern a game asked for, so a later empty message does not clear it and a reconnect restores it.
    BOOL _gameLEDSet[16];
    uint8_t _gameLEDMask[16];
    NSInteger _originalGCPlayerIndex[16];
    BOOL _hasOriginalGCPlayerIndex[16];
    NSMutableDictionary<NSString *, NSNumber *> *_lastPlayerForKey;
    BOOL _loggedMissingRawIdentity;
    BOOL _rawMute[16];
    uint8_t _gameMuteLED[16];  // the mute LED value the game last asked for; 0 until it asks
    id _originalLightColor[16];  // GCColor, kept as id so the ivar needs no availability guard
    BOOL _loggedBluetoothAudioSkipped;
    // Pad audio (the "pad-audio" extension, offered with ds5PadAudioOffer): a four-channel frame was seen for
    // this pad, the pad's audio bytes were written, and whether the real pad reports a headset (-1 unknown).
    BOOL _padAudioSeen[16];
    BOOL _padAudioConfigured[16];
    int _padHeadset[16];
    BOOL _padAudioSelfTestRan;
    BOOL _padAudioSelfTestFlag, _padAudioSelfTestFlagRead;
    BOOL _padSpeakerStream;  // this stream plays the host's speaker pair on a pad (decided at stream start)
    BOOL _loggedIrUnavailable;

}

@synthesize shouldSendInputEvents = _shouldSendInputEvents;
@synthesize dualSenseTouchpad = _dualSenseTouchpad;

- (AlkDs5Core *)ds5CoreForPlayer:(NSUInteger)player {
    if (player >= 16) return NULL;
    if (_ds5Core[player] == NULL) {
        AlkDs5BackendEvidence evidence = {
            .struct_size = sizeof(evidence), .abi = ALK_DS5_CORE_ABI_VERSION,
            .proven_capabilities = ALK_DS5_CAP_AUDIO_PCM | ALK_DS5_CAP_AUDIO_RENDER,
            .audio = {sizeof(AlkDs5AudioFacts), ALK_DS5_CORE_ABI_VERSION, 48000u, 16u, 4u,
                      {1u, 2u, 3u, 4u}, 2400u, 1u, 1u, 0u}};
        AlkDs5Profile profile = {
            .struct_size = sizeof(profile), .abi = ALK_DS5_CORE_ABI_VERSION,
            .vendor_id = 0x054c, .product_id = 0x0ce6,
            .transport = ALK_DS5_TRANSPORT_USB, .max_devices = 1,
            .product_string = "DualSense", .manufacturer = "Sony",
            .backend_evidence = &evidence};
        if (alk_ds5_core_create(&profile, &_ds5Core[player]) != ALK_DS5_OK) return NULL;
        AlkDs5Event event = {.struct_size = sizeof(event), .abi = ALK_DS5_CORE_ABI_VERSION};
        if (alk_ds5_core_arrive(_ds5Core[player], 0, &event) != ALK_DS5_OK) {
            alk_ds5_core_destroy(_ds5Core[player]);
            _ds5Core[player] = NULL;
            return NULL;
        }
        _ds5Sequence[player] = event.sequence;
        (void)alk_ds5_core_begin_session(_ds5Core[player], 1u);
    }
    return _ds5Core[player];
}

// The core is not thread safe: raw HID input arrives on the HID queue, feedback on the
// main queue, IR and PCM on the control thread. Nothing on this client reads core events,
// so they are discarded here to keep the bounded queue from rejecting later submissions.
- (AlkDs5Error)withDS5CoreForPlayer:(NSUInteger)player call:(AlkDs5Error (NS_NOESCAPE ^)(AlkDs5Core *core))call {
    AlkDs5Error result = ALK_DS5_ERROR_NOT_FOUND;
    os_unfair_lock_lock(&_ds5CoreLock);
    AlkDs5Core *core = [self ds5CoreForPlayer:player];
    if (core != NULL) {
        result = call(core);
        AlkDs5Event discarded = {.struct_size = sizeof(discarded), .abi = ALK_DS5_CORE_ABI_VERSION};
        while (alk_ds5_core_poll_event(core, &discarded) == ALK_DS5_OK) {}
    }
    os_unfair_lock_unlock(&_ds5CoreLock);
    return result;
}

// TEMPORARY, for test builds: remove the [ds5-diag] lines (this function, noteDS5InputSent,
// noteDS5GCGyroPeak and the _diag* state) once the DualSense options are settled.
// Test-build measurement: how long a raw report's change takes to reach the send path, and
// the gyro scale GameController delivers against the report's nominal 1024 counts per deg/s.
- (void)flushDS5DiagLockedAt:(CFAbsoluteTime)now {
    if (now - _diagLastLog < 1.0) {
        os_unfair_lock_unlock(&_ds5CoreLock);
        return;
    }
    const BOOL inputActive = _diagLagCount != 0 || _diagRawGyroPeak >= 5.0 || _diagGCGyroPeak >= 5.0 ||
                             _rawImuRate != 0 || _gcMotionRate != 0;
    double avg = _diagLagCount != 0 ? _diagLagSum / _diagLagCount : 0.0, max = _diagLagMax;
    uint32_t count = _diagLagCount;
    double rawPeak = _diagRawGyroPeak, gcPeak = _diagGCGyroPeak;
    uint8_t steps = _diagRawBatterySteps, charging = _diagRawCharging, percent = _diagGCBatteryPercent;
    unsigned rawRate = _rawImuRate, gcRate = _gcMotionRate, sentRate = _gyroSentRate;
    unsigned hostGyro = _motionGyroRate[0], hostAccel = _motionAccelRate[0];
    int source = (int)_motionSourceEffective;
    DS5RawHIDBridge *bridge = _rawHID;
    NSString *transportIdentity = _rawHIDIdentity[0];
    _diagLagSum = _diagLagMax = _diagRawGyroPeak = _diagGCGyroPeak = 0.0;
    _diagLagCount = 0;
    _diagLastLog = now;
    os_unfair_lock_unlock(&_ds5CoreLock);
    // The output counters of the same second, so one log shows the input and the output rates side by side.
    const DS5OutputStats out = bridge != nil ? [bridge takeOutputStats] : (DS5OutputStats){0};
    const BOOL outputActive = out.requested != 0 || out.written != 0 || out.failed != 0;
    if (!inputActive && !outputActive) return;
    Log(LOG_I, @"[ds5-diag] rawToSend avgMs=%.1f maxMs=%.1f n=%u gyroPeakDegS raw=%.0f gc=%.0f battery raw=%u/10 charging=%u gc=%u%% out req=%u wr=%u merged=%u same=%u fail=%u pulsesWritten=%u kept=%u dropped=%u maxWriteMs=%.1f",
        avg * 1000.0, max * 1000.0, count, rawPeak, gcPeak, steps, charging, percent,
        out.requested, out.written, out.merged, out.identical, out.failed, out.pulses, out.kept, out.dropped, out.maxWriteMs);
    if (rawRate != 0 || gcRate != 0 || sentRate != 0) {
        Log(LOG_I, @"[ds5-diag] motion rawImu/s=%u gcMotion/s=%u gyroSent/s=%u source=%@ transport=%@ hostAsks gyro=%uHz accel=%uHz",
            rawRate, gcRate, sentRate, source == DS5_MOTION_SOURCE_RAW ? @"raw" : @"gamecontroller",
            [bridge transportNameForIdentity:transportIdentity], hostGyro, hostAccel);
    }
}

- (void)noteDS5InputSent {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    os_unfair_lock_lock(&_ds5CoreLock);
    if (_diagRawChangedAt != 0) {
        double lag = now - _diagRawChangedAt;
        _diagRawChangedAt = 0;
        if (lag >= 0 && lag < 2.0) {
            _diagLagSum += lag;
            _diagLagMax = MAX(_diagLagMax, lag);
            _diagLagCount++;
        }
    }
    [self flushDS5DiagLockedAt:now];
}

- (void)noteDS5GCGyroPeak:(double)degreesPerSecond {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    os_unfair_lock_lock(&_ds5CoreLock);
    _diagGCGyroPeak = MAX(_diagGCGyroPeak, degreesPerSecond);
    [self flushDS5DiagLockedAt:now];
}

// The pad address of a raw device: from its feature 0x09 when that was read, else from a serial that is an address.
- (NSString *)padKeyForIdentity:(NSString *)identity {
    if (identity.length == 0) return nil;
    os_unfair_lock_lock(&_ds5CoreLock);
    NSString *known = _rawAddressKey[identity];
    os_unfair_lock_unlock(&_ds5CoreLock);
    if (known != nil) return known;
    char key[13];
    return ds5_serial_key(identity.UTF8String, key) ? [NSString stringWithUTF8String:key] : nil;
}

// Feature 0x09 of a raw device arrived with the pad's address: when another device of the same address is already a raw pad,
// only one of them stays, the USB one (in the lower player number of the two).
- (void)noteRawPadAddress:(NSString *)key forIdentity:(NSString *)identity {
    NSString *snapshot[16] = {nil};
    os_unfair_lock_lock(&_ds5CoreLock);
    if (_rawAddressKey == nil) _rawAddressKey = [NSMutableDictionary dictionary];
    _rawAddressKey[identity] = key;
    for (NSUInteger index = 0; index < 16; index++) snapshot[index] = _rawHIDIdentity[index];
    os_unfair_lock_unlock(&_ds5CoreLock);
    NSUInteger mine = NSNotFound, other = NSNotFound;
    for (NSUInteger index = 0; index < 16; index++) {
        if (snapshot[index] == nil) continue;
        if ([snapshot[index] isEqualToString:identity]) { mine = index; continue; }
        NSString *otherKey = [self padKeyForIdentity:snapshot[index]];
        if ([otherKey isEqualToString:key] && other == NSNotFound) other = index;
    }
    if (mine == NSNotFound || other == NSNotFound) return;
    const BOOL mineUSB = [_rawHID isUSBDeviceForIdentity:identity];
    const BOOL otherUSB = [_rawHID isUSBDeviceForIdentity:snapshot[other]];
    const BOOL keepMine = mineUSB && !otherUSB;                 // the USB device wins; ties keep the older one
    NSString *keeper = keepMine ? identity : snapshot[other];
    NSString *loser = keepMine ? snapshot[other] : identity;
    const NSUInteger keeperSlot = keepMine ? mine : other, loserSlot = keepMine ? other : mine;
    const NSUInteger lowSlot = MIN(keeperSlot, loserSlot), highSlot = MAX(keeperSlot, loserSlot);
    const double now = [NSProcessInfo processInfo].systemUptime;
    os_unfair_lock_lock(&_ds5CoreLock);
    if ([_rawHIDIdentity[mine] isEqualToString:identity] && [_rawHIDIdentity[other] isEqualToString:snapshot[other]]) {
        if (_rawTwinIgnored == nil) _rawTwinIgnored = [NSMutableDictionary dictionary];
        _rawTwinIgnored[loser] = @(now);
        _rawHIDIdentity[lowSlot] = [keeper copy];
        _rawHIDIdentity[highSlot] = nil;
    }
    os_unfair_lock_unlock(&_ds5CoreLock);
    Log(LOG_I, @"[ds5-hid] the raw devices %@ (%@) and %@ (%@) are one pad (address %@): %@ is kept as player %lu, the other is ignored",
        identity, mineUSB ? @"USB" : @"not USB", snapshot[other], otherUSB ? @"USB" : @"not USB", key, keeper, (unsigned long)lowSlot);
}

- (NSUInteger)rawHIDPlayerForIdentity:(NSString *)identity {
    NSUInteger player = NSNotFound;
    NSString *assigned[16] = {nil};
    BOOL ignoredRecently = NO;
    const double now = [NSProcessInfo processInfo].systemUptime;
    os_unfair_lock_lock(&_ds5CoreLock);
    for (NSUInteger index = 0; index < 16; index++) {
        assigned[index] = _rawHIDIdentity[index];
        if ([_rawHIDIdentity[index] isEqualToString:identity]) player = index;
    }
    if (player == NSNotFound) {
        NSNumber *checked = _rawTwinIgnored[identity];
        ignoredRecently = checked != nil && now - checked.doubleValue < 1.0;
    }
    os_unfair_lock_unlock(&_ds5CoreLock);
    if (player != NSNotFound) return player;
    if (ignoredRecently) return NSNotFound;

    // Is this the other transport of a pad that already has a raw device?
    NSString *key = [self padKeyForIdentity:identity];
    NSUInteger twin = NSNotFound;
    if (key != nil) {
        for (NSUInteger index = 0; index < 16; index++) {
            if (assigned[index] != nil && ![assigned[index] isEqualToString:identity] && [[self padKeyForIdentity:assigned[index]] isEqualToString:key]) { twin = index; break; }
        }
    }
    DS5TwinDecision decision = DS5_TWIN_NONE;
    if (twin != NSNotFound) {
        decision = ds5_twin_decide(true, [_rawHID hasDeviceForIdentity:assigned[twin]],
                                   [_rawHID isUSBDeviceForIdentity:identity], [_rawHID isUSBDeviceForIdentity:assigned[twin]]);
    }
    os_unfair_lock_lock(&_ds5CoreLock);
    if (_rawTwinIgnored == nil) _rawTwinIgnored = [NSMutableDictionary dictionary];
    if (decision == DS5_TWIN_IGNORE_NEW) {
        const BOOL first = _rawTwinIgnored[identity] == nil;
        _rawTwinIgnored[identity] = @(now);
        os_unfair_lock_unlock(&_ds5CoreLock);
        if (first) Log(LOG_I, @"[ds5-hid] %@ is the other transport of the pad already served as player %lu (same address %@): its reports are ignored",
                       identity, (unsigned long)twin, key);
        return NSNotFound;
    }
    if (decision == DS5_TWIN_REPLACE_OLD && [_rawHIDIdentity[twin] isEqualToString:assigned[twin]]) {
        _rawTwinIgnored[assigned[twin]] = @(now);
        _rawHIDIdentity[twin] = [identity copy];
        [_rawTwinIgnored removeObjectForKey:identity];
        player = twin;
        os_unfair_lock_unlock(&_ds5CoreLock);
        Log(LOG_I, @"[ds5-hid] %@ (USB) takes the place of its Bluetooth twin %@ as player %lu (same address %@)",
            identity, assigned[twin], (unsigned long)twin, key);
        return player;
    }
    [_rawTwinIgnored removeObjectForKey:identity];
    for (NSUInteger index = 0; index < 16; index++) {
        if ([_rawHIDIdentity[index] isEqualToString:identity]) { player = index; break; }
    }
    if (player == NSNotFound) {
        for (NSUInteger index = 0; index < 16; index++) {
            if (_rawHIDIdentity[index] == nil) { _rawHIDIdentity[index] = [identity copy]; player = index; break; }
        }
    }
    os_unfair_lock_unlock(&_ds5CoreLock);
    return player;
}

- (NSString *)rawHIDIdentityForPlayer:(NSUInteger)player {
    if (player >= 16) return nil;
    os_unfair_lock_lock(&_ds5CoreLock);
    NSString *identity = _rawHIDIdentity[player];
    os_unfair_lock_unlock(&_ds5CoreLock);
    return identity;
}

// Closes the one-second sample window and chooses the motion source for the next one. Called with
// _ds5CoreLock held, from whichever source delivers a sample first.
- (void)rollMotionWindowLockedAt:(double)now {
    if (_motionWindowStart == 0.0) {
        _motionWindowStart = now;
        return;
    }
    if (now - _motionWindowStart < 1.0) return;
    _rawImuRate = _rawImuWindow;
    _gcMotionRate = _gcMotionWindow;
    _gyroSentRate = _gyroSentWindow;
    _rawImuWindow = _gcMotionWindow = _gyroSentWindow = 0;
    _motionWindowStart = now;
    NSUInteger rawDevices = 0;
    for (NSUInteger index = 0; index < 16; index++) {
        if (_rawHIDIdentity[index] != nil) rawDevices++;
    }
    // The raw report is tied to a player only by arrival order, so it is used for one controller only.
    const unsigned minimum = 60;
    if (rawDevices != 1) {
        _motionSourceEffective = DS5_MOTION_SOURCE_GAMECONTROLLER;
    } else if (self.controllerMotionSource == 1) {
        _motionSourceEffective = DS5_MOTION_SOURCE_GAMECONTROLLER;
    } else if (self.controllerMotionSource == 2) {
        _motionSourceEffective = _rawImuRate >= minimum ? DS5_MOTION_SOURCE_RAW : DS5_MOTION_SOURCE_GAMECONTROLLER;
    } else {
        _motionSourceEffective = ds5_motion_select_source(_motionSourceEffective, _rawImuRate, _gcMotionRate, minimum);
    }
}

// A GameController motion sample arrived. Returns whether it is the source that should be sent.
- (BOOL)noteGCMotionSampleShouldSend {
    const double now = [NSProcessInfo processInfo].systemUptime;
    os_unfair_lock_lock(&_ds5CoreLock);
    _gcMotionWindow++;
    [self rollMotionWindowLockedAt:now];
    BOOL send = _motionSourceEffective == DS5_MOTION_SOURCE_GAMECONTROLLER;
    os_unfair_lock_unlock(&_ds5CoreLock);
    return send;
}

- (void)noteGyroSent {
    os_unfair_lock_lock(&_ds5CoreLock);
    _gyroSentWindow++;
    os_unfair_lock_unlock(&_ds5CoreLock);
}

- (PML_CONTROL_STREAM_CONTEXT)ds5ControlContext {
    PML_INPUT_STREAM_CONTEXT input = ControllerInputContext(self);
    if (input == NULL || !LiInputContextIsInitialized(input) || input->connectionContext == NULL) return NULL;
    return &input->connectionContext->controlContext;
}

- (void)handleRawHIDInput:(NSString *)identity input:(const AlkDs5ExtendedInput *)input {
    if (input == NULL) return;
    NSUInteger player = [self rawHIDPlayerForIdentity:identity];
    if (player == NSNotFound) return;
    const double uptime = [NSProcessInfo processInfo].systemUptime;
    __block BOOL sendGyro = NO, sendAccel = NO, sendJack = NO, muteChanged = NO, muteNow = NO;
    __block DS5Vec3 gyroDps = {{0, 0, 0}}, accelMs2 = {{0, 0, 0}};
    __block NSString *motionLog = nil;
    __block uint8_t jackHeadset = 0, jackMicrophone = 0, jackMuted = 0;
    __block BOOL padAudioReconfigure = NO;
    (void)[self withDS5CoreForPlayer:player call:^AlkDs5Error(AlkDs5Core *core) {
        AlkDs5State state = input->state;
        const uint8_t sticks[4] = {state.left_x, state.left_y, state.right_x, state.right_y};
        BOOL changed = state.buttons != self->_diagRawButtons;
        for (int axis = 0; axis < 4; axis++) changed = changed || abs((int)sticks[axis] - (int)self->_diagRawSticks[axis]) >= 4;
        if (changed) {
            memcpy(self->_diagRawSticks, sticks, sizeof(sticks));
            self->_diagRawButtons = state.buttons;
            if (self->_diagRawChangedAt == 0) self->_diagRawChangedAt = CFAbsoluteTimeGetCurrent();
        }
        for (int axis = 0; axis < 3; axis++) {
            self->_diagRawGyroPeak = MAX(self->_diagRawGyroPeak,
                                         fabs((double)ds5_raw_gyro_dps(&self->_imuCalibration[player], axis, input->motion.gyro[axis])));
        }
        self->_diagRawBatterySteps = input->battery.level_steps;
        self->_diagRawCharging = input->battery.charging_state;
        state.struct_size = sizeof(state);
        state.abi = ALK_DS5_CORE_ABI_VERSION;
        state.device_index = 0;
        state.sequence = ++self->_ds5Sequence[player];
        AlkDs5Event event = {.struct_size = sizeof(event), .abi = ALK_DS5_CORE_ABI_VERSION};
        (void)alk_ds5_core_submit_state(core, &state, &event);
        for (NSUInteger index = 0; index < 2; index++) {
            AlkDs5TouchObservation touch = {
                .struct_size = sizeof(touch), .abi = ALK_DS5_CORE_ABI_VERSION,
                .device_index = 0, .sequence = state.sequence,
                .contact_id = input->touch[index].contact_id,
                .active = input->touch[index].active,
                .x = input->touch[index].x, .y = input->touch[index].y,
                .pressure = input->touch[index].pressure};
            (void)alk_ds5_core_submit_touch(core, &touch);
        }
        AlkDs5MotionObservation motion = {
            .struct_size = sizeof(motion), .abi = ALK_DS5_CORE_ABI_VERSION,
            .device_index = 0, .sequence = state.sequence,
            .gyro = {input->motion.gyro[0], input->motion.gyro[1], input->motion.gyro[2]},
            .accelerometer = {input->motion.accelerometer[0], input->motion.accelerometer[1], input->motion.accelerometer[2]},
            .sensor_timestamp = input->motion.sensor_timestamp};
        (void)alk_ds5_core_submit_motion(core, &motion);
        AlkDs5BatteryObservation battery = {
            .struct_size = sizeof(battery), .abi = ALK_DS5_CORE_ABI_VERSION,
            .device_index = 0, .sequence = state.sequence,
            .level_steps = input->battery.level_steps, .charging_state = input->battery.charging_state,
            .full = input->battery.full};
        (void)alk_ds5_core_submit_battery(core, &battery);
        AlkDs5JackObservation jack = {
            .struct_size = sizeof(jack), .abi = ALK_DS5_CORE_ABI_VERSION,
            .device_index = 0, .sequence = state.sequence,
            .headset_present = input->jack.headset_present,
            .microphone_present = input->jack.microphone_present,
            .microphone_muted = input->jack.microphone_muted};
        (void)alk_ds5_core_submit_jack(core, &jack);

        // The Mute button exists only in the raw report. A change is handed to the main queue below.
        muteNow = ds5_raw_mute_pressed(input->state.buttons);
        if (ds5_mute_changed(self->_rawMute[player], muteNow)) {
            self->_rawMute[player] = muteNow;
            muteChanged = YES;
        }

        // The headset the real pad reports decides the output path of pad audio; a change rewrites the pad's audio bytes.
        {
            const int headsetNow = input->jack.headset_present ? 1 : 0;
            const BOOL wanted = self->_padAudioSeen[player] || self->_padSpeakerStream || [self padAudioSelfTestWanted];
            if (self->_padHeadset[player] != headsetNow) {
                self->_padHeadset[player] = headsetNow;
                if (wanted) padAudioReconfigure = YES;
            } else if (wanted && !self->_padAudioConfigured[player]) {
                padAudioReconfigure = YES;
            }
            if (padAudioReconfigure) self->_padAudioConfigured[player] = YES;  // queued once, not once per report
        }

        // Raw sensor path: the sample is converted on the spot and sent after the lock is released.
        self->_rawImuWindow++;
        [self rollMotionWindowLockedAt:uptime];
        if (self->_motionSourceEffective == DS5_MOTION_SOURCE_RAW) {
            const DS5ImuCalibration *calibration = &self->_imuCalibration[player];
            if (ds5_motion_due(uptime, self->_rawLastGyroSent[player], self->_motionGyroRate[player])) {
                self->_rawLastGyroSent[player] = uptime;
                for (int axis = 0; axis < 3; axis++) gyroDps.v[axis] = ds5_raw_gyro_wire_dps(input->motion.gyro[axis]);
                sendGyro = YES;
                self->_gyroSentWindow++;
            }
            if (ds5_motion_due(uptime, self->_rawLastAccelSent[player], self->_motionAccelRate[player])) {
                self->_rawLastAccelSent[player] = uptime;
                for (int axis = 0; axis < 3; axis++) accelMs2.v[axis] = ds5_raw_accel_wire_ms2(input->motion.accelerometer[axis]);
                sendAccel = YES;
            }
        }

        // Low-rate log of the raw report next to what goes on the wire (once a second while the pad moves,
        // every five seconds at rest).
        {
            const double magnitude = sqrt((double)input->motion.gyro[0] * input->motion.gyro[0] +
                                          (double)input->motion.gyro[1] * input->motion.gyro[1] +
                                          (double)input->motion.gyro[2] * input->motion.gyro[2]);
            if (magnitude >= self->_mlRawPeak) {
                self->_mlRawPeak = magnitude;
                for (int axis = 0; axis < 3; axis++) {
                    self->_mlRawGyro[axis] = input->motion.gyro[axis];
                    self->_mlRawAccel[axis] = input->motion.accelerometer[axis];
                    self->_mlWireGyro[axis] = ds5_raw_gyro_wire_dps(input->motion.gyro[axis]);
                    self->_mlWireAccel[axis] = ds5_raw_accel_wire_ms2(input->motion.accelerometer[axis]);
                    self->_mlCalGyro[axis] = ds5_raw_gyro_dps(&self->_imuCalibration[player], axis, input->motion.gyro[axis]);
                }
            }
            const BOOL moving = self->_mlRawPeak >= 3.0 * DS5_WIRE_GYRO_COUNTS_PER_DPS;
            if (uptime - self->_motionLogLast >= 1.0 && (moving || uptime - self->_motionLogIdleLast >= 5.0)) {
                const float gain = (float)self.gyroSensitivity;
                motionLog = [NSString stringWithFormat:
                    @"[ds5-motion] source=%@ rates raw=%u gc=%u sent=%u | real report gyro counts %d %d %d accel counts %d %d %d"
                    @" | wire gyro deg/s %.2f %.2f %.2f x client gain %.2f -> host counts %ld %ld %ld (calibrated deg/s would be %.2f %.2f %.2f)"
                    @" | wire accel m/s2 %.2f %.2f %.2f"
                    @" | latest GameController rotation rad/s %.3f %.3f %.3f accel g %.3f %.3f %.3f -> wire deg/s %.2f %.2f %.2f",
                    self->_motionSourceEffective == DS5_MOTION_SOURCE_RAW ? @"raw" : @"gamecontroller",
                    self->_rawImuRate, self->_gcMotionRate, self->_gyroSentRate,
                    self->_mlRawGyro[0], self->_mlRawGyro[1], self->_mlRawGyro[2],
                    self->_mlRawAccel[0], self->_mlRawAccel[1], self->_mlRawAccel[2],
                    self->_mlWireGyro[0], self->_mlWireGyro[1], self->_mlWireGyro[2], gain,
                    lrintf(self->_mlWireGyro[0] * gain * 16.4f), lrintf(self->_mlWireGyro[1] * gain * 16.4f), lrintf(self->_mlWireGyro[2] * gain * 16.4f),
                    self->_mlCalGyro[0], self->_mlCalGyro[1], self->_mlCalGyro[2],
                    self->_mlWireAccel[0], self->_mlWireAccel[1], self->_mlWireAccel[2],
                    self->_mlGCRot[0], self->_mlGCRot[1], self->_mlGCRot[2], self->_mlGCAcc[0], self->_mlGCAcc[1], self->_mlGCAcc[2],
                    self->_mlGCProto[0], self->_mlGCProto[1], self->_mlGCProto[2]];
                self->_motionLogLast = uptime;
                if (!moving) self->_motionLogIdleLast = uptime;
                self->_mlRawPeak = 0.0;
            }
        }

        // Headset and microphone facts go to the host when they change, and again every few seconds so a
        // host that created the virtual controller later still learns them.
        if (self.ds5ReportHeadset) {
            const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            const BOOL stale = !self->_sentJack[player].valid || now - self->_sentJack[player].sentAt > 5.0;
            if (stale || self->_sentJack[player].headset != input->jack.headset_present ||
                self->_sentJack[player].microphone != input->jack.microphone_present ||
                self->_sentJack[player].muted != input->jack.microphone_muted) {
                sendJack = YES;
                jackHeadset = input->jack.headset_present;
                jackMicrophone = input->jack.microphone_present;
                jackMuted = input->jack.microphone_muted;
            }
        }
        return ALK_DS5_OK;
    }];

    if (motionLog != nil) Log(LOG_I, @"%@", motionLog);
    if (padAudioReconfigure) {
        __weak typeof(self) weakSelf = self;
        const NSUInteger audioPlayer = player;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf configurePadAudioForPlayer:audioPlayer]; });
    }
    if (muteChanged) {
        const BOOL pressed = muteNow;
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            ControllerSupport *strongSelf = weakSelf;
            Controller *controller = strongSelf != nil ? [strongSelf->_controllers objectForKey:@(player)] : nil;
            if (controller == nil) return;
            controller.rawMuteButton = pressed;
            [strongSelf updateFinished:controller];
            // The pad's firmware flips its own mute LED on the button. The LED follows the virtual device:
            // what the game last asked for, off when it never asked.
            if (pressed && strongSelf.ds5ApplyHostLights) [strongSelf assertMuteLEDForPlayer:(unsigned short)player];
        });
    }
    if (sendGyro || sendAccel) {
        PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
        if (inputCtx != NULL && self->_shouldSendInputEvents && LiInputContextIsInitialized(inputCtx)) {
            if (sendAccel) LiSendControllerMotionEventCtx(inputCtx, (uint8_t)player, LI_MOTION_TYPE_ACCEL,
                                                          accelMs2.v[0], accelMs2.v[1], accelMs2.v[2]);
            if (sendGyro) {
                const float gyroGain = (float)self.gyroSensitivity;
                LiSendControllerMotionEventCtx(inputCtx, (uint8_t)player, LI_MOTION_TYPE_GYRO,
                                               gyroDps.v[0] * gyroGain, gyroDps.v[1] * gyroGain, gyroDps.v[2] * gyroGain);
            }
        }
    }
    if (sendJack) {
        PML_CONTROL_STREAM_CONTEXT control = [self ds5ControlContext];
        // The library refuses (LI_ERR_UNSUPPORTED) until the host has declared input-status=1, so a host
        // that never did sees nothing and the next report asks again.
        if (control != NULL && LiSendDs5InputStatusCtx(control, (uint16_t)player,
                LI_DS5_IN_HEADSET | LI_DS5_IN_MICROPHONE | LI_DS5_IN_MIC_MUTED,
                jackHeadset, jackMicrophone, jackMuted) == 0) {
            os_unfair_lock_lock(&_ds5CoreLock);
            _sentJack[player].valid = YES;
            _sentJack[player].headset = jackHeadset;
            _sentJack[player].microphone = jackMicrophone;
            _sentJack[player].muted = jackMuted;
            _sentJack[player].sentAt = CFAbsoluteTimeGetCurrent();
            os_unfair_lock_unlock(&_ds5CoreLock);
            Log(LOG_I, @"[ds5-ext] input status sent player=%lu headset=%u microphone=%u muted=%u",
                (unsigned long)player, jackHeadset, jackMicrophone, jackMuted);
        }
    }
}

- (void)handleRawHIDFeature:(NSString *)identity reportID:(uint8_t)reportID
                     report:(const uint8_t *)report length:(size_t)length {
    // The bytes the real pad answers to a read-only GET_REPORT, once per attach. The virtual pad on the host
    // takes its default answers from these.
    {
        NSMutableString *dump = [NSMutableString stringWithCapacity:length * 2];
        for (size_t index = 0; index < length && index < 96; index++) [dump appendFormat:@"%02x", report[index]];
        Log(LOG_I, @"[ds5-feature] real pad report 0x%02x length %zu: %@", reportID, length, dump);
    }
    if (reportID == 0x09 && length >= 7) {
        char text[13];
        snprintf(text, sizeof text, "%02x%02x%02x%02x%02x%02x", report[1], report[2], report[3], report[4], report[5], report[6]);
        [self noteRawPadAddress:[NSString stringWithUTF8String:text] forIdentity:identity];
    }
    NSUInteger player = [self rawHIDPlayerForIdentity:identity];
    if (player == NSNotFound) return;
    if (reportID == ALK_DS5_FEATURE_CALIBRATION_ID) {
        DS5ImuCalibration calibration;
        const bool factory = ds5_imu_calibration_from_report(report, length, &calibration);
        os_unfair_lock_lock(&_ds5CoreLock);
        _imuCalibration[player] = calibration;
        os_unfair_lock_unlock(&_ds5CoreLock);
        Log(LOG_I, @"[ds5-ext] imu calibration player=%lu factory=%d gyroSensitivity=%.1f,%.1f,%.1f", (unsigned long)player,
            factory, calibration.sensitivity[0], calibration.sensitivity[1], calibration.sensitivity[2]);
    }
    (void)[self withDS5CoreForPlayer:player call:^AlkDs5Error(AlkDs5Core *core) {
        return alk_ds5_core_set_feature_report_for_device(core, 0, reportID, report, length);
    }];
}

- (void)setShouldSendInputEvents:(BOOL)enabled {
    BOOL wasEnabled = _shouldSendInputEvents;
    _shouldSendInputEvents = enabled;
    if (wasEnabled && !enabled) {
        [_dualSenseTouchpad releaseAll];
        for (Controller *controller in _controllers.allValues) {
            ControllerMenuGesture gesture = controller.menuGesture;
            ControllerMenuGestureInterrupt(&gesture, controller.gamepad.extendedGamepad.buttonMenu.pressed);
            controller.menuGesture = gesture;
        }
        PML_INPUT_STREAM_CONTEXT input = ControllerInputContext(self);
        if (input != NULL && LiInputContextIsInitialized(input)) {
            [_controllerStreamLock lock];
            for (Controller *controller in _controllers.allValues) {
                // A pad that is gone, or that the host never heard of, gets nothing: a neutral event would
                // create it on the host.
                if (!ds5_pad_may_send(controller.gamepad != nil, controller.controllerAnnounced)) continue;
                // The host holds the last rotation rate it was given. GameController stops reporting
                // while the app is not active, so without this a game keeps turning on its own.
                BOOL gyroRequested = NO;
                @synchronized (controller) {
                    gyroRequested = controller.gyroReportRateHz > 0;
                }
                if (gyroRequested) {
                    LiSendControllerMotionEventCtx(input, (uint8_t)(_multiController ? controller.playerIndex : 0),
                                                   LI_MOTION_TYPE_GYRO, 0.0f, 0.0f, 0.0f);
                }
                LiSendMultiControllerEventCtx(input, _multiController ? controller.playerIndex : 0,
                    _multiController ? (unsigned char)_controllerNumbers : 1, 0, 0, 0, 0, 0, 0, 0);
                if (controller.trackpadMouseButton != 0)
                    LiSendMouseButtonEventCtx(input, BUTTON_ACTION_RELEASE, controller.trackpadMouseButton);
                controller.hasSentGamepadState = NO;
                ResetControllerTrackpadMouseState(controller);
            }
            [_controllerStreamLock unlock];
            Log(LOG_I, @"[controller] Neutral input sent before pausing controller delivery");
        }
    } else if (!wasEnabled && enabled) {
        for (Controller *controller in _controllers.allValues) {
            controller.hasSentGamepadState = NO;
            [self updateFinished:controller];
        }
    }
}

+ (NSUInteger)connectedNonDualSensePadCount
{
    NSUInteger count = 0;
    if (@available(macOS 11.0, *)) {
        for (GCController *controller in GCController.controllers) {
            if (![self isSupportedGamepad:controller]) continue;  // a micro gamepad or a motion controller is no pad of the session
            if (![controller.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]]) count++;
        }
    }
    return count;
}

+ (BOOL)hasDualSenseController
{
    if (@available(macOS 11.0, *)) {
        for (GCController *controller in GCController.controllers) {
            if ([controller.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]]) {
                return YES;
            }
        }
    }
    return NO;
}

- (void)setGamepadMouseModeLongPressMenuEnabled:(BOOL)enabled {
    if (_gamepadMouseModeLongPressMenuEnabled == enabled) return;
    _gamepadMouseModeLongPressMenuEnabled = enabled;
    for (Controller *controller in [_controllers allValues]) {
        ControllerMenuGesture gesture = controller.menuGesture;
        ControllerMenuGestureInterrupt(&gesture, controller.gamepad.extendedGamepad.buttonMenu.pressed);
        controller.menuGesture = gesture;
    }
}

- (void)setGamepadMouseModeActive:(BOOL)active forController:(Controller *)controller {
    if (controller.isMouseMode == active) return;
    PML_INPUT_STREAM_CONTEXT input = ControllerInputContext(self);
    if (input) {
        if (controller.lastMouseModeButtonFlags & A_FLAG)
            LiSendMouseButtonEventCtx(input, BUTTON_ACTION_RELEASE, BUTTON_LEFT);
        if (controller.lastMouseModeButtonFlags & B_FLAG)
            LiSendMouseButtonEventCtx(input, BUTTON_ACTION_RELEASE, BUTTON_RIGHT);
    }
    controller.lastMouseModeButtonFlags = 0;
    controller.isMouseMode = active;
    _accumulatedMouseX = 0;
    _accumulatedMouseY = 0;
    GCExtendedGamepad *gamepad = controller.gamepad.extendedGamepad;
    // Restore only controls affected by mouse emulation. Calling the complete
    // input handler here would also feed a held Menu into its debouncer.
    @synchronized(controller) {
        controller.lastButtonFlags &= ~(A_FLAG | B_FLAG);
        if (!active && gamepad.buttonA.pressed) controller.lastButtonFlags |= A_FLAG;
        if (!active && gamepad.buttonB.pressed) controller.lastButtonFlags |= B_FLAG;
    }
    [self updateRightStick:controller
        x:active ? 0 : (short)(gamepad.rightThumbstick.xAxis.value * 0x7FFE)
        y:active ? 0 : (short)(gamepad.rightThumbstick.yAxis.value * 0x7FFE)];
    [self updateFinished:controller];
}

- (void)setGamepadMouseModeEnabled:(BOOL)enabled {
    if (_gamepadMouseModeEnabled == enabled) return;
    _gamepadMouseModeEnabled = enabled;
    for (Controller *controller in [_controllers allValues]) {
        if (![controller.gamepad.extendedGamepad isKindOfClass:GCDualSenseGamepad.class]) {
            ControllerMenuGesture gesture = controller.menuGesture;
            ControllerMenuGestureInterrupt(&gesture, controller.gamepad.extendedGamepad.buttonMenu.pressed);
            controller.menuGesture = gesture;
        }
        if (!enabled && controller.isMouseMode) {
            [self setGamepadMouseModeActive:NO forController:controller];
            if ([_presenceDelegate respondsToSelector:@selector(mouseModeToggled:)])
                [_presenceDelegate mouseModeToggled:NO];
        }
    }
}

// UPDATE_BUTTON_FLAG(controller, flag, pressed)
#define UPDATE_BUTTON_FLAG(controller, x, y) \
((y) ? [self setButtonFlag:controller flags:x] : [self clearButtonFlag:controller flags:x])

- (DS5BluetoothMode)bluetoothHapticsMode {
    return ds5_resolve_bluetooth_mode((int)_ds5BtHapticsFallback, (int)_ds5BtOutput, NULL);
}

// Whether rumble may be played on this pad: key 10/100 "off" silences a DualSense that is not on USB.
- (BOOL)bluetoothPolicyAllowsRumbleForPlayer:(unsigned short)controllerNumber {
    if (ds5_bluetooth_allows_rumble([self bluetoothHapticsMode])) return YES;
    Controller *controller = [_controllers objectForKey:@(controllerNumber)];
    if (![controller.gamepad.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]]) return YES;
    return [_rawHID isUSBDeviceForIdentity:[self rawHIDIdentityForPlayer:controllerNumber]];
}

static double RumbleNowMs(void) { return CFAbsoluteTimeGetCurrent() * 1000.0; }

// Host rumble arrives on the control thread and is played on the main queue, which also delivers the GameController
// input. Input never waits for it: the control thread only appends to a bounded ring and schedules one drain.
// The drain feeds every value, in order, to the pulse scheduler (DS5RumbleScheduler.h), which applies a start at
// once and holds it for a minimum length, defers an early stop to the end of the hold and keeps the louder value
// of each motor inside the hold. So a menu tick that starts and stops between two drains is still played.
- (void)drainPendingRumble {
    unsigned short low[16][32], high[16][32];
    BOOL direct[16][32];
    unsigned count[16];
    @synchronized(_hapticsMailboxLock) {
        for (NSUInteger index = 0; index < 16; index++) {
            count[index] = _rumbleEventCount[index];
            for (unsigned item = 0; item < count[index]; item++) {
                low[index][item] = _rumbleEvents[index][item].low;
                high[index][item] = _rumbleEvents[index][item].high;
                direct[index][item] = _rumbleEvents[index][item].direct;
            }
            _rumbleEventCount[index] = 0;
        }
        _rumbleDrainScheduled = NO;
    }
    if (!self.shouldSendInputEvents) return;
    for (NSUInteger index = 0; index < 16; index++) {
        for (unsigned item = 0; item < count[index]; item++) {
            if (direct[index][item]) {
                // A value computed on the client (the PCM fallback): played as it is, and the pulse state starts over.
                ds5_rs_reset(&_rumbleSched[index]);
                [self applyRumbleNow:(unsigned short)index lowFreqMotor:low[index][item] highFreqMotor:high[index][item]];
                continue;
            }
            const DS5RumbleAction action = ds5_rs_event(&_rumbleSched[index], RumbleNowMs(), low[index][item], high[index][item]);
            if (action.apply) [self applyRumbleNow:(unsigned short)index lowFreqMotor:action.low highFreqMotor:action.high];
        }
        [self scheduleRumbleTickForPlayer:index];
    }
    [self logRumbleWindow];
}

// One timer per player at most: it fires when a held pulse may end.
- (void)scheduleRumbleTickForPlayer:(NSUInteger)player {
    const double due = ds5_rs_next_due(&_rumbleSched[player]);
    if (due < 0.0) return;
    const unsigned generation = ++_rumbleTimerGeneration[player];
    const double wait = due - RumbleNowMs();
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(fmax(0.0, wait) * (double)NSEC_PER_MSEC) + 500000), dispatch_get_main_queue(), ^{
        ControllerSupport *strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf->_rumbleTimerGeneration[player] != generation) return;
        const DS5RumbleAction action = ds5_rs_tick(&strongSelf->_rumbleSched[player], RumbleNowMs());
        if (action.apply) [strongSelf applyRumbleNow:(unsigned short)player lowFreqMotor:action.low highFreqMotor:action.high];
        [strongSelf scheduleRumbleTickForPlayer:player];
    });
}

// Every five seconds while rumble flows: how many host values arrived, how many were played, what the pulses looked like.
- (void)logRumbleWindow {
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_rumbleLastLog == 0) _rumbleLastLog = now;
    if (now - _rumbleLastLog < 5.0) return;
    _rumbleLastLog = now;
    DS5RumbleStats total = {0};
    for (NSUInteger index = 0; index < 16; index++) {
        const DS5RumbleStats stats = ds5_rs_take_stats(&_rumbleSched[index]);
        total.received += stats.received;
        total.applied += stats.applied;
        total.pulses += stats.pulses;
        total.deferred += stats.deferred;
        total.merged += stats.merged;
        if (stats.shortestPulseMs != 0.0 && (total.shortestPulseMs == 0.0 || stats.shortestPulseMs < total.shortestPulseMs)) total.shortestPulseMs = stats.shortestPulseMs;
        if (stats.longestPulseMs > total.longestPulseMs) total.longestPulseMs = stats.longestPulseMs;
    }
    unsigned dropped = 0;
    @synchronized(_hapticsMailboxLock) { dropped = _rumbleDropped; _rumbleDropped = 0; }
    if (total.received == 0 && dropped == 0) return;
    Log(LOG_I, @"[controller-rumble] 5 s window: host values received=%u, pulses started=%u, applied=%u, stops deferred to the end of a pulse=%u, merged into a running pulse=%u, dropped (ring full)=%u, host pulse length shortest=%.1f ms longest=%.1f ms",
        total.received, total.pulses, total.applied, total.deferred, total.merged, dropped, total.shortestPulseMs, total.longestPulseMs);
}

// Host rumble from the control thread (or anywhere): queued, never played on the caller's thread.
-(void) rumble:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor
{
    [self queueRumble:controllerNumber low:lowFreqMotor high:highFreqMotor direct:NO];
}

- (void)queueRumble:(unsigned short)controllerNumber low:(unsigned short)low high:(unsigned short)high direct:(BOOL)direct {
    if (controllerNumber >= 16) return;
    BOOL schedule = NO;
    @synchronized(_hapticsMailboxLock) {
        unsigned *count = &_rumbleEventCount[controllerNumber];
        if (*count >= 32) {
            // The main queue is far behind: keep the newest value in the last slot so the final state is right.
            _rumbleEvents[controllerNumber][31].low = low;
            _rumbleEvents[controllerNumber][31].high = high;
            _rumbleEvents[controllerNumber][31].direct = direct;
            _rumbleDropped++;
        } else {
            _rumbleEvents[controllerNumber][*count].low = low;
            _rumbleEvents[controllerNumber][*count].high = high;
            _rumbleEvents[controllerNumber][*count].direct = direct;
            (*count)++;
        }
        if (!_rumbleDrainScheduled) { _rumbleDrainScheduled = YES; schedule = YES; }
    }
    if (schedule) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf drainPendingRumble]; });
    }
}

// Plays one value on the pad now (main queue): CoreHaptics first, a raw output report when CoreHaptics refuses.
-(void) applyRumbleNow:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor
{
    if (!ControllerIsFeedbackTarget(self, controllerNumber)) return;
    if (![self bluetoothPolicyAllowsRumbleForPlayer:controllerNumber]) return;
    // The strength option scales the amplitude the host asked for (host tuning key ds5.rumble.strength).
    if (self.rumbleStrength != 1.0) {
        lowFreqMotor = (unsigned short)lrint(fmin(65535.0, (double)lowFreqMotor * self.rumbleStrength));
        highFreqMotor = (unsigned short)lrint(fmin(65535.0, (double)highFreqMotor * self.rumbleStrength));
    }
    AlkDs5Feedback coreFeedback = _hasDS5Feedback[controllerNumber] ? _lastDS5Feedback[controllerNumber] :
        (AlkDs5Feedback){.struct_size = sizeof(coreFeedback), .abi = ALK_DS5_CORE_ABI_VERSION, .device_index = 0};
    // Rumble emulation needs both enable bits; valid_flag2 bit 2 selects the current firmware's curve.
    coreFeedback.valid_flag0 = 0x03u;
    coreFeedback.valid_flag1 = 0u;
    coreFeedback.valid_flag2 = 0x04u;
    coreFeedback.motor_left = (uint8_t)(lowFreqMotor >> 8);
    coreFeedback.motor_right = (uint8_t)(highFreqMotor >> 8);
    uint8_t coreReport[ALK_DS5_USB_OUTPUT_REPORT_BYTES] = {0};
    size_t coreReportLength = 0;
    (void)alk_ds5_build_output_report(&coreFeedback, coreReport, sizeof(coreReport), &coreReportLength);
    (void)[self withDS5CoreForPlayer:controllerNumber call:^AlkDs5Error(AlkDs5Core *core) { return alk_ds5_core_submit_feedback(core, &coreFeedback); }];
    _lastDS5Feedback[controllerNumber] = coreFeedback; _hasDS5Feedback[controllerNumber] = YES;
    Controller* controller = [_controllers objectForKey:[NSNumber numberWithInteger:controllerNumber]];
    if (controller == nil && controllerNumber == 0 && _oscEnabled) {
        // No physical controller, but we have on-screen controls
        controller = _player0osc;
    }
    if (controller == nil) {
        // No connected controller for this player
        return;
    }
    if (controller.lastAuthoredHapticsTime != 0 &&
        CFAbsoluteTimeGetCurrent() - controller.lastAuthoredHapticsTime < 0.25) return;
    BOOL left = [controller.lowFreqMotor setIntensity:lowFreqMotor / 65535.0f sharpness:0.5f];
    BOOL right = [controller.highFreqMotor setIntensity:highFreqMotor / 65535.0f sharpness:0.5f];
    if (!(left && right) && [controller.gamepad.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]]) {
        // A raw write is only for when CoreHaptics refused: gamecontrollerd writes this device too.
        [_rawHID sendOutputReport:coreReport length:coreReportLength playerIdentity:[self rawHIDIdentityForPlayer:controllerNumber]];
        return;
    }
    if (!(left && right) && [_presenceDelegate respondsToSelector:@selector(controllerRumbleFallback:low:high:)]) {
        [_presenceDelegate controllerRumbleFallback:controllerNumber low:lowFreqMotor high:highFreqMotor];
    }
}

// How many authored-haptics frames the stream delivered, and how many reached a pad: one line every five
// seconds while the numbers change, so a game that never produces haptics is visible in the log.
typedef enum { Ds5FrameIR = 0, Ds5FramePCM = 1 } Ds5FrameKind;
static void NoteHapticsFrame(Ds5FrameKind kind, BOOL accepted) {
    static _Atomic unsigned long sReceived[2], sAccepted[2], sLoggedTotal;
    static _Atomic CFAbsoluteTime sLastLog;
    atomic_fetch_add(&sReceived[kind], 1);
    if (accepted) atomic_fetch_add(&sAccepted[kind], 1);
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    const unsigned long total = atomic_load(&sReceived[0]) + atomic_load(&sReceived[1]);
    if (now - atomic_load(&sLastLog) >= 5.0 && total != atomic_load(&sLoggedTotal)) {
        atomic_store(&sLastLog, now);
        atomic_store(&sLoggedTotal, total);
        Log(LOG_I, @"[controller-haptics] frames from the host: IR received=%lu used=%lu, PCM received=%lu used=%lu",
            atomic_load(&sReceived[0]), atomic_load(&sAccepted[0]), atomic_load(&sReceived[1]), atomic_load(&sAccepted[1]));
    }
}

// The control receive thread only copies into a bounded, per-player mailbox.
// Controller ownership, engines and light state remain on the main queue.
- (void)ds5HapticsIrV2:(const LI_DS5_HAPTICS_IR_FRAME_V2 *)frame {
    if (!frame || !self.shouldSendInputEvents || frame->controllerNumber >= 16) {
        NoteHapticsFrame(Ds5FrameIR, NO);
        return;
    }
    NoteHapticsFrame(Ds5FrameIR, YES);
    AlkDs5IrHaptics coreFrame = {
        .struct_size = sizeof(coreFrame), .abi = ALK_DS5_CORE_ABI_VERSION,
        .device_index = 0,
        .left_intensity = (uint16_t)lrintf(fminf(1.0f, fmaxf(0.0f, frame->lanes[0].rmsAmplitude)) * 65535.0f),
        .right_intensity = (uint16_t)lrintf(fminf(1.0f, fmaxf(0.0f, frame->lanes[1].rmsAmplitude)) * 65535.0f),
        .left_sharpness = (uint16_t)lrintf(fminf(1.0f, fmaxf(0.0f, frame->lanes[0].lowBandRatio)) * 65535.0f),
        .right_sharpness = (uint16_t)lrintf(fminf(1.0f, fmaxf(0.0f, frame->lanes[1].lowBandRatio)) * 65535.0f),
        .pts_ns = frame->timestampUs * 1000ull};
    if ([self withDS5CoreForPlayer:frame->controllerNumber call:^AlkDs5Error(AlkDs5Core *core) { return alk_ds5_core_submit_ir_haptics(core, &coreFrame); }] != ALK_DS5_OK) return;
    DS5IrFrame irFrame;
    memset(&irFrame, 0, sizeof(irFrame));
    for (int lane = 0; lane < 2; ++lane) {
        irFrame.rms[lane] = frame->lanes[lane].rmsAmplitude;
        irFrame.peak[lane] = frame->lanes[lane].peakAmplitude;
        irFrame.transient[lane] = frame->lanes[lane].transientStrength;
        irFrame.lowBand[lane] = frame->lanes[lane].lowBandRatio;
    }
    irFrame.silent = (frame->flags & (LI_DS5_HAPTICS_IR_FLAG_SILENT | LI_DS5_HAPTICS_IR_FLAG_STREAM_END)) != 0;
    irFrame.flags = frame->flags;
    irFrame.seq = frame->sourceSequenceNumber;
    BOOL schedule = NO;
    @synchronized(_hapticsMailboxLock) {
        DS5IrPlayback *playback = &_irPlayback[frame->controllerNumber];
        if (frame->flags & LI_DS5_HAPTICS_IR_FLAG_DISCONTINUITY) {
            // A new stream: what is queued or deferred belongs to the old one.
            playback->count = 0;
            playback->hasPending = false;
        }
        ds5_irp_push(playback, &irFrame);
        if (!_hapticsDrainScheduled) { _hapticsDrainScheduled = YES; schedule = YES; }
    }
    if (schedule) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf drainAuthoredHaptics]; });
    }
}

- (void)drainAuthoredHaptics {
    // Every player's queue is stepped: the frames that arrived since the last drain, in order, and the value
    // deferred by the minimum hold of a pulse.
    const double now = CFAbsoluteTimeGetCurrent();
    DS5IrFrame chosen[16];
    BOOL apply[16], rising[16];
    double wake[16];
    @synchronized(_hapticsMailboxLock) {
        _hapticsDrainScheduled = NO;
        for (unsigned player = 0; player < 16; player++) {
            wake[player] = 0.0;
            apply[player] = ds5_irp_step(&_irPlayback[player], now, &chosen[player], &wake[player]);
            rising[player] = _irPlayback[player].lastRising;
            _irWakeAt[player] = wake[player];
        }
    }
    double earliestWake = 0.0;
    for (unsigned player = 0; player < 16; player++) {
        if (wake[player] != 0.0 && (earliestWake == 0.0 || wake[player] < earliestWake)) earliestWake = wake[player];
    }
    if (earliestWake != 0.0) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(fmax(0.0, earliestWake - now) * NSEC_PER_SEC) + 500 * NSEC_PER_USEC),
                       dispatch_get_main_queue(), ^{ [weakSelf drainAuthoredHaptics]; });
    }
    if (!self.shouldSendInputEvents) return;
    for (unsigned number = 0; number < 16; number++) {
        if (!apply[number]) continue;
        LI_DS5_HAPTICS_IR_FRAME_V2 frame;
        memset(&frame, 0, sizeof(frame));
        frame.controllerNumber = (uint16_t)number;
        frame.flags = chosen[number].flags;
        frame.sourceSequenceNumber = chosen[number].seq;
        for (int lane = 0; lane < 2; ++lane) {
            frame.lanes[lane].rmsAmplitude = chosen[number].rms[lane];
            frame.lanes[lane].peakAmplitude = chosen[number].peak[lane];
            frame.lanes[lane].transientStrength = chosen[number].transient[lane];
            frame.lanes[lane].lowBandRatio = chosen[number].lowBand[lane];
        }
        if (chosen[number].silent) frame.flags |= LI_DS5_HAPTICS_IR_FLAG_SILENT;
        if (!ControllerIsFeedbackTarget(self, frame.controllerNumber)) continue;
        Controller *controller = _controllers[@(number)];
        if (!controller) continue;
        if (!(frame.flags & LI_DS5_HAPTICS_IR_FLAG_DISCONTINUITY) &&
            controller.hasHapticsSequence &&
            (int32_t)(frame.sourceSequenceNumber - controller.lastHapticsSequence) <= 0) continue;
        controller.hasHapticsSequence = YES;
        controller.lastHapticsSequence = frame.sourceSequenceNumber;
        const BOOL silent = (frame.flags & (LI_DS5_HAPTICS_IR_FLAG_SILENT | LI_DS5_HAPTICS_IR_FLAG_STREAM_END)) != 0;
        controller.lastAuthoredHapticsTime = silent ? 0 : CFAbsoluteTimeGetCurrent();
        const BOOL compatibility = self.controllerHapticsMode == 2;
        if (frame.flags & LI_DS5_HAPTICS_IR_FLAG_DISCONTINUITY) controller.authoredHapticsFallback = NO;
        BOOL native = !compatibility && !controller.authoredHapticsFallback && controller.lowFreqMotor.available && controller.highFreqMotor.available;
        // GPL integration adapter: unpack the Foundation wire fields here.
        // The standalone policy accepts scalars and never imports this type.
        ControllerActuatorEnvelope envelopes[2];
        for (int lane = 0; lane < 2; ++lane) {
            envelopes[lane] = (ControllerActuatorEnvelope){
                frame.lanes[lane].rmsAmplitude, frame.lanes[lane].peakAmplitude,
                frame.lanes[lane].transientStrength, frame.lanes[lane].lowBandRatio};
        }
        if (native) {
            ControllerActuatorParameters left = ControllerFeedbackProject(envelopes[0], silent);
            ControllerActuatorParameters right = ControllerFeedbackProject(envelopes[1], silent);
            BOOL leftAccepted = [controller.lowFreqMotor setIntensity:left.intensity sharpness:left.sharpness];
            BOOL rightAccepted = [controller.highFreqMotor setIntensity:right.intensity sharpness:right.sharpness];
            native = leftAccepted && rightAccepted;
            if (native && rising[number]) {
                @synchronized(_hapticsMailboxLock) { ds5_irp_note_issued(&_irPlayback[number], true); }
            }
        }
        if (!native && !ds5_bluetooth_allows_motor_fallback([self bluetoothHapticsMode])) {
            // An explicit "ir" choice does not fall back to plain rumble: the haptics are unavailable.
            [controller.lowFreqMotor setMotorAmplitude:0];
            [controller.highFreqMotor setMotorAmplitude:0];
            if (!_loggedIrUnavailable) {
                _loggedIrUnavailable = YES;
                Log(LOG_W, @"[controller-haptics] UNAVAILABLE: analysed haptics are selected for Bluetooth but this pad cannot render them; no rumble fallback by choice");
            }
        } else if (!native) {
            [controller.lowFreqMotor setMotorAmplitude:0];
            [controller.highFreqMotor setMotorAmplitude:0];
            float low, high;
            ControllerFeedbackReduceBands(envelopes, silent, &low, &high);
            if ([_presenceDelegate respondsToSelector:@selector(controllerRumbleFallback:low:high:)]) {
                [_presenceDelegate controllerRumbleFallback:frame.controllerNumber
                    low:(unsigned short)lrintf(low * 65535.0f)
                    high:(unsigned short)lrintf(high * 65535.0f)];
            }
        }
        if (!controller.authoredHapticsLogged || controller.authoredHapticsFallback == native) {
            Log(LOG_I, @"[controller-haptics] Foundation IR v2 player=%hu path=%@ sequence=%u",
                frame.controllerNumber, native ? @"CoreHaptics-stereo-intensity-sharpness" : @"HID-spectral-fallback",
                frame.sourceSequenceNumber);
            controller.authoredHapticsLogged = YES;
        }
        controller.authoredHapticsFallback = !native;
    }
    [self logIrPlaybackWindow];
}

// One line every five seconds while analysed haptics flow: how many ticks (energy after silence) the stream
// delivered and how many were issued to the actuators. A difference is a tick lost between the two.
- (void)logIrPlaybackWindow {
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_irStatsLast == 0) _irStatsLast = now;
    if (now - _irStatsLast < 5.0) return;
    _irStatsLast = now;
    DS5IrStats total = {0};
    @synchronized(_hapticsMailboxLock) {
        for (unsigned player = 0; player < 16; player++) {
            const DS5IrStats stats = ds5_irp_take_stats(&_irPlayback[player]);
            total.framesIn += stats.framesIn; total.batches += stats.batches; total.overflows += stats.overflows;
            total.ticksSeen += stats.ticksSeen; total.risingApplied += stats.risingApplied; total.issued += stats.issued;
            total.applies += stats.applies;
            if (stats.maxBatch > total.maxBatch) total.maxBatch = stats.maxBatch;
        }
    }
    if (total.framesIn == 0) return;
    Log(LOG_I, @"[controller-haptics] IR 5 s window: frames=%u in %u drains (largest %u), ticks seen=%u, ticks played=%u, issued to the actuators=%u, lost=%d, queue overflows=%u",
        total.framesIn, total.batches, total.maxBatch, total.ticksSeen, total.risingApplied, total.issued,
        (int)total.ticksSeen - (int)total.issued, total.overflows);
}

- (void)controllerMaintenance:(NSTimer *)timer {
    (void)timer;
    if (!self.shouldSendInputEvents) return;
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL batteryTick = (++_maintenanceTicks % 50) == 0;
    for (Controller *controller in _controllers.allValues) {
        if (!controller.controllerAnnounced) [self updateFinished:controller];
        if (controller.lastAuthoredHapticsTime != 0 && now - controller.lastAuthoredHapticsTime >= 0.25) {
            [controller.lowFreqMotor setMotorAmplitude:0];
            [controller.highFreqMotor setMotorAmplitude:0];
            if (controller.authoredHapticsFallback &&
                [_presenceDelegate respondsToSelector:@selector(controllerRumbleFallback:low:high:)]) {
                [_presenceDelegate controllerRumbleFallback:(unsigned short)controller.playerIndex low:0 high:0];
            }
            controller.lastAuthoredHapticsTime = 0;
            Log(LOG_I, @"[controller-haptics] Lost-frame watchdog stopped player=%d", controller.playerIndex);
        }
        if (batteryTick && controller.controllerAnnounced && controller.gamepad.battery != nil) {
            GCDeviceBattery *battery = controller.gamepad.battery;
            uint8_t state = LI_BATTERY_STATE_UNKNOWN;
            switch (battery.batteryState) {
                case GCDeviceBatteryStateDischarging: state = LI_BATTERY_STATE_DISCHARGING; break;
                case GCDeviceBatteryStateCharging: state = LI_BATTERY_STATE_CHARGING; break;
                case GCDeviceBatteryStateFull: state = LI_BATTERY_STATE_FULL; break;
                default: break;
            }
            uint8_t percent = battery.batteryLevel >= 0 && battery.batteryLevel <= 1
                ? (uint8_t)lrintf(battery.batteryLevel * 100) : LI_BATTERY_PERCENTAGE_UNKNOWN;
            _diagGCBatteryPercent = percent;
            AlkDs5BatteryObservation batteryObservation = {
                .struct_size = sizeof(batteryObservation), .abi = ALK_DS5_CORE_ABI_VERSION,
                .device_index = 0, .sequence = (uint64_t)_maintenanceTicks,
                .level_steps = (uint8_t)fminf(10.0f, floorf(percent / 10.0f)),
                .charging_state = state, .full = state == LI_BATTERY_STATE_FULL ? 1u : 0u};
            (void)[self withDS5CoreForPlayer:(NSUInteger)controller.playerIndex call:^AlkDs5Error(AlkDs5Core *core) { return alk_ds5_core_submit_battery(core, &batteryObservation); }];
            PML_INPUT_STREAM_CONTEXT input = ControllerInputContext(self);
            if (input) LiSendControllerBatteryEventCtx(input, (uint8_t)controller.playerIndex, state, percent);
        }
    }
}

- (void)ds5HapticsPcm:(const LI_DS5_HAPTICS_PCM_FRAME *)frame
{
    NoteHapticsFrame(Ds5FramePCM, frame != NULL && ControllerIsFeedbackTarget(self, frame->controllerNumber));
    if (frame == NULL || !ControllerIsFeedbackTarget(self, frame->controllerNumber) ||
        frame->sampleRate != 48000 || (frame->channelCount != 2 && frame->channelCount != 4) ||
        frame->bitsPerSample != 16 || frame->frameCount > 480 ||
        frame->pcmDataLength != (uint32_t)frame->frameCount * frame->channelCount * 2u ||
        (frame->pcmDataLength != 0 && frame->pcmData == NULL)) {
        return;
    }
    // Four channels (the "pad-audio" extension) carry the pad's speaker first: speaker left, speaker right,
    // haptic left, haptic right. The core keeps all four; the rest of this method works on the haptic pair.
    if (frame->channelCount == 4 && frame->controllerNumber < 16 && !_padAudioSeen[frame->controllerNumber]) {
        NSString *seenIdentity = [self rawHIDIdentityForPlayer:frame->controllerNumber];
        NSString *seenTransport = [self->_rawHID transportNameForIdentity:seenIdentity];
        _padAudioSeen[frame->controllerNumber] = YES;
        if ([seenTransport isEqualToString:@"bluetooth"]) {
            // The speaker pair is not played over Bluetooth. Leave the speaker off.
            Log(LOG_I, @"[ds5-audio] four-channel frames for player %u on Bluetooth: speaker PCM ignored, haptics only", (unsigned)frame->controllerNumber);
        } else {
            Log(LOG_I, @"[ds5-audio] four-channel frames (speaker and haptics) arrive for player %u", (unsigned)frame->controllerNumber);
            const NSUInteger seenPlayer = frame->controllerNumber;
            __weak typeof(self) weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf configurePadAudioForPlayer:seenPlayer]; });
        }
    }
    // Bluetooth has no Core Audio endpoint on macOS. Channels 3-4 are the haptic
    // pair. They go out as one 0x32 report. Speaker samples are ignored here so
    // the pad speaker stays off; USB is the only speaker path.
    if (frame->controllerNumber < 16 && frame->frameCount > 0 && frame->pcmData != NULL) {
        NSString *identity = [self rawHIDIdentityForPlayer:frame->controllerNumber];
        NSString *transport = [self->_rawHID transportNameForIdentity:identity];
        if ([transport isEqualToString:@"bluetooth"]) {
            const int16_t *pcm = (const int16_t *)frame->pcmData;
            int16_t haptics[480u * 2u] = {0};
            if ((frame->flags & LI_DS5_HAPTICS_PCM_FLAG_DISCONTINUITY) != 0) {
                [_ds5BluetoothAudioRenderer resetPlayer:frame->controllerNumber];
            }
            for (uint16_t index = 0; index < frame->frameCount; index++) {
                if (frame->channelCount == 4) {
                    haptics[index * 2u] = pcm[index * 4u + 2u];
                    haptics[index * 2u + 1u] = pcm[index * 4u + 3u];
                } else {
                    haptics[index * 2u] = pcm[index * 2u];
                    haptics[index * 2u + 1u] = pcm[index * 2u + 1u];
                }
            }
            if (![_ds5BluetoothAudioRenderer enqueueSpeaker:NULL haptics:haptics frames:frame->frameCount
                                              playerIdentity:identity headsetRoute:NO
                                                    player:frame->controllerNumber]) {
                Log(LOG_W, @"[ds5-audio] Bluetooth audio frame was not queued for player %u", (unsigned)frame->controllerNumber);
            }
            if ((frame->flags & LI_DS5_HAPTICS_PCM_FLAG_STREAM_END) != 0) {
                [_ds5BluetoothAudioRenderer resetPlayer:frame->controllerNumber];
            }
        } else if (frame->controllerNumber < 16) {
            static uint16_t skipLogged;
            const uint16_t bit = (uint16_t)(1u << frame->controllerNumber);
            if ((skipLogged & bit) == 0) {
                skipLogged = (uint16_t)(skipLogged | bit);
                Log(LOG_W, @"[ds5-audio] PCM frame not sent as Bluetooth audio: player=%u transport=%@ identity=%@",
                    (unsigned)frame->controllerNumber, transport, identity);
            }
        }
    }
    int16_t coreSamples[480u * 4u] = {0};
    int16_t hapticsStereo[480u * 2u] = {0};
    const int16_t *pcmSamples = (const int16_t *)frame->pcmData;
    for (uint16_t index = 0; index < frame->frameCount; index++) {
        if (frame->channelCount == 4) {
            coreSamples[index * 4u] = pcmSamples[index * 4u];
            coreSamples[index * 4u + 1u] = pcmSamples[index * 4u + 1u];
            coreSamples[index * 4u + 2u] = pcmSamples[index * 4u + 2u];
            coreSamples[index * 4u + 3u] = pcmSamples[index * 4u + 3u];
        } else {
            coreSamples[index * 4u + 2u] = pcmSamples[index * 2u];
            coreSamples[index * 4u + 3u] = pcmSamples[index * 2u + 1u];
        }
        hapticsStereo[index * 2u] = coreSamples[index * 4u + 2u];
        hapticsStereo[index * 2u + 1u] = coreSamples[index * 4u + 3u];
    }
    LI_DS5_HAPTICS_PCM_FRAME stereoFrame = *frame;
    stereoFrame.channelCount = 2;
    stereoFrame.pcmData = (const uint8_t *)hapticsStereo;
    stereoFrame.pcmDataLength = (uint32_t)frame->frameCount * 4u;
    frame = &stereoFrame;
    AlkDs5AudioFrame coreFrame = {
        .struct_size = sizeof(coreFrame), .abi = ALK_DS5_CORE_ABI_VERSION,
        .device_index = 0, .sample_rate_hz = frame->sampleRate,
        .bits_per_sample = frame->bitsPerSample, .channel_count = 4u,
        .frame_count = frame->frameCount, .pts_ns = frame->presentationTimeUs * 1000ull,
        .samples = coreSamples};
    if ((frame->flags & LI_DS5_HAPTICS_PCM_FLAG_STREAM_END) != 0) {
        (void)[self withDS5CoreForPlayer:frame->controllerNumber call:^AlkDs5Error(AlkDs5Core *core) { return alk_ds5_core_audio_flush(core); }];
    } else if ([self withDS5CoreForPlayer:frame->controllerNumber call:^AlkDs5Error(AlkDs5Core *core) { return alk_ds5_core_audio_write(core, &coreFrame); }] != ALK_DS5_OK) {
        return;
    }

    Controller *controller = [_controllers objectForKey:@(frame->controllerNumber)];
    if (controller != nil) {
        BOOL dualSense = [controller.gamepad.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]];
        if (@available(macOS 11.0, *)) {
            if (dualSense &&
                [self withDS5CoreForPlayer:frame->controllerNumber call:^AlkDs5Error(AlkDs5Core *core) {
                    return [self->_ds5HapticsAudioRenderer drainCoreAudio:core] ? ALK_DS5_OK : ALK_DS5_ERROR_NOT_FOUND;
                }] == ALK_DS5_OK) {
                return;
            }
        }
        if (dualSense) return;
    }

    // Apple Game Controller does not expose authored PCM. When macOS does not
    // expose the physical four-channel DualSense endpoint, preserve useful
    // feedback with an RMS reduction into the public haptics localities.
    if ((frame->flags & LI_DS5_HAPTICS_PCM_FLAG_STREAM_END) != 0 ||
        frame->frameCount == 0) {
        [self queueRumble:frame->controllerNumber low:0 high:0 direct:YES];
        return;
    }

    double leftEnergy = 0.0;
    double rightEnergy = 0.0;
    const int16_t *samples = (const int16_t *)frame->pcmData;
    for (uint16_t index = 0; index < frame->frameCount; index++) {
        const double left = (double)samples[index * 2] / 32768.0;
        const double right = (double)samples[index * 2 + 1] / 32768.0;
        leftEnergy += left * left;
        rightEnergy += right * right;
    }

    const double divisor = (double)MAX(frame->frameCount, 1);
    const double leftAmplitude = MIN(1.0, sqrt(leftEnergy / divisor) * 1.5);
    const double rightAmplitude = MIN(1.0, sqrt(rightEnergy / divisor) * 1.5);
    [self queueRumble:frame->controllerNumber
                  low:(unsigned short)lrint(leftAmplitude * 65535.0)
                 high:(unsigned short)lrint(rightAmplitude * 65535.0)
               direct:YES];
}

-(void) rumbleTriggers:(unsigned short)controllerNumber
      leftTriggerMotor:(unsigned short)leftTriggerMotor
     rightTriggerMotor:(unsigned short)rightTriggerMotor
{
    if (!ControllerIsFeedbackTarget(self, controllerNumber)) {
        return;
    }
    Controller *controller = [_controllers objectForKey:@(controllerNumber)];
    if (controller == nil) {
        return;
    }

    // GameController exposes left/right haptic localities, but macOS has no
    // public trigger-motor API. Mapping the two trigger channels to those
    // localities preserves independent feedback on DualSense and provides a
    // documented fallback on other controllers.
    [controller.lowFreqMotor setMotorAmplitude:leftTriggerMotor];
    [controller.highFreqMotor setMotorAmplitude:rightTriggerMotor];
}

-(void) setControllerLED:(unsigned short)controllerNumber
                       red:(unsigned char)red
                     green:(unsigned char)green
                      blue:(unsigned char)blue
{
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakSelf.shouldSendInputEvents) [weakSelf setControllerLED:controllerNumber red:red green:green blue:blue];
        });
        return;
    }
    if (!ControllerIsFeedbackTarget(self, controllerNumber)) return;
    AlkDs5Feedback coreFeedback = _hasDS5Feedback[controllerNumber] ? _lastDS5Feedback[controllerNumber] :
        (AlkDs5Feedback){.struct_size = sizeof(coreFeedback), .abi = ALK_DS5_CORE_ABI_VERSION, .device_index = 0};
    coreFeedback.valid_flag0 = 0;
    coreFeedback.valid_flag1 = 0x04u;
    coreFeedback.valid_flag2 = 0;
    coreFeedback.lightbar_rgb[0] = red; coreFeedback.lightbar_rgb[1] = green; coreFeedback.lightbar_rgb[2] = blue;
    uint8_t coreReport[ALK_DS5_USB_OUTPUT_REPORT_BYTES] = {0};
    size_t coreReportLength = 0;
    (void)alk_ds5_build_output_report(&coreFeedback, coreReport, sizeof(coreReport), &coreReportLength);
    (void)[self withDS5CoreForPlayer:controllerNumber call:^AlkDs5Error(AlkDs5Core *core) { return alk_ds5_core_submit_feedback(core, &coreFeedback); }];
    _lastDS5Feedback[controllerNumber] = coreFeedback; _hasDS5Feedback[controllerNumber] = YES;
    Controller *controller = [_controllers objectForKey:@(controllerNumber)];
    GCController *gamepad = controller.gamepad;
    if (gamepad == nil) {
        return;
    }
    NSString *identity = [self rawHIDIdentityForPlayer:controllerNumber];
    // Bluetooth output uses the paced raw HID path so the report reaches the pad even when
    // GameController exposes a light object without being the active output writer.
    if (identity.length > 0 && ![_rawHID isUSBDeviceForIdentity:identity] &&
        [_rawHID sendOutputReport:coreReport length:coreReportLength playerIdentity:identity]) {
        Log(LOG_I, @"[controller-led] Output player=%hu rgb=%u,%u,%u path=RawHID-Bluetooth", controllerNumber, red, green, blue);
        return;
    }
    if (@available(macOS 11.0, *)) {
        if (gamepad.light != nil) {
            Log(LOG_I, @"[controller-led] Output player=%hu rgb=%u,%u,%u path=GameController", controllerNumber, red, green, blue);
            gamepad.light.color = [[GCColor alloc] initWithRed:red / 255.0
                                                         green:green / 255.0
                                                          blue:blue / 255.0];
            return;
        }
    }

    Log(LOG_I, @"Controller %hu does not expose a public RGB LED API on this macOS driver", controllerNumber);
}

// One output report write for the host controls. The report starts from the last feedback this
// player sent, so the fields the host did not touch keep their values, and carries fresh enable
// flags, so only the fields of this call are applied by the pad. The raw writer coalesces pending
// reports and keeps the union of their flags (DS5RawHIDBridge).
- (void)writeDualSenseFeedback:(unsigned short)controllerNumber
                         flag0:(uint8_t)flag0 flag1:(uint8_t)flag1 flag2:(uint8_t)flag2
                        update:(void (^)(AlkDs5Feedback *feedback))update {
    AlkDs5Feedback feedback = _hasDS5Feedback[controllerNumber] ? _lastDS5Feedback[controllerNumber] :
        (AlkDs5Feedback){.struct_size = sizeof(feedback), .abi = ALK_DS5_CORE_ABI_VERSION, .device_index = 0};
    feedback.valid_flag0 = flag0;
    feedback.valid_flag1 = flag1;
    feedback.valid_flag2 = flag2;
    update(&feedback);
    uint8_t report[ALK_DS5_USB_OUTPUT_REPORT_BYTES] = {0};
    size_t length = 0;
    if ([self withDS5CoreForPlayer:controllerNumber call:^AlkDs5Error(AlkDs5Core *core) { return alk_ds5_core_submit_feedback(core, &feedback); }] != ALK_DS5_OK ||
        alk_ds5_build_output_report(&feedback, report, sizeof(report), &length) != ALK_DS5_OK) {
        return;
    }
    _lastDS5Feedback[controllerNumber] = feedback;
    _hasDS5Feedback[controllerNumber] = YES;
    if (![_rawHID sendOutputReport:report length:length playerIdentity:[self rawHIDIdentityForPlayer:controllerNumber]] &&
        !_loggedMissingRawIdentity) {
        _loggedMissingRawIdentity = YES;
        Log(LOG_W, @"[ds5-ext] no raw HID device for player %hu; the host's light and audio settings cannot be written", controllerNumber);
    }
}

// Player LEDs have two possible writers: GameController draws them from GCController.playerIndex, and
// the raw output report can set any pattern. Writing both makes them fight, so exactly one writes at
// a time: a pattern GameController can draw (players 1 to 4, or off) goes through playerIndex; any
// other pattern is written raw after GameController has let go of the LEDs. The original playerIndex is
// restored when the session ends.
- (void)applyPlayerLEDMask:(uint8_t)mask forPlayer:(unsigned short)controllerNumber {
    Controller *controller = [_controllers objectForKey:@(controllerNumber)];
    GCController *gamepad = controller.gamepad;
    const NSInteger wanted = ds5_player_index_for_led_mask(mask);
    if (gamepad != nil && !_hasOriginalGCPlayerIndex[controllerNumber]) {
        _originalGCPlayerIndex[controllerNumber] = gamepad.playerIndex;
        _hasOriginalGCPlayerIndex[controllerNumber] = YES;
    }
    if (gamepad != nil && wanted >= -1) {
        gamepad.playerIndex = (GCControllerPlayerIndex)wanted;
        _playerLEDWriter[controllerNumber] = 1;
        Log(LOG_I, @"[ds5-ext] player LEDs mask=0x%02x writer=GameController playerIndex=%ld", mask, (long)wanted);
        return;
    }
    const BOOL handOver = gamepad != nil && _playerLEDWriter[controllerNumber] != 2;
    _playerLEDWriter[controllerNumber] = 2;
    void (^write)(void) = ^{
        [self writeDualSenseFeedback:controllerNumber flag0:0 flag1:DS5_FLAG1_PLAYER_LEDS flag2:0
                              update:^(AlkDs5Feedback *feedback) { feedback->player_led_mask = mask; }];
    };
    if (handOver) {
        // GameController writes the LEDs once when it lets go; the raw write has to come after that.
        gamepad.playerIndex = GCControllerPlayerIndexUnset;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self->_playerLEDWriter[controllerNumber] == 2) write();
        });
    } else {
        write();
    }
    Log(LOG_I, @"[ds5-ext] player LEDs mask=0x%02x writer=raw", mask);
}

// assignController gave a (re)connected pad its player number, which GameController draws on the LEDs
// (players 1 to 4; a fifth pad gets none). A pattern the game asked for earlier in the session wins over
// it again, and the writer state of the previous connection is forgotten.
- (void)restoreGamePlayerLEDsForController:(GCController *)gamepad {
    const NSInteger index = gamepad.playerIndex;
    if (index < 0 || index >= 16) return;
    _hasOriginalGCPlayerIndex[index] = NO;
    _playerLEDWriter[index] = 0;
    if (_gameLEDSet[index]) [self applyPlayerLEDMask:_gameLEDMask[index] forPlayer:(unsigned short)index];
}

- (void)restoreGameControllerPlayerLEDs {
    for (NSNumber *key in _controllers.allKeys) {
        const NSUInteger index = key.unsignedIntegerValue;
        if (index >= 16 || !_hasOriginalGCPlayerIndex[index]) continue;
        Controller *controller = [_controllers objectForKey:key];
        controller.gamepad.playerIndex = (GCControllerPlayerIndex)_originalGCPlayerIndex[index];
        _hasOriginalGCPlayerIndex[index] = NO;
        _playerLEDWriter[index] = 0;
        _gameLEDSet[index] = NO;
    }
}

- (void)assertMuteLEDForPlayer:(unsigned short)controllerNumber {
    if (controllerNumber >= 16) return;
    const uint8_t value = _gameMuteLED[controllerNumber];
    [self writeDualSenseFeedback:controllerNumber flag0:0 flag1:DS5_FLAG1_MUTE_LED flag2:0
                          update:^(AlkDs5Feedback *feedback) { feedback->mute_led = value; }];
}

// The host session is over (or the pad is going away): every output the stream wrote goes back to a
// neutral state. The mute LED, rumble and both adaptive trigger effects are written to the pad, the
// lightbar goes back to the colour it had when the stream took it over, and the player LEDs are handed
// back to GameController by restoreGameControllerPlayerLEDs.
- (void)restoreDualSenseOutputsForPlayer:(unsigned short)controllerNumber {
    if (controllerNumber >= 16) return;
    Controller *controller = [_controllers objectForKey:@(controllerNumber)];
    GCController *gamepad = controller.gamepad;
    if (gamepad == nil) return;
    _gameMuteLED[controllerNumber] = 0;
    const uint8_t flag0 = 0x01u | 0x04u | 0x08u;  // compatible vibration, right and left trigger effect
    [self writeDualSenseFeedback:controllerNumber flag0:flag0 flag1:DS5_FLAG1_MUTE_LED flag2:0
                          update:^(AlkDs5Feedback *feedback) {
        feedback->mute_led = 0;
        feedback->motor_left = 0;
        feedback->motor_right = 0;
        feedback->low_frequency = 0;
        feedback->high_frequency = 0;
        memset(&feedback->left_trigger, 0, sizeof(feedback->left_trigger));
        memset(&feedback->right_trigger, 0, sizeof(feedback->right_trigger));
        feedback->left_trigger.mode = ALK_DS5_TRIGGER_RAW;   // type byte 0: no effect
        feedback->right_trigger.mode = ALK_DS5_TRIGGER_RAW;
    }];
    if (@available(macOS 11.0, *)) {
        GCColor *original = (GCColor *)_originalLightColor[controllerNumber];
        if (original != nil && gamepad.light != nil) gamepad.light.color = original;
    }
    Log(LOG_I, @"[controller] Outputs restored for player %hu (mute LED, rumble, triggers, lightbar)", controllerNumber);
}

// ---- Pad audio over USB -------------------------------------------------------------------------------------------
// What the pad needs to play a speaker pair: output path 3 (the right channel to the internal speaker, the headphone
// muted) or path 0 (left and right to the headset, the speaker muted) in bits 5:4 of byte 8, the speaker volume in
// byte 6 (the pad accepts 0x3d to 0x64; the Linux driver sets 0x64), the headset volume in byte 5 (0 to 0x7f) and the
// speaker pre-amp in the low bits of byte 38 (the Linux driver sets +6 dB, value 2, with the speaker). The Linux
// driver chooses the path from the headset bit of the input report; so does this.

static NSInteger PadAudioDefault(NSString *key, NSInteger fallback, NSInteger low, NSInteger high) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:key] == nil) return fallback;
    return MIN(high, MAX(low, [defaults integerForKey:key]));
}

// Read once per stream: this is asked for every raw report (up to 380 a second), under the core lock.
- (BOOL)padAudioSelfTestWanted {
    if (!_padAudioSelfTestFlagRead) {
        _padAudioSelfTestFlag = [[NSUserDefaults standardUserDefaults] boolForKey:@"ds5PadAudioSelfTest"];
        _padAudioSelfTestFlagRead = YES;
    }
    return _padAudioSelfTestFlag;
}

// Main queue.
- (void)writePadAudioBytesForPlayer:(NSUInteger)player headset:(BOOL)headset speakerVolume:(uint8_t)speakerVolume headsetVolume:(uint8_t)headsetVolume {
    const DS5PadAudioBytes bytes = ds5_pad_audio_bytes(headset, speakerVolume, headsetVolume);
    [self writeDualSenseFeedback:(unsigned short)player flag0:bytes.flag0 flag1:bytes.flag1 flag2:0
                          update:^(AlkDs5Feedback *feedback) {
        feedback->headphone_volume = bytes.headphoneVolume;
        feedback->speaker_volume = bytes.speakerVolume;
        feedback->audio_control = bytes.audioControl;
        feedback->audio_control2 = bytes.audioControl2;
    }];
}

- (void)configurePadAudioForPlayer:(NSUInteger)player {
    if (player >= 16 || !ControllerIsFeedbackTarget(self, (unsigned short)player)) return;
    NSString *identity = [self rawHIDIdentityForPlayer:(unsigned short)player];
    NSString *transport = [_rawHID transportNameForIdentity:identity];
    const BOOL usb = [transport isEqualToString:@"usb"];
    const BOOL bluetooth = [transport isEqualToString:@"bluetooth"];
    if (identity.length == 0 || (!usb && !bluetooth)) {
        if (!_padAudioConfigured[player]) Log(LOG_I, @"[ds5-audio] player %lu: no supported raw HID transport for pad audio", (unsigned long)player);
        return;
    }
    const BOOL headset = _padHeadset[player] == 1;
    const uint8_t speakerVolume = (uint8_t)PadAudioDefault(@"ds5PadSpeakerVolume", 0x64, 0, 0xff);
    const uint8_t headsetVolume = (uint8_t)PadAudioDefault(@"ds5PadHeadsetVolume", 0x58, 0, 0x7f);
    [self writePadAudioBytesForPlayer:player headset:headset speakerVolume:speakerVolume headsetVolume:headsetVolume];
    _ds5HapticsAudioRenderer.headsetRoute = headset;
    const BOOL endpoint = usb && [_ds5HapticsAudioRenderer prepareDeviceForPadAudio];
    _padAudioConfigured[player] = YES;
    Log(LOG_I, @"[ds5-audio] pad audio configured player=%lu transport=%@ headset %@ (from the input report) -> output path %u (%@), speaker volume 0x%02x, headset volume 0x%02x, speaker pre-amp %@, speaker channels %@, pad endpoint open=%d",
        (unsigned long)player, transport, headset ? @"present" : @"absent", headset ? 0u : 3u, headset ? @"headset left/right, speaker muted" : @"speaker, right channel, headset muted",
        speakerVolume, headsetVolume, headset ? @"0 dB" : @"+6 dB", headset ? @"headset mix (DS5PadMix.h)" : @"speaker mix (DS5PadMix.h)", endpoint ? 1 : 0);
    if ([self padAudioSelfTestWanted] && !_padAudioSelfTestRan && endpoint) [self runPadAudioSelfTestForPlayer:player headset:headset];
}

// ds5PadAudioSelfTest: three beeps at three volume bytes on whichever output is active, each followed by a short buzz on the
// haptics channels, so a tester can say which volume is right and whether the haptics keep working next to the speaker.
- (void)runPadAudioSelfTestForPlayer:(NSUInteger)player headset:(BOOL)headset {
    _padAudioSelfTestRan = YES;
    Ds5HapticsAudioRenderer *renderer = _ds5HapticsAudioRenderer;
    NSArray<NSNumber *> *levels = headset ? @[@0x20, @0x40, @0x58] : @[@0x3d, @0x50, @0x64];
    const uint8_t speakerVolume = (uint8_t)PadAudioDefault(@"ds5PadSpeakerVolume", 0x64, 0, 0xff);
    const uint8_t headsetVolume = (uint8_t)PadAudioDefault(@"ds5PadHeadsetVolume", 0x58, 0, 0x7f);
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        ControllerSupport *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        Log(LOG_I, @"[ds5-audio] SELF TEST start: 3 beeps on the %@, then a restore", headset ? @"headset" : @"pad speaker");
        double phase = 0.0;
        for (int step = 0; step < 3; step++) {
            const uint8_t level = levels[step].unsignedCharValue;
            dispatch_sync(dispatch_get_main_queue(), ^{
                [strongSelf writePadAudioBytesForPlayer:player headset:headset
                                          speakerVolume:headset ? speakerVolume : level
                                          headsetVolume:headset ? level : headsetVolume];
            });
            usleep(300000);
            Log(LOG_I, @"[ds5-audio] SELF TEST beep %d of 3 on the %@ at volume byte 0x%02x, then a 0.3 s buzz on the haptics",
                step + 1, headset ? @"headset" : @"speaker", level);
            // 0.6 s of 880 Hz on the speaker pair, then 0.3 s of 170 Hz on the haptics pair, then 0.6 s of silence.
            for (int chunk = 0; chunk < 150; chunk++) {
                int16_t speaker[480 * 2] = {0}, haptics[480 * 2] = {0};
                const BOOL beep = chunk < 60, buzz = chunk >= 60 && chunk < 90;
                for (int frame = 0; frame < 480; frame++) {
                    const double time = (double)(chunk * 480 + frame) / 48000.0;
                    if (beep) { const int16_t v = (int16_t)lrint(sin(2.0 * M_PI * 880.0 * time) * 0.5 * 32767.0); speaker[frame * 2] = v; speaker[frame * 2 + 1] = v; }
                    if (buzz) { const int16_t v = (int16_t)lrint(sin(2.0 * M_PI * 170.0 * time) * 0.7 * 32767.0); haptics[frame * 2] = v; haptics[frame * 2 + 1] = v; }
                }
                for (int attempt = 0; attempt < 40 && ![renderer playSpeaker:speaker haptics:haptics frames:480]; attempt++) usleep(5000);
                usleep(9500);
            }
            (void)phase;
        }
        dispatch_sync(dispatch_get_main_queue(), ^{
            [strongSelf writePadAudioBytesForPlayer:player headset:headset speakerVolume:speakerVolume headsetVolume:headsetVolume];
        });
        Log(LOG_I, @"[ds5-audio] SELF TEST done; pad audio bytes restored to speaker 0x%02x headset 0x%02x", speakerVolume, headsetVolume);
    });
}

- (void)applyDualSenseOutputExtension:(const LI_DS5_OUTPUT_EXTENSION *)output {
    if (output == NULL) return;
    const LI_DS5_OUTPUT_EXTENSION copy = *output;
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakSelf.shouldSendInputEvents) [weakSelf applyDualSenseOutputExtension:&copy];
        });
        return;
    }
    const unsigned short controllerNumber = copy.controllerNumber;
    if (controllerNumber >= 16 || !ControllerIsFeedbackTarget(self, controllerNumber)) return;
    const uint32_t valid = copy.validMask;

    if (self.ds5ApplyHostLights) {
        if (valid & LI_DS5_OUT_PLAYER_LEDS) {
            // An empty mask is "no value" until the game has set a pattern: the host's initial snapshot and
            // a default message carry one, and must not clear the number the pad shows from connect.
            if (ds5_player_led_request_applies(valid, copy.playerLedMask, _gameLEDSet[controllerNumber])) {
                _gameLEDSet[controllerNumber] = copy.playerLedMask != 0;
                _gameLEDMask[controllerNumber] = copy.playerLedMask;
                [self applyPlayerLEDMask:copy.playerLedMask forPlayer:controllerNumber];
            } else {
                Log(LOG_I, @"[ds5-ext] player LEDs mask=0x%02x ignored: no pattern from the game yet, keeping the connect-time number",
                    copy.playerLedMask);
            }
        }
        if (valid & LI_DS5_OUT_MUTE_LED) _gameMuteLED[controllerNumber] = copy.muteLed;
        uint8_t flag1 = 0, flag2 = 0;
        ds5_ext_light_flags(&copy, &flag1, &flag2);
        // The brightness byte takes the values 0 (full), 1 (medium) and 2 (dim); it is not a 0 to 255
        // level. Anything else is not a value the pad accepts and is left alone.
        if ((valid & LI_DS5_OUT_LIGHTBAR_BRIGHTNESS) != 0 && !(flag2 & DS5_FLAG2_LIGHT_BRIGHTNESS)) {
            Log(LOG_W, @"[ds5-ext] lightbar brightness %u is outside 0 to 2 and was not applied", copy.lightbarBrightness);
        }
        if (flag1 != 0 || flag2 != 0) {
            [self writeDualSenseFeedback:controllerNumber flag0:0 flag1:flag1 flag2:flag2
                                  update:^(AlkDs5Feedback *feedback) { ds5_ext_apply_lights(feedback, &copy, flag1, flag2); }];
        }
    }

    if (self.ds5ApplyHostAudio) {
        uint8_t flag0 = 0, flag1 = 0;
        const int limit = (int)MIN(100, MAX(1, self.ds5VolumeLimitPercent > 0 ? self.ds5VolumeLimitPercent : 100));
        ds5_ext_audio_flags(&copy, &flag0, &flag1);
        if ((_padAudioSeen[controllerNumber] || _padSpeakerStream) && (flag0 & 0xf0) != 0) {
            // While the pad plays the host's audio, the speaker and headset volumes and the output path are the client's
            // (configurePadAudioForPlayer:): a value the game or the Windows driver writes, 0 or a small one, would silence
            // the pad. The microphone fields still follow the host.
            Log(LOG_I, @"[ds5-audio] host audio bytes ignored while pad audio runs: flag0&0xf0=0x%02x headphone=0x%02x speaker=0x%02x mic=0x%02x routing=0x%02x",
                flag0 & 0xf0, copy.headphoneVolume, copy.speakerVolume, copy.micVolume, copy.audioRouting);
            flag0 &= (uint8_t)~0xb0u;  // headphone volume, speaker volume and audio control; the microphone volume stays
        }
        if ((flag0 != 0 || flag1 != 0) &&
            ![_rawHID isUSBDeviceForIdentity:[self rawHIDIdentityForPlayer:controllerNumber]]) {
            // No Bluetooth audio path of the pad is known to work, and raw audio writes preceded a pad
            // hang on a test pad: the speaker, headset and microphone fields are written to a USB
            // pad only.
            if (!_loggedBluetoothAudioSkipped) {
                _loggedBluetoothAudioSkipped = YES;
                Log(LOG_W, @"[ds5-ext] audio controls from the host are not written over Bluetooth (valid=0x%02x); connect the pad by USB", valid);
            }
            flag0 = flag1 = 0;
        }
        if (flag0 != 0 || flag1 != 0) {
            [self writeDualSenseFeedback:controllerNumber flag0:flag0 flag1:flag1 flag2:0
                                  update:^(AlkDs5Feedback *feedback) { ds5_ext_apply_audio(feedback, &copy, flag0, flag1, limit); }];
        }
        Log(LOG_I, @"[ds5-ext] output extension player=%hu valid=0x%02x applied audio flags=0x%02x/0x%02x", controllerNumber, valid, flag0, flag1);
    }
}

- (void)setDualSensePlayerLEDs:(unsigned short)controllerNumber
                           mask:(unsigned char)mask
                        muteLED:(unsigned char)muteLED {
    if (controllerNumber >= 16 || !ControllerIsFeedbackTarget(self, controllerNumber)) return;
    LI_DS5_OUTPUT_EXTENSION output = {.controllerNumber = controllerNumber,
        .validMask = LI_DS5_OUT_PLAYER_LEDS | LI_DS5_OUT_MUTE_LED, .playerLedMask = mask, .muteLed = muteLED};
    [self applyDualSenseOutputExtension:&output];
}

- (void)setDualSenseAudioControls:(unsigned short)controllerNumber
                    speakerVolume:(unsigned char)speakerVolume
                  headphoneVolume:(unsigned char)headphoneVolume
                       micVolume:(unsigned char)micVolume
                     audioControl:(unsigned char)audioControl
                    audioControl2:(unsigned char)audioControl2
                          micMute:(BOOL)micMute {
    if (controllerNumber >= 16 || !ControllerIsFeedbackTarget(self, controllerNumber)) return;
    // The second audio control byte has no wire field; it is written directly.
    if (audioControl2 != 0 && !_padAudioSeen[controllerNumber] && !_padSpeakerStream) {
        [self writeDualSenseFeedback:controllerNumber flag0:0 flag1:DS5_FLAG1_AUDIO_CONTROL2 flag2:0
                              update:^(AlkDs5Feedback *feedback) { feedback->audio_control2 = audioControl2; }];
    }
    LI_DS5_OUTPUT_EXTENSION output = {.controllerNumber = controllerNumber,
        .validMask = LI_DS5_OUT_SPEAKER_VOLUME | LI_DS5_OUT_HEADPHONE_VOLUME | LI_DS5_OUT_MIC_VOLUME |
                     LI_DS5_OUT_AUDIO_ROUTING | LI_DS5_OUT_MIC_MUTE,
        .speakerVolume = speakerVolume, .headphoneVolume = headphoneVolume, .micVolume = micVolume,
        .audioRouting = audioControl, .micMute = micMute ? 1u : 0u};
    [self applyDualSenseOutputExtension:&output];
}

-(void) setAdaptiveTriggers:(unsigned short)controllerNumber
                 eventFlags:(unsigned char)eventFlags
                   typeLeft:(unsigned char)typeLeft
                  typeRight:(unsigned char)typeRight
                       left:(const unsigned char *)left
                      right:(const unsigned char *)right
{
    if (!ControllerIsFeedbackTarget(self, controllerNumber)) {
        return;
    }
    AlkDs5Feedback coreFeedback = _hasDS5Feedback[controllerNumber] ? _lastDS5Feedback[controllerNumber] :
        (AlkDs5Feedback){.struct_size = sizeof(coreFeedback), .abi = ALK_DS5_CORE_ABI_VERSION, .device_index = 0};
    // On the wire an effect is the type byte and ten parameters; 0x04 and 0x08 enable the right and left trigger.
    coreFeedback.valid_flag0 = 0u;
    coreFeedback.valid_flag1 = 0u;
    coreFeedback.valid_flag2 = 0u;
    if ((eventFlags & DS_EFFECT_LEFT_TRIGGER) != 0 && left != NULL) {
        coreFeedback.valid_flag0 |= 0x08u;
        coreFeedback.left_trigger.mode = ALK_DS5_TRIGGER_RAW;
        coreFeedback.left_trigger.raw[0] = typeLeft;
        memcpy(coreFeedback.left_trigger.raw + 1, left, DS_EFFECT_PAYLOAD_SIZE);
    }
    if ((eventFlags & DS_EFFECT_RIGHT_TRIGGER) != 0 && right != NULL) {
        coreFeedback.valid_flag0 |= 0x04u;
        coreFeedback.right_trigger.mode = ALK_DS5_TRIGGER_RAW;
        coreFeedback.right_trigger.raw[0] = typeRight;
        memcpy(coreFeedback.right_trigger.raw + 1, right, DS_EFFECT_PAYLOAD_SIZE);
    }
    uint8_t coreReport[ALK_DS5_USB_OUTPUT_REPORT_BYTES] = {0};
    size_t coreReportLength = 0;
    if (alk_ds5_build_output_report(&coreFeedback, coreReport, sizeof(coreReport), &coreReportLength) == ALK_DS5_OK) {
        (void)[self withDS5CoreForPlayer:controllerNumber call:^AlkDs5Error(AlkDs5Core *core) { return alk_ds5_core_submit_feedback(core, &coreFeedback); }];
        _lastDS5Feedback[controllerNumber] = coreFeedback; _hasDS5Feedback[controllerNumber] = YES;
        if ([_rawHID sendOutputReport:coreReport length:coreReportLength playerIdentity:[self rawHIDIdentityForPlayer:controllerNumber]]) return;
    }
    // A missing raw identity is an explicit capability loss for DS5 effects.
}

-(void) setMotionEventState:(unsigned short)controllerNumber
                  motionType:(unsigned char)motionType
                reportRateHz:(unsigned short)reportRateHz
{
    if (self.controllerMotionMode == 2 || !ControllerIsFeedbackTarget(self, controllerNumber)) {
        return;
    }
    Controller *controller = [_controllers objectForKey:@(controllerNumber)];
    GCController *gamepad = controller.gamepad;
    if (gamepad == nil) {
        return;
    }
    GCMotion *motion = gamepad.motion;
    if (motion == nil) {
        return;
    }

    // The host asks for the accelerometer and the gyro separately, so both requests are kept
    // and one handler serves them; a handler per request would replace the other one.
    // Tuning key 101: the client never reports faster than the cap (the host's request is the other limit).
    const unsigned short hostRequestedHz = reportRateHz;
    reportRateHz = (unsigned short)ds5_capped_report_rate(hostRequestedHz, (int)self.reportRateCapHz);
    BOOL anyRequested = NO;
    @synchronized (controller) {
        if (motionType == LI_MOTION_TYPE_ACCEL) {
            controller.accelReportRateHz = reportRateHz;
            controller.lastAccelReportTime = 0;
        } else if (motionType == LI_MOTION_TYPE_GYRO) {
            controller.gyroReportRateHz = reportRateHz;
            controller.lastGyroReportTime = 0;
        } else {
            return;
        }
        anyRequested = controller.accelReportRateHz > 0 || controller.gyroReportRateHz > 0;
    }

    if (controllerNumber < 16) {
        os_unfair_lock_lock(&_ds5CoreLock);
        _motionGyroRate[controllerNumber] = controller.gyroReportRateHz;
        _motionAccelRate[controllerNumber] = controller.accelReportRateHz;
        _rawLastGyroSent[controllerNumber] = 0.0;
        _rawLastAccelSent[controllerNumber] = 0.0;
        os_unfair_lock_unlock(&_ds5CoreLock);
    }
    Log(LOG_I, @"[ds5-ext] host motion request player=%hu type=%u rate=%huHz source=%ld", controllerNumber,
        (unsigned)motionType, reportRateHz, (long)self.controllerMotionSource);
    if (reportRateHz != hostRequestedHz) {
        Log(LOG_I, @"[ds5-ext] motion report rate capped from %huHz to %huHz by the report rate cap", hostRequestedHz, reportRateHz);
    }

    if (!anyRequested) {
        motion.valueChangedHandler = nil;
        motion.sensorsActive = NO;
        return;
    }

    __weak typeof(self) weakSelf = self;
    __weak Controller *weakController = controller;
    motion.valueChangedHandler = ^(GCMotion *sample) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        Controller *strongController = weakController;
        if (strongSelf == nil || strongController == nil) {
            return;
        }
        PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(strongSelf);
        // Every sample is counted so the automatic choice can compare the two sources; only the
        // chosen one is sent.
        if (![strongSelf noteGCMotionSampleShouldSend]) {
            return;
        }
        // Nothing is sent while controller delivery is paused; the pause itself sends a zero
        // rotation so the host does not keep turning at the last rate.
        if (inputCtx == NULL || !strongSelf->_shouldSendInputEvents) {
            return;
        }

        // Send at about the rate the host asked for. A sample is due once half the interval has
        // passed: a DualSense over Bluetooth reports every 7.7 ms with some jitter, and anything
        // stricter skips samples and sends at an uneven rate.
        NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
        BOOL sendAccel = NO;
        BOOL sendGyro = NO;
        @synchronized (strongController) {
            unsigned short accelRate = strongController.accelReportRateHz;
            if (ds5_motion_due(now, strongController.lastAccelReportTime, accelRate)) {
                strongController.lastAccelReportTime = now;
                sendAccel = YES;
            }
            unsigned short gyroRate = strongController.gyroReportRateHz;
            if (ds5_motion_due(now, strongController.lastGyroReportTime, gyroRate)) {
                strongController.lastGyroReportTime = now;
                sendGyro = YES;
            }
        }

        // The protocol wants what SDL reports: acceleration in m/s² as the force holding the
        // controller up (+g on Y when it lies flat) and rotation in deg/s, on SDL's gamepad axes
        // (X right, Y out of the face, Z toward the player).
        // GameController reports both sensors on one right-handed frame with X right, Y toward
        // the top edge and Z out of the face, acceleration as the direction of gravity in g and
        // rotation in rad/s. Measured on a DualSense: lying flat reads (0, 0, -1), standing on its
        // grips reads (0, -1, 0), and integrating the rotation rate on these axes reproduces how
        // the gravity reading moves. So both vectors take the same change of axes, (x, z, -y),
        // and the acceleration is negated on top of it.
        if (sendAccel) {
            GCAcceleration acceleration = sample.acceleration;
            AlkDs5MotionObservation motionObservation = {
                .struct_size = sizeof(motionObservation), .abi = ALK_DS5_CORE_ABI_VERSION,
                .device_index = 0, .sequence = (uint64_t)now * 1000u,
                .gyro = {0, 0, 0},
                .accelerometer = {(int16_t)lrintf(-acceleration.x * 1000.0f),
                                  (int16_t)lrintf(-acceleration.z * 1000.0f),
                                  (int16_t)lrintf(acceleration.y * 1000.0f)},
                .sensor_timestamp = (uint32_t)lrint(now * 1000000.0)};
            (void)[strongSelf withDS5CoreForPlayer:(NSUInteger)strongController.playerIndex call:^AlkDs5Error(AlkDs5Core *core) { return alk_ds5_core_submit_motion(core, &motionObservation); }];
            float protocolAccel[3];
            ds5_gc_accel_to_protocol(acceleration.x, acceleration.y, acceleration.z, protocolAccel);
            LiSendControllerMotionEventCtx(inputCtx, (uint8_t)strongController.playerIndex, LI_MOTION_TYPE_ACCEL,
                                           protocolAccel[0], protocolAccel[1], protocolAccel[2]);
        }
        if (sendGyro && sample.hasRotationRate) {
            static const double kRadiansToDegrees = 57.29577951308232;
            GCRotationRate rotation = sample.rotationRate;
            AlkDs5MotionObservation motionObservation = {
                .struct_size = sizeof(motionObservation), .abi = ALK_DS5_CORE_ABI_VERSION,
                .device_index = 0, .sequence = (uint64_t)now * 1000u,
                .gyro = {(int16_t)lrintf(rotation.x * 1000.0f),
                         (int16_t)lrintf(rotation.z * 1000.0f),
                         (int16_t)lrintf(-rotation.y * 1000.0f)},
                .accelerometer = {0, 0, 0}, .sensor_timestamp = (uint32_t)lrint(now * 1000000.0)};
            (void)[strongSelf withDS5CoreForPlayer:(NSUInteger)strongController.playerIndex call:^AlkDs5Error(AlkDs5Core *core) { return alk_ds5_core_submit_motion(core, &motionObservation); }];
            [strongSelf noteDS5GCGyroPeak:MAX(fabs(rotation.x), MAX(fabs(rotation.y), fabs(rotation.z))) * kRadiansToDegrees];
            float protocolGyro[3];
            ds5_gc_gyro_to_protocol(rotation.x, rotation.y, rotation.z, protocolGyro);
            strongSelf->_mlGCRot[0] = rotation.x; strongSelf->_mlGCRot[1] = rotation.y; strongSelf->_mlGCRot[2] = rotation.z;
            strongSelf->_mlGCAcc[0] = sample.acceleration.x; strongSelf->_mlGCAcc[1] = sample.acceleration.y; strongSelf->_mlGCAcc[2] = sample.acceleration.z;
            for (int axis = 0; axis < 3; axis++) strongSelf->_mlGCProto[axis] = protocolGyro[axis];
            strongSelf->_mlGCValid = YES;
            [strongSelf noteGyroSent];
            const float gyroGain = (float)strongSelf.gyroSensitivity;
            LiSendControllerMotionEventCtx(inputCtx, (uint8_t)strongController.playerIndex, LI_MOTION_TYPE_GYRO,
                                           protocolGyro[0] * gyroGain, protocolGyro[1] * gyroGain, protocolGyro[2] * gyroGain);
        }
    };
    motion.sensorsActive = YES;
}

-(void) updateLeftStick:(Controller*)controller x:(short)x y:(short)y
{
    @synchronized(controller) {
        controller.lastLeftStickX = ApplyStickCalibration(
            x, y, self.gamepadDeadzone, self.controllerLeftCenterX,
            self.controllerLeftCenterY, self.controllerLeftGain);
        controller.lastLeftStickY = ApplyStickCalibrationY(
            x, y, self.gamepadDeadzone, self.controllerLeftCenterX,
            self.controllerLeftCenterY, self.controllerLeftGain);
    }
}

-(void) updateRightStick:(Controller*)controller x:(short)x y:(short)y
{
    @synchronized(controller) {
        controller.lastRightStickX = ApplyStickCalibration(
            x, y, self.gamepadDeadzone, self.controllerRightCenterX,
            self.controllerRightCenterY, self.controllerRightGain);
        controller.lastRightStickY = ApplyStickCalibrationY(
            x, y, self.gamepadDeadzone, self.controllerRightCenterX,
            self.controllerRightCenterY, self.controllerRightGain);
    }
}

-(void) updateLeftTrigger:(Controller*)controller left:(unsigned char)left
{
    @synchronized(controller) {
        controller.lastLeftTrigger = left;
    }
}

-(void) updateRightTrigger:(Controller*)controller right:(unsigned char)right
{
    @synchronized(controller) {
        controller.lastRightTrigger = right;
    }
}

-(void) updateTriggers:(Controller*) controller left:(unsigned char)left right:(unsigned char)right
{
    @synchronized(controller) {
        controller.lastLeftTrigger = left;
        controller.lastRightTrigger = right;
    }
}

-(void) handleSpecialCombosReleased:(Controller*)controller releasedButtons:(int)releasedButtons
{
    [self->_debouncers enumerateKeysAndObjectsUsingBlock:^(NSNumber * _Nonnull keyFlag, NSMutableDictionary<NSNumber *,ButtonDebouncer *> * _Nonnull debouncers, BOOL * _Nonnull stop) {
        ButtonDebouncer *debouncer = debouncers[@(controller.playerIndex)];
        [debouncer handleRelease:controller releasedButtons:releasedButtons];
    }];
}

-(void) handleSpecialCombosPressed:(Controller*)controller pressedButtons:(int)pressedButtons
{
    [self->_debouncers enumerateKeysAndObjectsUsingBlock:^(NSNumber * _Nonnull keyFlag, NSMutableDictionary<NSNumber *,ButtonDebouncer *> * _Nonnull debouncers, BOOL * _Nonnull stop) {
        ButtonDebouncer *debouncer = debouncers[@(controller.playerIndex)];
        [debouncer handlePress:controller pressedButtons:pressedButtons];
    }];
}

-(void) updateButtonFlags:(Controller*)controller flags:(int)flags
{
    @synchronized(controller) {
        controller.lastButtonFlags = flags;

        // This must be called before handleSpecialCombosPressed
        // because we clear the original button flags there
        int releasedButtons = (controller.lastButtonFlags ^ flags) & ~flags;
        int pressedButtons = (controller.lastButtonFlags ^ flags) & flags;

        [self handleSpecialCombosReleased:controller releasedButtons:releasedButtons];

        [self handleSpecialCombosPressed:controller pressedButtons:pressedButtons];
    }
}

-(void) setButtonFlag:(Controller*)controller flags:(int)flags
{
    @synchronized(controller) {
        controller.lastButtonFlags |= flags;
        [self handleSpecialCombosPressed:controller pressedButtons:flags];
    }
}

-(void) clearButtonFlag:(Controller*)controller flags:(int)flags
{
    @synchronized(controller) {
        controller.lastButtonFlags &= ~flags;
        [self handleSpecialCombosReleased:controller releasedButtons:flags];
    }
}

// How often a controller callback found no controller, logged at most once a second.
- (void)noteOrphanUpdate {
    static _Atomic unsigned long sOrphans;
    static _Atomic CFAbsoluteTime sLast;
    const unsigned long count = atomic_fetch_add(&sOrphans, 1) + 1;
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - atomic_load(&sLast) >= 1.0) {
        atomic_store(&sLast, now);
        Log(LOG_W, @"[controller] update dropped: no controller object for the callback (total %lu)", count);
    }
}

-(void) updateFinished:(Controller*)controller
{
    if (!_shouldSendInputEvents) {
        return;
    }
    // A callback that found no controller must not announce or update one: the arrival would create
    // a pad on the host (nil reads as player 0) and every later event would repeat it.
    if (controller == nil) {
        [self noteOrphanUpdate];
        return;
    }
#if !TARGET_OS_IPHONE
    if (controller.gamepad == nil) return;
#endif

    @synchronized(controller) {
        // Quit Combo: Start+Select+L1+R1
        // Note: ButtonDebouncer converts Start+Select to SPECIAL_FLAG (Guide)
        // So we check for Guide + L1 + R1
        int quitFlags = SPECIAL_FLAG | LB_FLAG | RB_FLAG;
        if (self.controllerShortcutHandler == nil && (controller.lastButtonFlags & quitFlags) == quitFlags) {
             dispatch_async(dispatch_get_main_queue(), ^{
                 [[NSNotificationCenter defaultCenter] postNotificationName:HIDGamepadQuitNotification object:nil];
             });
            // Clear flags to avoid sending
            controller.lastButtonFlags = 0;
        }

        if (controller.isMouseMode) {
            // Don't send controller events while in mouse mode
            return;
        }

        // Standard Controller Mode
        [_controllerStreamLock lock];

        PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
        if (!inputCtx) {
            [_controllerStreamLock unlock];
            return;
        }

        if (!controller.controllerAnnounced) {
            uint8_t controllerType = LI_CTYPE_UNKNOWN;
            uint16_t capabilities = LI_CCAP_ANALOG_TRIGGERS | LI_CCAP_RUMBLE;
            uint32_t supportedButtonFlags = A_FLAG | B_FLAG | X_FLAG | Y_FLAG |
                                             UP_FLAG | DOWN_FLAG | LEFT_FLAG | RIGHT_FLAG |
                                             LB_FLAG | RB_FLAG | PLAY_FLAG | BACK_FLAG |
                                             LS_CLK_FLAG | RS_CLK_FLAG | SPECIAL_FLAG;
            GCExtendedGamepad *extended = controller.gamepad.extendedGamepad;
            BOOL hasTouchpad = [extended isKindOfClass:[GCDualSenseGamepad class]] ||
                               [extended isKindOfClass:[GCDualShockGamepad class]];
            // The arrival names what this pad is. The session's declared gamepad= value (one answer for the whole
            // session, ds5 as soon as a DualSense exists) must not decide it: an Xbox pad was announced as a
            // PlayStation pad that way (#139). It is the answer only for a pad whose maker is not known.
            unsigned declaredType = LI_CTYPE_UNKNOWN;
            if ([self.clientGamepad isEqualToString:@"x360"]) {
                declaredType = LI_CTYPE_XBOX;
            } else if ([self.clientGamepad isEqualToString:@"ds4"] ||
                       [self.clientGamepad isEqualToString:@"ds5"]) {
                declaredType = LI_CTYPE_PS;
            } else if (self.controllerVirtualType == 1) {
                declaredType = LI_CTYPE_XBOX;
            } else if (self.controllerVirtualType == 2) {
                declaredType = LI_CTYPE_PS;
            }
            const pad_family family = ControllerPadFamily(controller.gamepad);
            controllerType = (uint8_t)pad_wire_type(family, hasTouchpad ? LI_CTYPE_PS : declaredType);
            BOOL allowsPlayStationExtensions = controllerType != LI_CTYPE_XBOX && controllerType != LI_CTYPE_NINTENDO;
            if (!hasTouchpad) supportedButtonFlags |= TOUCHPAD_FLAG;
            if (hasTouchpad && allowsPlayStationExtensions) {
                capabilities |= LI_CCAP_TOUCHPAD;
                BOOL isDualSense = [extended isKindOfClass:GCDualSenseGamepad.class];
                if (isDualSense) {
                    capabilities |= LI_CCAP_DUALSENSE_IDENTITY;
                }
                NSString *rawIdentity = [self rawHIDIdentityForPlayer:controller.playerIndex];
                const BOOL bluetoothTransport = [[self->_rawHID transportNameForIdentity:rawIdentity] isEqualToString:@"bluetooth"];
                const BOOL bluetoothPadAudio = bluetoothTransport && [Ds5HapticsAudioRenderer padSpeakerEnabled];
                const BOOL bluetoothFullPcm = bluetoothTransport &&
                    ds5_bluetooth_requests_full_pcm((int)_ds5BtOutput, [self bluetoothHapticsMode]);
                if (isDualSense && self.controllerHapticsMode == 0 &&
                    (([Ds5HapticsAudioRenderer usbPcmRequested] && [Ds5HapticsAudioRenderer hasPhysicalEndpoint]) || bluetoothPadAudio || bluetoothFullPcm)) {
                    capabilities |= LI_CCAP_DS5_HAPTICS_PCM;
                }
                supportedButtonFlags |= TOUCHPAD_FLAG | MISC_FLAG;  // MISC_FLAG: the Mute button, read from the raw report
            } else if (!hasTouchpad && allowsPlayStationExtensions && self.advertiseTouchpadForShortcut) {
                capabilities |= LI_CCAP_TOUCHPAD;
            }
            if (controller.gamepad.motion != nil && allowsPlayStationExtensions) {
                capabilities |= LI_CCAP_ACCEL | LI_CCAP_GYRO;
            }
            if (controller.gamepad.battery != nil) {
                capabilities |= LI_CCAP_BATTERY_STATE;
            }
            if (controller.gamepad.light != nil && allowsPlayStationExtensions) {
                capabilities |= LI_CCAP_RGB_LED;
            }
            LiSendControllerArrivalEventCtx(inputCtx, (uint8_t)controller.playerIndex,
                                            ds5_pad_active_mask((unsigned)_controllerNumbers),
                                            controllerType, supportedButtonFlags, capabilities);
            LogControllerMappingDiagnostics(controller, controllerType, supportedButtonFlags, capabilities, self);
            controller.controllerAnnounced = YES;
            // The pad's mute LED may have been left on by an earlier run; the virtual device starts with it off.
            if (hasTouchpad && self.ds5ApplyHostLights && controller.playerIndex >= 0 && controller.playerIndex < 16) {
                [self assertMuteLEDForPlayer:(unsigned short)controller.playerIndex];
            }
            Log(LOG_I, @"[controller-send] arrival player=%ld mask=0x%x type=%u capabilities=%u gamepad=%p",
                (long)controller.playerIndex, (unsigned)ds5_pad_active_mask((unsigned)_controllerNumbers),
                (unsigned)controllerType, (unsigned)capabilities, (__bridge void *)controller.gamepad);

            if (controller.gamepad.battery != nil) {
                GCDeviceBattery *battery = controller.gamepad.battery;
                uint8_t batteryState = LI_BATTERY_STATE_UNKNOWN;
                switch (battery.batteryState) {
                    case GCDeviceBatteryStateDischarging: batteryState = LI_BATTERY_STATE_DISCHARGING; break;
                    case GCDeviceBatteryStateCharging: batteryState = LI_BATTERY_STATE_CHARGING; break;
                    case GCDeviceBatteryStateFull: batteryState = LI_BATTERY_STATE_FULL; break;
                    default: break;
                }
                uint8_t percentage = battery.batteryLevel >= 0.0f && battery.batteryLevel <= 1.0f
                    ? (uint8_t)lrintf(battery.batteryLevel * 100.0f)
                    : LI_BATTERY_PERCENTAGE_UNKNOWN;
                LiSendControllerBatteryEventCtx(inputCtx, (uint8_t)controller.playerIndex,
                                                batteryState, percentage);
            }
        }

        ControllerGamepadState state = {
            .buttons = ds5_merge_mute_flag((uint32_t)controller.lastButtonFlags, controller.rawMuteButton),
            .leftTrigger = controller.lastLeftTrigger, .rightTrigger = controller.lastRightTrigger,
            .leftX = controller.lastLeftStickX, .leftY = controller.lastLeftStickY,
            .rightX = controller.lastRightStickX, .rightY = controller.lastRightStickY
        };
        AlkDs5State coreState = {
            .struct_size = sizeof(coreState), .abi = ALK_DS5_CORE_ABI_VERSION,
            .device_index = 0,
            .buttons = state.buttons, .hat = 0,
            .left_trigger = state.leftTrigger, .right_trigger = state.rightTrigger,
            .left_x = (uint8_t)(((int)state.leftX + 32768) >> 8),
            .left_y = (uint8_t)(((int)state.leftY + 32768) >> 8),
            .right_x = (uint8_t)(((int)state.rightX + 32768) >> 8),
            .right_y = (uint8_t)(((int)state.rightY + 32768) >> 8)};
        // Core bookkeeping never decides whether input reaches the host.
        const NSUInteger corePlayer = (NSUInteger)controller.playerIndex;
        (void)[self withDS5CoreForPlayer:corePlayer call:^AlkDs5Error(AlkDs5Core *core) {
            AlkDs5State sequenced = coreState;
            sequenced.sequence = ++self->_ds5Sequence[corePlayer];
            AlkDs5Event coreEvent = {.struct_size = sizeof(coreEvent), .abi = ALK_DS5_CORE_ABI_VERSION};
            return alk_ds5_core_submit_state(core, &sequenced, &coreEvent);
        }];
        uint64_t routing = [self evaluateControllerShortcuts:controller];
        uint32_t consumed = ControllerShortcutProtocolMask(ControllerShortcutRouteConsumed(routing));
        uint32_t replayed = ControllerShortcutProtocolMask(ControllerShortcutRouteReplay(routing));
        state.buttons &= ~consumed;
        state.buttons |= replayed & ~(CONTROLLER_SHORTCUT_LEFT_TRIGGER_MARKER | CONTROLLER_SHORTCUT_RIGHT_TRIGGER_MARKER);
        if (ControllerShortcutRouteTouchpad(routing)) state.buttons |= TOUCHPAD_FLAG;
        if (consumed & CONTROLLER_SHORTCUT_LEFT_TRIGGER_MARKER) state.leftTrigger = 0;
        if (consumed & CONTROLLER_SHORTCUT_RIGHT_TRIGGER_MARKER) state.rightTrigger = 0;
        if (replayed & CONTROLLER_SHORTCUT_LEFT_TRIGGER_MARKER) state.leftTrigger = 0xFF;
        if (replayed & CONTROLLER_SHORTCUT_RIGHT_TRIGGER_MARKER) state.rightTrigger = 0xFF;
        if (controller.hasSentGamepadState && ControllerGamepadStateEqual(controller.sentGamepadState, state)) {
            [_controllerStreamLock unlock];
            return;
        }
        if (!_shouldSendInputEvents) { [_controllerStreamLock unlock]; return; }
        controller.sentGamepadState = state;
        controller.hasSentGamepadState = YES;
        [self noteDS5InputSent];
        if (_multiController) {
            LiSendMultiControllerEventCtx(inputCtx,
                                          controller.playerIndex,
                                          ds5_pad_active_mask((unsigned)_controllerNumbers),
                                          state.buttons,
                                          state.leftTrigger,
                                          state.rightTrigger,
                                          controller.lastLeftStickX,
                                          controller.lastLeftStickY,
                                          controller.lastRightStickX,
                                          controller.lastRightStickY);
        }
        else {
            LiSendControllerEventCtx(inputCtx,
                                     state.buttons,
                                     state.leftTrigger,
                                     state.rightTrigger,
                                     controller.lastLeftStickX,
                                     controller.lastLeftStickY,
                                     controller.lastRightStickX,
                                     controller.lastRightStickY);
        }

        [_controllerStreamLock unlock];
    }
}

#if TARGET_OS_IPHONE
+(BOOL) hasKeyboardOrMouse {
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        return GCMouse.mice.count > 0 || GCKeyboard.coalescedKeyboard != nil;
    }
    else {
        return NO;
    }
}
#endif

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

-(void) unregisterControllerCallbacks:(GCController*) controller
{
    if (controller != NULL) {
        controller.controllerPausedHandler = NULL;

        if (controller.extendedGamepad != NULL) {
            controller.extendedGamepad.valueChangedHandler = NULL;
            if (@available(macOS 11.0, *)) {
                if ([controller.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]]) {
                    GCDualSenseGamepad *dualSense = (GCDualSenseGamepad *)controller.extendedGamepad;
                    dualSense.touchpadPrimary.valueChangedHandler = nil;
                    dualSense.touchpadSecondary.valueChangedHandler = nil;
                    dualSense.touchpadButton.pressedChangedHandler = nil;
                } else if ([controller.extendedGamepad isKindOfClass:[GCDualShockGamepad class]]) {
                    GCDualShockGamepad *dualShock = (GCDualShockGamepad *)controller.extendedGamepad;
                    dualShock.touchpadPrimary.valueChangedHandler = nil;
                    dualShock.touchpadSecondary.valueChangedHandler = nil;
                    dualShock.touchpadButton.pressedChangedHandler = nil;
                }
                for (GCControllerTouchpad *touchpad in controller.physicalInputProfile.allTouchpads) {
                    touchpad.touchDown = nil;
                    touchpad.touchMoved = nil;
                    touchpad.touchUp = nil;
                }
            }
        }
        else if (controller.gamepad != NULL) {
            controller.gamepad.valueChangedHandler = NULL;
        }
        if (@available(iOS 13.0, tvOS 13.0, macOS 10.15, *)) {
            controller.motion.valueChangedHandler = nil;
            controller.motion.sensorsActive = NO;
        }
    }
}

-(void) initializeControllerHaptics:(Controller*) controller
{
    controller.lowFreqMotor = [HapticContext createContextForLowFreqMotor:controller.gamepad];
    controller.highFreqMotor = [HapticContext createContextForHighFreqMotor:controller.gamepad];
}

-(void) cleanupControllerHaptics:(Controller*) controller
{
    [controller.lowFreqMotor cleanup];
    [controller.highFreqMotor cleanup];
}

-(void) registerControllerCallbacks:(GCController*) controller
{
    if (controller != NULL) {
        // iOS 13 allows the Start button to behave like a normal button, however
        // older MFi controllers can send an instant down+up event for the start button
        // which means the button will not be down long enough to register on the PC.
        // To work around this issue, use the old controllerPausedHandler if the controller
        // doesn't have a Select button (which indicates it probably doesn't have a proper
        // Start button either).
        BOOL useLegacyPausedHandler = YES;
        if (@available(iOS 13.0, tvOS 13.0, macOS 10.15, *)) {
            if (controller.extendedGamepad != nil &&
                controller.extendedGamepad.buttonOptions != nil) {
                useLegacyPausedHandler = NO;
            }
        }

        if (useLegacyPausedHandler) {
            controller.controllerPausedHandler = ^(GCController *controller) {
                Controller* limeController = [self limeControllerForGC:controller];

                // Get off the main thread
                dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
                    [self setButtonFlag:limeController flags:PLAY_FLAG];
                    [self updateFinished:limeController];

                    // Pause for 100 ms
                    usleep(100 * 1000);

                    [self clearButtonFlag:limeController flags:PLAY_FLAG];
                    [self updateFinished:limeController];
                });
            };
        }

        __weak typeof(controller) weakController = controller;
        if (controller.extendedGamepad != NULL) {
            controller.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad *gamepad, GCControllerElement *element) {
                Controller* limeController = [self limeControllerForGC:weakController];
                [self evaluateControllerShortcuts:limeController];
                short leftStickX, leftStickY;
                short rightStickX, rightStickY;
                unsigned char leftTrigger, rightTrigger;

                if (limeController.isMouseMode) {
                    // Mouse Toggle and Movement are handled by timer

                    // Mouse Clicks (A = Left, B = Right)
                    BOOL currentA = gamepad.buttonA.pressed && !(ControllerShortcutProtocolMask(ControllerShortcutRouteConsumed(limeController.clientShortcutRouting)) & A_FLAG);
                    BOOL currentB = gamepad.buttonB.pressed && !(ControllerShortcutProtocolMask(ControllerShortcutRouteConsumed(limeController.clientShortcutRouting)) & B_FLAG);
                    BOOL lastA = (limeController.lastMouseModeButtonFlags & A_FLAG) != 0;
                    BOOL lastB = (limeController.lastMouseModeButtonFlags & B_FLAG) != 0;
                    PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);

                    if (currentA != lastA) {
                        if (inputCtx) {
                            LiSendMouseButtonEventCtx(inputCtx, currentA ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, BUTTON_LEFT);
                        }
                        if (currentA) limeController.lastMouseModeButtonFlags |= A_FLAG;
                        else limeController.lastMouseModeButtonFlags &= ~A_FLAG;
                    }
                    if (currentB != lastB) {
                        if (inputCtx) {
                            LiSendMouseButtonEventCtx(inputCtx, currentB ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, BUTTON_RIGHT);
                        }
                        if (currentB) limeController.lastMouseModeButtonFlags |= B_FLAG;
                        else limeController.lastMouseModeButtonFlags &= ~B_FLAG;
                    }
                }

                BOOL suppress = limeController.isMouseMode;

                UPDATE_BUTTON_FLAG(limeController, A_FLAG, suppress ? NO : gamepad.buttonA.pressed);
                UPDATE_BUTTON_FLAG(limeController, B_FLAG, suppress ? NO : gamepad.buttonB.pressed);
                UPDATE_BUTTON_FLAG(limeController, X_FLAG, gamepad.buttonX.pressed);
                UPDATE_BUTTON_FLAG(limeController, Y_FLAG, gamepad.buttonY.pressed);

                UPDATE_BUTTON_FLAG(limeController, UP_FLAG, gamepad.dpad.up.pressed);
                UPDATE_BUTTON_FLAG(limeController, DOWN_FLAG, gamepad.dpad.down.pressed);
                UPDATE_BUTTON_FLAG(limeController, LEFT_FLAG, gamepad.dpad.left.pressed);
                UPDATE_BUTTON_FLAG(limeController, RIGHT_FLAG, gamepad.dpad.right.pressed);

                UPDATE_BUTTON_FLAG(limeController, LB_FLAG, gamepad.leftShoulder.pressed);
                UPDATE_BUTTON_FLAG(limeController, RB_FLAG, gamepad.rightShoulder.pressed);

                // Yay, iOS 12.1 now supports analog stick buttons
                if (@available(iOS 12.1, tvOS 12.1, macOS 10.14.1, *)) {
                    if (gamepad.leftThumbstickButton != nil) {
                        UPDATE_BUTTON_FLAG(limeController, LS_CLK_FLAG, gamepad.leftThumbstickButton.pressed);
                    }
                    if (gamepad.rightThumbstickButton != nil) {
                        UPDATE_BUTTON_FLAG(limeController, RS_CLK_FLAG, gamepad.rightThumbstickButton.pressed);
                    }
                }

                if (@available(iOS 13.0, tvOS 13.0, macOS 10.15, *)) {
                    // For older MFi gamepads, the menu button will already be handled by
                    // the controllerPausedHandler.
                    UPDATE_BUTTON_FLAG(limeController, PLAY_FLAG, gamepad.buttonMenu.pressed && !limeController.menuGesture.consumed);

                    // Options button is optional (only present on Xbox One S and PS4 gamepads)
                    if (gamepad.buttonOptions != nil) {
                        UPDATE_BUTTON_FLAG(limeController, BACK_FLAG, gamepad.buttonOptions.pressed);
                    }
                }

                if (@available(iOS 14.0, tvOS 14.0, macOS 11.0, *)) {
                    if (gamepad.buttonHome != nil) {
                        UPDATE_BUTTON_FLAG(limeController, SPECIAL_FLAG, gamepad.buttonHome.pressed);
                    }
                }

                leftStickX = gamepad.leftThumbstick.xAxis.value * 0x7FFE;
                leftStickY = gamepad.leftThumbstick.yAxis.value * 0x7FFE;

                rightStickX = suppress ? 0 : (gamepad.rightThumbstick.xAxis.value * 0x7FFE);
                rightStickY = suppress ? 0 : (gamepad.rightThumbstick.yAxis.value * 0x7FFE);

                leftTrigger = gamepad.leftTrigger.value * 0xFF;
                rightTrigger = gamepad.rightTrigger.value * 0xFF;

                [self updateLeftStick:limeController x:leftStickX y:leftStickY];
                [self updateRightStick:limeController x:rightStickX y:rightStickY];
                [self updateTriggers:limeController left:leftTrigger right:rightTrigger];
                [self updateFinished:limeController];
            };

            if (@available(macOS 11.0, *)) {
                GCControllerDirectionPad *primary = nil;
                GCControllerDirectionPad *secondary = nil;
                if ([controller.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]]) {
                    GCDualSenseGamepad *dualSense = (GCDualSenseGamepad *)controller.extendedGamepad;
                    primary = dualSense.touchpadPrimary;
                    secondary = dualSense.touchpadSecondary;
                } else if ([controller.extendedGamepad isKindOfClass:[GCDualShockGamepad class]]) {
                    GCDualShockGamepad *dualShock = (GCDualShockGamepad *)controller.extendedGamepad;
                    primary = dualShock.touchpadPrimary;
                    secondary = dualShock.touchpadSecondary;
                }
                GCControllerTouchpad *physicalTouchpad = PhysicalControllerTouchpadForSurface(controller, primary);
                GCControllerTouchpad *secondaryTouchpad = PhysicalControllerTouchpadForSurface(controller, secondary);
                Log(LOG_I, @"[controller] Touchpad callbacks: player=%ld physical=%d primary=%d secondary=%d native=%d",
                    (long)controller.playerIndex,
                    physicalTouchpad != nil,
                    primary != nil,
                    secondary != nil,
                    self.nativeTouchpadEnabled);
                if (physicalTouchpad != nil) {
                    primary.valueChangedHandler = nil;
                    RegisterPhysicalTouchpad(self, [self limeControllerForGC:controller], physicalTouchpad, NO);
                } else if (primary != nil) {
                    Controller *touchController = [self limeControllerForGC:controller];
                    primary.valueChangedHandler = ^(GCControllerDirectionPad *pad, float xValue, float yValue) {
                        (void)pad; (void)xValue; (void)yValue;
                        QueueControllerTouchSnapshot(self, touchController, primary, secondary);
                    };
                }
                if (secondaryTouchpad != nil) {
                    secondary.valueChangedHandler = nil;
                    RegisterPhysicalTouchpad(self, [self limeControllerForGC:controller], secondaryTouchpad, YES);
                } else if (secondary != nil) {
                    Controller *touchController = [self limeControllerForGC:controller];
                    secondary.valueChangedHandler = ^(GCControllerDirectionPad *pad, float xValue, float yValue) {
                        (void)pad; (void)xValue; (void)yValue;
                        QueueControllerTouchSnapshot(self, touchController, primary, secondary);
                    };
                }

                GCControllerButtonInput *touchButton = nil;
                if ([controller.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]]) {
                    touchButton = [(GCDualSenseGamepad *)controller.extendedGamepad touchpadButton];
                } else if ([controller.extendedGamepad isKindOfClass:[GCDualShockGamepad class]]) {
                    touchButton = [(GCDualShockGamepad *)controller.extendedGamepad touchpadButton];
                }
                if (touchButton != nil) {
                    Controller *touchController = [self limeControllerForGC:controller];
                    touchButton.pressedChangedHandler = ^(GCControllerButtonInput *button, float value, BOOL pressed) {
                        (void)button;
                        (void)value;
                        [self evaluateControllerShortcuts:touchController];
                        if (ControllerShortcutProtocolMask(ControllerShortcutRouteConsumed(touchController.clientShortcutRouting)) & TOUCHPAD_FLAG)
                            pressed = NO;
                        if ([self.dualSenseTouchpad claimsTouchpad]) {
                            // The physical click rides on the precision touchpad contacts instead of a controller button.
                            if (self.shouldSendInputEvents) {
                                [self.dualSenseTouchpad setButtonPressed:pressed player:touchController.playerIndex];
                            }
                            return;
                        }
                        PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
                        if (inputCtx != NULL) {
                            if (ControllerTouchpadUsesMouse(self, touchController)) {
                                if (pressed) {
                                    touchController.trackpadPhysicalClickConsumed = YES;
                                    // Mechanical press deflection must not move the
                                    // cursor away from the button being clicked.
                                    touchController.trackpadClickMovementSuppressedUntil = NSProcessInfo.processInfo.systemUptime + 0.05;
                                    // A physical click with the second
                                    // contact down behaves like a secondary
                                    // click, matching the usual trackpad
                                    // convention. Remember the selected
                                    // button until release in case the
                                    // contact is lifted first.
                                }
                                // GC reports the button and touch axes in separate
                                // callbacks. Decide the click after their queued
                                // snapshot, rather than reading a stale contact bit.
                                if (physicalTouchpad == nil && primary != nil)
                                    QueueControllerTouchSnapshot(self, touchController, primary, secondary);
                                NSUInteger generation = touchController.trackpadGestureGeneration;
                                dispatch_async(dispatch_get_main_queue(), ^{
                                    if (generation != touchController.trackpadGestureGeneration ||
                                        !self.shouldSendInputEvents ||
                                        !ControllerTouchpadUsesMouse(self, touchController)) return;
                                    PML_INPUT_STREAM_CONTEXT input = ControllerInputContext(self);
                                    if (input == NULL) return;
                                    if (pressed) {
                                        ControllerTrackpadGesture state = touchController.trackpadGesture;
                                        BOOL twoFingers = ControllerTrackpadSecondaryClick(state,
                                            NSProcessInfo.processInfo.systemUptime, touchController.trackpadTouchEnded);
                                        touchController.trackpadMouseButton = twoFingers ? BUTTON_RIGHT : BUTTON_LEFT;
                                        Log(LOG_I, @"[controller-touch] Physical click player=%d contacts=%u button=%d",
                                            touchController.playerIndex, state.contacts, touchController.trackpadMouseButton);
                                    }
                                    int buttonCode = touchController.trackpadMouseButton;
                                    if (buttonCode == 0) return;
                                    LiSendMouseButtonEventCtx(input,
                                        pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, buttonCode);
                                    if (!pressed) {
                                        touchController.trackpadMouseButton = 0;
                                        touchController.trackpadClickMovementSuppressedUntil = NSProcessInfo.processInfo.systemUptime + 0.10;
                                    }
                                });
                            } else {
                                UPDATE_BUTTON_FLAG(touchController, TOUCHPAD_FLAG, pressed);
                                [self updateFinished:touchController];
                            }
                        }
                    };
                }
            }
        }
        else if (controller.gamepad != NULL) {
            controller.gamepad.valueChangedHandler = ^(GCGamepad *gamepad, GCControllerElement *element) {
                Controller* limeController = [self limeControllerForGC:weakController];
                UPDATE_BUTTON_FLAG(limeController, A_FLAG, gamepad.buttonA.pressed);
                UPDATE_BUTTON_FLAG(limeController, B_FLAG, gamepad.buttonB.pressed);
                UPDATE_BUTTON_FLAG(limeController, X_FLAG, gamepad.buttonX.pressed);
                UPDATE_BUTTON_FLAG(limeController, Y_FLAG, gamepad.buttonY.pressed);

                UPDATE_BUTTON_FLAG(limeController, UP_FLAG, gamepad.dpad.up.pressed);
                UPDATE_BUTTON_FLAG(limeController, DOWN_FLAG, gamepad.dpad.down.pressed);
                UPDATE_BUTTON_FLAG(limeController, LEFT_FLAG, gamepad.dpad.left.pressed);
                UPDATE_BUTTON_FLAG(limeController, RIGHT_FLAG, gamepad.dpad.right.pressed);

                UPDATE_BUTTON_FLAG(limeController, LB_FLAG, gamepad.leftShoulder.pressed);
                UPDATE_BUTTON_FLAG(limeController, RB_FLAG, gamepad.rightShoulder.pressed);

                [self updateFinished:limeController];
            };
        }
    } else {
        Log(LOG_W, @"Tried to register controller callbacks on NULL controller");
    }
}

#if TARGET_OS_IPHONE
-(void) unregisterMouseCallbacks:(GCMouse*)mouse API_AVAILABLE(ios(14.0)) {
    mouse.mouseInput.mouseMovedHandler = nil;

    mouse.mouseInput.leftButton.pressedChangedHandler = nil;
    mouse.mouseInput.middleButton.pressedChangedHandler = nil;
    mouse.mouseInput.rightButton.pressedChangedHandler = nil;

    for (GCControllerButtonInput* auxButton in mouse.mouseInput.auxiliaryButtons) {
        auxButton.pressedChangedHandler = nil;
    }
}

-(void) registerMouseCallbacks:(GCMouse*) mouse API_AVAILABLE(ios(14.0)) {
    mouse.mouseInput.mouseMovedHandler = ^(GCMouseInput * _Nonnull mouse, float deltaX, float deltaY) {
        self->accumulatedDeltaX += deltaX / MOUSE_SPEED_DIVISOR;
        self->accumulatedDeltaY += -deltaY / MOUSE_SPEED_DIVISOR;

        short truncatedDeltaX = (short)self->accumulatedDeltaX;
        short truncatedDeltaY = (short)self->accumulatedDeltaY;

        if (truncatedDeltaX != 0 || truncatedDeltaY != 0) {
            PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
            if (inputCtx) {
                LiSendMouseMoveEventCtx(inputCtx, truncatedDeltaX, truncatedDeltaY);
            }

            self->accumulatedDeltaX -= truncatedDeltaX;
            self->accumulatedDeltaY -= truncatedDeltaY;
        }
    };

    mouse.mouseInput.leftButton.pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
        PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
        if (inputCtx) {
            LiSendMouseButtonEventCtx(inputCtx, pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, BUTTON_LEFT);
        }
    };
    mouse.mouseInput.middleButton.pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
        PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
        if (inputCtx) {
            LiSendMouseButtonEventCtx(inputCtx, pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, BUTTON_MIDDLE);
        }
    };
    mouse.mouseInput.rightButton.pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
        PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
        if (inputCtx) {
            LiSendMouseButtonEventCtx(inputCtx, pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, BUTTON_RIGHT);
        }
    };

    if (mouse.mouseInput.auxiliaryButtons != nil) {
        if (mouse.mouseInput.auxiliaryButtons.count >= 1) {
            mouse.mouseInput.auxiliaryButtons[0].pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
                PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
                if (inputCtx) {
                    LiSendMouseButtonEventCtx(inputCtx, pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, BUTTON_X1);
                }
            };
        }
        if (mouse.mouseInput.auxiliaryButtons.count >= 2) {
            mouse.mouseInput.auxiliaryButtons[1].pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
                PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
                if (inputCtx) {
                    LiSendMouseButtonEventCtx(inputCtx, pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, BUTTON_X2);
                }
            };
        }
    }

    // TODO: Confirm scroll direction
    mouse.mouseInput.scroll.yAxis.valueChangedHandler = ^(GCControllerAxisInput * _Nonnull axis, float value) {
        self->accumulatedScrollY += -value;

        short truncatedScrollY = (short)self->accumulatedScrollY;

        if (truncatedScrollY != 0) {
            PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
            if (inputCtx) {
                LiSendHighResScrollEventCtx(inputCtx, truncatedScrollY);
            }

            self->accumulatedScrollY -= truncatedScrollY;
        }
    };
}
#endif

-(void) updateAutoOnScreenControlMode
{
    // Auto on-screen control support may not be enabled
    if (_osc == NULL) {
        return;
    }

    OnScreenControlsLevel level = OnScreenControlsLevelFull;

    // We currently stop after the first controller we find.
    // Maybe we'll want to change that logic later.
    for (int i = 0; i < [[GCController controllers] count]; i++) {
        GCController *controller = [GCController controllers][i];

        if (controller != NULL) {
            if (controller.extendedGamepad != NULL) {
                level = OnScreenControlsLevelAutoGCExtendedGamepad;
                if (@available(iOS 12.1, tvOS 12.1, macOS 10.14.1, *)) {
                    if (controller.extendedGamepad.leftThumbstickButton != nil &&
                        controller.extendedGamepad.rightThumbstickButton != nil) {
                        level = OnScreenControlsLevelAutoGCExtendedGamepadWithStickButtons;
                        if (@available(iOS 13.0, tvOS 13.0, macOS 10.15, *)) {
                            if (controller.extendedGamepad.buttonOptions != nil) {
                                // Has L3/R3 and Select, so we can show nothing :)
                                level = OnScreenControlsLevelOff;
                            }
                        }
                    }
                }
                break;
            }
            else if (controller.gamepad != NULL) {
                level = OnScreenControlsLevelAutoGCGamepad;
                break;
            }
        }
    }

#if TARGET_OS_IPHONE
    // If we didn't find a gamepad present and we have a keyboard or mouse, turn
    // the on-screen controls off to get the overlays out of the way.
    if (level == OnScreenControlsLevelFull && [ControllerSupport hasKeyboardOrMouse]) {
        level = OnScreenControlsLevelOff;

        // Ensure the virtual gamepad disappears to avoid confusing some games.
        // If the mouse and keyboard disconnect later, it will reappear when the
        // first OSC input is received.
        PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
        if (inputCtx) {
            LiSendMultiControllerEventCtx(inputCtx, 0, 0, 0, 0, 0, 0, 0, 0, 0);
        }
    }

    [_osc setLevel:level];
#endif
}

-(void) initAutoOnScreenControlMode:(OnScreenControls*)osc
{
    _osc = osc;

    [self updateAutoOnScreenControlMode];
}

// A pad that comes back keeps the number it had, when that number is still free.
- (NSString *)playerMemoryKeyForController:(GCController *)controller {
    return [NSString stringWithFormat:@"%@|%@", controller.vendorName ?: @"", controller.productCategory ?: @""];
}

- (BOOL)isDualSenseGCController:(GCController *)controller {
    if (@available(macOS 11.0, *)) {
        return [controller.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]];
    }
    return NO;
}

- (BOOL)acceptsGCController:(GCController *)controller {
    if (controller == nil || ![ControllerSupport isSupportedGamepad:controller]) return NO;
    if (!_dualSenseOnly) return YES;
    // A pad GameController took over from the HID driver (see considerHIDFallbackForGCController:) stays accepted.
    return [self isDualSenseGCController:controller] || [_hidFallbackPads containsObject:controller];
}

// In HID-driver mode a pad that is not a DualSense belongs to the HID driver, which only parses some report layouts.
// When it has said nothing for a few scans the pad is taken by GameController instead of being dropped by both (#139).
// Called once a second from the pad scan for every listed pad that is not accepted yet.
- (void)considerHIDFallbackForGCController:(GCController *)controller {
    if (controller == nil || ![ControllerSupport isSupportedGamepad:controller] || !_dualSenseOnly) return;
    if ([self acceptsGCController:controller]) return;
    if (_hidFallbackPads == nil) _hidFallbackPads = [NSHashTable weakObjectsHashTable];
    if (_unclaimedScans == nil) _unclaimedScans = [NSMapTable weakToStrongObjectsMapTable];
    const BOOL hidSeen = self.hidReportSeenProvider != nil && self.hidReportSeenProvider();
    const unsigned scans = (unsigned)[_unclaimedScans objectForKey:controller].unsignedIntegerValue;
    const ds5_gc_pad_route route = ds5_gc_pad_route_for(true, false, hidSeen, scans);
    if (route == DS5_GC_PAD_WAIT) {
        [_unclaimedScans setObject:@(scans + 1) forKey:controller];
        return;
    }
    if (route == DS5_GC_PAD_LEAVE_TO_HID) {
        [_unclaimedScans setObject:@0 forKey:controller];
        return;
    }
    Log(LOG_W, @"[controller-fallback] taking GameController pad vendor=%@ category=%@: the HID driver delivered no report for it in %u scans (HID reports seen=%d). %@",
        controller.vendorName ?: @"?", controller.productCategory ?: @"?", scans, hidSeen ? 1 : 0,
        self.hidDiagnosticProvider != nil ? self.hidDiagnosticProvider() : @"HID side: not reported");
    [_hidFallbackPads addObject:controller];
    [self attachGCController:controller via:@"hid-fallback"];
}

// The HID driver delivered its first parsed value of a pad while GameController already holds a pad through the fallback
// above (the pad was idle for a few scans, so the HID side looked silent). The HID driver announces the pad under a number
// of its own, so one of the two has to let go or the same pad is reported twice. The HID driver wins: it was chosen, and the fallback exists only for
// a pad it cannot deliver. Called on the main thread by HIDSupport before its send gate opens.
- (void)releaseHIDFallbackPadsToHIDDriver {
    if (_hidFallbackPads.count == 0) return;
    for (GCController *controller in _hidFallbackPads.allObjects) {
        [_hidFallbackPads removeObject:controller];
        [_unclaimedScans removeObjectForKey:controller];
        Controller *limeController = [self limeControllerForGC:controller];
        if (limeController == nil) continue;
        const NSInteger player = limeController.playerIndex;
        Log(LOG_W, @"[controller-fallback] releasing GameController pad vendor=%@ category=%@ (player %ld): the HID driver now delivers it",
            controller.vendorName ?: @"?", controller.productCategory ?: @"?", (long)player);
        [self unregisterControllerCallbacks:controller];
        _controllerNumbers &= ~(1 << player);
        [self cleanupControllerHaptics:limeController];
        limeController.gamepad = nil;
        // The HID driver announces its pad under a number of its own, so the host's pad of this number goes away.
        if (limeController.controllerAnnounced) {
            PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
            if (inputCtx != NULL && LiInputContextIsInitialized(inputCtx)) {
                [_controllerStreamLock lock];
                LiSendMultiControllerEventCtx(inputCtx, (unsigned short)player, ds5_pad_active_mask((unsigned)_controllerNumbers), 0, 0, 0, 0, 0, 0, 0);
                [_controllerStreamLock unlock];
            }
        }
        limeController.controllerAnnounced = NO;
        limeController.hasSentGamepadState = NO;
        [_controllers removeObjectForKey:@(player)];
    }
    [self updateAutoOnScreenControlMode];
    [_presenceDelegate gamepadPresenceChanged];
}

// One warning per pad when GameController lists it and IOHIDManager has delivered nothing at all for it (#139): with the
// HID driver's state in the same line, one user log separates "Input Monitoring not granted" from "device did not open",
// "firmware sends another layout" and "values arrive but no parser carries them". Called from the 1 s pad scan.
- (void)warnIfHIDSilentForGCController:(GCController *)controller {
    if (controller == nil || !_dualSenseOnly || ![ControllerSupport isSupportedGamepad:controller]) return;
    if (_firstListedAt == nil) _firstListedAt = [NSMapTable weakToStrongObjectsMapTable];
    if (_hidSilenceWarned == nil) _hidSilenceWarned = [NSHashTable weakObjectsHashTable];
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSNumber *first = [_firstListedAt objectForKey:controller];
    if (first == nil) {
        [_firstListedAt setObject:@(now) forKey:controller];
        return;
    }
    const unsigned long inputs = self.hidInputCountProvider != nil ? (unsigned long)self.hidInputCountProvider() : 0ul;
    if (!ds5_hid_silence_warn_due(_dualSenseOnly, [self isDualSenseGCController:controller],
                                  [_hidSilenceWarned containsObject:controller], now - first.doubleValue, inputs)) return;
    [_hidSilenceWarned addObject:controller];
    Log(LOG_W, @"[hid-silent] GameController lists a pad (vendor=%@ category=%@) but IOHIDManager delivered no input for it in %.0f s. %@",
        controller.vendorName ?: @"?", controller.productCategory ?: @"?", now - first.doubleValue,
        self.hidDiagnosticProvider != nil ? self.hidDiagnosticProvider() : @"HID side: not reported");
}

// ---- Pad numbers of the HID driver ---------------------------------------------------------------------------------
// GameController pads and HID pads share one set of player numbers (_controllerNumbers), so the active mask every packet
// carries names all of them. A packet whose mask lacks a pad's bit frees that pad on the host.

- (int)reserveHIDPlayerWithMemoryKey:(NSString *)memoryKey {
    @synchronized (self) {
        if (!_multiController) return 0;  // one pad only: every pad is the first
        const int preferred = _lastPlayerForKey[memoryKey] != nil ? _lastPlayerForKey[memoryKey].intValue : -1;
        const int number = ds5_pad_choose_number((unsigned)_controllerNumbers, preferred);
        if (number < 0) return -1;
        if (_lastPlayerForKey == nil) _lastPlayerForKey = [NSMutableDictionary dictionary];
        if (memoryKey != nil) _lastPlayerForKey[memoryKey] = @(number);
        _controllerNumbers |= (1 << number);
        Log(LOG_I, @"[controller-hid] reserved player %d for HID pad %@ (mask now 0x%x)", number, memoryKey ?: @"?",
            (unsigned)ds5_pad_active_mask((unsigned)_controllerNumbers));
        return number;
    }
}

- (void)releaseHIDPlayer:(int)player {
    @synchronized (self) {
        if (!_multiController || player < 0 || player >= DS5_PAD_MAX) return;
        _controllerNumbers &= ~(1 << player);
        Log(LOG_I, @"[controller-hid] released player %d (mask now 0x%x)", player, (unsigned)ds5_pad_active_mask((unsigned)_controllerNumbers));
    }
}

- (unsigned)activePlayerMask {
    @synchronized (self) {
        return _multiController ? ds5_pad_active_mask((unsigned)_controllerNumbers) : 1u;
    }
}

- (BOOL)hasPlayer:(unsigned short)player {
    return [_controllers objectForKey:@(player)] != nil;
}

- (BOOL)dualSenseOnly { return _dualSenseOnly; }

// The one path every new pad takes, whichever way it was noticed (notification or scan).
- (void)attachGCController:(GCController *)controller via:(NSString *)via {
    if (![self acceptsGCController:controller]) {
        // Ignore micro gamepads and motion controllers, and a pad that is not a DualSense while the HID driver delivers for it
        return;
    }
    if ([self limeControllerForGC:controller] != nil) return;
    Log(LOG_I, @"[controller-attach] via=%@ vendor=%@ category=%@", via, controller.vendorName ?: @"?", controller.productCategory ?: @"?");
    [self assignController:controller];
    [self restoreGamePlayerLEDsForController:controller];
    [self registerControllerCallbacks:controller];
    [self setupDebouncersForController:[self limeControllerForGC:controller]];
    [self updateAutoOnScreenControlMode];
    [self->_presenceDelegate gamepadPresenceChanged];
    if (_shouldSendInputEvents) {
        Controller *attached = [self limeControllerForGC:controller];
        if (attached != nil) [self updateFinished:attached];
    }
}

// Once a second during a stream: pads GameController lists that were never attached, and the HID devices
// the raw bridge sees. Logged only when something changes.
- (void)scanForControllers:(NSTimer *)timer {
    (void)timer;
    NSUInteger signature = 0;
    NSUInteger listed = 0;
    for (GCController *controller in [GCController controllers]) {
        listed++;
        signature = signature * 31u + (NSUInteger)controller.hash;
        [self warnIfHIDSilentForGCController:controller];
        if (![self acceptsGCController:controller]) {
            [self considerHIDFallbackForGCController:controller];
            continue;
        }
        if ([self limeControllerForGC:controller] == nil) {
            [self attachGCController:controller via:@"scan"];
        }
    }
    signature = signature * 31u + _controllers.count * 7u + (_rawHID.hasDevice ? 1u : 0u);
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (signature != _lastScanSignature || now - _lastScanLog >= 30.0) {
        _lastScanSignature = signature;
        _lastScanLog = now;
        Log(LOG_I, @"[controller-scan] GameController lists %lu pad(s), %lu assigned, raw HID device present=%d, DualSense-only=%d, HID reports seen=%d",
            (unsigned long)listed, (unsigned long)_controllers.count, _rawHID.hasDevice ? 1 : 0, _dualSenseOnly ? 1 : 0,
            (self.hidReportSeenProvider != nil && self.hidReportSeenProvider()) ? 1 : 0);
    }
}

// GameController's own player number is not a key: the host asks for LED patterns by writing it
// (ds5 player LEDs, including GCControllerPlayerIndexUnset), and a Bluetooth reconnect resets it. The
// controller is found by identity.
- (Controller *)limeControllerForGC:(GCController *)gamepad {
    if (gamepad == nil) return nil;
    for (Controller *candidate in _controllers.allValues) {
        if (candidate.gamepad == gamepad) return candidate;
    }
    return nil;
}

-(void) assignController:(GCController*)controller {
    NSString *memoryKey = [self playerMemoryKeyForController:controller];
    NSNumber *remembered = _lastPlayerForKey[memoryKey];
    const int preferred = remembered != nil ? remembered.intValue : -1;
    const int i = ds5_pad_choose_number((unsigned)_controllerNumbers, preferred);
    if (i >= 0) {
        {
            if (_lastPlayerForKey == nil) _lastPlayerForKey = [NSMutableDictionary dictionary];
            _lastPlayerForKey[memoryKey] = @(i);
            _controllerNumbers |= (1 << i);
            controller.playerIndex = i;

            Controller* limeController;

            if (i == 0) {
                // Player 0 shares a controller object with the on-screen controls
                limeController = _player0osc;
            } else {
                limeController = [[Controller alloc] init];
                limeController.playerIndex = i;
            }

            controller.handlerQueue = dispatch_get_main_queue();
            if (@available(macOS 11.0, *)) {
                if (controller.light != nil) _originalLightColor[i] = controller.light.color;
            }
            limeController.gamepad = controller;
            limeController.controllerAnnounced = NO;
            limeController.primaryTouchActive = NO;
            limeController.secondaryTouchActive = NO;

            // Prepare controller haptics for use
            [self initializeControllerHaptics:limeController];

            [_controllers setObject:limeController forKey:[NSNumber numberWithInteger:controller.playerIndex]];

            Log(LOG_I, @"Assigning controller index: %d", i);
        }
    }
}

#if TARGET_OS_IPHONE
-(Controller*) getOscController {
    return _player0osc;
}
#endif

+(bool) isSupportedGamepad:(GCController*) controller {
    return controller.extendedGamepad != nil || controller.gamepad != nil;
}

#pragma clang diagnostic pop

+(int) getGamepadCount {
    int count = 0;

    for (GCController* controller in [GCController controllers]) {
        if ([ControllerSupport isSupportedGamepad:controller]) {
            count++;
        }
    }

    return count;
}

+(int) getConnectedGamepadMask:(StreamConfiguration*)streamConfig {
    int mask = 0;

    if (streamConfig.multiController) {
        int i = 0;
        for (GCController* controller in [GCController controllers]) {
            if ([ControllerSupport isSupportedGamepad:controller]) {
                mask |= 1 << i++;
            }
        }
    }
    else {
        // Some games don't deal with having controller reconnected properly, so a connected pad is
        // always controller 1 in this mode. With no pad there is nothing to report: a virtual pad on
        // the host must follow a real one.
        for (GCController *controller in [GCController controllers]) {
            if ([ControllerSupport isSupportedGamepad:controller]) { mask = 0x1; break; }
        }
    }

#if TARGET_OS_IPHONE
    DataManager* dataMan = [[DataManager alloc] init];
    TemporarySettings* settings = [dataMan getSettings];
    OnScreenControlsLevel level = (OnScreenControlsLevel)[settings.onscreenControls integerValue];

    // Even if no gamepads are present, we will always count one if OSC is enabled,
    // or it's set to auto and no keyboard or mouse is present. Absolute touch mode
    // disables the OSC.
    if (level != OnScreenControlsLevelOff && (![ControllerSupport hasKeyboardOrMouse] || level != OnScreenControlsLevelAuto) && !settings.absoluteTouchMode) {
        mask |= 0x1;
    }
#endif

    return mask;
}

-(NSUInteger) getConnectedGamepadCount
{
    return _controllers.count;
}

-(id) initWithConfig:(StreamConfiguration*)streamConfig presenceDelegate:(id<InputPresenceDelegate>)delegate
{
    self = [super init];

    _controllerStreamLock = [[NSLock alloc] init];
    for (NSUInteger index = 0; index < 16; index++) ds5_rs_init(&_rumbleSched[index]);
    _hapticsMailboxLock = [[NSObject alloc] init];
    for (unsigned player = 0; player < 16; player++) ds5_irp_reset(&_irPlayback[player]);
    for (unsigned player = 0; player < 16; player++) _padHeadset[player] = -1;

    _ds5HapticsAudioRenderer = [[Ds5HapticsAudioRenderer alloc] init];
    _rawHID = [[DS5RawHIDBridge alloc] init];
    _ds5BluetoothAudioRenderer = [[Ds5BluetoothAudioRenderer alloc] initWithBridge:_rawHID];
    _padSpeakerStream = streamConfig.controllerHapticsMode == 0 && ![Ds5HapticsAudioRenderer usbPcmRequested] &&
        [Ds5HapticsAudioRenderer padSpeakerEnabled];
    __weak typeof(self) weakRawSelf = self;
    [_rawHID startWithInputHandler:^(NSString *identity, const AlkDs5ExtendedInput *input, BOOL bluetooth) {
        (void)bluetooth;
        [weakRawSelf handleRawHIDInput:identity input:input];
    } featureHandler:^(NSString *identity, uint8_t reportID, const uint8_t *report, size_t length) {
        [weakRawSelf handleRawHIDFeature:identity reportID:reportID report:report length:length];
    }];
    _controllers = [[NSMutableDictionary alloc] init];
    _controllerNumbers = 0;
    _multiController = streamConfig.multiController;
    _gamepadMouseModeEnabled = streamConfig.gamepadMouseMode;
    _nativeTouchpadEnabled = streamConfig.nativeTouchpad;
    _gamepadMouseModeLongPressMenuEnabled = streamConfig.gamepadMouseModeLongPressMenu;
    _gamepadTrackpadPointerSensitivity = streamConfig.gamepadTrackpadPointerSensitivity > 0.0
        ? streamConfig.gamepadTrackpadPointerSensitivity : 1.0;
    _gamepadTrackpadScrollSpeed = streamConfig.gamepadTrackpadScrollSpeed > 0.0
        ? streamConfig.gamepadTrackpadScrollSpeed : 1.0;
    _gamepadTrackpadReverseScroll = streamConfig.gamepadTrackpadReverseScroll;
    _gamepadDeadzone = MIN(0.30, MAX(0.0, streamConfig.gamepadDeadzone));
    _controllerHapticsMode = streamConfig.controllerHapticsMode;
    _controllerMotionMode = streamConfig.controllerMotionMode;
    _controllerFeedbackTarget = streamConfig.controllerFeedbackTarget;
    _controllerVirtualType = streamConfig.controllerVirtualType;
    _dualSenseOnly = streamConfig.controllerSupportDualSenseOnly;
    _controllerMotionSource = streamConfig.controllerMotionSource;
    _ds5ApplyHostLights = streamConfig.ds5ApplyHostLights;
    _ds5ApplyHostAudio = streamConfig.ds5ApplyHostAudio;
    _ds5ReportHeadset = streamConfig.ds5ReportHeadset;
    _ds5VolumeLimitPercent = streamConfig.ds5VolumeLimitPercent;
    _ds5BtHapticsFallback = streamConfig.ds5BtHapticsFallback;
    _ds5BtOutput = streamConfig.ds5BtOutput;
    _reportRateCapHz = streamConfig.reportRateCapHz > 0 ? streamConfig.reportRateCapHz : DS5_REPORT_RATE_CAP_DEFAULT;
    _gyroSensitivity = streamConfig.gyroSensitivity > 0.0 ? streamConfig.gyroSensitivity : 1.0;
    _rumbleStrength = streamConfig.rumbleStrength > 0.0 ? streamConfig.rumbleStrength : 1.0;
    _clientGamepad = [streamConfig.clientGamepad copy];
    _controllerLeftCenterX = MIN(1.0, MAX(-1.0, streamConfig.controllerLeftCenterX));
    _controllerLeftCenterY = MIN(1.0, MAX(-1.0, streamConfig.controllerLeftCenterY));
    _controllerRightCenterX = MIN(1.0, MAX(-1.0, streamConfig.controllerRightCenterX));
    _controllerRightCenterY = MIN(1.0, MAX(-1.0, streamConfig.controllerRightCenterY));
    _controllerLeftGain = MIN(2.0, MAX(0.25, streamConfig.controllerLeftGain > 0.0 ? streamConfig.controllerLeftGain : 1.0));
    _controllerRightGain = MIN(2.0, MAX(0.25, streamConfig.controllerRightGain > 0.0 ? streamConfig.controllerRightGain : 1.0));
    Log(LOG_I, @"[controller-settings] deadzone=%.3f haptics=%ld motion=%ld feedbackTarget=%ld calibration=(%.3f,%.3f)/(%.3f,%.3f) gain=(%.3f,%.3f)",
        (double)_gamepadDeadzone, (long)_controllerHapticsMode, (long)_controllerMotionMode,
        (long)_controllerFeedbackTarget, (double)_controllerLeftCenterX, (double)_controllerLeftCenterY,
        (double)_controllerRightCenterX, (double)_controllerRightCenterY,
        (double)_controllerLeftGain, (double)_controllerRightGain);
    _presenceDelegate = delegate;
    __weak typeof(self) weakSettingsSelf = self;
    NSString *sessionHostId = [streamConfig.hostUUID copy];
    _touchpadSettingsObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:@"ControllerTouchpadModeDidChange" object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *note) {
            ControllerSupport *me = weakSettingsSelf;
            NSString *host = note.userInfo[@"hostId"];
            if (!me || (![host isEqualToString:sessionHostId] && ![host isEqualToString:@"__global__"])) return;
            PML_INPUT_STREAM_CONTEXT input = ControllerInputContext(me);
            for (Controller *controller in me->_controllers.allValues) {
                if (input && ControllerTouchpadUsesMouse(me, controller) && controller.trackpadMouseButton)
                    LiSendMouseButtonEventCtx(input, BUTTON_ACTION_RELEASE, controller.trackpadMouseButton);
                if (input && !ControllerTouchpadUsesMouse(me, controller)) {
                    if (controller.primaryTouchActive) LiSendControllerTouchEventCtx(input, controller.playerIndex,
                        LI_TOUCH_EVENT_UP, controller.playerIndex * 2, controller.lastPrimaryTouchX, controller.lastPrimaryTouchY, 0);
                    if (controller.secondaryTouchActive) LiSendControllerTouchEventCtx(input, controller.playerIndex,
                        LI_TOUCH_EVENT_UP, controller.playerIndex * 2 + 1, controller.lastSecondaryTouchX, controller.lastSecondaryTouchY, 0);
                    [me clearButtonFlag:controller flags:TOUCHPAD_FLAG];
                    [me updateFinished:controller];
                }
                controller.hasTouchpadModeOverride = NO;
                ResetControllerTrackpadMouseState(controller);
            }
            me.nativeTouchpadEnabled = [note.userInfo[@"native"] boolValue];
            Log(LOG_I, @"[controller-touch] Live setting native=%d", me.nativeTouchpadEnabled);
        }];

    _dualSenseTouchpad = [[MLDualSenseTouchpad alloc] init];
    _dualSenseTouchpad.contextProvider = ^PML_INPUT_STREAM_CONTEXT {
        ControllerSupport *me = weakSettingsSelf;
        PML_INPUT_STREAM_CONTEXT ctx = me != nil ? ControllerInputContext(me) : NULL;
        return (ctx != NULL && LiInputContextIsInitialized(ctx)) ? ctx : NULL;
    };
    _dualSenseTouchpad.enabled = streamConfig.dualSensePrecisionTouchpad;
    Log(LOG_I, @"[touchpad] ds5 output=%@", streamConfig.dualSensePrecisionTouchpad ? @"precision" : @"controller");
    _dualSensePrecisionObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:@"ControllerDualSensePrecisionTouchpadDidChange" object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *note) {
            ControllerSupport *me = weakSettingsSelf;
            NSString *host = note.userInfo[@"hostId"];
            if (!me || (![host isEqualToString:sessionHostId] && ![host isEqualToString:@"__global__"])) return;
            BOOL precision = [note.userInfo[@"precision"] boolValue];
            PML_INPUT_STREAM_CONTEXT input = ControllerInputContext(me);
            // Whatever the previous output still holds on the host is let go before the switch.
            for (Controller *controller in me->_controllers.allValues) {
                if (input && controller.trackpadMouseButton)
                    LiSendMouseButtonEventCtx(input, BUTTON_ACTION_RELEASE, controller.trackpadMouseButton);
                if (input && controller.primaryTouchActive) LiSendControllerTouchEventCtx(input, controller.playerIndex,
                    LI_TOUCH_EVENT_UP, controller.playerIndex * 2, controller.lastPrimaryTouchX, controller.lastPrimaryTouchY, 0);
                if (input && controller.secondaryTouchActive) LiSendControllerTouchEventCtx(input, controller.playerIndex,
                    LI_TOUCH_EVENT_UP, controller.playerIndex * 2 + 1, controller.lastSecondaryTouchX, controller.lastSecondaryTouchY, 0);
                if (input && (controller.lastButtonFlags & TOUCHPAD_FLAG) != 0) {
                    [me clearButtonFlag:controller flags:TOUCHPAD_FLAG];
                    [me updateFinished:controller];
                }
                ResetControllerTrackpadMouseState(controller);
            }
            me->_dualSenseTouchpad.enabled = precision;
            Log(LOG_I, @"[touchpad] ds5 output=%@ (live setting)", precision ? @"precision" : @"controller");
        }];

    _controllerMaintenanceTimer = [NSTimer timerWithTimeInterval:0.1 target:self
        selector:@selector(controllerMaintenance:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_controllerMaintenanceTimer forMode:NSRunLoopCommonModes];


    _debouncers = [[NSMutableDictionary alloc] init];
    _debouncers[@(PLAY_FLAG)] = [[NSMutableDictionary alloc] init];
    _debouncers[@(BACK_FLAG)] = [[NSMutableDictionary alloc] init];

    _mouseTimer = [NSTimer timerWithTimeInterval:0.016 target:self selector:@selector(mouseTimerCallback:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_mouseTimer forMode:NSRunLoopCommonModes];

    _player0osc = [[Controller alloc] init];
    _player0osc.playerIndex = 0;

#if TARGET_OS_IPHONE
    DataManager* dataMan = [[DataManager alloc] init];
    _oscEnabled = (OnScreenControlsLevel)[[dataMan getSettings].onscreenControls integerValue] != OnScreenControlsLevelOff;
#endif

    Log(LOG_I, @"Number of supported controllers connected: %d", [ControllerSupport getGamepadCount]);
    Log(LOG_I, @"Multi-controller: %d", _multiController);

    for (GCController* controller in [GCController controllers]) {
        if ([self acceptsGCController:controller]) {
            [self assignController:controller];
            [self registerControllerCallbacks:controller];
            [self setupDebouncersForController:[self limeControllerForGC:controller]];
        }
    }

#if TARGET_OS_IPHONE
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        for (GCMouse* mouse in [GCMouse mice]) {
            [self registerMouseCallbacks:mouse];
        }
    }
#endif

    _controllerConnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCControllerDidConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        Log(LOG_I, @"Controller connected!");
        [self attachGCController:note.object via:@"connect-notification"];
    }];
    // Safety net: a pad that macOS connected without telling us is found within a second or two.
    _controllerScanTimer = [NSTimer timerWithTimeInterval:1.0 target:self selector:@selector(scanForControllers:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_controllerScanTimer forMode:NSRunLoopCommonModes];

    _controllerDisconnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCControllerDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        Log(LOG_I, @"Controller disconnected!");

        GCController* controller = note.object;

        if (![ControllerSupport isSupportedGamepad:controller]) {
            // Ignore micro gamepads and motion controllers
            return;
        }

        [self unregisterControllerCallbacks:controller];
        // The number this pad was given at assignController, not GameController's player number: that one
        // is rewritten for LED patterns and reset by a reconnect.
        Controller* limeController = [self limeControllerForGC:controller];
        if (limeController == nil) {
            Log(LOG_W, @"[controller] Disconnected pad has no controller object; nothing to remove");
            return;
        }
        const NSInteger gonePlayer = limeController.playerIndex;
        self->_controllerNumbers &= ~(1 << gonePlayer);
        Log(LOG_I, @"Unassigning controller index: %ld", (long)gonePlayer);

        // Lift the pad's fingers on the host before the controller goes away
        [self->_dualSenseTouchpad releasePlayer:gonePlayer];

        // Stop haptics on this controller
        [self cleanupControllerHaptics:limeController];

        // A pad that was dropped may still be reachable for a moment: hand its outputs back.
        if (self.ds5ApplyHostLights) [self restoreDualSenseOutputsForPlayer:(unsigned short)gonePlayer];

        limeController.gamepad = nil;

        // Tell the host the pad is gone: the multi-controller packet with the pad's bit cleared frees its
        // virtual pad. updateFinished sends nothing for a pad whose state did not change.
        if (limeController.controllerAnnounced) {
            PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
            if (inputCtx != NULL && LiInputContextIsInitialized(inputCtx)) {
                [self->_controllerStreamLock lock];
                LiSendMultiControllerEventCtx(inputCtx, (unsigned short)(gonePlayer >= 0 ? gonePlayer : 0),
                    ds5_pad_active_mask((unsigned)self->_controllerNumbers), 0, 0, 0, 0, 0, 0, 0);
                [self->_controllerStreamLock unlock];
            }
            limeController.controllerAnnounced = NO;
            limeController.hasSentGamepadState = NO;
            Log(LOG_I, @"[controller] Removal sent to the host: player=%ld mask=0x%x", (long)gonePlayer, (unsigned)ds5_pad_active_mask((unsigned)self->_controllerNumbers));
        }
        [self->_controllers removeObjectForKey:[NSNumber numberWithInteger:gonePlayer]];

        // Re-evaluate the on-screen control mode
        [self updateAutoOnScreenControlMode];

        // Notify the delegate
        [self->_presenceDelegate gamepadPresenceChanged];
    }];

#if TARGET_OS_IPHONE
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        _mouseConnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCMouseDidConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            Log(LOG_I, @"Mouse connected!");

            GCMouse* mouse = note.object;

            // Register for mouse events
            [self registerMouseCallbacks: mouse];

            // Re-evaluate the on-screen control mode
            [self updateAutoOnScreenControlMode];

            // Notify the delegate
            [self->_presenceDelegate mousePresenceChanged];
        }];
        _mouseDisconnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCMouseDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            Log(LOG_I, @"Mouse disconnected!");

            GCMouse* mouse = note.object;

            // Unregister for mouse events
            [self unregisterMouseCallbacks: mouse];

            // Re-evaluate the on-screen control mode
            [self updateAutoOnScreenControlMode];

            // Notify the delegate
            [self->_presenceDelegate mousePresenceChanged];
        }];
        _keyboardConnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCKeyboardDidConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            Log(LOG_I, @"Keyboard connected!");

            // Re-evaluate the on-screen control mode
            [self updateAutoOnScreenControlMode];
        }];
        _keyboardDisconnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCKeyboardDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            Log(LOG_I, @"Keyboard disconnected!");

            // Re-evaluate the on-screen control mode
            [self updateAutoOnScreenControlMode];
        }];
    }
#endif

    return self;
}

-(void) setupDebouncersForController:(Controller*)controller {
    if (@available(iOS 13.0, macOS 10.15, *)) {
        if (controller.gamepad.extendedGamepad == nil) return;

        ButtonDebouncer *play = [[ButtonDebouncer alloc] initWithButton:PLAY_FLAG input:controller.gamepad.extendedGamepad.buttonMenu controllerSupport:self chordButton:SPECIAL_FLAG];
        ButtonDebouncer *back = [[ButtonDebouncer alloc] initWithButton:BACK_FLAG input:controller.gamepad.extendedGamepad.buttonOptions controllerSupport:self chordButton:SPECIAL_FLAG];
        play.other = back;
        back.other = play;

        _debouncers[@(PLAY_FLAG)][@(controller.playerIndex)] = play;
        _debouncers[@(BACK_FLAG)][@(controller.playerIndex)] = back;
    }
}

-(void) cleanup
{
    [_dualSenseTouchpad releaseAll];
    _dualSenseTouchpad.enabled = NO;
    [[NSNotificationCenter defaultCenter] removeObserver:_dualSensePrecisionObserver];
    _dualSensePrecisionObserver = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:_touchpadSettingsObserver];
    _touchpadSettingsObserver = nil;
    [_controllerMaintenanceTimer invalidate];
    _controllerMaintenanceTimer = nil;
    @synchronized(_hapticsMailboxLock) { for (unsigned player = 0; player < 16; player++) ds5_irp_reset(&_irPlayback[player]); }

    [_controllerScanTimer invalidate];
    _controllerScanTimer = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:_controllerConnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_controllerDisconnectObserver];
#if TARGET_OS_IPHONE
    [[NSNotificationCenter defaultCenter] removeObserver:_mouseConnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_mouseDisconnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_keyboardConnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_keyboardDisconnectObserver];
#endif

    _controllerConnectObserver = nil;
    _controllerDisconnectObserver = nil;
#if TARGET_OS_IPHONE
    _mouseConnectObserver = nil;
    _mouseDisconnectObserver = nil;
    _keyboardConnectObserver = nil;
    _keyboardDisconnectObserver = nil;
#endif

    _controllerNumbers = 0;

    for (Controller* controller in [_controllers allValues]) {
        [self cleanupControllerHaptics:controller];
    }
    if (self.ds5ApplyHostLights) {
        for (NSNumber *key in _controllers.allKeys) [self restoreDualSenseOutputsForPlayer:(unsigned short)key.unsignedIntegerValue];
        [_rawHID flushOutputWithTimeout:0.5];
    }
    [self restoreGameControllerPlayerLEDs];
    // The pad's output path goes back to the headset path (what macOS leaves it on) and the macOS volume of its device back to what it was.
    for (NSUInteger player = 0; player < 16; player++) {
        if (!_padAudioConfigured[player]) continue;
        NSString *identity = [self rawHIDIdentityForPlayer:player];
        if (identity.length == 0 || ![_rawHID hasDeviceForIdentity:identity]) continue;
        [self writeDualSenseFeedback:(unsigned short)player flag0:DS5_FLAG0_AUDIO_CONTROL flag1:DS5_FLAG1_AUDIO_CONTROL2 flag2:0
                              update:^(AlkDs5Feedback *feedback) { feedback->audio_control = 0; feedback->audio_control2 = 0; }];
        Log(LOG_I, @"[ds5-audio] pad audio route written back for player %lu (headset path, pre-amp 0 dB)", (unsigned long)player);
    }
    [_rawHID flushOutputWithTimeout:0.5];
    [_ds5HapticsAudioRenderer restoreDeviceState];
    [_ds5HapticsAudioRenderer reset];
    _ds5HapticsAudioRenderer = nil;
    [_ds5BluetoothAudioRenderer reset];
    _ds5BluetoothAudioRenderer = nil;
    [_rawHID stop];
    _rawHID = nil;
    os_unfair_lock_lock(&_ds5CoreLock);
    for (NSUInteger index = 0; index < 16; index++) {
        if (_ds5Core[index] != NULL) {
            AlkDs5Event event = {.struct_size = sizeof(event), .abi = ALK_DS5_CORE_ABI_VERSION};
            (void)alk_ds5_core_remove(_ds5Core[index], 0, &event);
        }
        alk_ds5_core_destroy(_ds5Core[index]);
        _ds5Core[index] = NULL;
        _ds5Sequence[index] = 0;
        _rawHIDIdentity[index] = nil;
    }
    os_unfair_lock_unlock(&_ds5CoreLock);
    [_controllers removeAllObjects];

    for (GCController* controller in [GCController controllers]) {
        if ([ControllerSupport isSupportedGamepad:controller]) {
            [self unregisterControllerCallbacks:controller];
        }
    }

#if TARGET_OS_IPHONE
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        for (GCMouse* mouse in [GCMouse mice]) {
            [self unregisterMouseCallbacks:mouse];
        }
    }
#endif

    if (_mouseTimer) {
        [_mouseTimer invalidate];
        _mouseTimer = nil;
    }
}

- (void)toggleControllerMouseModeForPlayer:(unsigned short)player {
    Controller *controller = _controllers[@(player)];
    if (!controller) return;
    GCExtendedGamepad *gamepad = controller.gamepad.extendedGamepad;
    BOOL dualSense = [gamepad isKindOfClass:GCDualSenseGamepad.class];

            PML_INPUT_STREAM_CONTEXT input = ControllerInputContext(self);
            BOOL wasMouse = ControllerTouchpadUsesMouse(self, controller);
            if (input) {
                if (!wasMouse) {
                    if (controller.primaryTouchActive) LiSendControllerTouchEventCtx(input, (uint8_t)controller.playerIndex,
                        LI_TOUCH_EVENT_UP, controller.playerIndex * 2, controller.lastPrimaryTouchX, controller.lastPrimaryTouchY, 0);
                    if (controller.secondaryTouchActive) LiSendControllerTouchEventCtx(input, (uint8_t)controller.playerIndex,
                        LI_TOUCH_EVENT_UP, controller.playerIndex * 2 + 1, controller.lastSecondaryTouchX, controller.lastSecondaryTouchY, 0);
                    if ((controller.lastButtonFlags & TOUCHPAD_FLAG) != 0) [self clearButtonFlag:controller flags:TOUCHPAD_FLAG];
                } else if (controller.trackpadMouseButton) {
                    LiSendMouseButtonEventCtx(input, BUTTON_ACTION_RELEASE, controller.trackpadMouseButton);
                }
            }
            if (dualSense) {
                controller.touchpadMouseMode = !wasMouse;
                controller.hasTouchpadModeOverride = YES;
            } else [self setGamepadMouseModeActive:!controller.isMouseMode forController:controller];
            ResetControllerTrackpadMouseState(controller);
            [self clearButtonFlag:controller flags:PLAY_FLAG];
            [self updateFinished:controller];
            BOOL nowMouse = ControllerTouchpadUsesMouse(self, controller);
            Log(LOG_I, @"[controller-touch] Options held player=%d mode=%@", controller.playerIndex,
                nowMouse ? @"trackpad-pointer-scroll" : @"host-controller-touch");
            if ([_presenceDelegate respondsToSelector:@selector(mouseModeToggled:)])
                [_presenceDelegate mouseModeToggled:nowMouse];

}
- (uint64_t)evaluateControllerShortcuts:(Controller *)controller {
    if (self.controllerShortcutHandler == nil) return 0;
    uint32_t physical = ControllerShortcutNeutralMask(ControllerShortcutPhysicalButtons(controller.gamepad.extendedGamepad));
    controller.clientShortcutRouting = self.controllerShortcutHandler((unsigned short)controller.playerIndex, physical);
    return controller.clientShortcutRouting;
}
- (void)refreshControllerShortcutOutputForPlayer:(unsigned short)player {
    Controller *controller = _controllers[@(player)];
    if (controller) { [self evaluateControllerShortcuts:controller]; [self updateFinished:controller]; }
}

-(void) mouseTimerCallback:(NSTimer*)timer {
    for (Controller *controller in _controllers.allValues) [self evaluateControllerShortcuts:controller];
    if (!self.shouldSendInputEvents || !ControllerInputContext(self)) return;
    for (Controller* controller in [_controllers allValues]) {
        if (controller.gamepad == nil) continue;

        GCController *gcController = controller.gamepad;
        GCExtendedGamepad *gamepad = gcController.extendedGamepad;

        // The long-press shortcut has its own switch. As in 1.3.8, it can
        // enter mouse mode from the normal default gamepad configuration.
        // With the shortcut runtime attached, Menu long-press is one of its bindings.
        BOOL enabled = self.controllerShortcutHandler == nil && _gamepadMouseModeLongPressMenuEnabled;
        BOOL pressed = gamepad.buttonMenu.pressed;
        ControllerMenuGesture gesture = controller.menuGesture;
        BOOL toggle = ControllerMenuGestureUpdate(&gesture, enabled, pressed, NSProcessInfo.processInfo.systemUptime);
        controller.menuGesture = gesture;
        if (toggle) [self toggleControllerMouseModeForPlayer:(unsigned short)controller.playerIndex];

        // 2. Mouse Movement Logic
        if (controller.isMouseMode) {
            float deltaX = 0;
            float deltaY = 0;

            // The right stick remains a compatibility fallback, but a live
            // touch contact owns the pointer until it is lifted. This avoids
            // mixing stick motion into a precise touchpad gesture.
            if (gamepad && !controller.primaryTouchActive && !controller.secondaryTouchActive) {
                deltaX = gamepad.rightThumbstick.xAxis.value;
                deltaY = gamepad.rightThumbstick.yAxis.value;
            }

            // Apply deadzone and sensitivity
            if (fabs(deltaX) > 0.1 || fabs(deltaY) > 0.1) {
                // Sensitivity 15.0 per frame (approx 900px/sec at 60Hz)
                float sensitivity = 15.0;

                self->_accumulatedMouseX += deltaX * sensitivity;
                self->_accumulatedMouseY += -deltaY * sensitivity;

                short truncX = (short)self->_accumulatedMouseX;
                short truncY = (short)self->_accumulatedMouseY;

                if (truncX != 0 || truncY != 0) {
                    PML_INPUT_STREAM_CONTEXT inputCtx = ControllerInputContext(self);
                    if (inputCtx) {
                        LiSendMouseMoveEventCtx(inputCtx, truncX, truncY);
                    }
                    self->_accumulatedMouseX -= truncX;
                    self->_accumulatedMouseY -= truncY;
                }
            }
        }
    }
}

@end
