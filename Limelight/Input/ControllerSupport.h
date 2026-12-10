//
//  ControllerSupport.h
//  Moonlight
//
//  Created by Cameron Gutman on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "Controller.h"
#import "Limelight.h"
#import "StreamConfiguration.h"

@class OnScreenControls;
@class MLDualSenseTouchpad;

@protocol InputPresenceDelegate <NSObject>

- (void)gamepadPresenceChanged;
- (void)mousePresenceChanged;
- (void)mouseModeToggled:(BOOL)enabled;
@optional
- (void)controllerRumbleFallback:(unsigned short)number low:(unsigned short)low high:(unsigned short)high;

@end

@interface ControllerSupport : NSObject
@property(nonatomic) BOOL shouldSendInputEvents;
@property(nonatomic, copy) uint64_t (^controllerShortcutHandler)(unsigned short, uint32_t);
- (void)refreshControllerShortcutOutputForPlayer:(unsigned short)player;
- (void)toggleControllerMouseModeForPlayer:(unsigned short)player;
@property(nonatomic) BOOL gamepadMouseModeEnabled;
@property(nonatomic) BOOL gamepadMouseModeLongPressMenuEnabled;
@property(nonatomic) BOOL nativeTouchpadEnabled;
// Sends DualSense touchpads to the host as a Windows precision touchpad when the host supports it.
@property(nonatomic, readonly) MLDualSenseTouchpad *dualSenseTouchpad;
@property(nonatomic) CGFloat gamepadTrackpadPointerSensitivity;
@property(nonatomic) CGFloat gamepadTrackpadScrollSpeed;
@property(nonatomic) BOOL gamepadTrackpadReverseScroll;
@property(nonatomic) CGFloat gamepadDeadzone;
@property(nonatomic) NSInteger controllerHapticsMode;
@property(nonatomic) NSInteger controllerMotionMode;
@property(nonatomic) NSInteger controllerFeedbackTarget;
@property(nonatomic) NSInteger controllerVirtualType;
// Motion source: 0 automatic (the faster of the two measured), 1 GameController, 2 raw sensor report.
@property(nonatomic) NSInteger controllerMotionSource;
// Multipliers on the gyro rate sent to the host and on the rumble amplitude (1 = unchanged).
@property(nonatomic) CGFloat gyroSensitivity;
@property(nonatomic) CGFloat rumbleStrength;
// DualSense host controls (control message 0x5515) and input status (0x5516).
@property(nonatomic) BOOL ds5ApplyHostLights;
@property(nonatomic) BOOL ds5ApplyHostAudio;
@property(nonatomic) BOOL ds5ReportHeadset;
// Highest headset and speaker volume the host may set, in percent of the device range.
@property(nonatomic) NSInteger ds5VolumeLimitPercent;
// Tuning keys 10 and 100 (Bluetooth haptics path, key 100 wins) and 101 (motion report rate cap).
@property(nonatomic) NSInteger ds5BtHapticsFallback;
@property(nonatomic) NSInteger ds5BtOutput;
@property(nonatomic) NSInteger reportRateCapHz;
// Controller family declared to the host on launch/resume (x360, ds4, ds5), or nil.
@property(nonatomic, copy) NSString *clientGamepad;
// A shortcut maps buttons to the touchpad, so controllers without one still
// announce it and the host emulates a pad that has a touchpad.
@property(nonatomic) BOOL advertiseTouchpadForShortcut;
@property(nonatomic) CGFloat controllerLeftCenterX;
@property(nonatomic) CGFloat controllerLeftCenterY;
@property(nonatomic) CGFloat controllerRightCenterX;
@property(nonatomic) CGFloat controllerRightCenterY;
@property(nonatomic) CGFloat controllerLeftGain;
@property(nonatomic) CGFloat controllerRightGain;
@property(nonatomic, assign) void *inputContext;

- (id)initWithConfig:(StreamConfiguration *)streamConfig
    presenceDelegate:(id<InputPresenceDelegate>)delegate;

#if TARGET_OS_IPHONE
- (void)initAutoOnScreenControlMode:(OnScreenControls *)osc;
- (Controller *)getOscController;
#endif
- (void)cleanup;
// YES while ControllerSupport only takes DualSense pads (the HID driver owns every other pad).
@property(nonatomic, readonly) BOOL dualSenseOnly;
// Asked from the 1 s pad scan: has the HID driver parsed a report from a real pad? When it has, a pad that is not a
// DualSense stays with it; when it has not, the pad is taken by GameController after a few scans (#139).
@property(nonatomic, copy, nullable) BOOL (^hidReportSeenProvider)(void);
// What IOHIDManager delivered since the stream started (input values + raw reports, parsed or not), and a one-line
// description of the HID side for the log. A listed pad with zero deliveries for a while is warned about once (#139).
@property(nonatomic, copy, nullable) NSUInteger (^hidInputCountProvider)(void);
@property(nonatomic, copy, nullable) NSString * (^hidDiagnosticProvider)(void);
/// The HID driver is about to carry its first pad: a pad taken through the GameController fallback is released so the same
/// pad does not send on both paths. Main thread only.
- (void)releaseHIDFallbackPadsToHIDDriver;
// Player numbers of pads the HID driver carries, in the set GameController pads use, so the active mask of every packet
// names all pads. reserve returns the number (the remembered one for the same pad when it is free; -1 when all four are in
// use; 0 when the stream is not multi-controller) and release frees it. activePlayerMask is the mask for the packets.
- (int)reserveHIDPlayerWithMemoryKey:(NSString *)memoryKey;
- (void)releaseHIDPlayer:(int)player;
- (unsigned)activePlayerMask;
// Connected pads that are not DualSense pads (GameController's list), for the launch's declared host gamepad.
+ (NSUInteger)connectedNonDualSensePadCount;
// Whether a pad is assigned to this player number.
- (BOOL)hasPlayer:(unsigned short)player;
- (void)setGamepadMouseModeLongPressMenuEnabled:(BOOL)enabled;

- (void)updateLeftStick:(Controller *)controller x:(short)x y:(short)y;
- (void)updateRightStick:(Controller *)controller x:(short)x y:(short)y;

- (void)updateLeftTrigger:(Controller *)controller left:(unsigned char)left;
- (void)updateRightTrigger:(Controller *)controller right:(unsigned char)right;
- (void)updateTriggers:(Controller *)controller
                  left:(unsigned char)left
                 right:(unsigned char)right;

- (void)updateButtonFlags:(Controller *)controller flags:(int)flags;
- (void)setButtonFlag:(Controller *)controller flags:(int)flags;
- (void)clearButtonFlag:(Controller *)controller flags:(int)flags;

- (void)updateFinished:(Controller *)controller;

- (void)rumble:(unsigned short)controllerNumber
     lowFreqMotor:(unsigned short)lowFreqMotor
   highFreqMotor:(unsigned short)highFreqMotor;
- (void)rumbleTriggers:(unsigned short)controllerNumber
      leftTriggerMotor:(unsigned short)leftTriggerMotor
     rightTriggerMotor:(unsigned short)rightTriggerMotor;
- (void)setControllerLED:(unsigned short)controllerNumber
                       red:(unsigned char)red
                     green:(unsigned char)green
                      blue:(unsigned char)blue;
- (void)setDualSensePlayerLEDs:(unsigned short)controllerNumber
                           mask:(unsigned char)mask
                        muteLED:(unsigned char)muteLED;
- (void)setDualSenseAudioControls:(unsigned short)controllerNumber
                    speakerVolume:(unsigned char)speakerVolume
                  headphoneVolume:(unsigned char)headphoneVolume
                       micVolume:(unsigned char)micVolume
                     audioControl:(unsigned char)audioControl
                    audioControl2:(unsigned char)audioControl2
                          micMute:(BOOL)micMute;
// Applies the fields of a host output extension that are set in validMask.
- (void)applyDualSenseOutputExtension:(const LI_DS5_OUTPUT_EXTENSION *)output;
- (void)setAdaptiveTriggers:(unsigned short)controllerNumber
                 eventFlags:(unsigned char)eventFlags
                   typeLeft:(unsigned char)typeLeft
                  typeRight:(unsigned char)typeRight
                       left:(const unsigned char *)left
                      right:(const unsigned char *)right;
- (void)setMotionEventState:(unsigned short)controllerNumber
                  motionType:(unsigned char)motionType
                reportRateHz:(unsigned short)reportRateHz;
- (void)ds5HapticsPcm:(const LI_DS5_HAPTICS_PCM_FRAME *)frame;
- (void)ds5HapticsIrV2:(const LI_DS5_HAPTICS_IR_FRAME_V2 *)frame;

+ (int)getConnectedGamepadMask:(StreamConfiguration *)streamConfig;
+ (BOOL)hasDualSenseController;

- (NSUInteger)getConnectedGamepadCount;

@end
