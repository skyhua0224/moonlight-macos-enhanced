//
//  StreamViewController.m
//  Moonlight for macOS
//
//  Created by Michael Kenny on 25/12/17.
//  Copyright © 2017 Moonlight Stream. All rights reserved.
//

#import "LatencyProbe.h"
#import "HostPathRank.h"
#import "StreamViewController_Internal.h"
#import "AppAssetManager.h"
#import "RemoteUSBForwardingSession.h"
#import "ConnectionEndpointStore.h"
#import "PadIdentity.h"
#include <net/if.h>
#include "Limelight.h"
#include "../../../modules/controller-feedback/ControllerFeedbackEnvelope.h"
#include "../../Input/ControllerShortcutAdapter.h"

// AppKit requires a window subclass to retain key eligibility after the
// title bar is removed. The stream presentation segue creates this window.
@interface ClientWindow : NSWindow
@end

@interface StreamWindowSegue : NSStoryboardSegue
@end

@implementation StreamWindowSegue
- (void)perform {
    StreamViewController *controller = self.destinationController;
    // prepareForSegue: supplies the host/app before the view is loaded here.
    // The implicit "show" segue would instead create an ordinary NSWindow.
    NSRect contentRect = NSMakeRect(0, 0, controller.view.frame.size.width, controller.view.frame.size.height);
    ClientWindow *window = [[ClientWindow alloc] initWithContentRect:contentRect
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
            NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    window.contentViewController = controller;
    window.identifier = @"ClientStreamWindow";
    window.releasedWhenClosed = NO;
    window.tabbingMode = NSWindowTabbingModeDisallowed;
    NSWindowController *windowController = [[NSWindowController alloc] initWithWindow:window];
    controller.presentationWindowController = windowController;
    [windowController showWindow:self];
    [window makeKeyAndOrderFront:self];
}
@end

@implementation ClientWindow
- (void)close {
    // Keep the window and controller alive until AppKit has finished its close
    // notification, then break the presentation retain cycle explicitly.
    __attribute__((objc_precise_lifetime)) NSWindow *closingWindow = self;
    NSWindowController *windowController = self.windowController;
    NSViewController *contentController = self.contentViewController;
    [super close];
    if ([contentController isKindOfClass:StreamViewController.class]) {
        [(StreamViewController *)contentController finishClosingStreamWindow:self];
    }
    self.excludedFromWindowsMenu = YES;
    [NSApp removeWindowsItem:self];
    self.delegate = nil;
    self.contentViewController = nil;
    windowController.window = nil;
    (void)closingWindow;
}
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
@end

static NSScreen *MLScreenContainingMouseLocation(void) {
    NSPoint mouseLocation = [NSEvent mouseLocation];
    for (NSScreen *screen in [NSScreen screens]) {
        if (NSPointInRect(mouseLocation, screen.frame)) {
            return screen;
        }
    }
    return [NSScreen mainScreen];
}

// Estimates the display's HDR luminance (nits) from its EDR capability. macOS
// exposes no panel nits, so the headroom ratio is scaled by the 100-nit SDR
// reference white. Returns NO when the screen has no HDR headroom.
static BOOL MLEstimateScreenHdrLuminance(NSScreen *screen, double *maxNits, double *minNits, double *avgNits) {
    if (screen == nil) {
        return NO;
    }
    CGFloat potential = screen.maximumPotentialExtendedDynamicRangeColorComponentValue;
    CGFloat reference = screen.maximumReferenceExtendedDynamicRangeColorComponentValue;
    CGFloat current = screen.maximumExtendedDynamicRangeColorComponentValue;
    // Reference modes pin the headroom to the mastering peak; otherwise take
    // the best of what the system reports.
    CGFloat headroom = reference > 1.0 ? reference : MAX(potential, current);
    if (!(headroom > 1.05)) {
        return NO;
    }
    const double sdrReferenceWhiteNits = 100.0;
    double peak = MIN(MAX(headroom * sdrReferenceWhiteNits, 100.0), 10000.0);
    NSNumber *screenNumber = screen.deviceDescription[@"NSScreenNumber"];
    if (screenNumber != nil && CGDisplayIsBuiltin((CGDirectDisplayID)screenNumber.unsignedIntValue)) {
        // The built-in XDR panel peaks at 1600 nits whatever the SDR brightness.
        peak = MIN(peak, 1600.0);
    }
    *maxNits = peak;
    *minNits = 0.001;
    *avgNits = MAX(1.0, peak * 0.5);
    return YES;
}

static const NSTimeInterval MLClipboardMonitorInterval = 0.25;
static const NSUInteger MLClipboardImageSizeLimit = 4 * 1024 * 1024;
static const NSUInteger MLClipboardBlobSizeLimit = 64 * 1024 * 1024;
static const uint64_t MLClipboardActivationRepeatLogIntervalMs = 1000;
static const uint64_t MLClipboardControlStartupGraceMs = 500;
static const uint64_t MLClipboardFNVOffsetBasis = 14695981039346656037ULL;
static const uint64_t MLClipboardFNVPrime = 1099511628211ULL;
static const uint8_t MLClipboardAgentWireVersion = 1;
static const NSUInteger MLClipboardAgentFrameHeaderSize = 10;
static const NSUInteger MLClipboardAgentInlinePayloadLimit = 60000;
// common-c carries control payload lengths as a signed 16-bit value, so an
// outgoing frame must stay below INT16_MAX; anything larger goes via blob upload.
static const NSUInteger MLClipboardAgentOutgoingInlinePayloadLimit = 32000;

static __weak StreamViewController *MLActiveClipboardController = nil;

typedef NS_ENUM(NSInteger, MLClipboardActivationDiagnosticState) {
    MLClipboardActivationDiagnosticStateIdle = 0,
    MLClipboardActivationDiagnosticStateDisabled = 1,
    MLClipboardActivationDiagnosticStateNotOwner = 2,
    MLClipboardActivationDiagnosticStateNoConnection = 3,
    MLClipboardActivationDiagnosticStateControlNotReady = 4,
};

static uint64_t MLClipboardHashAppend(uint64_t hash, const void *bytes, NSUInteger length) {
    const uint8_t *cursor = bytes;
    for (NSUInteger index = 0; index < length; index++) {
        hash ^= cursor[index];
        hash *= MLClipboardFNVPrime;
    }
    return hash;
}

static NSString *MLNormalizeClipboardText(NSString *text) {
    if (text.length == 0) {
        return text ?: @"";
    }

    NSString *normalized = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    normalized = [normalized stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    return normalized;
}

static uint64_t MLComputeClipboardHash(uint8_t type, NSData *data, NSString *name) {
    uint64_t hash = MLClipboardFNVOffsetBasis;
    hash = MLClipboardHashAppend(hash, &type, sizeof(type));

    if (data.length > 0) {
        hash = MLClipboardHashAppend(hash, data.bytes, data.length);
    }

    const char *nameUtf8 = name.length > 0 ? name.UTF8String : NULL;
    if (nameUtf8 != NULL) {
        hash = MLClipboardHashAppend(hash, nameUtf8, strlen(nameUtf8));
    }

    return hash;
}

static uint64_t MLGenerateClipboardItemId(void) {
    return (((uint64_t)LiGetMillis()) << 16) ^ (uint64_t)arc4random();
}

static NSData *MLClipboardAgentEncodeFrame(uint8_t kind, uint32_t token, NSData *payload) {
    if (payload == nil || payload.length > MLClipboardAgentOutgoingInlinePayloadLimit) {
        return nil;
    }

    NSMutableData *frame = [NSMutableData dataWithCapacity:MLClipboardAgentFrameHeaderSize + payload.length];
    uint8_t version = MLClipboardAgentWireVersion;
    uint32_t tokenLE = CFSwapInt32HostToLittle(token);
    uint32_t lengthLE = CFSwapInt32HostToLittle((uint32_t)payload.length);
    [frame appendBytes:&version length:sizeof(version)];
    [frame appendBytes:&kind length:sizeof(kind)];
    [frame appendBytes:&tokenLE length:sizeof(tokenLE)];
    [frame appendBytes:&lengthLE length:sizeof(lengthLE)];
    [frame appendData:payload];
    return frame;
}

static BOOL MLClipboardAgentDecodeFrame(const uint8_t *bytes,
                                        NSUInteger length,
                                        uint8_t *kind,
                                        uint32_t *token,
                                        NSData **payload) {
    if (bytes == NULL || length < MLClipboardAgentFrameHeaderSize ||
        bytes[0] != MLClipboardAgentWireVersion || kind == NULL ||
        token == NULL || payload == NULL) {
        return NO;
    }

    uint32_t tokenLE = 0;
    uint32_t payloadLengthLE = 0;
    memcpy(&tokenLE, bytes + 2, sizeof(tokenLE));
    memcpy(&payloadLengthLE, bytes + 6, sizeof(payloadLengthLE));
    uint32_t payloadLength = CFSwapInt32LittleToHost(payloadLengthLE);
    if (payloadLength > MLClipboardAgentInlinePayloadLimit ||
        length < MLClipboardAgentFrameHeaderSize + payloadLength) {
        return NO;
    }

    uint8_t decodedKind = bytes[1];
    if (decodedKind != LI_CLIPBOARD_KIND_TEXT &&
        decodedKind != LI_CLIPBOARD_KIND_PNG &&
        decodedKind != LI_CLIPBOARD_KIND_REF) {
        return NO;
    }

    *kind = decodedKind;
    *token = CFSwapInt32LittleToHost(tokenLE);
    *payload = [NSData dataWithBytes:bytes + MLClipboardAgentFrameHeaderSize
                               length:payloadLength];
    return YES;
}

@interface MLClipboardItemSnapshot : NSObject

@property(nonatomic, assign) uint8_t type;
@property(nonatomic, strong) NSData *data;
@property(nonatomic, copy) NSString *mimeType;
@property(nonatomic, copy) NSString *name;
@property(nonatomic, assign) uint64_t itemId;
@property(nonatomic, assign) uint64_t contentHash;
@property(nonatomic, assign) uint32_t flags;

+ (instancetype)snapshotWithClipboardItem:(const LI_CLIPBOARD_ITEM *)item;

@end

@implementation MLClipboardItemSnapshot

+ (instancetype)snapshotWithClipboardItem:(const LI_CLIPBOARD_ITEM *)item {
    if (item == NULL) {
        return nil;
    }

    MLClipboardItemSnapshot *snapshot = [[MLClipboardItemSnapshot alloc] init];
    snapshot.type = item->type;
    snapshot.data = item->length > 0 && item->data != NULL
        ? [NSData dataWithBytes:item->data length:item->length]
        : [NSData data];
    snapshot.mimeType = item->mimeType != NULL ? [NSString stringWithUTF8String:item->mimeType] : nil;
    snapshot.name = item->name != NULL ? [NSString stringWithUTF8String:item->name] : nil;
    snapshot.itemId = item->itemId;
    snapshot.contentHash = item->contentHash;
    snapshot.flags = item->flags;
    return snapshot;
}

@end

@interface MLStreamScopedConnectionCallbacks : NSObject <ConnectionCallbacks>

- (instancetype)initWithOwner:(id<MLStreamScopedCallbackOwner>)owner generation:(NSUInteger)generation;

@end

@implementation MLStreamScopedConnectionCallbacks {
    __weak id<MLStreamScopedCallbackOwner> _owner;
    NSUInteger _generation;
}

- (instancetype)initWithOwner:(id<MLStreamScopedCallbackOwner>)owner generation:(NSUInteger)generation {
    self = [super init];
    if (self) {
        _owner = owner;
        _generation = generation;
    }
    return self;
}

- (BOOL)forwardIfCurrentNamed:(NSString *)name block:(void (^)(id<MLStreamScopedCallbackOwner> owner))block {
    id<MLStreamScopedCallbackOwner> owner = _owner;
    if (!owner) {
        Log(LOG_W, @"[diag] Dropping stream callback with no owner: %@ gen=%lu",
            name ?: @"unknown",
            (unsigned long)_generation);
        return NO;
    }
    if (![owner isActiveStreamGeneration:_generation]) {
        Log(LOG_I, @"[diag] Ignoring stale stream callback: %@ gen=%lu",
            name ?: @"unknown",
            (unsigned long)_generation);
        return NO;
    }
    if (block) {
        block(owner);
    }
    return YES;
}

- (void)connectionStarted {
    [self forwardIfCurrentNamed:@"connectionStarted" block:^(id<MLStreamScopedCallbackOwner> owner) {
        [owner connectionStarted];
    }];
}

- (void)connectionTerminated:(int)errorCode {
    [self forwardIfCurrentNamed:@"connectionTerminated" block:^(id<MLStreamScopedCallbackOwner> owner) {
        [owner connectionTerminated:errorCode];
    }];
}

- (void)stageStarting:(const char *)stageName {
    [self forwardIfCurrentNamed:@"stageStarting" block:^(id<MLStreamScopedCallbackOwner> owner) {
        [owner stageStarting:stageName];
    }];
}

- (void)stageComplete:(const char *)stageName {
    [self forwardIfCurrentNamed:@"stageComplete" block:^(id<MLStreamScopedCallbackOwner> owner) {
        [owner stageComplete:stageName];
    }];
}

- (void)stageFailed:(const char *)stageName withError:(int)errorCode {
    [self forwardIfCurrentNamed:@"stageFailed" block:^(id<MLStreamScopedCallbackOwner> owner) {
        [owner stageFailed:stageName withError:errorCode];
    }];
}

- (void)launchFailed:(NSString *)message {
    [self forwardIfCurrentNamed:@"launchFailed" block:^(id<MLStreamScopedCallbackOwner> owner) {
        [owner launchFailed:message];
    }];
}

- (void)rumble:(unsigned short)controllerNumber
 lowFreqMotor:(unsigned short)lowFreqMotor
highFreqMotor:(unsigned short)highFreqMotor {
    [self forwardIfCurrentNamed:@"rumble" block:^(id<MLStreamScopedCallbackOwner> owner) {
        [owner rumble:controllerNumber lowFreqMotor:lowFreqMotor highFreqMotor:highFreqMotor];
    }];
}

- (void)rumbleTriggers:(unsigned short)controllerNumber
      leftTriggerMotor:(unsigned short)leftTriggerMotor
     rightTriggerMotor:(unsigned short)rightTriggerMotor {
    [self forwardIfCurrentNamed:@"rumbleTriggers" block:^(id<MLStreamScopedCallbackOwner> owner) {
        if ([owner respondsToSelector:@selector(rumbleTriggers:leftTriggerMotor:rightTriggerMotor:)]) {
            [owner rumbleTriggers:controllerNumber leftTriggerMotor:leftTriggerMotor rightTriggerMotor:rightTriggerMotor];
        }
    }];
}

- (void)setControllerLED:(unsigned short)controllerNumber
                       red:(unsigned char)red
                     green:(unsigned char)green
                      blue:(unsigned char)blue {
    [self forwardIfCurrentNamed:@"setControllerLED" block:^(id<MLStreamScopedCallbackOwner> owner) {
        if ([owner respondsToSelector:@selector(setControllerLED:red:green:blue:)]) {
            [owner setControllerLED:controllerNumber red:red green:green blue:blue];
        }
    }];
}

- (void)setAdaptiveTriggers:(unsigned short)controllerNumber
                 eventFlags:(unsigned char)eventFlags
                   typeLeft:(unsigned char)typeLeft
                  typeRight:(unsigned char)typeRight
                       left:(const unsigned char *)left
                      right:(const unsigned char *)right {
    NSData *leftPayload = left != NULL ? [NSData dataWithBytes:left length:DS_EFFECT_PAYLOAD_SIZE] : nil;
    NSData *rightPayload = right != NULL ? [NSData dataWithBytes:right length:DS_EFFECT_PAYLOAD_SIZE] : nil;
    [self forwardIfCurrentNamed:@"setAdaptiveTriggers" block:^(id<MLStreamScopedCallbackOwner> owner) {
        if ([owner respondsToSelector:@selector(setAdaptiveTriggers:eventFlags:typeLeft:typeRight:left:right:)]) {
            [owner setAdaptiveTriggers:controllerNumber eventFlags:eventFlags typeLeft:typeLeft typeRight:typeRight
                                   left:leftPayload.bytes right:rightPayload.bytes];
        }
    }];
}

- (void)ds5HapticsIrV2:(const LI_DS5_HAPTICS_IR_FRAME_V2 *)frame {
    [self forwardIfCurrentNamed:@"ds5HapticsIrV2" block:^(id<MLStreamScopedCallbackOwner> owner) {
        if ([owner respondsToSelector:@selector(ds5HapticsIrV2:)]) [owner ds5HapticsIrV2:frame];
    }];
}

- (void)ds5OutputExtension:(const LI_DS5_OUTPUT_EXTENSION *)output {
    if (output == NULL) return;
    const LI_DS5_OUTPUT_EXTENSION copy = *output;
    [self forwardIfCurrentNamed:@"ds5OutputExtension" block:^(id<MLStreamScopedCallbackOwner> owner) {
        if ([owner respondsToSelector:@selector(ds5OutputExtension:)]) [owner ds5OutputExtension:&copy];
    }];
}

- (void)ds5HapticsPcm:(const LI_DS5_HAPTICS_PCM_FRAME *)frame {
    [self forwardIfCurrentNamed:@"ds5HapticsPcm" block:^(id<MLStreamScopedCallbackOwner> owner) {
        if ([owner respondsToSelector:@selector(ds5HapticsPcm:)]) {
            [owner ds5HapticsPcm:frame];
        }
    }];
}

- (void)setMotionEventState:(unsigned short)controllerNumber
                  motionType:(unsigned char)motionType
                reportRateHz:(unsigned short)reportRateHz {
    [self forwardIfCurrentNamed:@"setMotionEventState" block:^(id<MLStreamScopedCallbackOwner> owner) {
        if ([owner respondsToSelector:@selector(setMotionEventState:motionType:reportRateHz:)]) {
            [owner setMotionEventState:controllerNumber motionType:motionType reportRateHz:reportRateHz];
        }
    }];
}

- (void)connectionStatusUpdate:(int)status {
    [self forwardIfCurrentNamed:@"connectionStatusUpdate" block:^(id<MLStreamScopedCallbackOwner> owner) {
        [owner connectionStatusUpdate:status];
    }];
}

- (void)clipboardItemReceived:(const LI_CLIPBOARD_ITEM *)item {
    [self forwardIfCurrentNamed:@"clipboardItemReceived" block:^(id<MLStreamScopedCallbackOwner> owner) {
        if ([owner respondsToSelector:@selector(clipboardItemReceived:)]) {
            [owner clipboardItemReceived:item];
        }
    }];
}

- (void)streamResolutionChanged:(uint32_t)width height:(uint32_t)height {
    [self forwardIfCurrentNamed:@"streamResolutionChanged" block:^(id<MLStreamScopedCallbackOwner> owner) {
        if ([owner respondsToSelector:@selector(streamResolutionChanged:height:)]) {
            [owner streamResolutionChanged:width height:height];
        }
    }];
}

- (void)audioCodecNotice:(NSString *)message {
    [self forwardIfCurrentNamed:@"audioCodecNotice" block:^(id<MLStreamScopedCallbackOwner> owner) {
        if ([owner respondsToSelector:@selector(audioCodecNotice:)]) {
            [owner audioCodecNotice:message];
        }
    }];
}

- (void)audioLayoutUnavailable {
    [self forwardIfCurrentNamed:@"audioLayoutUnavailable" block:^(id<MLStreamScopedCallbackOwner> owner) {
        if ([owner respondsToSelector:@selector(audioLayoutUnavailable)]) {
            [owner audioLayoutUnavailable];
        }
    }];
}

- (void)remoteTextContextUpdated:(const LI_REMOTE_TEXT_CONTEXT *)context {
    // The context is only valid during the callback, so hand over a copy.
    NSData *snapshot = context != NULL ? [NSData dataWithBytes:context length:sizeof(*context)] : nil;
    [self forwardIfCurrentNamed:@"remoteTextContextUpdated" block:^(id<MLStreamScopedCallbackOwner> owner) {
        if (snapshot != nil && [owner respondsToSelector:@selector(remoteTextContextUpdated:)]) {
            [owner remoteTextContextUpdated:(const LI_REMOTE_TEXT_CONTEXT *)snapshot.bytes];
        }
    }];
}

- (void)clipboardDataReceived:(const uint8_t *)data length:(uint32_t)length {
    NSData *frame = data != NULL && length > 0 ? [NSData dataWithBytes:data length:length] : nil;
    [self forwardIfCurrentNamed:@"clipboardDataReceived" block:^(id<MLStreamScopedCallbackOwner> owner) {
        if ([owner respondsToSelector:@selector(clipboardDataReceived:length:)]) {
            [owner clipboardDataReceived:frame.bytes length:(uint32_t)frame.length];
        }
    }];
}

@end

@implementation StreamViewController

- (BOOL)useSystemControllerDriver {
    // DualSense touch and output reports are exposed by Apple's Game
    // Controller framework. Select that path automatically for a real DS5,
    // even when the legacy per-host driver preference is still HID.
    return [SettingsClass controllerDriverFor:self.app.host.uuid] == 1 ||
           [ControllerSupport hasDualSenseController];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    __weak StreamViewController *shortcutOwner = self;
    self.controllerShortcutRuntime = [[ControllerShortcutRuntime alloc] initWithHostId:self.app.host.uuid
        actionHandler:^(NSString *action, uint16_t player) {
            [shortcutOwner handleControllerShortcutAction:action player:player];
        } outputHandler:^(uint16_t player) {
            // Only the backend that owns this player may send its gamepad state.
            if (player >= CONTROLLER_SHORTCUT_HID_PLAYER_BASE) {
                [shortcutOwner.hidSupport refreshControllerShortcutOutput];
            } else {
                [shortcutOwner.controllerSupport refreshControllerShortcutOutputForPlayer:player];
            }
        }];

    
    self.cursorHiddenCounter = 0;
    self.isMouseCaptured = NO;
    self.disconnectWasUserInitiated = NO;
    self.suppressConnectionWarningsUntilMs = 0;
    self.pendingDisconnectSource = nil;
    self.currentStreamRiskAssessment = nil;
    self.lastOptionUncaptureAtMs = 0;
    self.stopStreamInProgress = NO;
    self.shouldAttemptReconnect = YES;
    self.reconnectAttemptCount = 0;
    self.reconnectInProgress = NO;
    self.connectWatchdogToken = 0;
    self.didAutoReconnectAfterTimeout = NO;
    self.streamOpQueue = [[NSOperationQueue alloc] init];
    self.streamOpQueue.maxConcurrentOperationCount = 1;
    self.streamHealthSawPayload = NO;
    self.streamHealthNoPayloadStreak = 0;
    self.streamHealthNoDecodeStreak = 0;
    self.streamHealthNoRenderStreak = 0;
    self.streamHealthHighDropStreak = 0;
    self.streamHealthLastPayloadReconnectMs = 0;
    self.streamHealthConnectionStartedMs = 0;
    self.lastConnectionStatus = -1;
    self.connectionPoorStatusBurstCount = 0;
    self.connectionPoorStatusBurstWindowStartMs = 0;
    self.connectionLastIdrRequestMs = 0;
    self.runtimeAutoBitrateCapKbps = 0;
    self.runtimeAutoBitrateBaselineKbps = 0;
    self.runtimeAutoBitrateStableStreak = 0;
    self.runtimeAutoBitrateLastRaiseMs = 0;
    self.isRemoteDesktopMode = [[SettingsClass mouseModeFor:self.app.host.uuid] isEqualToString:@"remote"];
    self.pendingFreeMouseReentryEdge = MLFreeMouseExitEdgeNone;
    self.pendingFreeMouseReentryAtMs = 0;
    self.suppressFreeMouseEdgeUncaptureUntilMs = 0;

    self.hideFullscreenControlBall = [[NSUserDefaults standardUserDefaults] boolForKey:[self fullscreenControlBallDefaultsKey]];
    [self loadPersistedFullscreenControlBallPlacement];
    
    self.awdlSessionOwnerID = NSUUID.UUID.UUIDString;
    [self prepareForStreaming];

    __weak typeof(self) weakSelf = self;

    self.windowDidExitFullScreenNotification = [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidExitFullScreenNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if ([weakSelf isOurWindowTheWindowInNotiifcation:note]) {
            weakSelf.fullscreenTransitionInProgress = NO;
            [weakSelf logCurrentWindowStateWithContext:@"window-did-exit-fullscreen"];
            if (weakSelf.pendingCloseWindowAfterFullscreenExit ||
                (note.object && weakSelf.closeOnLateFullscreenExitWindow == note.object)) {
                weakSelf.pendingCloseWindowAfterFullscreenExit = NO;
                weakSelf.closeOnLateFullscreenExitWindow = nil;
                [weakSelf requestSafeCloseOfStreamWindow];
                return;
            }
            if (weakSelf.pendingWindowMode == PendingWindowModeBorderless) {
                weakSelf.pendingWindowMode = PendingWindowModeNone;
                [weakSelf applyBorderlessMode];
            } else if (weakSelf.pendingWindowMode == PendingWindowModeWindowed) {
                weakSelf.pendingWindowMode = PendingWindowModeNone;
                [weakSelf applyWindowedMode];
            }

            [weakSelf requestStreamMenuEntrypointsVisibilityUpdate];
            if ([weakSelf.view.window isKeyWindow]) {
                [weakSelf uncaptureMouseWithCode:@"MUC001" reason:@"window-exited-fullscreen"];
                [weakSelf rearmMouseCaptureIfPossibleWithReason:@"window-exited-fullscreen"];
                [weakSelf scheduleDeferredMouseCaptureRearmWithReason:@"window-exited-fullscreen" delay:0.12];
                [weakSelf scheduleDeferredMouseCaptureRearmWithReason:@"window-exited-fullscreen" delay:0.35];
                [weakSelf scheduleDeferredMouseCaptureRearmWithReason:@"window-exited-fullscreen" delay:0.70];
            }
        }
    }];

    self.windowDidEnterFullScreenNotification = [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidEnterFullScreenNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if ([weakSelf isOurWindowTheWindowInNotiifcation:note]) {
            weakSelf.fullscreenTransitionInProgress = NO;
            [weakSelf logCurrentWindowStateWithContext:@"window-did-enter-fullscreen"];
            if (note.object && weakSelf.closeOnLateFullscreenExitWindow == note.object) {
                weakSelf.closeOnLateFullscreenExitWindow = nil;
                [weakSelf requestSafeCloseOfStreamWindow];
                return;
            }
            if (weakSelf.pendingCloseWindowAfterFullscreenExit) {
                // Disconnect raced entry. Leave only this Space, on the next turn.
                NSUInteger token = weakSelf.fullscreenCloseToken;
                __weak NSWindow *entered = note.object;
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSWindow *window = entered;
                    if (weakSelf.pendingCloseWindowAfterFullscreenExit && weakSelf.fullscreenCloseToken == token && window &&
                        window == weakSelf.view.window && !weakSelf.fullscreenTransitionInProgress &&
                        (window.styleMask & NSWindowStyleMaskFullScreen)) {
                        [window toggleFullScreen:weakSelf];
                    }
                });
                return;
            }
            [weakSelf requestStreamMenuEntrypointsVisibilityUpdate];
            if ([weakSelf isWindowInCurrentSpace]) {
                if ([weakSelf isWindowFullscreen]) {
                    if ([weakSelf.view.window isKeyWindow]) {
                        [weakSelf uncaptureMouseWithCode:@"MUC002" reason:@"window-entered-fullscreen"];
                        [weakSelf rearmMouseCaptureIfPossibleWithReason:@"window-entered-fullscreen"];
                        [weakSelf scheduleDeferredMouseCaptureRearmWithReason:@"window-entered-fullscreen" delay:0.12];
                        [weakSelf scheduleDeferredMouseCaptureRearmWithReason:@"window-entered-fullscreen" delay:0.35];
                        [weakSelf scheduleDeferredMouseCaptureRearmWithReason:@"window-entered-fullscreen" delay:0.70];
                    }
                }
            }
        }
    }];
    
    self.windowDidResignKeyNotification = [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidResignKeyNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        [weakSelf refreshControllerShortcutContext];
        [weakSelf refreshSystemGestureBlockWithReason:@"window-resigned-key"];
        if ([weakSelf isOurWindowTheWindowInNotiifcation:note]) {
            [weakSelf logKeyLossDiagnosticsForStage:@"received" code:@"MUC003" reason:@"window-resigned-key"];
            if ([weakSelf shouldSuppressTransientKeyLossUncaptureForCode:@"MUC003" reason:@"window-resigned-key"]) {
                [weakSelf logKeyLossDiagnosticsForStage:@"skip-top-edge-click" code:@"MUC003" reason:@"window-resigned-key"];
                [weakSelf logMouseUncaptureStage:@"skip-top-edge-click" code:@"MUC003" reason:@"window-resigned-key"];
                [weakSelf scheduleTransientKeyLossRecoveryWithReason:@"window-resigned-key"];
                return;
            }
            [weakSelf requestMouseUncaptureWhenSafeWithReason:@"window-resigned-key" code:@"MUC003"];
        }
    }];
    self.windowDidBecomeKeyNotification = [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidBecomeKeyNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        [weakSelf refreshControllerShortcutContext];
        [weakSelf refreshSystemGestureBlockWithReason:@"window-became-key"];
        if ([weakSelf isOurWindowTheWindowInNotiifcation:note]) {
            if ([weakSelf isWindowInCurrentSpace]) {
                if ([weakSelf.view.window isKeyWindow]) {
                    [weakSelf claimClipboardSyncOwnershipIfNeeded];
                    Log(LOG_D, @"[diag] Window became key; rearming input capture (fullscreen=%d style=%llu level=%ld)",
                        [weakSelf isWindowFullscreen] ? 1 : 0,
                        (unsigned long long)weakSelf.view.window.styleMask,
                        (long)weakSelf.view.window.level);
                    [weakSelf prepareCoreHIDFreeMouseStateForFocusRegainWithReason:@"window-became-key"];
                    [weakSelf uncaptureMouseWithCode:@"MUC004" reason:@"window-became-key"];
                    [weakSelf rearmMouseCaptureIfPossibleWithReason:@"window-became-key"];
                    [weakSelf scheduleDeferredMouseCaptureRearmWithReason:@"window-became-key" delay:0.10];
                    [weakSelf scheduleDeferredMouseCaptureRearmWithReason:@"window-became-key" delay:0.28];
                    [weakSelf scheduleDeferredMouseCaptureRearmWithReason:@"window-became-key" delay:0.60];
                }
            }
        } else {
            [weakSelf logKeyLossDiagnosticsForStage:@"received" code:@"MUC005" reason:@"other-window-became-key"];
            if ([weakSelf shouldSuppressTransientKeyLossUncaptureForCode:@"MUC005" reason:@"other-window-became-key"]) {
                [weakSelf logKeyLossDiagnosticsForStage:@"skip-top-edge-click" code:@"MUC005" reason:@"other-window-became-key"];
                [weakSelf logMouseUncaptureStage:@"skip-top-edge-click" code:@"MUC005" reason:@"other-window-became-key"];
                [weakSelf scheduleTransientKeyLossRecoveryWithReason:@"other-window-became-key"];
                return;
            }
            [weakSelf requestMouseUncaptureWhenSafeWithReason:@"other-window-became-key" code:@"MUC005"];
        }
    }];
    self.presentationVisibilityObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSWindowDidChangeOcclusionStateNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if ([weakSelf isOurWindowTheWindowInNotiifcation:note]) {
                NSWindow *window = weakSelf.view.window;
                weakSelf.streamMan.connection.renderer.presentationSuspended =
                    !window.isVisible || !(window.occlusionState & NSWindowOcclusionStateVisible);
            }
        }];
    
    self.windowWillCloseNotification = [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowWillCloseNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if ([weakSelf isOurWindowTheWindowInNotiifcation:note]) {
            [weakSelf beginStopStreamIfNeededWithReason:@"window-will-close"]; 
            weakSelf.presentationWindowController = nil;
        }
    }];

    self.appDidResignActiveObserver = [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidResignActiveNotification object:NSApp queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        [weakSelf refreshControllerShortcutContext];
        weakSelf.globalInactivePointerInsideStreamView = NO;
        [weakSelf refreshSystemGestureBlockWithReason:@"app-resigned-active"];
        [weakSelf requestMouseUncaptureWhenSafeWithReason:@"app-resigned-active" code:@"MUC006"];
    }];
    self.appDidBecomeActiveObserver = [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidBecomeActiveNotification object:NSApp queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        [weakSelf refreshControllerShortcutContext];
        weakSelf.globalInactivePointerInsideStreamView = NO;
        [weakSelf refreshSystemGestureBlockWithReason:@"app-became-active"];
        if ([weakSelf isWindowInCurrentSpace] && [weakSelf isCurrentPointerInsideStreamView]) {
            [weakSelf ensureStreamWindowKeyIfPossible];
        }
        [weakSelf prepareCoreHIDFreeMouseStateForFocusRegainWithReason:@"app-became-active"];
        [weakSelf rearmMouseCaptureIfPossibleWithReason:@"app-became-active"];
        [weakSelf scheduleDeferredMouseCaptureRearmWithReason:@"app-became-active" delay:0.10];
        [weakSelf scheduleDeferredMouseCaptureRearmWithReason:@"app-became-active" delay:0.28];
        [weakSelf scheduleDeferredMouseCaptureRearmWithReason:@"app-became-active" delay:0.60];
    }];

    self.activeSpaceDidChangeObserver = [[[NSWorkspace sharedWorkspace] notificationCenter]
        addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        if (strongSelf.stopStreamInProgress || strongSelf.reconnectInProgress) {
            return;
        }
        NSWindow *window = strongSelf.view.window;
        BOOL appActive = [NSApp isActive];
        BOOL windowInCurrentSpace = [strongSelf isWindowInCurrentSpace];
        BOOL windowKey = window != nil && window.isKeyWindow;
        BOOL windowMain = window != nil && window.isMainWindow;
        BOOL shouldReleaseForActiveSpaceChange = !appActive || !windowKey || !windowMain ||
            (!windowInCurrentSpace && !strongSelf.fullscreenTransitionInProgress);
        strongSelf.spaceTransitionInProgress = YES;
        [strongSelf logPointerContextForReason:@"active-space-changed"];
        Log(LOG_I, @"[diag] Active space change decision: release=%d appActive=%d currentSpace=%d key=%d main=%d captured=%d fullscreen=%d fullscreenTransition=%d remoteDesktop=%d",
            shouldReleaseForActiveSpaceChange ? 1 : 0,
            appActive ? 1 : 0,
            windowInCurrentSpace ? 1 : 0,
            windowKey ? 1 : 0,
            windowMain ? 1 : 0,
            strongSelf.isMouseCaptured ? 1 : 0,
            [strongSelf isWindowFullscreen] ? 1 : 0,
            strongSelf.fullscreenTransitionInProgress ? 1 : 0,
            strongSelf.isRemoteDesktopMode ? 1 : 0);
        if (shouldReleaseForActiveSpaceChange) {
            [strongSelf requestMouseUncaptureWhenSafeWithReason:@"active-space-changed" code:@"MUC007"];
        } else {
            [strongSelf logMouseUncaptureStage:@"skip-still-active" code:@"MUC007" reason:@"active-space-changed"];
        }
        if (!windowInCurrentSpace) {
            [strongSelf hideEdgeMenuForInactiveSpaceIfNeeded];
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!strongSelf) {
                return;
            }
            strongSelf.spaceTransitionInProgress = NO;
            if (strongSelf.stopStreamInProgress || strongSelf.reconnectInProgress) {
                return;
            }
            if (![strongSelf isWindowInCurrentSpace]) {
                [strongSelf hideEdgeMenuForInactiveSpaceIfNeeded];
                return;
            }
            [strongSelf requestStreamMenuEntrypointsVisibilityUpdate];
            if ([strongSelf isWindowInCurrentSpace] && strongSelf.view.window.isKeyWindow) {
                    [strongSelf rearmMouseCaptureIfPossibleWithReason:@"space-transition-finished"];
                    [strongSelf scheduleDeferredMouseCaptureRearmWithReason:@"space-transition-finished" delay:0.12];
                    [strongSelf scheduleDeferredMouseCaptureRearmWithReason:@"space-transition-finished" delay:0.35];
                    [strongSelf scheduleDeferredMouseCaptureRearmWithReason:@"space-transition-finished" delay:0.75];
            }
        });
    }];
    
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleMouseModeToggledNotification:) name:HIDMouseModeToggledNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleGamepadQuitNotification:) name:HIDGamepadQuitNotification object:nil];

    // Listen for disconnect requests from the session manager
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleSessionDisconnectRequest:) name:@"StreamingSessionRequestDisconnect" object:nil];

    [self installStreamMenuEntrypoints];
    self.controllerMenuBeginObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSMenuDidBeginTrackingNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            weakSelf.controllerMenuDepth++;
            [weakSelf refreshControllerShortcutContext];
        }];
    self.controllerMenuEndObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSMenuDidEndTrackingNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if (weakSelf.controllerMenuDepth > 0) weakSelf.controllerMenuDepth--;
            [weakSelf refreshControllerShortcutContext];
        }];
}

- (void)refreshControllerShortcutContext {
    self.controllerShortcutRuntime.active = NSApp.isActive && self.view.window.isKeyWindow &&
        self.controllerMenuDepth == 0 && !self.controllerControlCenterVisible && !self.stopStreamInProgress;
}
- (void)handleControllerShortcutAction:(NSString *)action player:(unsigned short)player {
    if (!self.controllerShortcutRuntime.active || self.stopStreamInProgress) return;
    if ([action isEqualToString:@"toggleGamepadMouseMode"]) {
        if (player >= CONTROLLER_SHORTCUT_HID_PLAYER_BASE || self.controllerSupport == nil) [self.hidSupport toggleControllerMouseMode];
        else [self.controllerSupport toggleControllerMouseModeForPlayer:player];
    } else if ([action isEqualToString:@"toggleFullscreen"]) {
        if ([self isWindowFullscreen]) [self switchToWindowedMode:nil];
        else [self switchToFullscreenMode:nil];
    } else if ([action isEqualToString:@"captureMouse"]) {
        [self captureMouse];
    } else if ([action isEqualToString:KeyboardTranslationProfile.localActionOpenControlCenter]) {
        [self presentControllerControlCenter];
    } else {
        [self performKeyboardTranslationLocalAction:action];
    }
}

- (void)handleSessionDisconnectRequest:(NSNotification *)note {
    NSString *hostUUID = note.userInfo[@"hostUUID"];
    NSNumber *quitApp = note.userInfo[@"quitApp"];
    Log(LOG_I, @"[diag] Session disconnect request received: requestHost=%@ currentHost=%@ quitApp=%@ userInfo=%@",
        hostUUID ?: @"(nil)",
        self.app.host.uuid ?: @"(nil)",
        quitApp != nil ? (quitApp.boolValue ? @"1" : @"0") : @"(nil)",
        note.userInfo ?: @{});

    if (hostUUID && self.app.host.uuid && ![hostUUID isEqualToString:self.app.host.uuid]) {
        return;
    }

    if (quitApp != nil) {
        if (quitApp.boolValue) {
            [self performCloseAndQuitApp:nil];
        } else {
            [self requestStreamCloseWithSource:@"session-manager-request"];
        }
        return;
    }

    // Programmatic disconnect requests should not show a confirmation alert.
    [self requestStreamCloseWithSource:@"session-manager-request-legacy"];
}

- (void)beginStopStreamIfNeededWithReason:(NSString *)reason {
    [self beginStopStreamIfNeededWithReason:reason completion:nil];
}

- (void)beginStopStreamIfNeededWithReason:(NSString *)reason completion:(void (^)(void))completion {
    @synchronized (self) {
        if (self.stopStreamInProgress) {
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), completion);
            }
            return;
        }
        self.stopStreamInProgress = YES;
        self.activeStreamGeneration += 1;
    }

    // The last picture becomes this app's backdrop the next time it starts.
    VideoDecoderRenderer *lastRenderer = self.streamMan.connection.renderer;
    NSString *backdropHost = self.app.host.uuid;
    NSString *backdropApp = self.app.id;
    if (lastRenderer != nil && backdropHost.length > 0 && backdropApp.length > 0) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            CGImageRef image = [lastRenderer copyLastFrameImageWithMaxWidth:960];
            if (image != NULL) {
                [StreamBackdropStore save:image host:backdropHost app:backdropApp];
                CGImageRelease(image);
            }
        });
    }

    if (backdropHost.length > 0 && backdropApp.length > 0) {
        [MLDeckActivity recordEndedWithHostUUID:backdropHost appId:backdropApp];
    }

    [self stopStreamHealthDiagnostics];
    [self endRemoteDisplayScaleSession];
    [[MLRemoteUSBForwardingSession sharedSession] stop];
    [self logStreamHealthSummaryWithReason:[NSString stringWithFormat:@"begin-stop:%@", reason ?: @"unknown"]];
    [self finalizeInputDiagnosticsWithReason:reason];
    [[AwdlHelperManager sharedManager] endStreamSessionForOwner:self.awdlSessionOwnerID withReason:reason ?: @"begin-stop"];
    [self tearDownStreamLifecycleObserversAndTimers];

    [self tearDownDirectTouchInput];
    self.hidSupport.shouldSendInputEvents = NO;
    self.controllerSupport.shouldSendInputEvents = NO;
    self.hidSupport.inputContext = NULL;
    self.controllerSupport.inputContext = NULL;

    [self broadcastHostOnlineStateForExit];

    // If we are closing while in borderless, ensure we restore system UI state and window constraints.
    dispatch_async(dispatch_get_main_queue(), ^{
        [self restorePresentationOptionsIfNeeded];
        if (self.savedContentAspectRatioValid && self.view.window) {
            @try {
                self.view.window.contentAspectRatio = self.savedContentAspectRatio;
            } @catch (NSException *exception) {
                // ignore
            }
            self.savedContentAspectRatioValid = NO;
        }
    });

    // If we are intentionally stopping, don't attempt auto-reconnect.
    self.shouldAttemptReconnect = NO;
    self.reconnectInProgress = NO;

    // Treat window close / quit shortcuts as a user-initiated disconnect to avoid
    // showing transient "connection is slow" warnings during teardown.
    [self markUserInitiatedDisconnectAndSuppressWarningsForSeconds:2.0 reason:reason];

    // Stopping the stream can block while common-c tears down sockets/ENet.
    // Do cleanup/stop off the main thread so window close doesn't feel like a hang.
    // The closed window may have dropped every other reference by the time the
    // stop finishes. Hold the controller through a __block slot, not a captured
    // self, so the last reference can be handed back to the main queue: dealloc
    // does AppKit cleanup and must not run on this global queue.
    __block StreamViewController *stopOwner = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        StreamViewController *strongSelf = stopOwner;
        stopOwner = nil;
        double start = CACurrentMediaTime();
        if (strongSelf.controllerSupport != nil) {
            double cleanupStart = CACurrentMediaTime();
            dispatch_sync(dispatch_get_main_queue(), ^{
                [strongSelf tearDownControllerSupportOnMainThreadIfNeeded];
            });
            Log(LOG_I, @"Controller cleanup took %.3fs", CACurrentMediaTime() - cleanupStart);
        }

        double stopStart = CACurrentMediaTime();
        [strongSelf.streamMan stopStream];
        Log(LOG_I, @"Stream stop took %.3fs (total %.3fs)", CACurrentMediaTime() - stopStart, CACurrentMediaTime() - start);

        // Ensure streaming state is cleared for this host even if we don't receive a termination callback
        if (strongSelf.app.host.uuid) {
            [[StreamingSessionManager shared] didDisconnectForHost:strongSelf.app.host.uuid];
        }

        if (completion) {
            dispatch_async(dispatch_get_main_queue(), completion);
        }

        void *lastReference = (__bridge_retained void *)strongSelf;
        strongSelf = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            (void)CFBridgingRelease(lastReference);
        });
    });
}

- (void)broadcastHostOnlineStateForExit {
    if (!self.app.host.uuid) {
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        self.app.host.state = StateOnline;

        NSMutableDictionary *states = [NSMutableDictionary dictionaryWithDictionary:self.app.host.addressStates ?: @{}];
        if (self.app.host.activeAddress) {
            states[self.app.host.activeAddress] = @(1);
        }
        self.app.host.addressStates = states;

        [[NSNotificationCenter defaultCenter] postNotificationName:@"HostLatencyUpdated"
                                                            object:nil
                                                          userInfo:@{
                                                              @"uuid": self.app.host.uuid,
                                                              @"latencies": self.app.host.addressLatencies ?: @{},
                                                              @"states": states
                                                          }];
    });
}

- (void)viewDidAppear {
    [super viewDidAppear];
    [self refreshControllerShortcutContext];
    
    self.streamView.keyboardNotifiable = self;
    self.streamView.appName = self.app.name;
    // viewDidAppear runs again every time the window comes back from the Dock or from Command-H. The loading cover
    // belongs to the first appearance only: the stream is running by then, the first frame has been shown and
    // will not be announced again, so a cover put up here would never be taken down (#149).
    if (!self.startupStatusShown) {
        self.startupStatusShown = YES;
        self.streamView.startupBackdrop = [StreamBackdropStore backdropWithHost:self.app.host.uuid ?: @""
                                                                             app:self.app.id ?: @""
                                                                      boxArtPath:[AppAssetManager boxArtPathForApp:self.app]];
        self.streamView.statusText = @"Starting";
    }
    self.view.window.tabbingMode = NSWindowTabbingModeDisallowed;
    self.view.window.delegate = self;
    [self prepareStreamWindowChromeForStreamingIfNeeded];
    [self.view.window makeFirstResponder:self];

    [self installLocalKeyMonitorIfNeeded];
    [self installLocalMouseClickMonitorIfNeeded];
    [self installGlobalMouseMonitorIfNeeded];
    [self installMouseTrackingArea];
    
    NSDictionary *prefs = [SettingsClass getSettingsFor:self.app.host.uuid];

    // A fixed aspect window keeps the stream's shape; Picture Aspect only matters where the
    // window cannot (fullscreen and borderless on a screen of another shape).
    if (!self.freeWindowActive) {
        int width = [self.class getResolution].width;
        int height = [self.class getResolution].height;

        BOOL scaleEnabled = prefs ? [prefs[@"streamResolutionScale"] boolValue] : NO;
        int ratio = prefs ? [prefs[@"streamResolutionScaleRatio"] intValue] : 100;
        if (scaleEnabled && ratio > 0 && ratio != 100) {
            int scaledWidth = width * ratio / 100;
            int scaledHeight = height * ratio / 100;
            width = (scaledWidth / 8) * 8;
            height = (scaledHeight / 8) * 8;
        }

        self.view.window.contentAspectRatio = NSMakeSize(width, height);
    }
    self.view.window.frameAutosaveName = @"Stream Window";
    
    struct Resolution res = [self.class getResolution];
    CGFloat aspectRatio = (res.height > 0) ? ((CGFloat)res.width / (CGFloat)res.height) : (16.0 / 9.0);
    CGFloat initialW = 1280.0;
    CGFloat initialH = initialW / aspectRatio;

    // Sanity check for portrait streams or extreme aspect ratios to avoid huge windows
    if (initialH > 900.0) {
        initialH = 900.0;
        initialW = initialH * aspectRatio;
    }

    NSScreen *preferredScreen = MLScreenContainingMouseLocation();
    NSString *autosaveKey = [NSString stringWithFormat:@"NSWindow Frame %@", self.view.window.frameAutosaveName];
    BOOL hasSavedFrame = [[NSUserDefaults standardUserDefaults] stringForKey:autosaveKey].length > 0;
    if (self.freeWindowActive) {
        // The stream was asked for at this size in prepareForStreaming.
        [self applyFreeWindowGeometryOnScreen:preferredScreen];
    } else if (hasSavedFrame) {
        [self.view.window moonlight_centerWindowOnScreen:preferredScreen];
    } else {
        [self.view.window setFrame:NSMakeRect(0, 0, initialW, initialH) display:NO];
        [self.view.window moonlight_centerWindowOnScreen:preferredScreen];
    }
    
    self.view.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];

    NSInteger displayMode = [SettingsClass displayModeFor:self.app.host.uuid];
    BOOL primeFullscreen = displayMode == 1 && ![self isWindowFullscreen] && !self.fullscreenTransitionInProgress;
    BOOL primeBorderless = displayMode == 2 && ![self isWindowBorderlessMode];
    if (primeFullscreen || primeBorderless) {
        Log(LOG_I, @"[diag] Priming startup display mode before connection handshake: mode=%ld", (long)displayMode);
        [self applyStartupDisplayMode:displayMode];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateWindowSubtitle];
        [self updateConfiguredShortcutMenus];
        [self requestStreamMenuEntrypointsVisibilityUpdate];
        if ([self.view.window isKeyWindow]) {
            [self claimClipboardSyncOwnershipIfNeeded];
        }

        if (!self.streamStartDate) {
            self.streamStartDate = [NSDate date];
        }
        [self startControlCenterTimerIfNeeded];
    });

    __weak typeof(self) weakSelf = self;
    self.settingsDidChangeObserver = [[NSNotificationCenter defaultCenter] addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        [weakSelf updateWindowSubtitle];
        [weakSelf refreshInputDiagnosticsPreference];
    }];
    self.streamShortcutSettingsDidChangeObserver = [[NSNotificationCenter defaultCenter] addObserverForName:@"MoonlightStreamShortcutsDidChange" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }

        NSString *hostId = note.userInfo[@"hostId"];
        if (hostId.length > 0 &&
            ![hostId isEqualToString:@"__global__"] &&
            ![hostId isEqualToString:strongSelf.app.host.uuid]) {
            return;
        }

        [strongSelf updateConfiguredShortcutMenus];
    }];
    self.mouseSettingsDidChangeObserver = [[NSNotificationCenter defaultCenter] addObserverForName:@"MoonlightMouseSettingsDidChange" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }

        NSString *hostId = note.userInfo[@"hostId"];
        if (hostId.length > 0 &&
            ![hostId isEqualToString:@"__global__"] &&
            ![hostId isEqualToString:strongSelf.app.host.uuid]) {
            return;
        }

        NSString *setting = note.userInfo[@"setting"];
        [strongSelf applyLiveMouseSettingsRefreshForSetting:setting];
    }];
    self.hostLatencyUpdatedObserver = [[NSNotificationCenter defaultCenter] addObserverForName:@"HostLatencyUpdated" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        [weakSelf updateWindowSubtitle];
    }];
}

- (void)updateWindowSubtitle {
    NSDictionary *prefs = [SettingsClass getSettingsFor:self.app.host.uuid];
    NSString *method = prefs[@"connectionMethod"];

    NSString* (^addressLabel)(NSString*) = ^NSString* (NSString* addr) {
        if (!addr) {
            return MLString(@"Unknown", nil);
        }

        NSNumber *state = self.app.host.addressStates[addr];
        NSNumber *latency = self.app.host.addressLatencies[addr];
        BOOL online = state ? (state.intValue == 1) : YES;

        if (!online) {
            return [NSString stringWithFormat:@"%@ (%@)", addr, MLString(@"Offline", nil)];
        }
        if (latency && latency.intValue >= 0) {
            NSString *latencyText = [self formattedLatencyTextForDisplay:latency];
            return [NSString stringWithFormat:@"%@ (%@)", addr, latencyText ?: MLString(@"Online", nil)];
        }
        return addr;
    };

    NSString *subtitle = nil;
    if (method && ![method isEqualToString:@"Auto"]) {
        subtitle = [NSString stringWithFormat:@"%@ (%@)", MLString(@"Manual", nil), addressLabel(method)];
    } else {
        subtitle = [NSString stringWithFormat:@"%@ (%@)", MLString(@"Auto", nil), addressLabel(self.app.host.activeAddress)];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        self.view.window.subtitle = subtitle;
    });
}

- (void)dealloc {
    [self tearDownPresentationWindowObservers];
    [[AwdlHelperManager sharedManager] endStreamSessionForOwner:self.awdlSessionOwnerID withReason:@"stream-view-controller-dealloc"];
    [self releaseClipboardSyncOwnershipWithUnbind:NO];
    [self restoreStreamWindowChromeIfNeeded];
    [self tearDownStreamLifecycleObserversAndTimers];

    [self removeMenuTitlebarAccessoryFromWindowIfNeeded];
    self.menuTitlebarAccessory = nil;
    self.menuTitlebarButton = nil;
    self.controlCenterPill = nil;
    self.controlCenterSignalImageView = nil;
    self.controlCenterTimeLabel = nil;
    self.controlCenterTitleLabel = nil;

    [self.edgeMenuAutoCollapseTimer invalidate];
    self.edgeMenuAutoCollapseTimer = nil;
    [self stopEdgeMenuFrameWatchdog];

    if (self.streamHealthTimer) {
        [self.streamHealthTimer invalidate];
        self.streamHealthTimer = nil;
    }

    if (self.localKeyDownMonitor) {
        [NSEvent removeMonitor:self.localKeyDownMonitor];
        self.localKeyDownMonitor = nil;
    }
    if (self.localKeyUpMonitor) {
        [NSEvent removeMonitor:self.localKeyUpMonitor];
        self.localKeyUpMonitor = nil;
    }
    [self.heldKeyEquivalentCodes removeAllObjects];
    if (self.localModifierMonitor) {
        [NSEvent removeMonitor:self.localModifierMonitor];
        self.localModifierMonitor = nil;
    }
    if (self.localMouseClickMonitor) {
        [NSEvent removeMonitor:self.localMouseClickMonitor];
        self.localMouseClickMonitor = nil;
    }
    if (self.globalMouseMovedMonitor) {
        [NSEvent removeMonitor:self.globalMouseMovedMonitor];
        self.globalMouseMovedMonitor = nil;
    }
    self.globalInactivePointerInsideStreamView = NO;

    if (self.mouseTrackingArea) {
        [self.view removeTrackingArea:self.mouseTrackingArea];
        self.mouseTrackingArea = nil;
    }

    if (self.edgeMenuButtonTrackingArea && self.edgeMenuButton) {
        [self.edgeMenuButton removeTrackingArea:self.edgeMenuButtonTrackingArea];
        self.edgeMenuButtonTrackingArea = nil;
    }

    [self.edgeMenuButton removeFromSuperview];
    self.edgeMenuButton = nil;

    [self stopInputDiagnosticsTimer];
    [self tearDownControllerSupportOnMainThreadIfNeeded];
    [self.hidSupport tearDownHidManager];
    self.hidSupport = nil;
}

- (void)tearDownControllerSupportOnMainThreadIfNeeded {
    if (![NSThread isMainThread]) {
        NSAssert(NO, @"tearDownControllerSupportOnMainThreadIfNeeded must run on the main thread");
        return;
    }

    if (self.controllerSupport == nil) {
        return;
    }

    self.controllerSupport.shouldSendInputEvents = NO;
    self.controllerSupport.inputContext = NULL;
    [self.controllerSupport cleanup];
    self.controllerSupport = nil;
}

- (void)tearDownPresentationWindowObservers {
    NSNotificationCenter *defaultCenter = NSNotificationCenter.defaultCenter;
    if (self.windowDidExitFullScreenNotification != nil) {
        [defaultCenter removeObserver:self.windowDidExitFullScreenNotification];
        self.windowDidExitFullScreenNotification = nil;
    }
    if (self.windowDidEnterFullScreenNotification != nil) {
        [defaultCenter removeObserver:self.windowDidEnterFullScreenNotification];
        self.windowDidEnterFullScreenNotification = nil;
    }
    if (self.windowWillCloseNotification != nil) {
        [defaultCenter removeObserver:self.windowWillCloseNotification];
        self.windowWillCloseNotification = nil;
    }
}

- (void)finishClosingStreamWindow:(NSWindow *)window {
    // Network teardown must not own the lifetime of a closed presentation.
    [self beginStopStreamIfNeededWithReason:@"presentation-window-closed"];
    [self tearDownPresentationWindowObservers];
    [self allowDisplaySleep];
    self.pendingCloseWindowAfterFullscreenExit = NO;
    self.closeOnLateFullscreenExitWindow = nil;
    self.presentationWindowController = nil;
}

- (void)tearDownStreamLifecycleObserversAndTimers {
    NSNotificationCenter *defaultCenter = [NSNotificationCenter defaultCenter];
    [self.disconnectConfirmation dismiss];
    self.disconnectConfirmation = nil;
    [self stopInputCaptureFilters];

    if (self.windowDidResignKeyNotification != nil) {
        [defaultCenter removeObserver:self.windowDidResignKeyNotification];
        self.windowDidResignKeyNotification = nil;
    }
    if (self.windowDidBecomeKeyNotification != nil) {
        [defaultCenter removeObserver:self.windowDidBecomeKeyNotification];
        self.windowDidBecomeKeyNotification = nil;
    }
    if (self.presentationVisibilityObserver != nil) {
        [defaultCenter removeObserver:self.presentationVisibilityObserver];
        self.presentationVisibilityObserver = nil;
    }
    self.controllerShortcutRuntime.active = NO;
    [defaultCenter removeObserver:self.controllerMenuBeginObserver];
    [defaultCenter removeObserver:self.controllerMenuEndObserver];
    self.controllerMenuBeginObserver = self.controllerMenuEndObserver = nil;
    if (self.appDidBecomeActiveObserver != nil) {
        [defaultCenter removeObserver:self.appDidBecomeActiveObserver];
        self.appDidBecomeActiveObserver = nil;
    }
    if (self.appDidResignActiveObserver != nil) {
        [defaultCenter removeObserver:self.appDidResignActiveObserver];
        self.appDidResignActiveObserver = nil;
    }
    if (self.settingsDidChangeObserver != nil) {
        [defaultCenter removeObserver:self.settingsDidChangeObserver];
        self.settingsDidChangeObserver = nil;
    }
    if (self.streamShortcutSettingsDidChangeObserver != nil) {
        [defaultCenter removeObserver:self.streamShortcutSettingsDidChangeObserver];
        self.streamShortcutSettingsDidChangeObserver = nil;
    }
    if (self.mouseSettingsDidChangeObserver != nil) {
        [defaultCenter removeObserver:self.mouseSettingsDidChangeObserver];
        self.mouseSettingsDidChangeObserver = nil;
    }
    if (self.hostLatencyUpdatedObserver != nil) {
        [defaultCenter removeObserver:self.hostLatencyUpdatedObserver];
        self.hostLatencyUpdatedObserver = nil;
    }

    [defaultCenter removeObserver:self name:HIDMouseModeToggledNotification object:nil];
    [defaultCenter removeObserver:self name:HIDGamepadQuitNotification object:nil];
    [defaultCenter removeObserver:self name:@"StreamingSessionRequestDisconnect" object:nil];
    if (self.activeSpaceDidChangeObserver != nil) {
        [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self.activeSpaceDidChangeObserver];
        self.activeSpaceDidChangeObserver = nil;
    }

    if (self.controlCenterTimer != nil) {
        [self.controlCenterTimer invalidate];
        self.controlCenterTimer = nil;
    }
    if (self.notificationTimer != nil) {
        [self.notificationTimer invalidate];
        self.notificationTimer = nil;
    }
    if (self.statsTimer != nil) {
        [self.statsTimer invalidate];
        self.statsTimer = nil;
    }
    if (self.streamHealthTimer != nil) {
        [self.streamHealthTimer invalidate];
        self.streamHealthTimer = nil;
    }
    if (self.inputDiagnosticsTimer != nil) {
        [self.inputDiagnosticsTimer invalidate];
        self.inputDiagnosticsTimer = nil;
    }
    if (self.edgeMenuAutoCollapseTimer != nil) {
        [self.edgeMenuAutoCollapseTimer invalidate];
        self.edgeMenuAutoCollapseTimer = nil;
    }

    if (self.localKeyDownMonitor != nil) {
        [NSEvent removeMonitor:self.localKeyDownMonitor];
        self.localKeyDownMonitor = nil;
    }
    if (self.localKeyUpMonitor != nil) {
        [NSEvent removeMonitor:self.localKeyUpMonitor];
        self.localKeyUpMonitor = nil;
    }
    [self.heldKeyEquivalentCodes removeAllObjects];
    if (self.localModifierMonitor != nil) {
        [NSEvent removeMonitor:self.localModifierMonitor];
        self.localModifierMonitor = nil;
    }
    if (self.localMouseClickMonitor != nil) {
        [NSEvent removeMonitor:self.localMouseClickMonitor];
        self.localMouseClickMonitor = nil;
    }
    if (self.globalMouseMovedMonitor != nil) {
        [NSEvent removeMonitor:self.globalMouseMovedMonitor];
        self.globalMouseMovedMonitor = nil;
    }
    self.globalInactivePointerInsideStreamView = NO;

    if (self.hidSupport != nil) {
        [self.hidSupport setFreeMouseVirtualCursorActive:NO];
        [self.hidSupport resetFreeMouseVirtualCursorState];
        self.hidSupport.freeMouseAbsoluteSyncHandler = nil;
        [self.hidSupport invalidateFreeMouseLivePointerMap];
    }
}

- (BOOL)isWindowBorderlessMode {
    if (!self.view.window) {
        return NO;
    }
    BOOL isFullscreen = [self isWindowFullscreen];
    return ((self.view.window.styleMask & NSWindowStyleMaskTitled) == 0) && !isFullscreen;
}

- (StreamViewMac *)streamView {
    return (StreamViewMac *)self.view;
}


#pragma mark - Streaming Operations

- (void)prepareForStreaming {
    const uint64_t startupBeginMs = LiGetMillis();
    // One line per attempt that talks to the host, so a second launch within a second of the first shows who asked for it:
    // the caller, whether the earlier attempt had connected, and how long ago it began.
    {
        static uint64_t lastBeginMs = 0;
        const uint64_t sincePrevious = lastBeginMs == 0 ? 0 : startupBeginMs - lastBeginMs;
        NSArray<NSString *> *stack = [NSThread callStackSymbols];
        Log(LOG_I, @"[session] prepareForStreaming begin generation=%lu sincePreviousMs=%llu hadStreamMan=%d reconnectInProgress=%d caller=%@",
            (unsigned long)self.activeStreamGeneration + 1, (unsigned long long)sincePrevious, self.streamMan != nil ? 1 : 0,
            self.reconnectInProgress ? 1 : 0, stack.count > 1 ? stack[1] : @"?");
        if (lastBeginMs != 0 && sincePrevious < 5000) {
            Log(LOG_W, @"[session] a second stream start %llu ms after the previous one: the host may allocate a virtual pad for each", (unsigned long long)sincePrevious);
        }
        lastBeginMs = startupBeginMs;
    }
    self.startupSummaryLogged = NO;
    [self stopStreamHealthDiagnostics];
    [self resetStreamHealthDiagnostics];
    self.pendingDisconnectSource = nil;
    self.activeStreamGeneration += 1;
    NSUInteger streamGeneration = self.activeStreamGeneration;
    [self releaseClipboardSyncOwnershipWithUnbind:NO];
    self.clipboardRuntimeConnection = nil;
    LiSetThreadConnectionContext(NULL);

    // Defensive cleanup: avoid overlapping stream operations when a previous attempt
    // hasn't fully quiesced yet.
    StreamManager *previousStreamMan = self.streamMan;
    self.streamMan = nil;
    if (self.streamOpQueue) {
        [self.streamOpQueue cancelAllOperations];
    }
    if (previousStreamMan) {
        [previousStreamMan stopStream];
    }

    StreamConfiguration *streamConfig = [[StreamConfiguration alloc] init];
    streamConfig.startupBeginMs = startupBeginMs;
    
    streamConfig.hostUUID = self.app.host.uuid;
    
    NSDictionary* prefs = [SettingsClass getSettingsFor:self.app.host.uuid];
    NSString *selectedConnectionMethod = nil;
    if (prefs) {
        selectedConnectionMethod = prefs[@"connectionMethod"];
    }
    streamConfig.host = [ConnectionEndpointStore streamEndpointForHost:self.app.host connectionMethod:selectedConnectionMethod];
    if (streamConfig.host.length == 0) {
        Log(LOG_E, @"[diag] Stream startup has no enabled endpoint for host=%@", self.app.host.uuid);
        [self launchFailed:MLString(@"Failed to connect to PC", nil)];
        return;
    }
    // 网卡: a pinned interface has to be there now; no stream starts on another one in its place
    NSString *pinnedInterface = [ConnectionEndpointStore networkInterfaceForHost:self.app.host.uuid];
    if (pinnedInterface.length > 0) {
        if ([Utils usableInterfaceIndexForName:pinnedInterface] == 0) {
            Log(LOG_E, @"[nic] Pinned interface %@ is not available; the stream does not start", pinnedInterface);
            [self launchFailed:[NSString stringWithFormat:[[LanguageManager shared] localize:@"deck.nic.streamUnavailable"], pinnedInterface]];
            return;
        }
        streamConfig.networkInterface = pinnedInterface;
    }
    if (selectedConnectionMethod.length == 0 || [selectedConnectionMethod isEqualToString:@"Auto"]) {
        self.app.host.activeAddress = streamConfig.host;
    }
    Log(LOG_I, @"[diag] Stream target selection: method=%@ active=%@ local=%@ address=%@ external=%@ ipv6=%@",
        selectedConnectionMethod ?: @"Auto",
        self.app.host.activeAddress ?: @"",
        self.app.host.localAddress ?: @"",
        self.app.host.address ?: @"",
        self.app.host.externalAddress ?: @"",
        self.app.host.ipv6Address ?: @"");

    // The route and VPN probes below (a system proxy settings copy and a routing lookup)
    // cost tens of milliseconds, yet nothing before Connection setup reads the result:
    // the launch/resume request does not carry streamingRemotely. They run once the
    // stream manager is queued, which is still ahead of any Connection setup because
    // that is dispatched to the main thread, which is busy until this method returns.
    void (^classifyStreamTarget)(void) = ^{
        BOOL vpnActive = [Utils isActiveNetworkVPN];
        BOOL remoteByAddress = [self isRemoteStreamTargetAddress:streamConfig.host];
        NSString *egressSource = nil;
        NSString *egressIf = [Utils outboundInterfaceNameForAddress:streamConfig.host sourceAddress:&egressSource];
        BOOL routeKnown = egressIf.length > 0;
        BOOL remoteByRoute = routeKnown && [Utils isTunnelInterfaceName:egressIf];
        BOOL remoteByVpnFallback = vpnActive && !routeKnown;
        streamConfig.streamingRemotely = remoteByAddress || remoteByRoute || remoteByVpnFallback;

        NSMutableArray<NSString *> *reasonParts = [NSMutableArray array];
        if (streamConfig.streamingRemotely) {
            if (remoteByRoute) {
                [reasonParts addObject:[NSString stringWithFormat:@"route-via-%@", egressIf]];
            }
            if (remoteByAddress) {
                [reasonParts addObject:@"address-public-or-external"];
            }
            if (remoteByVpnFallback) {
                [reasonParts addObject:@"vpn-fallback-no-route"];
            }
        } else {
            if (routeKnown) {
                [reasonParts addObject:[NSString stringWithFormat:@"route-via-%@", egressIf]];
            } else {
                [reasonParts addObject:@"route-unknown-no-vpn"];
            }
            if (!remoteByAddress) {
                [reasonParts addObject:@"address-private-or-local"];
            }
        }
        NSString *classifyReason = reasonParts.count > 0 ? [reasonParts componentsJoinedByString:@","] : @"n/a";

        Log(LOG_I, @"[diag] Stream target classification: host=%@ remote=%d local=%d vpn=%d byAddress=%d byRoute=%d byVpnFallback=%d egressIf=%@ source=%@ main=%@ ipv6=%@ external=%@ reason=%@",
            streamConfig.host ?: @"(null)",
            streamConfig.streamingRemotely ? 1 : 0,
            streamConfig.streamingRemotely ? 0 : 1,
            vpnActive ? 1 : 0,
            remoteByAddress ? 1 : 0,
            remoteByRoute ? 1 : 0,
            remoteByVpnFallback ? 1 : 0,
            egressIf ?: @"(unknown)",
            egressSource ?: @"",
            self.app.host.localAddress ?: @"",
            self.app.host.ipv6Address ?: @"",
            self.app.host.externalAddress ?: @"",
            classifyReason);
    };
    
    streamConfig.appID = self.app.id;
    streamConfig.appName = self.app.name;
    streamConfig.serverCert = self.app.host.serverCert;
    streamConfig.serverCodecModeSupport = self.app.host.serverCodecModeSupport;

    // Size and frame rate for the screen the stream is shown on: the window's, or for a new
    // window the one under the pointer, where viewDidAppear places it.
    NSScreen *targetScreen = self.view.window.screen ?: MLScreenContainingMouseLocation();
    self.freeWindowActive = [self shouldStartAsFreeWindow];
    [SettingsClass loadMoonlightSettingsFor:self.app.host.uuid screen:targetScreen];
    [SettingsClass noteResolutionUsedFor:self.app.host.uuid screen:targetScreen];

    DataManager* dataMan = [[DataManager alloc] init];
    TemporarySettings* streamSettings = [dataMan getSettings];
    
    self.liveStreamWidth = 0;
    self.liveStreamHeight = 0;
    streamConfig.width = [self.class getResolution].width;
    streamConfig.height = [self.class getResolution].height;
    if (self.freeWindowActive && self.view.window != nil) {
        // Reconnecting: the window is already there, and its size is what to ask for.
        NSSize target = [self freeWindowTargetStreamSize];
        streamConfig.width = (int)target.width;
        streamConfig.height = (int)target.height;
        self.liveStreamWidth = streamConfig.width;
        self.liveStreamHeight = streamConfig.height;
    }

    streamConfig.frameRate = [streamSettings.framerate intValue];

    // Apply resolution scaling (mirrors moonlight-qt behavior)
    BOOL scaleEnabled = prefs ? [prefs[@"streamResolutionScale"] boolValue] : NO;
    int scaleRatio = prefs ? [prefs[@"streamResolutionScaleRatio"] intValue] : 100;
    // A free window asks for its own size; Point Size is how it sends fewer pixels.
    if (!self.freeWindowActive && scaleEnabled && scaleRatio > 0 && scaleRatio != 100) {
        int scaledWidth = streamConfig.width * scaleRatio / 100;
        int scaledHeight = streamConfig.height * scaleRatio / 100;
        streamConfig.width = (scaledWidth / 8) * 8;
        streamConfig.height = (scaledHeight / 8) * 8;
    }

    // Default bitrate (may be overridden by auto-adjust below)
    streamConfig.bitRate = [streamSettings.bitrate intValue];

    BOOL enableYuv444 = prefs ? [prefs[@"yuv444"] boolValue] : NO;
    streamConfig.videoRendererMode = prefs[@"videoRendererMode"] != nil ? [prefs[@"videoRendererMode"] intValue] : 2;
    int modeWidth = streamConfig.width;
    int modeHeight = streamConfig.height;
    int modeFps = streamConfig.frameRate;

    // Incorporate remote overrides (host render mode) for bitrate calculation and risk assessment
    if (prefs != nil) {
        if ([prefs[@"remoteResolution"] boolValue]) {
            int rw = [prefs[@"remoteResolutionWidth"] intValue];
            int rh = [prefs[@"remoteResolutionHeight"] intValue];
            if (rw > 0 && rh > 0) {
                modeWidth = rw;
                modeHeight = rh;
            }
        }
        if ([prefs[@"remoteFps"] boolValue]) {
            int rfps = [prefs[@"remoteFpsRate"] intValue];
            if (rfps > 0) {
                modeFps = rfps;
            }
        }

        NSNumber *hdrTransferFunction = prefs[@"hdrTransferFunction"];
        streamConfig.hdrTransferFunction = hdrTransferFunction != nil ? [hdrTransferFunction intValue] : 0;
        streamConfig.hdrMetadataSource = prefs[@"hdrMetadataSource"] != nil ? [prefs[@"hdrMetadataSource"] intValue] : 2;
        streamConfig.hdrClientDisplayProfile = prefs[@"hdrClientDisplayProfile"] != nil ? [prefs[@"hdrClientDisplayProfile"] intValue] : 0;
        streamConfig.hdrManualMaxBrightness = prefs[@"hdrManualMaxBrightness"] != nil ? [prefs[@"hdrManualMaxBrightness"] doubleValue] : 1000.0;
        streamConfig.hdrManualMinBrightness = prefs[@"hdrManualMinBrightness"] != nil ? [prefs[@"hdrManualMinBrightness"] doubleValue] : 0.001;
        streamConfig.hdrManualMaxAverageBrightness = prefs[@"hdrManualMaxAverageBrightness"] != nil ? [prefs[@"hdrManualMaxAverageBrightness"] doubleValue] : 1000.0;
        streamConfig.hdrOpticalOutputScale = prefs[@"hdrOpticalOutputScale"] != nil ? [prefs[@"hdrOpticalOutputScale"] doubleValue] : 100.0;
        streamConfig.hdrHlgViewingEnvironment = prefs[@"hdrHlgViewingEnvironment"] != nil ? [prefs[@"hdrHlgViewingEnvironment"] intValue] : 0;
        streamConfig.hdrEdrStrategy = prefs[@"hdrEdrStrategy"] != nil ? [prefs[@"hdrEdrStrategy"] intValue] : 0;
        streamConfig.hdrToneMappingPolicy = prefs[@"hdrToneMappingPolicy"] != nil ? [prefs[@"hdrToneMappingPolicy"] intValue] : 0;
        streamConfig.dynamicHdrPreference = prefs[@"dynamicHdrPreference"] != nil ? [prefs[@"dynamicHdrPreference"] intValue] : 0;

        if (self.hasSessionSunshineTargetDisplayOverride) {
            streamConfig.sunshineTargetDisplayName = self.sessionSunshineTargetDisplayNameOverride ?: @"";
        } else {
            NSString *targetDisplayName = [prefs[@"sunshineTargetDisplayName"] isKindOfClass:[NSString class]]
                ? prefs[@"sunshineTargetDisplayName"] : nil;
            if (targetDisplayName.length > 0) {
                streamConfig.sunshineTargetDisplayName = targetDisplayName;
            }
        }

        BOOL requestedUseVdd = self.sessionSunshineUseVirtualDisplayOverride != nil
            ? self.sessionSunshineUseVirtualDisplayOverride.boolValue
            : [prefs[@"sunshineUseVirtualDisplay"] boolValue];
        streamConfig.sunshineUseVirtualDisplay = requestedUseVdd &&
            [SettingsClass sunshineVddSupportsFor:self.app.host.uuid];
        if (requestedUseVdd && !streamConfig.sunshineUseVirtualDisplay) {
            Log(LOG_W, @"[sunshine] Ignoring useVdd=1 because the latest display topology probe reports VDD unsupported");
        }
        streamConfig.sunshineScreenMode = self.sessionSunshineScreenModeOverride != nil
            ? self.sessionSunshineScreenModeOverride.intValue
            : (prefs[@"sunshineScreenMode"] != nil ? [prefs[@"sunshineScreenMode"] intValue] : -1);
        streamConfig.sunshineTouchKeyboardAutoInvoke = [prefs[@"sunshineTouchKeyboardAutoInvoke"] boolValue];
        streamConfig.sunshineHdrBrightnessOverride = [prefs[@"sunshineHdrBrightnessOverride"] boolValue];
        streamConfig.sunshineMaxBrightness = prefs[@"sunshineMaxBrightness"] != nil ? [prefs[@"sunshineMaxBrightness"] doubleValue] : 1000.0;
        streamConfig.sunshineMinBrightness = prefs[@"sunshineMinBrightness"] != nil ? [prefs[@"sunshineMinBrightness"] doubleValue] : 0.001;
        streamConfig.sunshineMaxAverageBrightness = prefs[@"sunshineMaxAverageBrightness"] != nil ? [prefs[@"sunshineMaxAverageBrightness"] doubleValue] : 1000.0;
    }

    // Keep even dimensions
    modeWidth &= ~1;
    modeHeight &= ~1;

    NSInteger codecPreference = [SettingsClass videoCodecFor:self.app.host.uuid];
    streamConfig.videoCodecPreference = (int)MAX(0, MIN(codecPreference, 2));

    BOOL hevcDecodeSupported = NO;
    if (@available(iOS 11.3, tvOS 11.3, macOS 10.14, *)) {
        hevcDecodeSupported = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC);
    }
    BOOL av1DecodeSupported = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1);

    streamConfig.allowHevc = streamConfig.videoCodecPreference != 0;
    if (streamConfig.videoCodecPreference == 2) {
        streamConfig.enableHdr = streamSettings.enableHdr && av1DecodeSupported;
    } else if (streamConfig.videoCodecPreference == 1) {
        streamConfig.enableHdr = streamSettings.enableHdr && hevcDecodeSupported;
    } else {
        streamConfig.enableHdr = NO;
    }
    streamConfig.enable10BitSdr = [SettingsClass enable10BitSdrFor:self.app.host.uuid] &&
                                  !streamConfig.enableHdr &&
                                  streamConfig.videoCodecPreference != 0 &&
                                  (streamConfig.videoCodecPreference == 2 ? av1DecodeSupported : hevcDecodeSupported);

    if (streamConfig.enableHdr) {
        NSScreen *displayScreen = self.view.window.screen ?: MLScreenContainingMouseLocation();
        streamConfig.hdrTargetDisplayID = [displayScreen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    }
    // Resolve the chroma / Dolby Vision interaction once for this session. Dolby
    // Vision profile 8 is 4:2:0 only: Automatic keeps 4:4:4 and withholds Dolby
    // Vision, an explicit Dolby Vision choice requests 4:2:0 instead. The stored
    // YUV 4:4:4 setting is not modified. Everything below (automatic bitrate,
    // risk assessment) and Connection use this result.
    int dynamicHdrPreferenceForChroma = streamConfig.dynamicHdrPreference;
    if (dynamicHdrPreferenceForChroma < 0 || dynamicHdrPreferenceForChroma > 3) {
        dynamicHdrPreferenceForChroma = 0;
    }
    BOOL dolbyVisionUsable = streamConfig.enableHdr &&
        MLAppleDolbyVisionDirectSurfaceAvailable(streamConfig.hdrTargetDisplayID);
    if (streamConfig.videoCodecPreference == 2 && !av1DecodeSupported) {
        // AV1 in software is 4:2:0 only; the setting is shown as off there.
        enableYuv444 = NO;
    }
    StreamChromaDecision *chromaDecision =
        [StreamChromaDecision resolveWithHdrEnabled:streamConfig.enableHdr
                               videoCodecPreference:streamConfig.videoCodecPreference
                               dynamicHdrPreference:dynamicHdrPreferenceForChroma
                                    requestedYUV444:enableYuv444
                                  dolbyVisionUsable:dolbyVisionUsable];
    streamConfig.requestedYuv444 = chromaDecision.requestedYUV444;
    streamConfig.enableYuv444 = chromaDecision.effectiveYUV444;
    streamConfig.suppressDolbyVision = !chromaDecision.offerDolbyVision;
    enableYuv444 = chromaDecision.effectiveYUV444;
    self.sessionEffectiveYuv444 = chromaDecision.effectiveYUV444;

    // Auto-adjust bitrate (mirrors moonlight-qt default algorithm)
    BOOL autoAdjustBitrate = prefs ? [prefs[@"autoAdjustBitrate"] boolValue] : NO;
    streamConfig.autoAdjustBitrate = autoAdjustBitrate;
    if (!autoAdjustBitrate) {
        self.runtimeAutoBitrateCapKbps = 0;
        self.runtimeAutoBitrateBaselineKbps = 0;
        self.runtimeAutoBitrateStableStreak = 0;
        self.runtimeAutoBitrateLastRaiseMs = 0;
    }
    if (autoAdjustBitrate) {
        int defaultKbps = [StreamViewController automaticBitrateKbpsForWidth:modeWidth
                                                                       height:modeHeight
                                                                          fps:modeFps
                                                                       yuv444:enableYuv444];
        streamConfig.bitRate = defaultKbps;
        self.runtimeAutoBitrateBaselineKbps = streamConfig.bitRate;
        if (self.runtimeAutoBitrateCapKbps > 0 && self.runtimeAutoBitrateCapKbps > streamConfig.bitRate) {
            self.runtimeAutoBitrateCapKbps = streamConfig.bitRate;
        }
        if (self.runtimeAutoBitrateCapKbps > 0 && streamConfig.bitRate > self.runtimeAutoBitrateCapKbps) {
            Log(LOG_I, @"[diag] Runtime auto bitrate cap applied: %d -> %ld kbps",
                streamConfig.bitRate,
                (long)self.runtimeAutoBitrateCapKbps);
            streamConfig.bitRate = (int)self.runtimeAutoBitrateCapKbps;
        }
    }
    streamConfig.optimizeGameSettings = streamSettings.optimizeGames;
    streamConfig.playAudioOnPC = streamSettings.playAudioOnPC;
    if (streamConfig.enableHdr && !streamConfig.sunshineHdrBrightnessOverride) {
        NSScreen *targetScreen = self.view.window.screen ?: MLScreenContainingMouseLocation();
        double autoMax = 0, autoMin = 0, autoAvg = 0;
        if (MLEstimateScreenHdrLuminance(targetScreen, &autoMax, &autoMin, &autoAvg)) {
            streamConfig.hdrAutoLuminanceAvailable = YES;
            streamConfig.hdrAutoMaxBrightness = autoMax;
            streamConfig.hdrAutoMinBrightness = autoMin;
            streamConfig.hdrAutoMaxAverageBrightness = autoAvg;
        }
        Log(LOG_I, @"[hdr] Display luminance estimate: screen=%@ potentialEDR=%.2f referenceEDR=%.2f currentEDR=%.2f available=%d",
            targetScreen.localizedName ?: @"Unknown",
            targetScreen.maximumPotentialExtendedDynamicRangeColorComponentValue,
            targetScreen.maximumReferenceExtendedDynamicRangeColorComponentValue,
            targetScreen.maximumExtendedDynamicRangeColorComponentValue,
            streamConfig.hdrAutoLuminanceAvailable ? 1 : 0);
    }

    NSInteger audioConfigSelection = [SettingsClass audioConfigurationFor:self.app.host.uuid];
    BOOL surround714Replaced = NO;
    if (audioConfigSelection == 3 && self.app.host.uuid.length > 0 &&
        [SettingsClass surround714UnavailableForHost:self.app.host.uuid]) {
        // An earlier stream got no audio at all for 7.1.4 from this host.
        Log(LOG_W, @"[audio] 7.1.4 was not delivered by this host before; asking for 7.1 surround");
        audioConfigSelection = 2;
        surround714Replaced = YES;
    } else if (audioConfigSelection == 3) {
        // 7.1.4 is really asked for (first time, or after Retry): the fallback may happen again.
        self.surroundLayoutFallbackState = 0;
    }
    int audioConfig = AUDIO_CONFIGURATION_STEREO;
    if (audioConfigSelection == 1) {
        audioConfig = AUDIO_CONFIGURATION_51_SURROUND;
    } else if (audioConfigSelection == 2) {
        audioConfig = AUDIO_CONFIGURATION_71_SURROUND;
    } else if (audioConfigSelection == 3) {
        audioConfig = AUDIO_CONFIGURATION_714_SURROUND;
    }
    int audioOutputMode = (int)[SettingsClass audioOutputModeFor:self.app.host.uuid];
    streamConfig.audioOutputMode = audioOutputMode;
    streamConfig.disableHighQualitySurround =
        (audioOutputMode == 1 && audioConfig == AUDIO_CONFIGURATION_714_SURROUND);
    streamConfig.audioConfiguration = audioConfig;
    // The audio transport is planned before the risk assessment so its bandwidth
    // is part of the stream total. The host is not known to be Foundation Sunshine
    // yet; the connection makes that last check once serverinfo has been read.
    NSInteger requestedAudioCodec = [SettingsClass audioCodecFor:self.app.host.uuid];
    BOOL requestedAudioCodecFailed = [SettingsClass audioCodecFailed:requestedAudioCodec
                                                             forHost:self.app.host.uuid];
    MLAudioStreamPlan *audioPlan =
        [MLAudioStreamPlan planWithRequestedCodec:requestedAudioCodec
                                     channelCount:[MLAudioStreamPlan channelCountForAudioConfigurationIndex:audioConfigSelection]
                                 videoBitrateKbps:streamConfig.bitRate
                       disableHighQualitySurround:streamConfig.disableHighQualitySurround
                                   foundationHost:-1
                                      codecFailed:requestedAudioCodecFailed];
    streamConfig.audioCodec = (int)audioPlan.effectiveCodec;
    streamConfig.audioExcessBitrateKbps = (int)audioPlan.excessKbps;
    streamConfig.continuousAudio = [SettingsClass continuousAudioFor:self.app.host.uuid];
    self.pendingAudioPlanNotice = nil;
    if (audioPlan.fallbackReason != MLAudioFallbackReasonNone) {
        Log(LOG_W, @"[audio] Requested codec %@ replaced by opus: %@",
            audioPlan.requestedCodecName, audioPlan.fallbackLogText);
        if (audioPlan.fallbackReason == MLAudioFallbackReasonTooManyChannels) {
            // The settings page asks the user to pick a combination; a stream started
            // without picking one should not hide that the codec was not used.
            // Same keys as the Audio Configuration choices that exceed 5.1.
            NSString *layoutName = [[LanguageManager shared] localize:
                (audioConfigSelection == 3 ? @"7.1.4 surround sound" : @"7.1 surround sound")];
            self.pendingAudioPlanNotice =
                [NSString stringWithFormat:[[LanguageManager shared] localize:@"Audio codec conflict notice"],
                 [MLAudioStreamPlan codecDisplayName:requestedAudioCodec], layoutName];
        }
    }
    // Said once, on the connection that follows finding out; later streams just use 7.1
    // (the audio settings say so next to the choice).
    if (surround714Replaced && self.surroundLayoutFallbackState == 1) {
        self.surroundLayoutFallbackState = 2;
        if (self.pendingAudioPlanNotice.length == 0) {
            self.pendingAudioPlanNotice = [[LanguageManager shared] localize:@"Using 7.1 surround: the host is not sending 7.1.4 audio."];
        }
    }

    NSString *codecName = @"H.264";
    if (streamConfig.videoCodecPreference == 2) {
        codecName = @"AV1";
    } else if (streamConfig.videoCodecPreference == 1) {
        codecName = @"H.265";
    }
    // The assessment only feeds the diagnostics overlay and the log, so it does not have to
    // delay the host request. It reads the bitrate as configured here: the stream manager
    // may lower streamConfig.bitRate from its bandwidth probe once it is running.
    const int riskBitrateKbps = streamConfig.bitRate;
    void (^assessStreamRisk)(void) = ^{
        self.currentStreamRiskAssessment = [StreamRiskAssessor assessWithHost:self.app.host
                                                                targetAddress:streamConfig.host
                                                             connectionMethod:selectedConnectionMethod
                                                                        width:modeWidth
                                                                       height:modeHeight
                                                                          fps:modeFps
                                                                  bitrateKbps:riskBitrateKbps
                                                                    codecName:codecName
                                                                 enableYUV444:enableYuv444
                                                                     autoMode:autoAdjustBitrate
                                                                   audioCodec:audioPlan.effectiveCodec
                                                                  audioChannels:audioPlan.channelCount
                                                    disableHighQualitySurround:streamConfig.disableHighQualitySurround];
        Log(LOG_I, @"[diag] Stream risk assessment: %@ codec=%@ chroma=%@ decode=%d target=%@",
            self.currentStreamRiskAssessment.summaryLine ?: @"(none)",
            self.currentStreamRiskAssessment.codecName ?: codecName,
            self.currentStreamRiskAssessment.chromaName ?: (enableYuv444 ? @"4:4:4" : @"4:2:0"),
            self.currentStreamRiskAssessment.decodeSupported ? 1 : 0,
            self.currentStreamRiskAssessment.targetAddress ?: streamConfig.host ?: @"(null)");
        if (self.currentStreamRiskAssessment.recommendedFallbacks.count > 0) {
            StreamRiskRecommendation *firstRecommendation = self.currentStreamRiskAssessment.recommendedFallbacks.firstObject;
            Log(LOG_I, @"[diag] Recommended fallback: %@", firstRecommendation.summaryLine ?: @"(none)");
        }
        if (streamConfig.videoCodecPreference == 2) {
            Log(LOG_I, @"[diag] AV1 preference: serverAdvertises=%d localDecode=%d hdr=%d yuv444=%d",
                (self.app.host.serverCodecModeSupport & SCM_MASK_AV1) != 0 ? 1 : 0,
                av1DecodeSupported ? 1 : 0,
                streamConfig.enableHdr ? 1 : 0,
                enableYuv444 ? 1 : 0);
        }
    };

    streamConfig.multiController = streamSettings.multiController;
    streamConfig.gamepadMask = self.useSystemControllerDriver ? (int)[ControllerSupport getConnectedGamepadMask:streamConfig] : 1;
    
    streamConfig.enhancedAudioOutputTarget = (int)[SettingsClass enhancedAudioOutputTargetFor:self.app.host.uuid];
    streamConfig.enhancedAudioPreset = (int)[SettingsClass enhancedAudioPresetFor:self.app.host.uuid];
    streamConfig.enhancedAudioSpatialIntensity = [SettingsClass enhancedAudioSpatialIntensityFor:self.app.host.uuid];
    streamConfig.enhancedAudioSoundstageWidth = [SettingsClass enhancedAudioSoundstageWidthFor:self.app.host.uuid];
    streamConfig.enhancedAudioReverbAmount = [SettingsClass enhancedAudioReverbAmountFor:self.app.host.uuid];
    streamConfig.enhancedAudioEQState = [SettingsClass enhancedAudioEQStateFor:self.app.host.uuid];
    streamConfig.enhancedAudioSpatialMode = (int)[SettingsClass enhancedAudioSpatialModeFor:self.app.host.uuid];
    if (streamConfig.disableHighQualitySurround) {
        Log(LOG_I, @"[diag] Using 7.1.4 compatibility audio topology for Enhanced mode");
    }
    
    streamConfig.enableAdaptiveBitrate = prefs[@"enableAdaptiveBitrate"] != nil ? [prefs[@"enableAdaptiveBitrate"] boolValue] : NO;
    streamConfig.framePacingMode = (int)[SettingsClass framePacingFor:self.app.host.uuid];
    streamConfig.smoothnessLatencyMode = (int)[SettingsClass smoothnessLatencyModeFor:self.app.host.uuid];
        streamConfig.timingBufferLevel = (int)[SettingsClass timingBufferLevelFor:self.app.host.uuid];
        streamConfig.timingPrioritizeResponsiveness = [SettingsClass timingPrioritizeResponsivenessFor:self.app.host.uuid];
        streamConfig.timingCompatibilityMode = [SettingsClass timingCompatibilityModeFor:self.app.host.uuid];
        streamConfig.timingSdrCompatibilityWorkaround = [SettingsClass timingSdrCompatibilityWorkaroundFor:self.app.host.uuid];
        streamConfig.enableVsync = [SettingsClass enableVsyncFor:self.app.host.uuid];
        streamConfig.displaySyncMode = prefs[@"displaySyncMode"] != nil ? [prefs[@"displaySyncMode"] intValue] : 0;
        streamConfig.frameQueueTarget = prefs[@"frameQueueTarget"] != nil ? [prefs[@"frameQueueTarget"] intValue] : -1;
        streamConfig.videoFecPercentage = prefs[@"videoFecPercentage"] != nil ? [prefs[@"videoFecPercentage"] intValue] : -2;
        streamConfig.timingResponsivenessBias = prefs[@"timingResponsivenessBias"] != nil ? [prefs[@"timingResponsivenessBias"] intValue] : (streamConfig.timingPrioritizeResponsiveness ? 1 : 0);
        streamConfig.allowDrawableTimeoutMode = prefs[@"allowDrawableTimeoutMode"] != nil ? [prefs[@"allowDrawableTimeoutMode"] intValue] : 0;
    streamConfig.showPerformanceOverlay = [SettingsClass showPerformanceOverlayFor:self.app.host.uuid];
    streamConfig.gamepadMouseMode = [SettingsClass gamepadMouseModeFor:self.app.host.uuid];
    streamConfig.gamepadMouseModeLongPressMenu = [SettingsClass gamepadMouseModeLongPressMenuFor:self.app.host.uuid];
    streamConfig.wantsRemoteTextContext = [SettingsClass imeTextInputFor:self.app.host.uuid];
    NSDictionary<NSString *, NSNumber *> *dualSense = [SettingsClass dualSenseClientValuesFor:self.app.host.uuid];
    streamConfig.wantsDs5Extensions = dualSense[@"extensionsEnabled"].boolValue;
    streamConfig.controllerMotionSource = dualSense[@"motionSource"].integerValue;
    streamConfig.gyroSensitivity = dualSense[@"gyroSensitivity"].doubleValue;
    streamConfig.rumbleStrength = dualSense[@"rumbleStrength"].doubleValue;
    streamConfig.ds5ApplyHostLights = dualSense[@"applyHostLights"].boolValue;
    streamConfig.ds5ApplyHostAudio = dualSense[@"applyHostAudio"].boolValue;
    streamConfig.ds5ReportHeadset = dualSense[@"reportHeadset"].boolValue;
    streamConfig.ds5BtHapticsFallback = dualSense[@"btHapticsFallback"].integerValue;
    streamConfig.ds5BtOutput = dualSense[@"btOutput"].integerValue;
    streamConfig.reportRateCapHz = (NSInteger)llround(dualSense[@"reportRateCapHz"].doubleValue);
    streamConfig.ds5VolumeLimitPercent = (NSInteger)llround(dualSense[@"volumeLimitPercent"].doubleValue);
    streamConfig.nativeTouchpad = [SettingsClass nativeTouchpadFor:self.app.host.uuid];
    streamConfig.dualSensePrecisionTouchpad = [SettingsClass dualSensePrecisionTouchpadFor:self.app.host.uuid];
    streamConfig.gamepadTrackpadPointerSensitivity = [SettingsClass pointerSensitivityFor:self.app.host.uuid];
    streamConfig.gamepadTrackpadScrollSpeed = [SettingsClass gestureScrollSpeedFor:self.app.host.uuid];
    streamConfig.gamepadTrackpadReverseScroll = [SettingsClass reverseScrollDirectionFor:self.app.host.uuid];
    streamConfig.gamepadDeadzone = [SettingsClass controllerDeadzoneFor:self.app.host.uuid];
    streamConfig.controllerHapticsMode = [SettingsClass controllerHapticsModeFor:self.app.host.uuid];
    streamConfig.controllerMotionMode = [SettingsClass controllerMotionModeFor:self.app.host.uuid];
    streamConfig.controllerFeedbackTarget = [SettingsClass controllerFeedbackTargetFor:self.app.host.uuid];
    streamConfig.controllerVirtualType = [SettingsClass controllerVirtualTypeFor:self.app.host.uuid];
    // Foundation Sunshine accepts gamepad=auto|x360|ds4|ds5 on /launch and
    // /resume (nvhttp.cpp make_launch_session). An explicit Host Controller
    // Type is passed through as chosen. Automatic omits the parameter on
    // purpose: the host treats "auto" as a declared choice that overrides its
    // own per-app/global controller selection, while an absent parameter keeps
    // that selection. The one Automatic exception is a connected DualSense,
    // which still declares ds5 as before, but only while every pad present is a
    // DualSense: a declared ds5 makes the host emulate a DualSense for every pad of
    // the session, so with an Xbox pad next to it nothing is declared and each pad
    // is emulated from what its own arrival says (#139). The arrival type names the
    // pad it belongs to; the declared value decides it only for a pad of unknown make.
    NSString *declaredGamepad = nil;
    switch (streamConfig.controllerVirtualType) {
        case 1: declaredGamepad = @"x360"; break;
        case 2: declaredGamepad = @"ds4"; break;
        case 3: declaredGamepad = @"ds5"; break;
        default:
            if (pad_declare_ds5_automatically([ControllerSupport hasDualSenseController] ? 1u : 0u,
                                              (unsigned)[ControllerSupport connectedNonDualSensePadCount])) {
                declaredGamepad = @"ds5";
            }
            break;
    }
    streamConfig.clientGamepad = declaredGamepad;
    Log(LOG_I, @"[controller] Host controller type setting=%ld declared gamepad=%@",
        (long)streamConfig.controllerVirtualType, declaredGamepad ?: @"(none)");
    NSDictionary<NSString *, NSNumber *> *controllerCalibration =
        [SettingsClass controllerCalibrationFor:self.app.host.uuid];
    streamConfig.controllerLeftCenterX = controllerCalibration[@"leftCenterX"].doubleValue;
    streamConfig.controllerLeftCenterY = controllerCalibration[@"leftCenterY"].doubleValue;
    streamConfig.controllerRightCenterX = controllerCalibration[@"rightCenterX"].doubleValue;
    streamConfig.controllerRightCenterY = controllerCalibration[@"rightCenterY"].doubleValue;
    streamConfig.controllerLeftGain = controllerCalibration[@"leftGain"].doubleValue;
    streamConfig.controllerRightGain = controllerCalibration[@"rightGain"].doubleValue;
    streamConfig.upscalingMode = (int)[SettingsClass upscalingModeFor:self.app.host.uuid];
    streamConfig.frameInterpolationMode = prefs[@"frameInterpolationMode"] != nil ? [prefs[@"frameInterpolationMode"] intValue] : 0;
    // A free window is briefly a different shape than the stream while its size is being sent.
    streamConfig.stretchToFill = [prefs[@"ignoreAspectRatio"] boolValue] || self.freeWindowActive;
    Log(LOG_I, @"[diag] Stream timing config: preset=%d framePacing=%d buffer=%d responsiveness=%d compatibility=%d vsync=%d sdrCompat=%d",
        (int)streamConfig.smoothnessLatencyMode,
        (int)streamConfig.framePacingMode,
        (int)streamConfig.timingBufferLevel,
        streamConfig.timingPrioritizeResponsiveness ? 1 : 0,
        streamConfig.timingCompatibilityMode ? 1 : 0,
        streamConfig.enableVsync ? 1 : 0,
        streamConfig.timingSdrCompatibilityWorkaround ? 1 : 0);
    [[AwdlHelperManager sharedManager] beginStreamSessionIfEnabled:[SettingsClass awdlStabilityHelperEnabled]
                                                        generation:streamGeneration
                                                           ownerID:self.awdlSessionOwnerID];

    // ControllerSupport always runs. When nothing needed it at stream start it takes DualSense pads only, so a pad
    // that connects during the stream is picked up without leaving the stream.
    streamConfig.controllerSupportDualSenseOnly = !self.useSystemControllerDriver;
    if (@available(iOS 13, tvOS 13, macOS 10.15, *)) {
        self.controllerSupport = [[ControllerSupport alloc] initWithConfig:streamConfig presenceDelegate:self];
    }
    self.hidSupport = [[HIDSupport alloc] init:self.app.host];
    __weak StreamViewController *hidReportOwner = self;
    self.controllerSupport.hidReportSeenProvider = ^BOOL{ return hidReportOwner.hidSupport.hidGamepadReportSeen; };
    self.controllerSupport.hidInputCountProvider = ^NSUInteger{
        HIDSupport *hid = hidReportOwner.hidSupport;
        return hid.hidInputValueCount + hid.hidInputReportCount;
    };
    self.controllerSupport.hidDiagnosticProvider = ^NSString *{ return [hidReportOwner.hidSupport hidDiagnosticSummary] ?: @"HID side: not running"; };
    self.hidSupport.hidTakesPadHandler = ^{ [hidReportOwner.controllerSupport releaseHIDFallbackPadsToHIDDriver]; };
    // The HID driver's pads take their player numbers from the same set as GameController's, and announce themselves.
    self.hidSupport.hidPadReserveHandler = ^int(NSString *key) { return [hidReportOwner.controllerSupport reserveHIDPlayerWithMemoryKey:key]; };
    self.hidSupport.hidPadReleaseHandler = ^(int player) { [hidReportOwner.controllerSupport releaseHIDPlayer:player]; };
    self.hidSupport.hidActiveMaskProvider = ^unsigned { return [hidReportOwner.controllerSupport activePlayerMask]; };
    // Whether the HID driver carries the pads that are not DualSense pads is decided once, at stream start, the same way
    // ControllerSupport decides what it takes: a DualSense that connects later must not switch the HID pads off.
    self.hidSupport.controllerDriverOverride = streamConfig.controllerSupportDualSenseOnly ? 0 : 1;
    [self configurePrecisionTouchpadInput];
    [self configureDirectTouchInputWithVideoWidth:streamConfig.width height:streamConfig.height stretch:streamConfig.stretchToFill];
    [self refreshTextInputConfiguration];
    __weak StreamViewController *shortcutOwner = self;
    uint64_t (^shortcutHandler)(unsigned short, uint32_t) = ^uint64_t(unsigned short player, uint32_t buttons) {
        return [shortcutOwner.controllerShortcutRuntime processButtons:buttons player:player];
    };
    self.hidSupport.controllerShortcutHandler = shortcutHandler;
    self.controllerSupport.controllerShortcutHandler = shortcutHandler;
    self.controllerSupport.advertiseTouchpadForShortcut = self.controllerShortcutRuntime.mapsTouchpadButton;
    __weak typeof(self) weakSelf = self;
    self.hidSupport.freeMouseAbsoluteSyncHandler = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.isRemoteDesktopMode || !strongSelf.isMouseCaptured) {
            return;
        }
        strongSelf.pendingHybridRemoteCursorSync = NO;
        [strongSelf reconcileHybridFreeMouseAnchorToCurrentPointer];
    };
    [self resetInputDiagnosticsState];
    [self refreshInputDiagnosticsPreference];
    
    id<ConnectionCallbacks> scopedCallbacks = [[MLStreamScopedConnectionCallbacks alloc] initWithOwner:self generation:streamGeneration];
    self.streamMan = [[StreamManager alloc] initWithConfig:streamConfig renderView:self.view connectionCallbacks:scopedCallbacks];
    if (!self.streamOpQueue) {
        self.streamOpQueue = [[NSOperationQueue alloc] init];
        self.streamOpQueue.maxConcurrentOperationCount = 1;
    }
    [self.streamOpQueue addOperation:self.streamMan];

    // The stream manager now runs on its own thread (key exchange, serverinfo, the host
    // launch/resume request). Everything that does not feed that request continues here
    // in parallel instead of delaying it.
    classifyStreamTarget();
    assessStreamRisk();

    [self startConnectWatchdog];
    
    // Don’t create the overlay before streaming starts. The video view may be inserted later
    // and would otherwise cover the overlay.
}

+ (struct Resolution)getResolution {
    DataManager* dataMan = [[DataManager alloc] init];
    TemporarySettings* streamSettings = [dataMan getSettings];

    struct Resolution resolution;
    
    resolution.width = [streamSettings.width intValue];
    resolution.height = [streamSettings.height intValue];

    return resolution;
}


#pragma mark - ConnectionCallbacks

- (void)stageStarting:(const char *)stageName {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *lowerCase = [NSString stringWithFormat:@"%s in progress...", stageName];
        NSString *titleCase = [[[lowerCase substringToIndex:1] uppercaseString] stringByAppendingString:[lowerCase substringFromIndex:1]];
        self.streamView.statusText = titleCase;
    });
}

- (void)stageComplete:(const char *)stageName {
    if (stageName == NULL) {
        return;
    }

    // Ensure input context is bound as soon as input stream establishment completes.
    if (strcmp(stageName, "input stream establishment") == 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            void *inputContext = self.streamMan.connection ? [self.streamMan.connection inputStreamContext] : NULL;
            if (inputContext == NULL) {
                Log(LOG_W, @"Input stream established but inputContext is NULL");
                return;
            }
            PML_INPUT_STREAM_CONTEXT ctx = (PML_INPUT_STREAM_CONTEXT)inputContext;
            Log(LOG_I, @"Input stream established: ctx=%p initialized=%d libInit=%d libConn=%p", ctx, ctx->initialized, LiInputContextIsInitialized(ctx), LiInputContextGetConnectionCtx(ctx));
            if (ctx->initialized) {
                self.hidSupport.inputContext = inputContext;
                self.controllerSupport.inputContext = inputContext;
                self.hidSupport.shouldSendInputEvents = YES;
                self.controllerSupport.shouldSendInputEvents = YES;
                [self rearmMouseCaptureIfPossibleWithReason:@"input-stream-established"];
            }
        });
    }
}

// Clears the startup loading indicator. Main thread only.
- (void)finishWaitingForFirstRenderedFrameVia:(NSString *)source {
    self.waitingForFirstRenderedFrame = NO;
    self.streamView.statusText = nil;
    Log(LOG_I, @"[diag] First rendered frame observed via %@; clearing loading indicator", source);
    [self logStartupSummary];
}

// One line that says where the time from click to first frame went. The stages are
// contiguous, so beforeRequest + hostLaunch + replyToConnect + connectToFirstVideo +
// firstVideoToFrame add up to the total. connectToFirstVideo covers the RTSP handshake and
// the host starting its encoder, and counts as host time although it includes a little
// client decoder setup. indicator is the extra delay until the loading indicator was cleared
// and is not part of the total. Logged once per stream attempt; main thread only.
- (void)logStartupSummary {
    if (self.startupSummaryLogged) {
        return;
    }
    self.startupSummaryLogged = YES;

    StreamConfiguration *config = self.streamMan.streamConfiguration;
    VideoDecoderRenderer *renderer = self.streamMan.connection.renderer;
    if (config == nil || renderer == nil || config.startupBeginMs == 0) {
        return;
    }

    uint64_t (^span)(uint64_t, uint64_t) = ^uint64_t(uint64_t from, uint64_t to) {
        return (from != 0 && to >= from) ? to - from : 0;
    };
    const uint64_t presentedMs = renderer.firstFramePresentedMs != 0 ? renderer.firstFramePresentedMs : LiGetMillis();
    const uint64_t beforeRequest = span(config.startupBeginMs, config.startupRequestMs);
    const uint64_t hostLaunch = span(config.startupRequestMs, config.startupReplyMs);
    const uint64_t replyToConnect = span(config.startupReplyMs, config.startupConnectMs);
    const uint64_t connectToFirstVideo = span(config.startupConnectMs, renderer.firstDecodeInputMs);
    const uint64_t firstVideoToFrame = span(renderer.firstDecodeInputMs, presentedMs);
    const uint64_t indicator = span(presentedMs, LiGetMillis());
    Log(LOG_I, @"[startup] first frame after %llums: beforeRequest=%llums hostLaunch=%llums replyToConnect=%llums connectToFirstVideo=%llums firstVideoToFrame=%llums indicator=%llums (client≈%llums host≈%llums)",
        (unsigned long long)span(config.startupBeginMs, presentedMs),
        (unsigned long long)beforeRequest,
        (unsigned long long)hostLaunch,
        (unsigned long long)replyToConnect,
        (unsigned long long)connectToFirstVideo,
        (unsigned long long)firstVideoToFrame,
        (unsigned long long)indicator,
        (unsigned long long)(beforeRequest + replyToConnect + firstVideoToFrame),
        (unsigned long long)(hostLaunch + connectToFirstVideo));
}

// The renderer reports its first rendered frame the moment it happens, so the indicator does
// not have to wait for the next tick of the startup poll below (which stays as the fallback).
- (void)handleFirstFramePresentedForGeneration:(NSUInteger)generation {
    if (!self.waitingForFirstRenderedFrame || self.activeStreamGeneration != generation) {
        return;
    }

    if (self.streamMan.connection.renderer.hasPresentedVideo) {
        [self finishWaitingForFirstRenderedFrameVia:@"renderer notification"];
    }
}

- (void)scheduleInitialRenderedFrameCheckForGeneration:(NSUInteger)generation remainingAttempts:(NSUInteger)remainingAttempts {
    if (!self.waitingForFirstRenderedFrame || self.activeStreamGeneration != generation) {
        return;
    }

    VideoDecoderRenderer *renderer = self.streamMan.connection.renderer;
    if (renderer != nil) {
        if (renderer.hasPresentedVideo) {
            [self finishWaitingForFirstRenderedFrameVia:@"startup poll"];
            return;
        }
        if (renderer.canDismissMetalStartupOverlay) {
            // Clear only the overlay. Keep presentation statistics and the
            // first-frame timing summary reserved for confirmed presentation.
            self.waitingForFirstRenderedFrame = NO;
            self.streamView.statusText = nil;
            return;
        }
    }

    if (remainingAttempts == 0) {
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }

        [strongSelf scheduleInitialRenderedFrameCheckForGeneration:generation remainingAttempts:remainingAttempts - 1];
    });
}

- (void)publishSunshineDisplayRuntimeState:(NSString *)phase {
    if (self.app.host.uuid.length == 0) {
        return;
    }

    NSDictionary *prefs = [SettingsClass getSettingsFor:self.app.host.uuid] ?: @{};
    NSString *displayName = self.sessionSunshineTargetDisplayNameOverride.length > 0
        ? self.sessionSunshineTargetDisplayNameOverride
        : ([prefs[@"sunshineTargetDisplayName"] isKindOfClass:[NSString class]]
           ? prefs[@"sunshineTargetDisplayName"] : @"");
    BOOL useVdd = self.sessionSunshineUseVirtualDisplayOverride != nil
        ? self.sessionSunshineUseVirtualDisplayOverride.boolValue
        : [prefs[@"sunshineUseVirtualDisplay"] boolValue];
    NSInteger screenMode = self.sessionSunshineScreenModeOverride != nil
        ? self.sessionSunshineScreenModeOverride.integerValue
        : (prefs[@"sunshineScreenMode"] != nil ? [prefs[@"sunshineScreenMode"] integerValue] : -1);

    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"MoonlightSunshineDisplayRuntimeDidChange"
                      object:nil
                    userInfo:@{
                        @"hostKey": self.app.host.uuid,
                        @"phase": phase ?: @"idle",
                        @"displayName": displayName ?: @"",
                        @"useVdd": @(useVdd),
                        @"screenMode": @(screenMode)
                    }];
    Log(LOG_I, @"[sunshine] Display runtime state: phase=%@ host=%@ display=%@ useVdd=%d customScreenMode=%ld",
        phase ?: @"idle",
        self.app.host.uuid,
        displayName.length > 0 ? displayName : @"Host Default",
        useVdd ? 1 : 0,
        (long)screenMode);
}

- (void)connectionStarted {
    Log(LOG_I, @"[diag] StreamViewController connectionStarted received: main=%d activeGen=%lu",
        [NSThread isMainThread] ? 1 : 0,
        (unsigned long)self.activeStreamGeneration);
    Connection *callbackConn = [Connection currentConnection];
    void *callbackInputContext = callbackConn ? [callbackConn inputStreamContext] : NULL;
    dispatch_async(dispatch_get_main_queue(), ^{
        Log(LOG_I, @"[diag] StreamViewController connectionStarted main block begin: window=%p callbackConn=%p callbackInput=%p streamConn=%p",
            self.view.window,
            callbackConn,
            callbackInputContext,
            self.streamMan.connection);
        [self freeWindowConnectionStarted:callbackConn ?: self.streamMan.connection];
        if (self.pendingAudioPlanNotice.length > 0) {
            NSString *audioPlanNotice = self.pendingAudioPlanNotice;
            self.pendingAudioPlanNotice = nil;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self audioCodecNotice:audioPlanNotice];
            });
        }
        @try {
            CFAbsoluteTime mainThreadStartupStartedAt = CFAbsoluteTimeGetCurrent();
            Log(LOG_W, @"[ds5-hid] stream startup main-thread stall guard active; raw HID feature reads and output are asynchronous");
            // Notify session manager (main-thread only for window access).
            [[StreamingSessionManager shared] startStreamingWithHost:self.app.host.uuid
                                                                 appId:self.app.id
                                                               appName:self.app.name
                                                  windowController:self.view.window.windowController];
            CFAbsoluteTime mainThreadStartupElapsed = CFAbsoluteTimeGetCurrent() - mainThreadStartupStartedAt;
            if (mainThreadStartupElapsed > 0.050) {
                Log(LOG_W, @"[ds5-hid] stream startup main-thread stall: session setup took %.1f ms",
                    mainThreadStartupElapsed * 1000.0);
            }

                [self resetClipboardActivationDiagnosticState];
                self.clipboardRuntimeConnection = callbackConn ?: self.streamMan.connection;
                Log(LOG_I, @"[clipboard] Runtime clipboard connection selected: callback=%p stream=%p active=%p",
                    callbackConn,
                    self.streamMan.connection,
                    self.clipboardRuntimeConnection);

                void *inputContext = callbackInputContext;
                if (!inputContext && self.streamMan.connection) {
                    inputContext = [self.streamMan.connection inputStreamContext];
                }
                if (inputContext) {
                    PML_INPUT_STREAM_CONTEXT ctx = (PML_INPUT_STREAM_CONTEXT)inputContext;
                    Log(LOG_I, @"Input ABI: size=%u off_init=%u off_conn=%u", LiGetInputContextStructSize(), LiGetInputContextOffsetInitialized(), LiGetInputContextOffsetConnectionContext());
                    Log(LOG_I, @"Binding input context on connection start: ctx=%p initialized=%d libInit=%d libConn=%p", ctx, ctx->initialized, LiInputContextIsInitialized(ctx), LiInputContextGetConnectionCtx(ctx));
                    self.hidSupport.inputContext = inputContext;
                    self.controllerSupport.inputContext = inputContext;
                    // Ensure input is enabled immediately after stream start
                    self.hidSupport.shouldSendInputEvents = YES;
                    self.controllerSupport.shouldSendInputEvents = YES;
                    // The host's feature flags are readable now: decide native touch or a fallback.
                    [self refreshDirectTouchInput];

                    // If input stream isn't initialized yet, retry briefly to bind after start
                    __block int remainingAttempts = 20;
                    __weak typeof(self) weakSelf = self;
                    __block void (^retryBind)(void) = nil;
                    __weak void (^weakRetryBind)(void) = nil;
                    retryBind = ^{
                        __strong typeof(weakSelf) strongSelf = weakSelf;
                        if (!strongSelf) {
                            return;
                        }
                        PML_INPUT_STREAM_CONTEXT ctx = (PML_INPUT_STREAM_CONTEXT)inputContext;
                        if (ctx != NULL && LiInputContextIsInitialized(ctx)) {
                            strongSelf.hidSupport.inputContext = inputContext;
                            strongSelf.controllerSupport.inputContext = inputContext;
                            [strongSelf rearmMouseCaptureIfPossibleWithReason:@"input-context-retry-bound"];
                            return;
                        }
                        if (remainingAttempts-- <= 0) {
                            Log(LOG_W, @"Input context still not initialized after retries");
                            return;
                        }
                        void (^strongRetryBind)(void) = weakRetryBind;
                        if (!strongRetryBind) {
                            return;
                        }
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), strongRetryBind);
                    };
                    weakRetryBind = retryBind;
                    retryBind();
                }

        self.waitingForFirstRenderedFrame = YES;
        self.pendingDisconnectSource = nil;
        [self startStreamHealthDiagnostics];
        [self startAdaptiveBitrateIfEnabled];
        [self startRemoteDisplayScaleForCurrentSession];
        self.streamHealthConnectionStartedMs = [self nowMs];
        [self refreshInputDiagnosticsPreference];
        NSUInteger startupGeneration = self.activeStreamGeneration;
        __weak typeof(self) weakStartupSelf = self;
        self.streamMan.connection.renderer.firstFramePresentedHandler = ^{
            // Called on the thread that counted the frame; the indicator is main-thread state.
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakStartupSelf handleFirstFramePresentedForGeneration:startupGeneration];
            });
        };
        // Checks right away, so a frame presented before the handler was set is not missed,
        // then keeps polling as the fallback.
        [self scheduleInitialRenderedFrameCheckForGeneration:startupGeneration remainingAttempts:80];

        Log(LOG_I, @"connectionStarted (t=%.0fms) window style=%llu level=%ld", CACurrentMediaTime() * 1000.0, (unsigned long long)self.view.window.styleMask, (long)self.view.window.level);

        BOOL wasReconnect = self.reconnectInProgress;
        [self publishSunshineDisplayRuntimeState:wasReconnect ? @"reconnected" : @"active"];
        [self scheduleStreamPathSuccessCheck];
        // format: 0 none, 1 HDR10+, 2/3 Vivid, 4 DV 8.1, 5 DV 8.4 (host's choice).
        Connection *startedConnection = self.streamMan.connection;
        Log(LOG_I, @"[hdr] Foundation dynamic HDR result: format=%d fallback=%d",
            [startedConnection negotiatedDynamicHdrFormat],
            [startedConnection negotiatedDynamicHdrFallback]);
        if (startedConnection != nil) {
            NSDictionary *fecPrefs = [SettingsClass getSettingsFor:self.app.host.uuid];
            Log(LOG_I, @"[fec] Host RS FEC control active=%d (client preference %d, -2 host default)",
                [startedConnection hostFecControlSupported] ? 1 : 0,
                fecPrefs[@"videoFecPercentage"] != nil ? [fecPrefs[@"videoFecPercentage"] intValue] : -2);
        }
        if (self.reconnectInProgress) {
            self.reconnectInProgress = NO;
            [self hideReconnectOverlay];
        }

        // Create overlay after streaming starts so it stays on top of the video view.
        if ([SettingsClass showPerformanceOverlayFor:self.app.host.uuid] && !self.overlayContainer) {
            [self setupOverlay];
        }
        
        NSInteger displayMode = [SettingsClass displayModeFor:self.app.host.uuid];
        // 0: Windowed, 1: Fullscreen, 2: Borderless Windowed
        
        if (wasReconnect && self.reconnectPreserveFullscreenStateValid) {
            // If we were reconnecting, try to preserve state
            displayMode = self.reconnectPreservedWindowMode;
        }
        self.reconnectPreserveFullscreenStateValid = NO;
        NSString *displayModeName = [self displayModeDebugName:displayMode];
        Log(LOG_I, @"[diag] connectionStarted display mode=%ld (%@) wasReconnect=%d",
            (long)displayMode,
            displayModeName,
            wasReconnect ? 1 : 0);
        [self resetEdgeMenuPlacementForNewStreamSession];
        [self logCurrentWindowStateWithContext:@"connection-started-before-capture"];

        // Make the stream interactive as soon as we have video.
        // Without this, fullscreen transitions can leave input disabled until AppKit
        // finishes space/key-window transitions, which can take several seconds.
        [self captureMouse];
        [self logCurrentWindowStateWithContext:@"connection-started-after-capture"];
        [self claimClipboardSyncOwnershipIfNeeded];
        NSUInteger clipboardRetryGeneration = self.activeStreamGeneration;
        for (NSNumber *delay in @[@0.15, @0.50, @1.00, @2.00, @4.00, @8.00, @12.00]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (self.activeStreamGeneration != clipboardRetryGeneration) {
                    return;
                }
                if (![self isClipboardSyncOwner] || self.clipboardSessionBound) {
                    return;
                }
                [self activateClipboardBindingIfPossible];
            });
        }

        NSInteger startupDisplayMode = displayMode;
        BOOL startupModeAlreadyPrimed =
            (startupDisplayMode == 1 && ([self isWindowFullscreen] || self.fullscreenTransitionInProgress)) ||
            (startupDisplayMode == 2 && [self isWindowBorderlessMode]);
        NSTimeInterval startupDisplayDelay = (startupDisplayMode == 0 || startupModeAlreadyPrimed) ? 0.0 : 0.12;
        Log(LOG_I, @"[diag] Scheduling startup display mode apply: mode=%ld (%@) delay=%.2fs",
            (long)startupDisplayMode,
            displayModeName,
            startupDisplayDelay);
        if (startupModeAlreadyPrimed) {
            Log(LOG_I, @"[diag] Startup display mode already primed; skipping duplicate apply");
        } else {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(startupDisplayDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self applyStartupDisplayMode:startupDisplayMode];
            });
        }

        // Re-assert capture shortly after mode switches in case AppKit temporarily steals focus.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((startupDisplayDelay + 0.35) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!self.isMouseCaptured) {
                [self captureMouse];
            }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            VideoStats stats = (VideoStats){0};
            if (self.streamMan.connection && self.streamMan.connection.renderer) {
                stats = self.streamMan.connection.renderer.videoStats;
            }
            [self logCurrentWindowStateWithContext:@"post-start-checkpoint-1s"];
            Log(LOG_D, @"[diag] Post-start checkpoint: rf=%u df=%u ren=%u total=%u bytes=%llu captured=%d input=%d",
                stats.receivedFrames,
                stats.decodedFrames,
                stats.renderedFrames,
                stats.totalFrames,
                (unsigned long long)stats.receivedBytes,
                self.isMouseCaptured ? 1 : 0,
                self.hidSupport.shouldSendInputEvents ? 1 : 0);
        });
        } @catch (NSException *exception) {
            Log(LOG_E, @"[diag] connectionStarted main block exception: %@ - %@",
                exception.name ?: @"(unknown)",
                exception.reason ?: @"(no reason)");
        }
    });
}

- (void)connectionTerminated:(int)errorCode {
    Log(LOG_I, @"Connection terminated: %ld (0x%08x)", (long)errorCode, (unsigned int)errorCode);
    [self notePathVerdictForTerminationCode:errorCode];
    [self publishSunshineDisplayRuntimeState:@"idle"];
    LiSetThreadConnectionContext(NULL);
    self.clipboardRuntimeConnection = nil;
    self.waitingForFirstRenderedFrame = NO;
    [self stopStreamHealthDiagnostics];
    [self stopAdaptiveBitrate];
    [[MLRemoteUSBForwardingSession sharedSession] stop];
    [self finalizeInputDiagnosticsWithReason:[NSString stringWithFormat:@"connection-terminated:%d", errorCode]];
    self.streamHealthConnectionStartedMs = 0;
    [self logStreamHealthSummaryWithReason:[NSString stringWithFormat:@"connection-terminated:%d", errorCode]];
    [[AwdlHelperManager sharedManager] endStreamSessionForOwner:self.awdlSessionOwnerID withReason:[NSString stringWithFormat:@"connection-terminated:%d", errorCode]];

    // Notify session manager
    if (self.app.host.uuid) {
        [[StreamingSessionManager shared] didDisconnectForHost:self.app.host.uuid];
    }

    self.hidSupport.inputContext = NULL;
    self.controllerSupport.inputContext = NULL;

    dispatch_async(dispatch_get_main_queue(), ^{
        [self releaseClipboardSyncOwnershipWithUnbind:NO];
        [self hideConnectionTimeoutOverlay];
        if (self.statsTimer) {
            [self.statsTimer invalidate];
            self.statsTimer = nil;
        }
        if (self.overlayContainer) {
            [self.overlayContainer removeFromSuperview];
            self.overlayContainer = nil;
            self.overlayLabel = nil;
        }
        if (self.mouseModeContainer) {
            [self.mouseModeContainer removeFromSuperview];
            self.mouseModeContainer = nil;
            self.mouseModeLabel = nil;
        }
        self.edgeMenuButton.hidden = YES;

        if (self.reconnectInProgress) {
            return;
        }

        // The stream is really over (not restarting).
        [self endRemoteDisplayScaleSession];
        
        // If it was user initiated, just close normally.
        if (self.disconnectWasUserInitiated) {
             if ([SettingsClass quitAppAfterStreamFor:self.app.host.uuid]) {
                 [self.delegate quitApp:self.app completion:nil];
             } else {
                 [self closeWindowFromMainQueueWithMessage:nil];
             }
             return;
        }
        
        // Once a stream has been established, any termination here should close the stream window
        // instead of leaving the last frame or an error page behind. Launch/setup failures are
        // handled separately by stageFailed/launchFailed.
        if (errorCode != 0) {
            Log(LOG_W, @"[diag] Closing stream window after non-zero termination code: %d", errorCode);
        }

        if ([SettingsClass quitAppAfterStreamFor:self.app.host.uuid]) {
            [self.delegate quitApp:self.app completion:nil];
        } else {
            [self closeWindowFromMainQueueWithMessage:nil];
        }
    });
}

- (void)stageFailed:(const char *)stageName withError:(int)errorCode {
    Log(LOG_I, @"Stage %s failed: %ld", stageName, errorCode);
    [self publishSunshineDisplayRuntimeState:@"failed"];
    self.connectWatchdogToken += 1;
    [self stopStreamHealthDiagnostics];
    [self finalizeInputDiagnosticsWithReason:[NSString stringWithFormat:@"stage-failed:%s", stageName ?: "unknown"]];
    self.streamHealthConnectionStartedMs = 0;
    [[AwdlHelperManager sharedManager] endStreamSessionForOwner:self.awdlSessionOwnerID withReason:[NSString stringWithFormat:@"stage-failed:%s", stageName ?: "unknown"]];
    StreamManager *failedStreamManager = self.streamMan;
    if (failedStreamManager) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [failedStreamManager stopStream];
        });
    }
    NSString *message = [NSString stringWithFormat:@"%s failed with error %d", stageName, errorCode];
    NSString *audioMessage = [self audioCodecRejectionMessageForError:errorCode];
    if (audioMessage != nil) {
        message = audioMessage;
    }
    // a socket that could not be bound to the pinned interface failed this stage: say that, not an errno
    LI_BOUND_INTERFACE_STATUS pinStatus;
    LiGetBoundInterfaceStatus(&pinStatus);
    if (pinStatus.ifIndex != 0) {
        int bindFailures = 0;
        for (int kind = 0; kind < LI_BOUND_IF_KIND_COUNT; kind++) {
            bindFailures += pinStatus.failed[kind];
        }
        char pinName[IF_NAMESIZE] = {0};
        if (bindFailures > 0 && if_indextoname(pinStatus.ifIndex, pinName) != NULL) {
            message = [NSString stringWithFormat:[[LanguageManager shared] localize:@"deck.nic.streamUnavailable"], @(pinName)];
        }
    }
    [self closeWindowFromMainQueueWithMessage:message];
}

// The host answers 415 when it cannot encode AC3 / E-AC3 (its FFmpeg has no such
// encoder). It answers 415 for other unsupported settings too, so this only applies
// when the session really asked for one of the two. The codec is remembered as
// failed, which makes the next attempt use Opus.
- (NSString *)audioCodecRejectionMessageForError:(int)errorCode {
    NSString *hostKey = self.app.host.uuid;
    if (errorCode != 415 || hostKey.length == 0) {
        return nil;
    }
    NSInteger requestedCodec = [SettingsClass audioCodecFor:hostKey];
    if (requestedCodec != 1 && requestedCodec != 2) {
        return nil;
    }
    NSInteger audioConfigSelection = [SettingsClass audioConfigurationFor:hostKey];
    MLAudioStreamPlan *plan =
        [MLAudioStreamPlan planWithRequestedCodec:requestedCodec
                                     channelCount:[MLAudioStreamPlan channelCountForAudioConfigurationIndex:audioConfigSelection]
                                 videoBitrateKbps:0
                       disableHighQualitySurround:NO
                                   foundationHost:-1
                                      codecFailed:[SettingsClass audioCodecFailed:requestedCodec forHost:hostKey]];
    if (plan.effectiveCodec != requestedCodec) {
        return nil;
    }
    [SettingsClass markAudioCodecFailed:requestedCodec forHost:hostKey];
    Log(LOG_W, @"[audio] Host rejected the stream with 415 while %@ was requested; remembered as unsupported, Opus is used next time",
        plan.requestedCodecName);
    NSString *format = [[LanguageManager shared] localize:@"The host rejected the stream while %@ audio was requested. Opus will be used next time; start the stream again."];
    return [NSString stringWithFormat:format, [MLAudioStreamPlan codecDisplayName:requestedCodec]];
}

- (void)launchFailed:(NSString *)message {
    [self publishSunshineDisplayRuntimeState:@"failed"];
    self.connectWatchdogToken += 1;
    [self stopStreamHealthDiagnostics];
    [self finalizeInputDiagnosticsWithReason:@"launch-failed"];
    self.streamHealthConnectionStartedMs = 0;
    [[AwdlHelperManager sharedManager] endStreamSessionForOwner:self.awdlSessionOwnerID withReason:@"launch-failed"];
    StreamManager *failedStreamManager = self.streamMan;
    if (failedStreamManager) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [failedStreamManager stopStream];
        });
    }
    [self closeWindowFromMainQueueWithMessage:message];
}

// ControllerSupport owns a player when it is the only pad backend, or when it holds a pad for that number.
- (BOOL)controllerSupportOwnsPlayer:(unsigned short)player {
    return self.controllerSupport != nil && (!self.controllerSupport.dualSenseOnly || [self.controllerSupport hasPlayer:player]);
}

- (void)rumble:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor {
    if ([SettingsClass rumbleFor:self.app.host.uuid]) {
        if (self.hidSupport.shouldSendInputEvents) {
            if ([self controllerSupportOwnsPlayer:controllerNumber]) {
                [self.controllerSupport rumble:controllerNumber lowFreqMotor:lowFreqMotor highFreqMotor:highFreqMotor];
            } else {
                [self.hidSupport rumbleLowFreqMotor:lowFreqMotor highFreqMotor:highFreqMotor];
            }
        }
    }
}

- (void)rumbleTriggers:(unsigned short)controllerNumber
      leftTriggerMotor:(unsigned short)leftTriggerMotor
     rightTriggerMotor:(unsigned short)rightTriggerMotor {
    if (![SettingsClass rumbleFor:self.app.host.uuid] || !self.hidSupport.shouldSendInputEvents) {
        return;
    }
    [self.controllerSupport rumbleTriggers:controllerNumber leftTriggerMotor:leftTriggerMotor rightTriggerMotor:rightTriggerMotor];
}

- (void)setControllerLED:(unsigned short)controllerNumber
                       red:(unsigned char)red
                     green:(unsigned char)green
                      blue:(unsigned char)blue {
    if (!self.hidSupport.shouldSendInputEvents) {
        return;
    }
    [self.controllerSupport setControllerLED:controllerNumber red:red green:green blue:blue];
}

- (void)setAdaptiveTriggers:(unsigned short)controllerNumber
                 eventFlags:(unsigned char)eventFlags
                   typeLeft:(unsigned char)typeLeft
                  typeRight:(unsigned char)typeRight
                       left:(const unsigned char *)left
                      right:(const unsigned char *)right {
    if (!self.hidSupport.shouldSendInputEvents) {
        return;
    }
    [self.controllerSupport setAdaptiveTriggers:controllerNumber eventFlags:eventFlags typeLeft:typeLeft typeRight:typeRight left:left right:right];
}

- (void)ds5OutputExtension:(const LI_DS5_OUTPUT_EXTENSION *)output {
    if (output == NULL || !self.hidSupport.shouldSendInputEvents) return;
    [self.controllerSupport applyDualSenseOutputExtension:output];
}

- (void)ds5HapticsIrV2:(const LI_DS5_HAPTICS_IR_FRAME_V2 *)frame {
    if (frame == NULL || ![SettingsClass rumbleFor:self.app.host.uuid] ||
        !self.hidSupport.shouldSendInputEvents) return;
    if ([self controllerSupportOwnsPlayer:frame->controllerNumber]) {
        [self.controllerSupport ds5HapticsIrV2:frame];
    } else if (frame->controllerNumber == 0) {
        ControllerActuatorEnvelope envelopes[2];
        for (unsigned lane = 0; lane < 2; lane++) {
            envelopes[lane] = (ControllerActuatorEnvelope){
                frame->lanes[lane].rmsAmplitude, frame->lanes[lane].peakAmplitude,
                frame->lanes[lane].transientStrength, frame->lanes[lane].lowBandRatio};
        }
        BOOL silent = (frame->flags & (LI_DS5_HAPTICS_IR_FLAG_SILENT | LI_DS5_HAPTICS_IR_FLAG_STREAM_END)) != 0;
        float low, high;
        ControllerFeedbackReduceBands(envelopes, silent, &low, &high);
        [self.hidSupport submitAuthoredRumbleLow:(unsigned short)lrintf(low * 65535.0f)
            high:(unsigned short)lrintf(high * 65535.0f) sequence:frame->sourceSequenceNumber
            discontinuity:(frame->flags & LI_DS5_HAPTICS_IR_FLAG_DISCONTINUITY) != 0];
    }
}

- (void)controllerRumbleFallback:(unsigned short)number low:(unsigned short)low high:(unsigned short)high {
    // Legacy HID backend is single-device. Never misroute another player's output.
    if (number == 0 && self.hidSupport.shouldSendInputEvents) {
        [self.hidSupport rumbleLowFreqMotor:low highFreqMotor:high];
    }
}

- (void)ds5HapticsPcm:(const LI_DS5_HAPTICS_PCM_FRAME *)frame {
    if (frame == NULL || !self.hidSupport.shouldSendInputEvents ||
        ![SettingsClass rumbleFor:self.app.host.uuid]) {
        return;
    }
    if (self.controllerSupport != nil) {
        [self.controllerSupport ds5HapticsPcm:frame];
    } else if (frame->controllerNumber == 0 && frame->sampleRate == 48000 &&
               frame->channelCount == 2 && frame->bitsPerSample == 16 && frame->frameCount <= 480 &&
               frame->pcmDataLength == (uint32_t)frame->frameCount * 4 &&
               (frame->pcmDataLength == 0 || frame->pcmData != NULL)) {
        float low = 0, high = 0;
        if (!(frame->flags & LI_DS5_HAPTICS_PCM_FLAG_STREAM_END))
            ControllerFeedbackReducePCM16LE(frame->pcmData, frame->frameCount, &low, &high);
        [self.hidSupport submitAuthoredRumbleLow:(unsigned short)lrintf(low * 65535.0f)
            high:(unsigned short)lrintf(high * 65535.0f) sequence:frame->sequenceNumber
            discontinuity:(frame->flags & (LI_DS5_HAPTICS_PCM_FLAG_STREAM_START | LI_DS5_HAPTICS_PCM_FLAG_DISCONTINUITY)) != 0];
    }
}

- (void)setMotionEventState:(unsigned short)controllerNumber
                  motionType:(unsigned char)motionType
                reportRateHz:(unsigned short)reportRateHz {
    if (!self.hidSupport.shouldSendInputEvents) {
        return;
    }
    [self.controllerSupport setMotionEventState:controllerNumber motionType:motionType reportRateHz:reportRateHz];
}

- (void)connectionStatusUpdate:(int)status {
    dispatch_async(dispatch_get_main_queue(), ^{
        Log(LOG_I, @"[diag] Connection status update: status=%d captured=%d input=%d reconnect=%d stopInProgress=%d",
            status,
            self.isMouseCaptured ? 1 : 0,
            self.hidSupport.shouldSendInputEvents ? 1 : 0,
            self.reconnectInProgress ? 1 : 0,
            self.stopStreamInProgress ? 1 : 0);
        uint64_t now = [self nowMs];
        if (status == CONN_STATUS_POOR) {
            if (self.lastConnectionStatus != CONN_STATUS_POOR) {
                if (self.connectionPoorStatusBurstWindowStartMs == 0 ||
                    now - self.connectionPoorStatusBurstWindowStartMs > 25000) {
                    self.connectionPoorStatusBurstWindowStartMs = now;
                    self.connectionPoorStatusBurstCount = 1;
                } else {
                    self.connectionPoorStatusBurstCount += 1;
                }
            }

            if (self.connectionPoorStatusBurstCount >= 2) {
                Log(LOG_W, @"[diag] Connection status flap detected (poor bursts=%lu in %.1fs), attempting adaptive mitigation",
                    (unsigned long)self.connectionPoorStatusBurstCount,
                    (now - self.connectionPoorStatusBurstWindowStartMs) / 1000.0);
                self.connectionPoorStatusBurstCount = 0;
                self.connectionPoorStatusBurstWindowStartMs = now;
                [self attemptAdaptiveMitigationForDropRate:100.0f];
            }

            if (self.disconnectWasUserInitiated || now < self.suppressConnectionWarningsUntilMs) {
                // Avoid showing a misleading warning during intentional teardown/detach.
                [self hideConnectionWarning];
            } else if ([SettingsClass showConnectionWarningsFor:self.app.host.uuid]) {
                [self showConnectionWarning];
            }
        } else if (status == CONN_STATUS_OKAY) {
            [self hideConnectionWarning];
            if (self.lastConnectionStatus == CONN_STATUS_POOR &&
                (self.connectionLastIdrRequestMs == 0 || now - self.connectionLastIdrRequestMs > 3000) &&
                [self.streamMan.connection requestIdrFrame]) {
                self.connectionLastIdrRequestMs = now;
                Log(LOG_I, @"[diag] Requested IDR on POOR->OKAY transition");
            }
        }
        self.lastConnectionStatus = status;
    });
}

- (Connection *)currentClipboardConnection {
    return self.clipboardRuntimeConnection;
}

- (BOOL)isClipboardSyncEnabledForCurrentHost {
    NSString *hostKey = self.app.host.uuid;
    if (hostKey.length == 0) {
        NSString *address = self.app.host.activeAddress ?: self.app.host.address ?: @"";
        hostKey = [SettingsClass getHostUUIDFrom:address];
    }
    if (hostKey.length == 0) {
        hostKey = @"__global__";
    }
    return [SettingsClass clipboardSyncEnabledFor:hostKey];
}

- (BOOL)isClipboardSyncOwner {
    return MLActiveClipboardController == self;
}

- (BOOL)usesClipboardAgentProtocolForConnection:(Connection *)connection {
    // The negotiated protocol is authoritative. A UI host label can be absent
    // when display/VDD discovery is unavailable, despite clipboard support.
    uint32_t flags = [connection clipboardHostFeatureFlags];
    return (flags & (LI_FF_CLIPBOARD_TEXT | LI_FF_CLIPBOARD_IMAGE)) != 0;
}

- (void)logClipboardActivationStateIfNeeded:(MLClipboardActivationDiagnosticState)state
                                    message:(NSString *)message {
    uint64_t nowMs = [self nowMs];
    BOOL sameState = (self.clipboardLastActivationDiagnosticState == state);
    BOOL sameMessage = ((self.clipboardLastActivationDiagnosticMessage == nil && message.length == 0) ||
                        [self.clipboardLastActivationDiagnosticMessage isEqualToString:message ?: @""]);
    if (sameState &&
        sameMessage &&
        nowMs - self.clipboardLastActivationDiagnosticLogMs < MLClipboardActivationRepeatLogIntervalMs) {
        return;
    }

    self.clipboardLastActivationDiagnosticState = state;
    self.clipboardLastActivationDiagnosticMessage = [message copy] ?: @"";
    self.clipboardLastActivationDiagnosticLogMs = nowMs;
    if (message.length > 0) {
        Log(LOG_I, @"[clipboard] %@", message);
    }
}

- (void)resetClipboardActivationDiagnosticState {
    self.clipboardLastActivationDiagnosticState = MLClipboardActivationDiagnosticStateIdle;
    self.clipboardLastActivationDiagnosticMessage = nil;
    self.clipboardLastActivationDiagnosticLogMs = 0;
}

- (void)claimClipboardSyncOwnershipIfNeeded {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self claimClipboardSyncOwnershipIfNeeded];
        });
        return;
    }

    if (![self isClipboardSyncEnabledForCurrentHost]) {
        [self logClipboardActivationStateIfNeeded:MLClipboardActivationDiagnosticStateDisabled
                                          message:[NSString stringWithFormat:@"Clipboard sync disabled for host=%@", self.app.host.uuid ?: @"(unknown)"]];
        return;
    }

    StreamViewController *previousOwner = MLActiveClipboardController;
    if (previousOwner != self) {
        MLActiveClipboardController = self;
        [self resetClipboardActivationDiagnosticState];
        Log(LOG_I, @"[clipboard] Claimed clipboard sync ownership for host=%@", self.app.host.uuid ?: @"(unknown)");

        if (previousOwner != nil) {
            [previousOwner releaseClipboardSyncOwnershipWithUnbind:YES];
        }
    }

    [self activateClipboardBindingIfPossible];
}

- (void)releaseClipboardSyncOwnershipWithUnbind:(BOOL)shouldUnbind {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self releaseClipboardSyncOwnershipWithUnbind:shouldUnbind];
        });
        return;
    }

    Connection *connection = [self currentClipboardConnection];
    BOOL shouldRequestUnbind = shouldUnbind && self.clipboardSessionBound;

    [self stopClipboardMonitor];
    self.clipboardAwaitingInitialSnapshot = NO;
    self.clipboardInitialSnapshotDeadlineMs = 0;
    self.clipboardSessionBound = NO;
    self.clipboardUnsupportedNoticeShown = NO;
    self.clipboardHasPendingEchoSuppressionHash = NO;
    self.clipboardPendingEchoSuppressionHash = 0;
    [self resetClipboardActivationDiagnosticState];

    if (shouldRequestUnbind && connection != nil && ![self usesClipboardAgentProtocolForConnection:connection]) {
        int err = [connection unbindClipboardSession];
        if (err != 0 && err != LI_ERR_UNSUPPORTED) {
            Log(LOG_W, @"[clipboard] Failed to unbind clipboard session: %d", err);
        }
    }

    if (MLActiveClipboardController == self) {
        MLActiveClipboardController = nil;
    }
    self.clipboardRuntimeConnection = nil;
}

- (void)activateClipboardBindingIfPossible {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self activateClipboardBindingIfPossible];
        });
        return;
    }

    if (![self isClipboardSyncOwner]) {
        [self logClipboardActivationStateIfNeeded:MLClipboardActivationDiagnosticStateNotOwner
                                          message:@"Skipping clipboard activation because this stream is not the active clipboard owner"];
        return;
    }

    if (![self isClipboardSyncEnabledForCurrentHost]) {
        if (self.clipboardSessionBound) {
            [self releaseClipboardSyncOwnershipWithUnbind:YES];
        }
        [self logClipboardActivationStateIfNeeded:MLClipboardActivationDiagnosticStateDisabled
                                          message:[NSString stringWithFormat:@"Clipboard activation stopped because sync is disabled for host=%@", self.app.host.uuid ?: @"(unknown)"]];
        return;
    }

    Connection *connection = [self currentClipboardConnection];
    if (connection == nil) {
        [self logClipboardActivationStateIfNeeded:MLClipboardActivationDiagnosticStateNoConnection
                                          message:@"Clipboard activation is waiting for the stream connection object"];
        return;
    }

    if (self.stopStreamInProgress || self.reconnectInProgress) {
        [self logClipboardActivationStateIfNeeded:MLClipboardActivationDiagnosticStateControlNotReady
                                          message:@"Clipboard activation is paused while the stream is stopping or reconnecting"];
        return;
    }

    uint64_t nowMs = [self nowMs];
    if (self.streamHealthConnectionStartedMs != 0 &&
        (self.waitingForFirstRenderedFrame ||
         nowMs - self.streamHealthConnectionStartedMs < MLClipboardControlStartupGraceMs)) {
        [self logClipboardActivationStateIfNeeded:MLClipboardActivationDiagnosticStateControlNotReady
                                          message:@"Clipboard activation is waiting for the stream startup window to settle"];
        return;
    }

    if (self.clipboardSessionBound) {
        [self resetClipboardActivationDiagnosticState];
        [self startClipboardMonitorIfNeeded];
        return;
    }

    [self resetClipboardActivationDiagnosticState];
    if ([self usesClipboardAgentProtocolForConnection:connection]) {
        NSString *readiness = [connection clipboardControlReadinessReason];
        if (![readiness hasPrefix:@"ready-stage-"]) return;
        // Foundation v1 has text/PNG/blob frames, not legacy bind/snapshot
        // commands. Match its GUI agent's existing bidirectional transport.
        self.clipboardSessionBound = YES;
        self.clipboardAwaitingInitialSnapshot = NO;
        self.clipboardInitialSnapshotDeadlineMs = 0;
        self.clipboardHasPendingEchoSuppressionHash = NO;
        self.clipboardPendingEchoSuppressionHash = 0;
        self.clipboardLastChangeCount = [NSPasteboard generalPasteboard].changeCount;
        [self startClipboardMonitorIfNeeded];
        Log(LOG_I, @"[clipboard] Activated Foundation v1 text/PNG/blob transport from negotiated capabilities");
        return;
    }
    int bindErr = [connection bindClipboardSession];
    if (bindErr == LI_ERR_UNSUPPORTED) {
        Log(LOG_I, @"[clipboard] Host does not advertise clipboard sync");
        // Sync is switched on for this host, so say once per stream that it
        // cannot work, instead of leaving copy and paste silently broken.
        if (!self.clipboardUnsupportedNoticeShown) {
            self.clipboardUnsupportedNoticeShown = YES;
            [self showNotification:MLString(@"Clipboard sync unsupported notice", nil) forSeconds:6.0];
        }
        return;
    }
    if (bindErr != 0) {
        [self logClipboardActivationStateIfNeeded:MLClipboardActivationDiagnosticStateControlNotReady
                                          message:[NSString stringWithFormat:@"Clipboard activation is waiting for bind to succeed (err=%d)", bindErr]];
        return;
    }

    self.clipboardSessionBound = YES;
    self.clipboardAwaitingInitialSnapshot = YES;
    self.clipboardInitialSnapshotDeadlineMs = [self nowMs] + 1500;
    self.clipboardHasPendingEchoSuppressionHash = NO;
    self.clipboardPendingEchoSuppressionHash = 0;
    self.clipboardLastChangeCount = [NSPasteboard generalPasteboard].changeCount;
    Log(LOG_I, @"[clipboard] Clipboard session bound locally; requesting initial host snapshot");
    [self startClipboardMonitorIfNeeded];

    int snapshotErr = [connection requestClipboardSnapshot];
    if (snapshotErr == LI_ERR_UNSUPPORTED) {
        Log(LOG_I, @"[clipboard] Clipboard snapshot request was not supported by host");
        self.clipboardSessionBound = NO;
        self.clipboardAwaitingInitialSnapshot = NO;
        self.clipboardInitialSnapshotDeadlineMs = 0;
        [self stopClipboardMonitor];
        return;
    }
    if (snapshotErr != 0) {
        Log(LOG_W, @"[clipboard] Initial clipboard snapshot request failed: %d", snapshotErr);
        self.clipboardAwaitingInitialSnapshot = NO;
        self.clipboardInitialSnapshotDeadlineMs = 0;
    }
}

- (void)startClipboardMonitorIfNeeded {
    if (self.clipboardMonitorTimer != nil) {
        return;
    }

    __weak typeof(self) weakSelf = self;
    NSTimer *timer = [NSTimer timerWithTimeInterval:MLClipboardMonitorInterval repeats:YES block:^(NSTimer * _Nonnull timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) {
            [timer invalidate];
            return;
        }
        [strongSelf handleClipboardMonitorTick];
    }];
    timer.tolerance = 0.05;
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.clipboardMonitorTimer = timer;
}

- (void)stopClipboardMonitor {
    if (self.clipboardMonitorTimer != nil) {
        [self.clipboardMonitorTimer invalidate];
        self.clipboardMonitorTimer = nil;
    }
}

- (void)handleClipboardMonitorTick {
    if (![self isClipboardSyncEnabledForCurrentHost]) {
        if (self.clipboardSessionBound) {
            [self releaseClipboardSyncOwnershipWithUnbind:YES];
        } else {
            [self stopClipboardMonitor];
        }
        return;
    }

    if (![self isClipboardSyncOwner]) {
        [self stopClipboardMonitor];
        return;
    }

    if (!self.clipboardSessionBound) {
        [self activateClipboardBindingIfPossible];
        return;
    }

    if (self.clipboardAwaitingInitialSnapshot) {
        uint64_t nowMs = [self nowMs];
        if (self.clipboardInitialSnapshotDeadlineMs != 0 &&
            nowMs >= self.clipboardInitialSnapshotDeadlineMs) {
            self.clipboardAwaitingInitialSnapshot = NO;
            self.clipboardInitialSnapshotDeadlineMs = 0;
            Log(LOG_I, @"[clipboard] Initial host clipboard snapshot timed out; continuing with local clipboard sync");
        }
        else {
        return;
        }
    }

    [self sendCurrentLocalClipboardIfNeeded];
}

- (void)sendCurrentLocalClipboardIfNeeded {
    Connection *connection = [self currentClipboardConnection];
    if (connection == nil) {
        return;
    }

    BOOL foundationRawClipboard = [self usesClipboardAgentProtocolForConnection:connection];

    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    NSInteger changeCount = pasteboard.changeCount;
    if (changeCount == self.clipboardLastChangeCount) {
        return;
    }

    NSData *payload = nil;
    NSData *compoundTextPayload = nil;
    NSString *mimeType = nil;
    NSString *itemName = nil;
    uint8_t itemType = LI_CLIPBOARD_ITEM_TYPE_NONE;

    NSData *pngData = [pasteboard dataForType:NSPasteboardTypePNG];
    if (pngData.length > 0) {
        NSUInteger imageLimit = foundationRawClipboard ? MLClipboardBlobSizeLimit : MLClipboardImageSizeLimit;
        if (pngData.length > imageLimit) {
            self.clipboardLastChangeCount = changeCount;
            Log(LOG_I, @"[clipboard] Rejecting image clipboard payload larger than %lu bytes",
                (unsigned long)imageLimit);
            return;
        }
        payload = pngData;
        mimeType = @"image/png";
        itemType = LI_CLIPBOARD_ITEM_TYPE_IMAGE;
    } else {
        NSArray<NSImage *> *images = [pasteboard readObjectsForClasses:@[[NSImage class]] options:nil];
        if (images.count > 1) {
            self.clipboardLastChangeCount = changeCount;
            Log(LOG_I, @"[clipboard] Ignoring multi-image clipboard payload");
            return;
        } else if (images.count == 1) {
            NSImage *image = images.firstObject;
            NSBitmapImageRep *bitmapRep = nil;
            for (NSImageRep *rep in image.representations) {
                if ([rep isKindOfClass:[NSBitmapImageRep class]]) {
                    bitmapRep = (NSBitmapImageRep *)rep;
                    break;
                }
            }
            if (bitmapRep == nil && image.TIFFRepresentation != nil) {
                bitmapRep = [NSBitmapImageRep imageRepWithData:image.TIFFRepresentation];
            }
            pngData = bitmapRep != nil ? [bitmapRep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] : nil;
            if (pngData.length == 0) {
                self.clipboardLastChangeCount = changeCount;
                Log(LOG_I, @"[clipboard] Ignoring image clipboard payload that could not be normalized to PNG");
                return;
            }
            NSUInteger imageLimit = foundationRawClipboard ? MLClipboardBlobSizeLimit : MLClipboardImageSizeLimit;
            if (pngData.length > imageLimit) {
                self.clipboardLastChangeCount = changeCount;
                Log(LOG_I, @"[clipboard] Rejecting image clipboard payload larger than %lu bytes",
                    (unsigned long)imageLimit);
                return;
            }
            payload = pngData;
            mimeType = @"image/png";
            itemType = LI_CLIPBOARD_ITEM_TYPE_IMAGE;
        } else {
            NSString *text = [pasteboard stringForType:NSPasteboardTypeString];
            if (text == nil) {
                self.clipboardLastChangeCount = changeCount;
                Log(LOG_I, @"[clipboard] Ignoring unsupported clipboard payload");
                return;
            }
            text = MLNormalizeClipboardText(text);
            NSData *textData = [text dataUsingEncoding:NSUTF8StringEncoding];
            if (textData == nil) {
                self.clipboardLastChangeCount = changeCount;
                Log(LOG_W, @"[clipboard] Failed to encode clipboard text as UTF-8");
                return;
            }
            payload = textData;
            mimeType = @"text/plain;charset=utf-8";
            itemType = LI_CLIPBOARD_ITEM_TYPE_TEXT;
        }
    }

    if (payload == nil || itemType == LI_CLIPBOARD_ITEM_TYPE_NONE) {
        return;
    }

    if (foundationRawClipboard && itemType == LI_CLIPBOARD_ITEM_TYPE_IMAGE) {
        NSString *compoundText = MLNormalizeClipboardText([pasteboard stringForType:NSPasteboardTypeString]);
        NSData *textData = [compoundText dataUsingEncoding:NSUTF8StringEncoding];
        if (textData.length > 0 && textData.length <= MLClipboardAgentOutgoingInlinePayloadLimit) {
            compoundTextPayload = textData;
        }
    }

    uint64_t contentHash = MLComputeClipboardHash(itemType, payload, itemName);
    if (self.clipboardHasPendingEchoSuppressionHash &&
        self.clipboardPendingEchoSuppressionHash == contentHash) {
        self.clipboardLastChangeCount = changeCount;
        self.clipboardHasPendingEchoSuppressionHash = NO;
        self.clipboardPendingEchoSuppressionHash = 0;
        Log(LOG_I, @"[clipboard] Suppressed echoed local clipboard item hash=%llu", contentHash);
        return;
    }

    NSData *rawFrame = nil;
    int err = 0;
    BOOL sentCompoundRawFrame = NO;
    if (foundationRawClipboard && payload.length > MLClipboardAgentOutgoingInlinePayloadLimit) {
        self.clipboardLastChangeCount = changeCount;
        [self uploadClipboardBlob:payload mimeType:mimeType contentHash:contentHash];
        return;
    }
    if (foundationRawClipboard && compoundTextPayload.length > 0) {
        uint32_t token = arc4random() | 1U;
        NSData *textFrame = MLClipboardAgentEncodeFrame(LI_CLIPBOARD_KIND_TEXT, token, compoundTextPayload);
        NSData *imageFrame = MLClipboardAgentEncodeFrame(LI_CLIPBOARD_KIND_PNG, token, payload);
        err = textFrame != nil && imageFrame != nil ? [connection sendClipboardRawData:textFrame] : -1;
        if (err == 0) {
            err = [connection sendClipboardRawData:imageFrame];
        }
        sentCompoundRawFrame = err == 0;
        rawFrame = imageFrame;
    } else {
        rawFrame = foundationRawClipboard
            ? MLClipboardAgentEncodeFrame(itemType == LI_CLIPBOARD_ITEM_TYPE_IMAGE
                                          ? LI_CLIPBOARD_KIND_PNG
                                          : LI_CLIPBOARD_KIND_TEXT,
                                          0,
                                          payload)
            : nil;
        err = rawFrame != nil
            ? [connection sendClipboardRawData:rawFrame]
            : [connection sendClipboardItemData:payload
                                           type:itemType
                                       mimeType:mimeType
                                           name:itemName
                                         itemId:MLGenerateClipboardItemId()
                                    contentHash:contentHash];
    }
    if (err == LI_ERR_UNSUPPORTED && rawFrame != nil) {
        // Keep legacy Sunshine compatibility when a host advertises the old
        // clipboard extension but has no user-session v1 agent.
        err = [connection sendClipboardItemData:payload
                                           type:itemType
                                       mimeType:mimeType
                                           name:itemName
                                         itemId:MLGenerateClipboardItemId()
                                    contentHash:contentHash];
    }
    if (err == LI_ERR_UNSUPPORTED) {
        self.clipboardLastChangeCount = changeCount;
        Log(LOG_I, @"[clipboard] Host rejected clipboard item type=%u; keeping sync active for supported types",
            itemType);
        return;
    }
    if (err != 0) {
        self.clipboardSessionBound = NO;
        self.clipboardAwaitingInitialSnapshot = NO;
        self.clipboardInitialSnapshotDeadlineMs = 0;
        [self logClipboardActivationStateIfNeeded:MLClipboardActivationDiagnosticStateControlNotReady
                                          message:[NSString stringWithFormat:@"Clipboard send failed; will retry bind (err=%d)", err]];
        Log(LOG_W, @"[clipboard] Failed to send local clipboard item: %d", err);
        return;
    }

    self.clipboardLastChangeCount = changeCount;
    [self resetClipboardActivationDiagnosticState];
    Log(LOG_I, @"[clipboard] Sent local clipboard item: type=%u length=%lu raw=%d compound=%d name=%@",
        itemType,
        (unsigned long)payload.length,
        rawFrame != nil ? 1 : 0,
        sentCompoundRawFrame ? 1 : 0,
        itemName ?: @"");
}

- (void)applyReceivedClipboardSnapshot:(MLClipboardItemSnapshot *)item {
    if (item == nil) {
        return;
    }

    if (![self isClipboardSyncOwner]) {
        Log(LOG_I, @"[clipboard] Ignoring clipboard item for inactive stream session");
        return;
    }

    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    uint64_t suppressionHash = item.contentHash;

    if (item.type == LI_CLIPBOARD_ITEM_TYPE_NONE) {
        if ((item.flags & LI_CLIPBOARD_ITEM_FLAG_SNAPSHOT) != 0) {
            [pasteboard clearContents];
            self.clipboardLastChangeCount = pasteboard.changeCount;
            self.clipboardHasPendingEchoSuppressionHash = NO;
            self.clipboardPendingEchoSuppressionHash = 0;
            Log(LOG_I, @"[clipboard] Applied empty host clipboard snapshot");
        }
        self.clipboardAwaitingInitialSnapshot = NO;
        self.clipboardInitialSnapshotDeadlineMs = 0;
        return;
    }

    switch (item.type) {
        case LI_CLIPBOARD_ITEM_TYPE_TEXT: {
            NSData *textData = item.data ?: [NSData data];
            NSString *text = [[NSString alloc] initWithData:textData encoding:NSUTF8StringEncoding];
            if (text == nil) {
                Log(LOG_W, @"[clipboard] Failed to decode remote text clipboard payload");
                self.clipboardAwaitingInitialSnapshot = NO;
                self.clipboardInitialSnapshotDeadlineMs = 0;
                return;
            }
            text = MLNormalizeClipboardText(text);
            [pasteboard clearContents];
            [pasteboard setString:text forType:NSPasteboardTypeString];
            if (suppressionHash == 0) {
                NSData *normalizedData = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
                suppressionHash = MLComputeClipboardHash(LI_CLIPBOARD_ITEM_TYPE_TEXT, normalizedData, nil);
            }
            break;
        }
        case LI_CLIPBOARD_ITEM_TYPE_IMAGE: {
            NSData *pngData = item.data ?: [NSData data];
            NSImage *image = [[NSImage alloc] initWithData:pngData];
            if (image == nil) {
                Log(LOG_W, @"[clipboard] Failed to decode remote image clipboard payload");
                self.clipboardAwaitingInitialSnapshot = NO;
                self.clipboardInitialSnapshotDeadlineMs = 0;
                return;
            }
            [pasteboard clearContents];
            [pasteboard declareTypes:@[NSPasteboardTypePNG, NSPasteboardTypeTIFF] owner:nil];
            [pasteboard setData:pngData forType:NSPasteboardTypePNG];
            NSData *tiffData = image.TIFFRepresentation;
            if (tiffData.length > 0) {
                [pasteboard setData:tiffData forType:NSPasteboardTypeTIFF];
            }
            if (suppressionHash == 0) {
                suppressionHash = MLComputeClipboardHash(LI_CLIPBOARD_ITEM_TYPE_IMAGE, pngData, nil);
            }
            break;
        }
        default:
            Log(LOG_W, @"[clipboard] Ignoring unsupported remote clipboard item type: %u", item.type);
            self.clipboardAwaitingInitialSnapshot = NO;
            self.clipboardInitialSnapshotDeadlineMs = 0;
            return;
    }

    self.clipboardLastChangeCount = pasteboard.changeCount;
    self.clipboardAwaitingInitialSnapshot = NO;
    self.clipboardInitialSnapshotDeadlineMs = 0;
    if (suppressionHash != 0) {
        self.clipboardHasPendingEchoSuppressionHash = YES;
        self.clipboardPendingEchoSuppressionHash = suppressionHash;
    } else {
        self.clipboardHasPendingEchoSuppressionHash = NO;
        self.clipboardPendingEchoSuppressionHash = 0;
    }
}

- (void)clipboardItemReceived:(const LI_CLIPBOARD_ITEM *)item {
    MLClipboardItemSnapshot *snapshot = [MLClipboardItemSnapshot snapshotWithClipboardItem:item];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self isClipboardSyncEnabledForCurrentHost]) {
            Log(LOG_I, @"[clipboard] Ignoring clipboard item because clipboard sync is disabled");
            return;
        }
        Log(LOG_I, @"[clipboard] StreamViewController received item: type=%u length=%u flags=0x%x itemId=%llu mime=%s name=%s",
            snapshot != nil ? snapshot.type : 0,
            snapshot != nil ? (unsigned int)snapshot.data.length : 0,
            snapshot != nil ? snapshot.flags : 0,
            snapshot != nil ? snapshot.itemId : 0,
            snapshot.mimeType.UTF8String ?: "",
            snapshot.name.UTF8String ?: "");
        [self applyReceivedClipboardSnapshot:snapshot];
    });
}

- (void)resetPendingClipboardAgentBurst {
    [self.clipboardPendingAgentTimer invalidate];
    self.clipboardPendingAgentTimer = nil;
    self.clipboardPendingAgentToken = 0;
    self.clipboardPendingAgentText = nil;
    self.clipboardPendingAgentPNG = nil;
}

- (HttpManager *)clipboardHTTPManagerForCurrentHost {
    if (self.clipboardHTTPManager == nil && self.app.host.activeAddress.length > 0 && self.app.host.serverCert != nil) {
        self.clipboardHTTPManager = [[HttpManager alloc] initWithHost:self.app.host.activeAddress
                                                              uniqueId:[IdManager getUniqueId]
                                                            serverCert:self.app.host.serverCert];
    }
    return self.clipboardHTTPManager;
}

- (void)uploadClipboardBlob:(NSData *)payload
                   mimeType:(NSString *)mimeType
                contentHash:(uint64_t)contentHash {
    if (payload.length == 0 || payload.length > MLClipboardBlobSizeLimit) {
        return;
    }

    HttpManager *http = [self clipboardHTTPManagerForCurrentHost];
    NSURLRequest *baseRequest = [http newClipboardRequestWithPath:@"/api/v1/clipboard/blob"];
    if (baseRequest == nil) {
        Log(LOG_W, @"[clipboard] Cannot create blob upload request");
        return;
    }

    NSMutableURLRequest *request = [baseRequest mutableCopy];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/octet-stream" forHTTPHeaderField:@"Content-Type"];
    [request setValue:mimeType ?: @"application/octet-stream" forHTTPHeaderField:@"X-Clipboard-Mime"];
    request.HTTPBody = payload;

    [http executeDataRequest:request completion:^(NSData *data, NSHTTPURLResponse *response, NSError *error) {
        if (error != nil || response.statusCode < 200 || response.statusCode >= 300) {
            Log(LOG_W, @"[clipboard] Blob upload failed: status=%ld error=%@",
                (long)response.statusCode, error.localizedDescription ?: @"none");
            return;
        }

        NSError *jsonError = nil;
        NSDictionary *json = data.length > 0 ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError] : nil;
        NSString *blobId = [json isKindOfClass:[NSDictionary class]] ? json[@"id"] : nil;
        if (![blobId isKindOfClass:[NSString class]] || blobId.length == 0 || blobId.length > 128) {
            Log(LOG_W, @"[clipboard] Blob upload returned no valid id: %@", jsonError.localizedDescription ?: @"invalid response");
            return;
        }

        NSDictionary *descriptor = @{
            @"id": blobId,
            @"mime": mimeType ?: @"application/octet-stream",
            @"size": @(payload.length),
            @"hash": @(contentHash),
        };
        NSData *descriptorData = [NSJSONSerialization dataWithJSONObject:descriptor options:0 error:&jsonError];
        NSData *frame = descriptorData != nil ? MLClipboardAgentEncodeFrame(LI_CLIPBOARD_KIND_REF, 0, descriptorData) : nil;
        Connection *connection = [self currentClipboardConnection];
        if (frame == nil || connection == nil || [connection sendClipboardRawData:frame] != 0) {
            Log(LOG_W, @"[clipboard] Failed to send blob reference after upload");
            return;
        }
        Log(LOG_I, @"[clipboard] Sent blob reference id=%@ length=%lu", blobId, (unsigned long)payload.length);
    }];
}

- (void)fetchClipboardBlobWithDescriptor:(NSDictionary *)descriptor {
    NSString *blobId = descriptor[@"id"];
    NSString *mimeType = descriptor[@"mime"];
    NSNumber *advertisedSize = descriptor[@"size"];
    NSCharacterSet *allowedIdCharacters = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"];
    if (![blobId isKindOfClass:[NSString class]] || blobId.length == 0 || blobId.length > 128 ||
        ![mimeType isKindOfClass:[NSString class]] ||
        [blobId rangeOfCharacterFromSet:[allowedIdCharacters invertedSet]].location != NSNotFound) {
        Log(LOG_W, @"[clipboard] Dropping malformed blob reference");
        return;
    }
    if (advertisedSize != nil && (advertisedSize.longLongValue < 0 || advertisedSize.unsignedLongLongValue > MLClipboardBlobSizeLimit)) {
        Log(LOG_W, @"[clipboard] Dropping oversized blob reference id=%@", blobId);
        return;
    }

    HttpManager *http = [self clipboardHTTPManagerForCurrentHost];
    NSURLRequest *request = [http newClipboardRequestWithPath:[NSString stringWithFormat:@"/api/v1/clipboard/blob/%@", blobId]];
    if (request == nil) {
        return;
    }
    [http executeDataRequest:request completion:^(NSData *data, NSHTTPURLResponse *response, NSError *error) {
        if (error != nil || response.statusCode < 200 || response.statusCode >= 300 || data.length == 0 || data.length > MLClipboardBlobSizeLimit) {
            Log(LOG_W, @"[clipboard] Blob fetch failed id=%@ status=%ld error=%@", blobId, (long)response.statusCode, error.localizedDescription ?: @"none");
            return;
        }
        if (advertisedSize != nil && advertisedSize.unsignedIntegerValue != data.length) {
            Log(LOG_W, @"[clipboard] Blob size mismatch id=%@ got=%lu advertised=%@", blobId, (unsigned long)data.length, advertisedSize);
            return;
        }
        if ([mimeType isEqualToString:@"image/png"]) {
            [self handleClipboardAgentFrameKind:LI_CLIPBOARD_KIND_PNG token:0 payload:data];
        } else if ([mimeType hasPrefix:@"text/"] && [data rangeOfData:[NSData dataWithBytes:"\0" length:1] options:0 range:NSMakeRange(0, data.length)].location == NSNotFound) {
            [self handleClipboardAgentFrameKind:LI_CLIPBOARD_KIND_TEXT token:0 payload:data];
        } else {
            Log(LOG_I, @"[clipboard] Ignoring fetched blob with unsupported mime=%@", mimeType);
        }
    }];
}

- (void)applyPendingClipboardAgentCompoundIfReady {
    if (self.clipboardPendingAgentText.length == 0 || self.clipboardPendingAgentPNG.length == 0) {
        return;
    }

    NSImage *image = [[NSImage alloc] initWithData:self.clipboardPendingAgentPNG];
    NSString *text = [[NSString alloc] initWithData:self.clipboardPendingAgentText encoding:NSUTF8StringEncoding];
    if (image == nil || text == nil) {
        [self resetPendingClipboardAgentBurst];
        return;
    }

    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard declareTypes:@[NSPasteboardTypeString, NSPasteboardTypePNG, NSPasteboardTypeTIFF] owner:nil];
    [pasteboard setString:MLNormalizeClipboardText(text) forType:NSPasteboardTypeString];
    [pasteboard setData:self.clipboardPendingAgentPNG forType:NSPasteboardTypePNG];
    NSData *tiff = image.TIFFRepresentation;
    if (tiff.length > 0) {
        [pasteboard setData:tiff forType:NSPasteboardTypeTIFF];
    }

    self.clipboardLastChangeCount = pasteboard.changeCount;
    self.clipboardHasPendingEchoSuppressionHash = YES;
    self.clipboardPendingEchoSuppressionHash = MLComputeClipboardHash(
        LI_CLIPBOARD_ITEM_TYPE_IMAGE, self.clipboardPendingAgentPNG, nil);
    [self resetPendingClipboardAgentBurst];
}

- (void)handleClipboardAgentFrameKind:(uint8_t)kind
                                token:(uint32_t)token
                              payload:(NSData *)payload {
    if (token == 0) {
        MLClipboardItemSnapshot *snapshot = [[MLClipboardItemSnapshot alloc] init];
        snapshot.type = kind == LI_CLIPBOARD_KIND_TEXT ? LI_CLIPBOARD_ITEM_TYPE_TEXT : LI_CLIPBOARD_ITEM_TYPE_IMAGE;
        snapshot.data = payload;
        snapshot.mimeType = kind == LI_CLIPBOARD_KIND_TEXT ? @"text/plain;charset=utf-8" : @"image/png";
        snapshot.contentHash = MLComputeClipboardHash(snapshot.type, payload, nil);
        [self applyReceivedClipboardSnapshot:snapshot];
        return;
    }

    if (self.clipboardPendingAgentToken != token) {
        [self resetPendingClipboardAgentBurst];
        self.clipboardPendingAgentToken = token;
    }
    if (kind == LI_CLIPBOARD_KIND_TEXT) {
        self.clipboardPendingAgentText = payload;
    } else if (kind == LI_CLIPBOARD_KIND_PNG) {
        self.clipboardPendingAgentPNG = payload;
    }

    [self.clipboardPendingAgentTimer invalidate];
    self.clipboardPendingAgentTimer = nil;
    if (self.clipboardPendingAgentText.length > 0 && self.clipboardPendingAgentPNG.length > 0) {
        [self applyPendingClipboardAgentCompoundIfReady];
        return;
    }

    __weak typeof(self) weakSelf = self;
    self.clipboardPendingAgentTimer = [NSTimer scheduledTimerWithTimeInterval:0.15 repeats:NO block:^(__unused NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.clipboardPendingAgentToken != token) {
            return;
        }
        NSData *singlePayload = strongSelf.clipboardPendingAgentText ?: strongSelf.clipboardPendingAgentPNG;
        uint8_t singleKind = strongSelf.clipboardPendingAgentText != nil ? LI_CLIPBOARD_KIND_TEXT : LI_CLIPBOARD_KIND_PNG;
        [strongSelf resetPendingClipboardAgentBurst];
        if (singlePayload.length > 0) {
            [strongSelf handleClipboardAgentFrameKind:singleKind token:0 payload:singlePayload];
        }
    }];
}

- (void)clipboardDataReceived:(const uint8_t *)data length:(uint32_t)length {
    if (data == NULL || length == 0) {
        return;
    }

    NSData *frame = [NSData dataWithBytes:data length:length];
    dispatch_async(dispatch_get_main_queue(), ^{
        uint8_t kind = 0;
        uint32_t token = 0;
        NSData *payload = nil;
        if (!MLClipboardAgentDecodeFrame(frame.bytes, frame.length, &kind, &token, &payload)) {
            Log(LOG_W, @"[clipboard] Dropping malformed Foundation clipboard agent frame length=%u", length);
            return;
        }
        if (![self isClipboardSyncEnabledForCurrentHost] || ![self isClipboardSyncOwner]) {
            return;
        }
        if (kind == LI_CLIPBOARD_KIND_REF) {
            NSError *jsonError = nil;
            NSDictionary *descriptor = [NSJSONSerialization JSONObjectWithData:payload options:0 error:&jsonError];
            if (![descriptor isKindOfClass:[NSDictionary class]]) {
                Log(LOG_W, @"[clipboard] Dropping malformed blob reference: %@", jsonError.localizedDescription ?: @"invalid JSON");
                return;
            }
            [self fetchClipboardBlobWithDescriptor:descriptor];
            return;
        }
        [self handleClipboardAgentFrameKind:kind token:token payload:payload];
    });
}

@end
