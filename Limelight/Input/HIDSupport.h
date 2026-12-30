//
//  HIDSupport.h
//  Moonlight for macOS
//
//  Created by Michael Kenny on 26/12/17.
//  Copyright © 2017 Moonlight Stream. All rights reserved.
//

#import "TemporaryHost.h"
#import <Foundation/Foundation.h>

extern NSString *const HIDMouseModeToggledNotification;
extern NSString *const HIDGamepadQuitNotification;
typedef void (^HIDFreeMouseAbsoluteSyncHandler)(void);
@class StreamShortcut;

@interface HIDInputDiagnosticsSnapshot : NSObject
@property(nonatomic) NSUInteger mouseMoveEvents;
@property(nonatomic) NSUInteger nonZeroRelativeEvents;
@property(nonatomic) NSUInteger relativeDispatches;
@property(nonatomic) NSUInteger absoluteDispatches;
@property(nonatomic) NSUInteger absoluteDuplicateSkips;
@property(nonatomic) NSUInteger coreHIDRawEvents;
@property(nonatomic) NSUInteger coreHIDDispatches;
@property(nonatomic) NSUInteger suppressedRelativeEvents;
@property(nonatomic) NSInteger rawRelativeDeltaX;
@property(nonatomic) NSInteger rawRelativeDeltaY;
@property(nonatomic) NSInteger sentRelativeDeltaX;
@property(nonatomic) NSInteger sentRelativeDeltaY;
/// Free mouse: reconciles of the virtual cursor against the live pointer made on the CoreHID thread, how many of them
/// sent a correction, the largest drift (view points) found by one, and the largest disagreement between the live
/// pointer map and the pointer the main thread read (view points).
@property(nonatomic) NSUInteger freeMouseLiveReconciles;
@property(nonatomic) NSUInteger freeMouseLiveCorrections;
@property(nonatomic) double freeMouseLiveMaxDrift;
@property(nonatomic) double freeMouseLiveMapMaxError;
@end

@interface HIDSupport : NSObject
@property(atomic) BOOL shouldSendInputEvents;
/// Runs on the main queue when input is switched off (focus lost, menu opened): live touches must be let go.
@property(nonatomic, copy) void (^touchSuspendHandler)(void);
/// Returns YES only when a direct-touch begin was observed immediately before this GameController button event.
/// The callback runs on the GameController input path; it must not block.
@property(nonatomic, copy, nullable) BOOL (^directTouchGCMouseButtonGate)(int button, BOOL pressed, NSTimeInterval time);
/// LiSendTouchEvent calls that did not go out (input queue full, not initialised, host without the feature), and the
/// last error code. Read for the debug overlay and the touch log.
@property(atomic) NSUInteger touchSendFailures;
@property(atomic) int touchLastSendError;
/// Pointer ids whose DOWN went out and whose UP has not (bit n = pointer n). Touched on the input queue only.
@property(nonatomic) uint32_t touchDownSentMask;
/// Gamepad devices the HID manager currently matches, and whether one of them delivered a report this
/// class parsed. The HID driver sends controller packets only after such a report: without a real pad
/// it must say nothing, because any controller packet creates a virtual pad on the host.
@property(atomic) NSInteger hidGamepadDeviceCount;
@property(atomic) BOOL hidGamepadReportSeen;
/// Called on the main thread right before hidGamepadReportSeen turns YES (the HID driver starts carrying a pad). The stream
/// view controller uses it to make ControllerSupport release a pad it took through the GameController fallback.
@property(nonatomic, copy, nullable) void (^hidTakesPadHandler)(void);
/// The HID driver's pads take their player numbers from the same set as GameController's, so one number is one pad and
/// the active mask of every packet names all of them. reserve gets the number for a pad (-1 when none is free), release
/// gives it back, the mask provider says which numbers are in use. Main thread; set by the stream view controller.
@property(nonatomic, copy, nullable) int (^hidPadReserveHandler)(NSString *memoryKey);
@property(nonatomic, copy, nullable) void (^hidPadReleaseHandler)(int player);
@property(nonatomic, copy, nullable) unsigned (^hidActiveMaskProvider)(void);
/// Who carries gamepad input: 0 the HID driver, 1 GameController, -1 (the default) decided from the setting and from
/// whether a DualSense is listed right now. A stream sets it once at start, so a DualSense that connects later does not
/// switch the HID driver's pads off.
@property(nonatomic) NSInteger controllerDriverOverride;
/// The host asks for motion reports of one player's pad. Any thread.
- (void)setMotionEventState:(unsigned short)controllerNumber motionType:(unsigned char)motionType reportRateHz:(unsigned short)reportRateHz;
/// Opens the send gate for a real pad's first parsed value or report (runs hidTakesPadHandler first). Main thread only.
- (void)markHIDGamepadReportSeen;
/// What IOHIDManager delivered for the gamepad-class devices it matches, counted whether or not a parser knows the
/// layout: input values and raw input reports since the manager was set up. Zero for a pad GameController lists means
/// the HID side got nothing from it at all (#139). Main thread only (the callbacks run on the main run loop).
@property(atomic) NSUInteger hidInputValueCount;
@property(atomic) NSUInteger hidInputReportCount;
/// IOHIDManagerOpen's result code, set by setupHidManager (0 is kIOReturnSuccess).
@property(atomic) int hidManagerOpenResult;
/// One line for the log: Input Monitoring state (IOHIDCheckAccess), the manager open result, the matched device count and
/// the delivery counters. Safe from any thread.
- (NSString *)hidDiagnosticSummary;
@property(nonatomic, copy) uint64_t (^controllerShortcutHandler)(unsigned short, uint32_t);
- (void)refreshControllerShortcutOutput;
- (void)toggleControllerMouseModeForPlayer:(unsigned short)player;
@property(atomic) TemporaryHost *host;
@property(nonatomic, assign) void *inputContext;
@property(nonatomic, copy) HIDFreeMouseAbsoluteSyncHandler freeMouseAbsoluteSyncHandler;

/// Main thread: the pointer is at `viewPoint` in the stream view now. Calibrates the map that lets the CoreHID thread
/// read the pointer in view coordinates without the main thread (FreeMouseLivePointer.h).
- (void)updateFreeMouseLivePointerMapWithViewPoint:(NSPoint)viewPoint
                                     referenceSize:(NSSize)referenceSize
                                       viewFlipped:(BOOL)viewFlipped;
/// Main thread: the map is no longer valid (the pointer is not the stream's: capture released, menu, outside the view).
- (void)invalidateFreeMouseLivePointerMap;

- (instancetype)init:(TemporaryHost *)host;

- (void)flagsChanged:(NSEvent *)event;

// Tells the adapter about a Command edge the stream window saw, including one it holds back from the host.
- (void)noteKeyboardCommandEdgeForEvent:(NSEvent *)event;
- (void)keyDown:(NSEvent *)event;
- (void)keyUp:(NSEvent *)event;

// Sends committed text from the Mac input method as UTF-8 text. Returns NO when nothing could be sent.
- (BOOL)sendUtf8Text:(NSString *)text;

- (void)releaseAllModifierKeys;
- (void)sendSyntheticRemoteShortcut:(StreamShortcut *)shortcut;
- (void)sendDirectCapsLockDown:(BOOL)down modifierEvent:(nullable NSEvent *)event;
- (void)sendSyntheticRemoteModifierTapForFlags:(NSEventModifierFlags)modifierFlags;
- (void)sendSyntheticRemoteModifierTapForKeyCode:(unsigned short)keyCode
            preferShortcutTranslationCommandMapping:(BOOL)preferShortcutTranslationCommandMapping;
- (void)beginDeferredShortcutTranslationCommandHoldForKeyCode:(unsigned short)keyCode;
- (void)endDeferredShortcutTranslationCommandHoldForKeyCode:(unsigned short)keyCode;
- (BOOL)getLastAbsolutePointerHostX:(short *)hostX
                              hostY:(short *)hostY
                     referenceWidth:(short *)referenceWidth
                    referenceHeight:(short *)referenceHeight
                              ageMs:(uint64_t *)ageMs
                             source:(NSString * __autoreleasing *)source;
- (void)refreshInputDiagnosticsPreference;
- (void)resetInputDiagnostics;
- (HIDInputDiagnosticsSnapshot *)consumeInputDiagnosticsSnapshot;
- (void)refreshMouseInputConfiguration;
- (void)refreshGamepadMouseModeConfiguration;
- (void)tearDownHidManager;
- (BOOL)shouldUseAbsolutePointerPathForCurrentConfiguration;
- (BOOL)shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration;
- (BOOL)hasRecentCoreHIDMouseMovement;
/// hasRecentCoreHIDMouseMovement read once for an AppKit mouse event: the first caller for the event reads it and
/// later callers for the same event get that answer, so the reconciliation and the event dispatch cannot disagree.
- (BOOL)hasRecentCoreHIDMouseMovementForAppKitEvent:(NSEvent *)event;
/// The CoreHID mouse state for the log: Input Monitoring, the devices it matched, and whether it was found silent.
- (NSString *)coreHIDDiagnosticSummary;

@end

// Native Windows precision touchpad: raw trackpad contacts instead of mouse motion and scrolling.
@interface HIDSupport (PrecisionTouchpad)
- (void)setUpPrecisionTouchpad;
- (void)refreshPrecisionTouchpadConfiguration;
- (void)handleTrackpadTouchesEvent:(NSEvent *)event inView:(NSView *)view;
@end

// Direct touch (touchscreen Mac, Sidecar iPad): what reaches the host from the touch layer. All of these
// queue on the input queue like every other input; none of them read AppKit events.
@interface HIDSupport (DirectTouch)
/// LiGetHostFeatureFlags() of this stream's connection (0 until the connection knows).
- (uint32_t)touchHostFeatureFlags;
/// LiSendTouchEvent, in order on the input queue. A pointer's later events go out only after its DOWN did.
- (void)sendTouchWireEvent:(uint8_t)eventType pointerId:(uint32_t)pointerId x:(float)x y:(float)y;
- (void)sendTouchRelativeDeltaX:(short)deltaX deltaY:(short)deltaY;
/// x and y in 0..1 over the picture, top-left origin. referenceSize is the picture size in pixels.
- (void)sendTouchAbsoluteX:(float)x y:(float)y referenceSize:(CGSize)referenceSize;
- (void)sendTouchMouseButton:(int)button pressed:(BOOL)pressed;
- (void)sendTouchHighResScroll:(short)amount;
@end

@interface HIDSupport (PointerInput)
- (BOOL)hasPressedMouseButtons;
- (void)releaseAllPressedMouseButtons;
- (void)mouseDown:(NSEvent *)event withButton:(int)button;
- (void)mouseUp:(NSEvent *)event withButton:(int)button;
- (void)mouseMoved:(NSEvent *)event;
- (void)setFreeMouseVirtualCursorActive:(BOOL)active;
- (void)resetFreeMouseVirtualCursorState;
- (void)updateFreeMouseVirtualCursorAnchorWithViewPoint:(NSPoint)viewPoint
                                          referenceSize:(NSSize)referenceSize;
- (BOOL)reconcileFreeMouseVirtualCursorToViewPoint:(NSPoint)viewPoint
                                     referenceSize:(NSSize)referenceSize
                               correctionThreshold:(CGFloat)correctionThreshold;
/// Same, and reports how far (view points, larger axis) the virtual cursor was from `viewPoint` before it was re-anchored.
- (BOOL)reconcileFreeMouseVirtualCursorToViewPoint:(NSPoint)viewPoint
                                     referenceSize:(NSSize)referenceSize
                               correctionThreshold:(CGFloat)correctionThreshold
                                          driftOut:(nullable double *)driftOut;
- (BOOL)getFreeMouseVirtualCursorPoint:(NSPoint *)viewPoint
                         referenceSize:(NSSize *)referenceSize;
- (void)sendAbsoluteMousePositionForViewPoint:(NSPoint)viewPoint
                                referenceSize:(NSSize)referenceSize
                                clampToBounds:(BOOL)clampToBounds;
- (void)sendMouseButton:(int)button
                pressed:(BOOL)pressed
      syncedToViewPoint:(NSPoint)viewPoint
          referenceSize:(NSSize)referenceSize
          clampToBounds:(BOOL)clampToBounds;
- (BOOL)absoluteMousePayloadForViewPoint:(NSPoint)viewPoint
                           referenceSize:(NSSize)referenceSize
                           clampToBounds:(BOOL)clampToBounds
                                   hostX:(short *)hostX
                                   hostY:(short *)hostY
                          referenceWidth:(short *)referenceWidth
                         referenceHeight:(short *)referenceHeight;
- (void)suppressRelativeMouseMotionForMilliseconds:(uint64_t)durationMs;
@end

@interface HIDSupport (ScrollInput)
- (void)scrollWheel:(NSEvent *)event;
@end

@interface HIDSupport (RumbleOutput)
- (void)submitAuthoredRumbleLow:(unsigned short)low high:(unsigned short)high
                     sequence:(uint32_t)sequence discontinuity:(BOOL)discontinuity;
- (void)rumbleForPlayer:(unsigned short)player low:(UInt16)low high:(UInt16)high;
- (void)rumbleLowFreqMotor:(unsigned short)lowFreqMotor
             highFreqMotor:(unsigned short)highFreqMotor;
@end
