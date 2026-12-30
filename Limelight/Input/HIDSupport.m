//
//  HIDSupport.m
//  Moonlight for macOS
//
//  Created by Michael Kenny on 26/12/17.
//  Copyright © 2017 Moonlight Stream. All rights reserved.
//
#import "HIDSupport_Internal.h"
#import "DS5PadPresence.h"
#import "XboxHIDLayout.h"
#import "PadIdentity.h"
#import "KeyboardRouting.h"

#import <IOKit/hid/IOHIDElement.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#include "ControllerShortcutAdapter.h"


NSString *const HIDMouseModeToggledNotification = @"HIDMouseModeToggledNotification";
NSString *const HIDGamepadQuitNotification = @"HIDGamepadQuitNotification";


struct KeyMapping {
    unsigned short mac;
    short windows;
};

static struct KeyMapping keys[] = {
    {kVK_ANSI_A, 'A'},
    {kVK_ANSI_B, 'B'},
    {kVK_ANSI_C, 'C'},
    {kVK_ANSI_D, 'D'},
    {kVK_ANSI_E, 'E'},
    {kVK_ANSI_F, 'F'},
    {kVK_ANSI_G, 'G'},
    {kVK_ANSI_H, 'H'},
    {kVK_ANSI_I, 'I'},
    {kVK_ANSI_J, 'J'},
    {kVK_ANSI_K, 'K'},
    {kVK_ANSI_L, 'L'},
    {kVK_ANSI_M, 'M'},
    {kVK_ANSI_N, 'N'},
    {kVK_ANSI_O, 'O'},
    {kVK_ANSI_P, 'P'},
    {kVK_ANSI_Q, 'Q'},
    {kVK_ANSI_R, 'R'},
    {kVK_ANSI_S, 'S'},
    {kVK_ANSI_T, 'T'},
    {kVK_ANSI_U, 'U'},
    {kVK_ANSI_V, 'V'},
    {kVK_ANSI_W, 'W'},
    {kVK_ANSI_X, 'X'},
    {kVK_ANSI_Y, 'Y'},
    {kVK_ANSI_Z, 'Z'},

    {kVK_ANSI_0, '0'},
    {kVK_ANSI_1, '1'},
    {kVK_ANSI_2, '2'},
    {kVK_ANSI_3, '3'},
    {kVK_ANSI_4, '4'},
    {kVK_ANSI_5, '5'},
    {kVK_ANSI_6, '6'},
    {kVK_ANSI_7, '7'},
    {kVK_ANSI_8, '8'},
    {kVK_ANSI_9, '9'},
    
    {kVK_ANSI_Equal, 0xBB},
    {kVK_ANSI_Minus, 0xBD},
    {kVK_ANSI_RightBracket, 0xDD},
    {kVK_ANSI_LeftBracket, 0xDB},
    {kVK_ANSI_Quote, 0xDE},
    {kVK_ANSI_Semicolon, 0xBA},
    {kVK_ANSI_Backslash, 0xDC},
    {kVK_ANSI_Comma, 0xBC},
    {kVK_ANSI_Slash, 0xBF},
    {kVK_ANSI_Period, 0xBE},
    {kVK_ANSI_Grave, 0xC0},
    {kVK_ANSI_KeypadDecimal, 0x6E},
    {kVK_ANSI_KeypadMultiply, 0x6A},
    {kVK_ANSI_KeypadPlus, 0x6B},
    {kVK_ANSI_KeypadClear, 0xFE},
    {kVK_ANSI_KeypadDivide, 0x6F},
    {kVK_ANSI_KeypadEnter, 0x0D},
    {kVK_ANSI_KeypadMinus, 0x6D},
    {kVK_ANSI_KeypadEquals, 0xBB},
    {kVK_ANSI_Keypad0, 0x60},
    {kVK_ANSI_Keypad1, 0x61},
    {kVK_ANSI_Keypad2, 0x62},
    {kVK_ANSI_Keypad3, 0x63},
    {kVK_ANSI_Keypad4, 0x64},
    {kVK_ANSI_Keypad5, 0x65},
    {kVK_ANSI_Keypad6, 0x66},
    {kVK_ANSI_Keypad7, 0x67},
    {kVK_ANSI_Keypad8, 0x68},
    {kVK_ANSI_Keypad9, 0x69},
    
    {kVK_Delete, 0x08},
    {kVK_Tab, 0x09},
    {kVK_Return, 0x0D},
    {kVK_Shift, 0xA0},
    {kVK_Control, 0xA2},
    {kVK_Option, 0xA4},
    {kVK_CapsLock, 0x14},
    {kVK_Escape, 0x1B},
    {kVK_Space, 0x20},
    {kVK_PageUp, 0x21},
    {kVK_PageDown, 0x22},
    {kVK_End, 0x23},
    {kVK_Home, 0x24},
    {kVK_LeftArrow, 0x25},
    {kVK_UpArrow, 0x26},
    {kVK_RightArrow, 0x27},
    {kVK_DownArrow, 0x28},
    {kVK_ForwardDelete, 0x2E},
    {kVK_Help, 0x2F},
    {kVK_Command, 0x5B},
    {kVK_RightCommand, 0x5C},
    {kVK_RightShift, 0xA1},
    {kVK_RightOption, 0xA5},
    {kVK_RightControl, 0xA3},
    {kVK_Mute, 0xAD},
    {kVK_VolumeDown, 0xAE},
    {kVK_VolumeUp, 0xAF},

    // Keys that exist only on ISO and JIS keyboards. Each value is a virtual
    // key the host's VK-to-scancode table (keylayout.h) knows, with the scancode
    // of the same physical key:
    //   VK_OEM_102  0xE2 -> 0x56  extra ISO key beside left Shift
    //   VK_ABNT_C1  0xC1 -> 0x73  JIS Ro / underscore key
    //   VK_ABNT_C2  0xC2 -> 0x7E  JIS keypad comma
    // The JIS Yen key (scancode 0x7D) and the Eisu/Kana keys have no entry in
    // the host table, so they are deliberately not mapped.
    // Note: on some ISO keyboards macOS reports this key and the grave key with
    // their codes swapped; that case is not handled here.
    {kVK_ISO_Section, 0xE2},
    {kVK_JIS_Underscore, 0xC1},
    {kVK_JIS_KeypadComma, 0xC2},

    {kVK_F1, 0x70},
    {kVK_F2, 0x71},
    {kVK_F3, 0x72},
    {kVK_F4, 0x73},
    {kVK_F5, 0x74},
    {kVK_F6, 0x75},
    {kVK_F7, 0x76},
    {kVK_F8, 0x77},
    {kVK_F9, 0x78},
    {kVK_F10, 0x79},
    {kVK_F11, 0x7A},
    {kVK_F12, 0x7B},
    {kVK_F13, 0x7C},
    {kVK_F14, 0x7D},
    {kVK_F15, 0x7E},
    {kVK_F16, 0x7F},
    {kVK_F17, 0x80},
    {kVK_F18, 0x81},
    {kVK_F19, 0x82},
    {kVK_F20, 0x83},
};

static HIDKeyboardPhysicalModifierMask HIDPhysicalModifierMaskForKeyCode(unsigned short keyCode) {
    switch (keyCode) {
        case kVK_Shift:
            return HIDKeyboardPhysicalModifierMaskLeftShift;
        case kVK_RightShift:
            return HIDKeyboardPhysicalModifierMaskRightShift;
        case kVK_Control:
            return HIDKeyboardPhysicalModifierMaskLeftControl;
        case kVK_RightControl:
            return HIDKeyboardPhysicalModifierMaskRightControl;
        case kVK_Option:
            return HIDKeyboardPhysicalModifierMaskLeftOption;
        case kVK_RightOption:
            return HIDKeyboardPhysicalModifierMaskRightOption;
        case kVK_Command:
            return HIDKeyboardPhysicalModifierMaskLeftCommand;
        case kVK_RightCommand:
            return HIDKeyboardPhysicalModifierMaskRightCommand;
        default:
            return 0;
    }
}

static NSEventModifierFlags HIDModifierFlagForKeyCode(unsigned short keyCode) {
    switch (keyCode) {
        case kVK_Shift:
        case kVK_RightShift:
            return NSEventModifierFlagShift;
        case kVK_Control:
        case kVK_RightControl:
            return NSEventModifierFlagControl;
        case kVK_Option:
        case kVK_RightOption:
            return NSEventModifierFlagOption;
        case kVK_Command:
        case kVK_RightCommand:
            return NSEventModifierFlagCommand;
        default:
            return 0;
    }
}

static NSEventModifierFlags HIDDeviceModifierMaskForKeyCode(unsigned short keyCode) {
    switch (keyCode) {
        case kVK_Shift:        return NX_DEVICELSHIFTKEYMASK;
        case kVK_RightShift:   return NX_DEVICERSHIFTKEYMASK;
        case kVK_Control:      return NX_DEVICELCTLKEYMASK;
        case kVK_RightControl: return NX_DEVICERCTLKEYMASK;
        case kVK_Option:       return NX_DEVICELALTKEYMASK;
        case kVK_RightOption:  return NX_DEVICERALTKEYMASK;
        case kVK_Command:      return NX_DEVICELCMDKEYMASK;
        case kVK_RightCommand: return NX_DEVICERCMDKEYMASK;
        default:               return 0;
    }
}

static BOOL HIDEventCarriesDeviceModifierState(NSEventModifierFlags flags) {
    static const NSEventModifierFlags deviceModifiers =
        NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK |
        NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK |
        NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK |
        NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK;
    return (flags & deviceModifiers) != 0;
}

static HIDKeyboardPhysicalModifierMask HIDEffectivePhysicalModifierMaskForEvent(HIDKeyboardPhysicalModifierMask physicalMask,
                                                                                NSEvent *event) {
    if (event == nil) {
        return physicalMask;
    }

    // A flagsChanged event describes one physical modifier transition. The
    // per-key state above is authoritative for that transition. Aggregate
    // device-independent flags are also needed when a deferred Command edge
    // is followed by another modifier edge.
    NSEventModifierFlags modifierFlags = event.modifierFlags;

    if ((modifierFlags & NSEventModifierFlagShift) != 0 &&
        (physicalMask & (HIDKeyboardPhysicalModifierMaskLeftShift | HIDKeyboardPhysicalModifierMaskRightShift)) == 0) {
        physicalMask |= HIDKeyboardPhysicalModifierMaskLeftShift;
    }
    if ((modifierFlags & NSEventModifierFlagControl) != 0 &&
        (physicalMask & (HIDKeyboardPhysicalModifierMaskLeftControl | HIDKeyboardPhysicalModifierMaskRightControl)) == 0) {
        physicalMask |= HIDKeyboardPhysicalModifierMaskLeftControl;
    }
    if ((modifierFlags & NSEventModifierFlagOption) != 0 &&
        (physicalMask & (HIDKeyboardPhysicalModifierMaskLeftOption | HIDKeyboardPhysicalModifierMaskRightOption)) == 0) {
        physicalMask |= HIDKeyboardPhysicalModifierMaskLeftOption;
    }
    if ((modifierFlags & NSEventModifierFlagCommand) != 0 &&
        (physicalMask & (HIDKeyboardPhysicalModifierMaskLeftCommand | HIDKeyboardPhysicalModifierMaskRightCommand)) == 0) {
        physicalMask |= HIDKeyboardPhysicalModifierMaskLeftCommand;
    }

    return physicalMask;
}

static BOOL HIDIsModifierKeyCode(unsigned short keyCode) {
    return HIDPhysicalModifierMaskForKeyCode(keyCode) != 0;
}

static char HIDRemoteModifierFlagsToGenericFlags(NSUInteger remoteMask) {
    return ((remoteMask & (HIDKeyboardRemoteModifierMaskLeftShift | HIDKeyboardRemoteModifierMaskRightShift)) ? MODIFIER_SHIFT : 0) |
           ((remoteMask & (HIDKeyboardRemoteModifierMaskLeftControl | HIDKeyboardRemoteModifierMaskRightControl)) ? MODIFIER_CTRL : 0) |
           ((remoteMask & (HIDKeyboardRemoteModifierMaskLeftAlt | HIDKeyboardRemoteModifierMaskRightAlt)) ? MODIFIER_ALT : 0) |
           ((remoteMask & (HIDKeyboardRemoteModifierMaskLeftMeta | HIDKeyboardRemoteModifierMaskRightMeta)) ? MODIFIER_META : 0);
}

static NSUInteger HIDSyntheticRemoteModifierMaskForKeyCode(HIDSupport *support,
                                                           unsigned short keyCode,
                                                           BOOL preferShortcutTranslationCommandMapping) {
    BOOL swapLeftControlAndWin = [support usesKeyboardLeftControlWinSwapCompatibility];
    BOOL hardMapCommandToControl = [support usesKeyboardCommandToControlCompatibility];
    BOOL shortcutTranslationCommandToControl =
        preferShortcutTranslationCommandMapping && [support usesKeyboardShortcutTranslationCompatibility];
    BOOL swapOptionAndCommand = [support usesKeyboardOptionCommandSwapCompatibility];

    switch (keyCode) {
        case kVK_Shift:
            return HIDKeyboardRemoteModifierMaskLeftShift;
        case kVK_RightShift:
            return HIDKeyboardRemoteModifierMaskRightShift;
        case kVK_Control:
            return swapLeftControlAndWin ? HIDKeyboardRemoteModifierMaskLeftMeta : HIDKeyboardRemoteModifierMaskLeftControl;
        case kVK_RightControl:
            return HIDKeyboardRemoteModifierMaskRightControl;
        case kVK_Option:
            return swapOptionAndCommand ? HIDKeyboardRemoteModifierMaskLeftMeta : HIDKeyboardRemoteModifierMaskLeftAlt;
        case kVK_RightOption:
            return swapOptionAndCommand ? HIDKeyboardRemoteModifierMaskRightMeta : HIDKeyboardRemoteModifierMaskRightAlt;
        case kVK_Command:
            if (swapOptionAndCommand) {
                return HIDKeyboardRemoteModifierMaskLeftAlt;
            }
            return (hardMapCommandToControl || swapLeftControlAndWin || shortcutTranslationCommandToControl)
                ? HIDKeyboardRemoteModifierMaskLeftControl
                : HIDKeyboardRemoteModifierMaskLeftMeta;
        case kVK_RightCommand:
            if (swapOptionAndCommand) {
                return HIDKeyboardRemoteModifierMaskRightAlt;
            }
            return (hardMapCommandToControl || shortcutTranslationCommandToControl)
                ? HIDKeyboardRemoteModifierMaskRightControl
                : HIDKeyboardRemoteModifierMaskRightMeta;
        default:
            return 0;
    }
}

static void HIDDispatchSyntheticRemoteModifierTap(HIDSupport *support,
                                                  NSUInteger remoteModifierMask,
                                                  const char *op) {
    if (remoteModifierMask == 0) {
        return;
    }

    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(support);
    if (!HIDValidateInputContext(inputCtx, op)) {
        return;
    }

    static const HIDKeyboardRemoteModifierMask remoteOrder[] = {
        HIDKeyboardRemoteModifierMaskLeftShift,
        HIDKeyboardRemoteModifierMaskRightShift,
        HIDKeyboardRemoteModifierMaskLeftControl,
        HIDKeyboardRemoteModifierMaskRightControl,
        HIDKeyboardRemoteModifierMaskLeftAlt,
        HIDKeyboardRemoteModifierMaskRightAlt,
        HIDKeyboardRemoteModifierMaskLeftMeta,
        HIDKeyboardRemoteModifierMaskRightMeta,
    };

    char translatedModifiers = HIDRemoteModifierFlagsToGenericFlags(remoteModifierMask);
    HIDDispatchInput(support, inputCtx, ^{
        for (NSUInteger i = 0; i < sizeof(remoteOrder) / sizeof(remoteOrder[0]); i++) {
            HIDKeyboardRemoteModifierMask mask = remoteOrder[i];
            if ((remoteModifierMask & mask) == 0) {
                continue;
            }

            unsigned short modifierKeyCode = HIDRemoteModifierKeyCode(mask);
            if (modifierKeyCode != 0) {
                LiSendKeyboardEventCtx(inputCtx, modifierKeyCode, KEY_ACTION_DOWN, translatedModifiers);
                LiSendKeyboardEventCtx(inputCtx, modifierKeyCode, KEY_ACTION_UP, 0);
            }
        }
    });
}

// A key event is sent as a (virtual key, flags) pair. The pair used for a key-down
// is remembered per Mac key code and reused for the matching key-up, because the
// host tracks key state per (VK, flags).
static inline uint32_t HIDPackKeyPair(short keyCode, uint8_t flags) {
    return ((uint32_t)flags << 16) | (uint32_t)(uint16_t)keyCode;
}

static inline short HIDKeyPairKeyCode(uint32_t pair) {
    return (short)(uint16_t)(pair & 0xFFFF);
}

static inline char HIDKeyPairFlags(uint32_t pair) {
    return (char)((pair >> 16) & 0xFF);
}

// Main-block character keys: the keys whose character can come from a layout
// (letters, digits and the punctuation positions). Keypad, modifier, function,
// navigation and ISO/JIS-only keys are never remapped by typed character.
static BOOL HIDIsTypedMappingCandidateKeyCode(unsigned short keyCode) {
    switch (keyCode) {
        case kVK_ANSI_A: case kVK_ANSI_B: case kVK_ANSI_C: case kVK_ANSI_D: case kVK_ANSI_E:
        case kVK_ANSI_F: case kVK_ANSI_G: case kVK_ANSI_H: case kVK_ANSI_I: case kVK_ANSI_J:
        case kVK_ANSI_K: case kVK_ANSI_L: case kVK_ANSI_M: case kVK_ANSI_N: case kVK_ANSI_O:
        case kVK_ANSI_P: case kVK_ANSI_Q: case kVK_ANSI_R: case kVK_ANSI_S: case kVK_ANSI_T:
        case kVK_ANSI_U: case kVK_ANSI_V: case kVK_ANSI_W: case kVK_ANSI_X: case kVK_ANSI_Y:
        case kVK_ANSI_Z:
        case kVK_ANSI_0: case kVK_ANSI_1: case kVK_ANSI_2: case kVK_ANSI_3: case kVK_ANSI_4:
        case kVK_ANSI_5: case kVK_ANSI_6: case kVK_ANSI_7: case kVK_ANSI_8: case kVK_ANSI_9:
        case kVK_ANSI_Equal: case kVK_ANSI_Minus: case kVK_ANSI_RightBracket:
        case kVK_ANSI_LeftBracket: case kVK_ANSI_Quote: case kVK_ANSI_Semicolon:
        case kVK_ANSI_Backslash: case kVK_ANSI_Comma: case kVK_ANSI_Slash:
        case kVK_ANSI_Period: case kVK_ANSI_Grave:
            return YES;
        default:
            return NO;
    }
}

// The Windows virtual key for a character, if it is A-Z or 0-9 (VK == ASCII code).
static short HIDVirtualKeyForTypedCharacter(UniChar character) {
    if (character >= 'a' && character <= 'z') {
        return (short)(character - 'a' + 'A');
    }
    if ((character >= 'A' && character <= 'Z') || (character >= '0' && character <= '9')) {
        return (short)character;
    }
    return 0;
}

@implementation HIDInputDiagnosticsSnapshot
@end

@implementation HIDPadSlot
@end

@implementation HIDSupport {
    // Mac key code -> packed (VK, flags) of the key-down that is still held.
    // Guarded by _pressedKeyPairsLock; written from key events, drained by
    // releaseAllModifierKeys.
    NSMutableDictionary<NSNumber *, NSNumber *> *_pressedKeyPairs;
    NSLock *_pressedKeyPairsLock;
    // The CoreHID free-mouse virtual cursor; guarded by freeMouseVirtualCursorLock.
    MLFreeMouseVirtualCursor _freeMouseVirtualCursor;
    MLCoreHIDSilence _coreHIDSilence;
    MLLivePointerMap _freeMouseLivePointerMap;
    // Typed-character cache. Main thread only (Text Input Services is not
    // thread safe); key events arrive on the main thread.
    NSMutableDictionary<NSNumber *, NSNumber *> *_typedVirtualKeyCache;
    NSString *_typedLayoutID;
    CFAbsoluteTime _typedLayoutCheckTime;
    NSInteger _loggedKeyMappingMode;
    NSString *_loggedKeyMappingLayoutID;
    // The user's stick settings as the GameController path applies them (left, right), re-read once a second.
    xbox_stick_shaping _xboxShaping[2];
    CFAbsoluteTime _xboxShapingReadAt;
}

@synthesize shouldSendInputEvents = _shouldSendInputEvents;
- (BOOL)shouldSendInputEvents {
    return __atomic_load_n(&_shouldSendInputEvents, __ATOMIC_ACQUIRE);
}
- (void)setShouldSendInputEvents:(BOOL)enabled {
    BOOL wasEnabled = __atomic_load_n(&_shouldSendInputEvents, __ATOMIC_ACQUIRE);
    if (wasEnabled && !enabled) {
        void (^suspendHandler)(void) = self.touchSuspendHandler;
        if (suspendHandler != nil) dispatch_async(dispatch_get_main_queue(), suspendHandler);
        [self.precisionTouchpad reset];
        [self releaseAllPressedMouseButtons];
        [self releaseAllModifierKeys];
        if (self.controllerDriver == 0 && ds5_hid_may_send(self.hidGamepadReportSeen)) {
            PML_INPUT_STREAM_CONTEXT input = HIDInputContext(self);
            if (HIDValidateInputContext(input, "pause-controller-input")) {
                // Every pad that has spoken gets its own neutral state.
                for (HIDPadSlot *slot in [self.padSlots copy]) {
                    if (!slot.reportSeen || slot.player < 0 || !slot.announced) continue;
                    const int player = slot.player;
                    const unsigned mask = [self hidActiveMaskFor:slot];
                    [self traceHIDControllerSend:"pause-neutral" player:player mask:(int)mask];
                    HIDDispatchInput(self, input, ^{
                        LiSendMultiControllerEventCtx(input, player, mask, 0, 0, 0, 0, 0, 0, 0);
                    });
                }
            }
        }
        [self rumbleLowFreqMotor:0 highFreqMotor:0];
        for (HIDPadSlot *slot in self.padSlots) {
            if (slot.steamRumbleTimer) [self rumbleForPlayer:slot.player low:0 high:0];
        }
        ControllerMenuGesture gesture = self.controller.menuGesture;
        ControllerMenuGestureInterrupt(&gesture, self.gamepadMenuPressed);
        self.controller.menuGesture = gesture;
    }
    __atomic_store_n(&_shouldSendInputEvents, enabled, __ATOMIC_RELEASE);
    if (!wasEnabled && enabled && self.controllerDriver == 0) [self sendControllerEvent];
}

- (void)setInputContext:(void *)inputContext {
    _inputContext = inputContext;
    [self syncScrollTraceDiagnosticsPreferenceToInputContext];
}

- (void)refreshInputDiagnosticsPreference {
    self.inputDiagnosticsEnabled = [SettingsClass inputDiagnosticsEnabled];
    [self syncScrollTraceDiagnosticsPreferenceToInputContext];
}

- (void)resetInputDiagnostics {
    [self refreshInputDiagnosticsPreference];

    @synchronized (self.inputDiagnosticsLock) {
        self.inputDiagnosticsDetailedLogSequence = 0;
        self.inputDiagnosticsRemainingDetailedLogs = self.inputDiagnosticsEnabled ? 24 : 0;
        self.inputDiagnosticsRemainingScrollDetailedLogs = self.inputDiagnosticsEnabled ? 256 : 0;
        self.scrollTraceSequence = 0;
        self.activeScrollTraceId = 0;
        self.activeScrollTraceStartedMs = 0;
        self.activeScrollTraceLastEventMs = 0;
        self.activeScrollTraceLockedToPrecise = NO;
        self.activeScrollTraceSource = nil;
        self.inputDiagnosticsMouseMoveEvents = 0;
        self.inputDiagnosticsNonZeroRelativeEvents = 0;
        self.inputDiagnosticsRelativeDispatches = 0;
        self.inputDiagnosticsAbsoluteDispatches = 0;
        self.inputDiagnosticsAbsoluteDuplicateSkips = 0;
        self.inputDiagnosticsCoreHIDRawEvents = 0;
        self.inputDiagnosticsCoreHIDDispatches = 0;
        self.inputDiagnosticsSuppressedRelativeEvents = 0;
        self.inputDiagnosticsRawRelativeDeltaX = 0;
        self.inputDiagnosticsRawRelativeDeltaY = 0;
        self.inputDiagnosticsSentRelativeDeltaX = 0;
        self.inputDiagnosticsSentRelativeDeltaY = 0;
        self.inputDiagnosticsFreeMouseLiveReconciles = 0;
        self.inputDiagnosticsFreeMouseLiveCorrections = 0;
        self.inputDiagnosticsFreeMouseLiveMaxDrift = 0;
        self.inputDiagnosticsFreeMouseLiveMapMaxError = 0;
    }
}

- (HIDInputDiagnosticsSnapshot *)consumeInputDiagnosticsSnapshot {
    HIDInputDiagnosticsSnapshot *snapshot = [[HIDInputDiagnosticsSnapshot alloc] init];

    @synchronized (self.inputDiagnosticsLock) {
        snapshot.mouseMoveEvents = self.inputDiagnosticsMouseMoveEvents;
        snapshot.nonZeroRelativeEvents = self.inputDiagnosticsNonZeroRelativeEvents;
        snapshot.relativeDispatches = self.inputDiagnosticsRelativeDispatches;
        snapshot.absoluteDispatches = self.inputDiagnosticsAbsoluteDispatches;
        snapshot.absoluteDuplicateSkips = self.inputDiagnosticsAbsoluteDuplicateSkips;
        snapshot.coreHIDRawEvents = self.inputDiagnosticsCoreHIDRawEvents;
        snapshot.coreHIDDispatches = self.inputDiagnosticsCoreHIDDispatches;
        snapshot.suppressedRelativeEvents = self.inputDiagnosticsSuppressedRelativeEvents;
        snapshot.rawRelativeDeltaX = self.inputDiagnosticsRawRelativeDeltaX;
        snapshot.rawRelativeDeltaY = self.inputDiagnosticsRawRelativeDeltaY;
        snapshot.sentRelativeDeltaX = self.inputDiagnosticsSentRelativeDeltaX;
        snapshot.sentRelativeDeltaY = self.inputDiagnosticsSentRelativeDeltaY;
        snapshot.freeMouseLiveReconciles = self.inputDiagnosticsFreeMouseLiveReconciles;
        snapshot.freeMouseLiveCorrections = self.inputDiagnosticsFreeMouseLiveCorrections;
        snapshot.freeMouseLiveMaxDrift = self.inputDiagnosticsFreeMouseLiveMaxDrift;
        snapshot.freeMouseLiveMapMaxError = self.inputDiagnosticsFreeMouseLiveMapMaxError;

        self.inputDiagnosticsMouseMoveEvents = 0;
        self.inputDiagnosticsNonZeroRelativeEvents = 0;
        self.inputDiagnosticsRelativeDispatches = 0;
        self.inputDiagnosticsAbsoluteDispatches = 0;
        self.inputDiagnosticsAbsoluteDuplicateSkips = 0;
        self.inputDiagnosticsCoreHIDRawEvents = 0;
        self.inputDiagnosticsCoreHIDDispatches = 0;
        self.inputDiagnosticsSuppressedRelativeEvents = 0;
        self.inputDiagnosticsRawRelativeDeltaX = 0;
        self.inputDiagnosticsRawRelativeDeltaY = 0;
        self.inputDiagnosticsSentRelativeDeltaX = 0;
        self.inputDiagnosticsSentRelativeDeltaY = 0;
        self.inputDiagnosticsFreeMouseLiveReconciles = 0;
        self.inputDiagnosticsFreeMouseLiveCorrections = 0;
        self.inputDiagnosticsFreeMouseLiveMaxDrift = 0;
        self.inputDiagnosticsFreeMouseLiveMapMaxError = 0;
    }

    return snapshot;
}

- (BOOL)reserveDetailedInputDiagnosticsLogSequence:(NSUInteger *)sequence {
    BOOL shouldLog = NO;

    @synchronized (self.inputDiagnosticsLock) {
        if (!self.inputDiagnosticsEnabled || self.inputDiagnosticsRemainingDetailedLogs == 0) {
            return NO;
        }

        self.inputDiagnosticsDetailedLogSequence += 1;
        self.inputDiagnosticsRemainingDetailedLogs -= 1;
        shouldLog = YES;
        if (sequence != NULL) {
            *sequence = self.inputDiagnosticsDetailedLogSequence;
        }
    }

    return shouldLog;
}

- (void)syncScrollTraceDiagnosticsPreferenceToInputContext {
    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    LiSetScrollTraceDiagnosticsEnabledCtx(inputCtx, self.inputDiagnosticsEnabled ? true : false);
}

- (uint64_t)prepareScrollTraceFromSource:(NSString *)source
                               rawDeltaX:(CGFloat)rawDeltaX
                               rawDeltaY:(CGFloat)rawDeltaY
                                   phase:(NSEventPhase)phase
                           momentumPhase:(NSEventPhase)momentumPhase
                        hasPreciseDeltas:(BOOL)hasPreciseDeltas {
    [self syncScrollTraceDiagnosticsPreferenceToInputContext];
    if (!self.inputDiagnosticsEnabled) {
        return 0;
    }

    uint64_t nowMs = LiGetMillis();
    __block BOOL startsNewTrace = NO;
    __block uint64_t traceId = 0;

    @synchronized (self.inputDiagnosticsLock) {
        BOOL idleExpired = self.activeScrollTraceLastEventMs == 0 ||
                           nowMs < self.activeScrollTraceLastEventMs ||
                           nowMs - self.activeScrollTraceLastEventMs > 180;
        BOOL explicitBegin = phase == NSEventPhaseBegan || momentumPhase == NSEventPhaseBegan;
        BOOL sourceChanged = (self.activeScrollTraceSource == nil && source != nil) ||
                             (self.activeScrollTraceSource != nil && source == nil) ||
                             (self.activeScrollTraceSource != nil && source != nil &&
                              ![self.activeScrollTraceSource isEqualToString:source]);
        if (self.activeScrollTraceId == 0 || explicitBegin || idleExpired || sourceChanged) {
            self.scrollTraceSequence += 1;
            if (self.scrollTraceSequence == 0) {
                self.scrollTraceSequence = 1;
            }
            self.activeScrollTraceId = self.scrollTraceSequence;
            self.activeScrollTraceStartedMs = nowMs;
            self.activeScrollTraceLockedToPrecise = NO;
            self.activeScrollTraceSource = [source copy];
            startsNewTrace = YES;
        } else if (source != nil) {
            self.activeScrollTraceSource = [source copy];
        }

        self.activeScrollTraceLastEventMs = nowMs;
        traceId = self.activeScrollTraceId;
    }

    if (startsNewTrace) {
        PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
        LiStartScrollTraceCtx(inputCtx, traceId, nowMs);
        Log(LOG_D, @"[inputdiag] scroll-trace start trace=%llu source=%@ raw=(%.3f,%.3f) phase=%lu momentum=%lu precise=%d",
            (unsigned long long)traceId,
            source ?: @"unknown",
            rawDeltaX,
            rawDeltaY,
            (unsigned long)phase,
            (unsigned long)momentumPhase,
            hasPreciseDeltas ? 1 : 0);
    }

    return traceId;
}

- (void)recordRelativeInputDiagnosticsFrom:(NSString *)source
                                 rawDeltaX:(CGFloat)rawDeltaX
                                 rawDeltaY:(CGFloat)rawDeltaY
                                sentDeltaX:(short)sentDeltaX
                                sentDeltaY:(short)sentDeltaY
                                suppressed:(BOOL)suppressed {
    if (!self.inputDiagnosticsEnabled) {
        return;
    }

    BOOL rawNonZero = (rawDeltaX != 0.0 || rawDeltaY != 0.0);
    NSUInteger sequence = 0;

    @synchronized (self.inputDiagnosticsLock) {
        self.inputDiagnosticsMouseMoveEvents += 1;
        if (rawNonZero) {
            self.inputDiagnosticsNonZeroRelativeEvents += 1;
            self.inputDiagnosticsRawRelativeDeltaX += (NSInteger)llround(rawDeltaX);
            self.inputDiagnosticsRawRelativeDeltaY += (NSInteger)llround(rawDeltaY);
        }
        if (suppressed) {
            self.inputDiagnosticsSuppressedRelativeEvents += 1;
        } else if (sentDeltaX != 0 || sentDeltaY != 0) {
            self.inputDiagnosticsRelativeDispatches += 1;
            self.inputDiagnosticsSentRelativeDeltaX += sentDeltaX;
            self.inputDiagnosticsSentRelativeDeltaY += sentDeltaY;
        }
    }

    if ([self reserveDetailedInputDiagnosticsLogSequence:&sequence]) {
        Log(LOG_D, @"[inputdiag] #%lu %@ relative raw=(%.3f,%.3f) sent=(%d,%d) suppressed=%d ctx=%p",
            (unsigned long)sequence,
            source ?: @"unknown",
            rawDeltaX,
            rawDeltaY,
            sentDeltaX,
            sentDeltaY,
            suppressed ? 1 : 0,
            self.inputContext);
    }
}

- (void)recordAbsoluteInputDiagnosticsFrom:(NSString *)source
                                         x:(short)x
                                         y:(short)y
                                     width:(short)width
                                    height:(short)height {
    NSUInteger sequence = 0;
    BOOL diagnosticsEnabled = self.inputDiagnosticsEnabled;
    @synchronized (self.inputDiagnosticsLock) {
        self.lastAbsolutePointerHostX = x;
        self.lastAbsolutePointerHostY = y;
        self.lastAbsolutePointerReferenceWidth = width;
        self.lastAbsolutePointerReferenceHeight = height;
        self.lastAbsolutePointerAtMs = LiGetMillis();
        self.lastAbsolutePointerSource = [source copy];
        if (diagnosticsEnabled) {
            self.inputDiagnosticsMouseMoveEvents += 1;
            self.inputDiagnosticsAbsoluteDispatches += 1;
        }
    }

    if (diagnosticsEnabled && [self reserveDetailedInputDiagnosticsLogSequence:&sequence]) {
        Log(LOG_D, @"[inputdiag] #%lu %@ absolute pos=(%d,%d) ref=%dx%d ctx=%p",
            (unsigned long)sequence,
            source ?: @"unknown",
            x,
            y,
            width,
            height,
            self.inputContext);
    }
}

- (BOOL)getLastAbsolutePointerHostX:(short *)hostX
                              hostY:(short *)hostY
                     referenceWidth:(short *)referenceWidth
                    referenceHeight:(short *)referenceHeight
                              ageMs:(uint64_t *)ageMs
                             source:(NSString * __autoreleasing *)source {
    @synchronized (self.inputDiagnosticsLock) {
        if (self.lastAbsolutePointerAtMs == 0) {
            return NO;
        }

        if (hostX != NULL) {
            *hostX = self.lastAbsolutePointerHostX;
        }
        if (hostY != NULL) {
            *hostY = self.lastAbsolutePointerHostY;
        }
        if (referenceWidth != NULL) {
            *referenceWidth = self.lastAbsolutePointerReferenceWidth;
        }
        if (referenceHeight != NULL) {
            *referenceHeight = self.lastAbsolutePointerReferenceHeight;
        }
        if (ageMs != NULL) {
            uint64_t nowMs = LiGetMillis();
            *ageMs = nowMs >= self.lastAbsolutePointerAtMs ? (nowMs - self.lastAbsolutePointerAtMs) : 0;
        }
        if (source != NULL) {
            *source = [self.lastAbsolutePointerSource copy];
        }
        return YES;
    }
}

- (void)recordMouseButtonDiagnosticsAction:(NSString *)action
                                    button:(int)button
                                      mask:(uint32_t)mask
                                 synthetic:(BOOL)synthetic {
    if (!self.inputDiagnosticsEnabled) {
        return;
    }

    NSUInteger sequence = 0;
    if ([self reserveDetailedInputDiagnosticsLogSequence:&sequence]) {
        Log(LOG_D, @"[inputdiag] #%lu mouse-button action=%@ button=%d mask=0x%02X synthetic=%d ctx=%p",
            (unsigned long)sequence,
            action ?: @"unknown",
            button,
            (unsigned int)mask,
            synthetic ? 1 : 0,
            self.inputContext);
    }
}

- (void)recordScrollInputDiagnosticsMode:(NSString *)mode
                                 traceId:(uint64_t)traceId
                               rawDeltaX:(CGFloat)rawDeltaX
                               rawDeltaY:(CGFloat)rawDeltaY
                            rawWheelDeltaX:(NSInteger)rawWheelDeltaX
                            rawWheelDeltaY:(NSInteger)rawWheelDeltaY
                        normalizedDeltaX:(CGFloat)normalizedDeltaX
                        normalizedDeltaY:(CGFloat)normalizedDeltaY
                              continuous:(BOOL)continuous
                        hasPreciseDeltas:(BOOL)hasPreciseDeltas
                             lineDeltaX:(NSInteger)lineDeltaX
                             lineDeltaY:(NSInteger)lineDeltaY
                            pointDeltaX:(NSInteger)pointDeltaX
                            pointDeltaY:(NSInteger)pointDeltaY
                          fixedDeltaXRaw:(NSInteger)fixedDeltaXRaw
                          fixedDeltaYRaw:(NSInteger)fixedDeltaYRaw
                                   phase:(NSEventPhase)phase
                           momentumPhase:(NSEventPhase)momentumPhase
                              dispatchedX:(short)dispatchedX
                              dispatchedY:(short)dispatchedY {
    if (!self.inputDiagnosticsEnabled) {
        return;
    }

    uint64_t nowMs = LiGetMillis();
    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);

    NSUInteger sequence = 0;
    BOOL shouldLog = NO;
    @synchronized (self.inputDiagnosticsLock) {
        if (self.inputDiagnosticsRemainingScrollDetailedLogs > 0) {
            self.inputDiagnosticsDetailedLogSequence += 1;
            self.inputDiagnosticsRemainingScrollDetailedLogs -= 1;
            sequence = self.inputDiagnosticsDetailedLogSequence;
            shouldLog = YES;
        }
    }

    if (shouldLog) {
        uint64_t traceStartMs = LiGetScrollTraceStartMsCtx(inputCtx);
        uint64_t traceAgeMs = traceStartMs != 0 && nowMs >= traceStartMs ? nowMs - traceStartMs : 0;
        Log(LOG_D, @"[inputdiag] #%lu scroll trace=%llu ageMs=%llu mode=%@ raw=(%.3f,%.3f) rawWheel=(%ld,%ld) normalized=(%.3f,%.3f) dispatched=(%d,%d) continuous=%d precise=%d line=(%ld,%ld) point=(%ld,%ld) fixedRaw=(%ld,%ld) phase=%lu momentum=%lu ctx=%p",
            (unsigned long)sequence,
            (unsigned long long)traceId,
            (unsigned long long)traceAgeMs,
            mode ?: @"unknown",
            rawDeltaX,
            rawDeltaY,
            (long)rawWheelDeltaX,
            (long)rawWheelDeltaY,
            normalizedDeltaX,
            normalizedDeltaY,
            dispatchedX,
            dispatchedY,
            continuous ? 1 : 0,
            hasPreciseDeltas ? 1 : 0,
            (long)lineDeltaX,
            (long)lineDeltaY,
            (long)pointDeltaX,
            (long)pointDeltaY,
            (long)fixedDeltaXRaw,
            (long)fixedDeltaYRaw,
            (unsigned long)phase,
            (unsigned long)momentumPhase,
            self.inputContext);
    }
}

- (instancetype)init:(TemporaryHost *)host {
    self = [super init];
    if (self) {
        self.host = host;
        self.inputQueue = dispatch_queue_create("com.moonlight.input", DISPATCH_QUEUE_SERIAL);
        _pressedKeyPairs = [NSMutableDictionary dictionary];
        _pressedKeyPairsLock = [[NSLock alloc] init];
        _typedVirtualKeyCache = [NSMutableDictionary dictionary];
        _loggedKeyMappingMode = -1;
        [self setUpPrecisionTouchpad];
        self.freeMouseVirtualCursorLock = [[NSObject alloc] init];
        MLFreeMouseVirtualCursorReset(&_freeMouseVirtualCursor);
        MLCoreHIDSilenceReset(&_coreHIDSilence);
        self.inputDiagnosticsLock = [[NSObject alloc] init];
        self.pressedMouseButtonsMask = 0;
        [self resetInputDiagnostics];
        
        [self setupHidManager];
        
        self.ticks = [[Ticks alloc] init];
        self.switchUsingBluetooth = YES;
        
        self.previousLowFreqMotor = 0xFF;
        self.previousHighFreqMotor = 0xFF;

        [self rumbleSync];

        self.controller = [[Controller alloc] init];
        self.padSlots = [NSMutableArray array];
        self.controllerDriverOverride = -1;
        [self refreshGamepadMouseModeConfiguration];
        
        for (GCMouse *mouse in GCMouse.mice) {
            [self registerMouseCallbacks:mouse];
        }
        
        self.mouseConnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCMouseDidConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
            [self registerMouseCallbacks:note.object];
        }];
        self.mouseDisconnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCMouseDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
            [self unregisterMouseCallbacks:note.object];
        }];
        
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        for (size_t i = 0; i < sizeof(keys) / sizeof(struct KeyMapping); i++) {
            struct KeyMapping m = keys[i];
            [d setObject:@(m.windows) forKey:@(m.mac)];
        }
        _mappings = [NSDictionary dictionaryWithDictionary:d];

        // The typed-character cache is per keyboard layout; drop it when the
        // layout changes. keyDown also re-checks the layout id (throttled).
        [[NSDistributedNotificationCenter defaultCenter]
            addObserver:self
               selector:@selector(keyboardInputSourceDidChange:)
                   name:(__bridge NSString *)kTISNotifySelectedKeyboardInputSourceChanged
                 object:nil
     suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
        [self logKeyMappingStateForMode:[self usesTypedKeyMapping] ? 1 : 0];

        [self initializeDisplayLink];
        [self setupCoreHIDMouseDriverIfNeeded];
    }
    return self;
}

- (void)dealloc {
    [[NSDistributedNotificationCenter defaultCenter] removeObserver:self];
    [self.authoredRumbleTimer invalidate];
    [self.gamepadMenuTimer invalidate];
    [self tearDownCoreHIDMouseDriver];
    NSLog(@"HIDSupport dealloc");
}


- (uint64_t)evaluateControllerShortcuts {
    if (self.controllerShortcutHandler == nil) return 0;
    uint32_t physical = self.controllerShortcutPhysicalButtons |
        (self.controller.lastLeftTrigger >= 30 ? CONTROLLER_SHORTCUT_LEFT_TRIGGER_MARKER : 0) |
        (self.controller.lastRightTrigger >= 30 ? CONTROLLER_SHORTCUT_RIGHT_TRIGGER_MARKER : 0);
    return self.controllerShortcutHandler(
        (unsigned short)(CONTROLLER_SHORTCUT_HID_PLAYER_BASE + self.controller.playerIndex),
        ControllerShortcutNeutralMask(physical));
}

// Every controller packet the HID driver sends is traced: the first few of a stream in full, then one
// line a second, so a packet that creates a pad on the host can be found in the log.
- (void)traceHIDControllerSend:(const char *)kind player:(int)player mask:(int)mask {
    static _Atomic unsigned long sCount;
    static _Atomic CFAbsoluteTime sLast;
    const unsigned long count = atomic_fetch_add(&sCount, 1) + 1;
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (count <= 4 || now - atomic_load(&sLast) >= 1.0) {
        atomic_store(&sLast, now);
        NSLog(@"[controller-send] hid %s player=%d mask=0x%x pads=%ld seen=%d (packet %lu)", kind, player, mask,
              (long)self.hidGamepadDeviceCount, self.hidGamepadReportSeen ? 1 : 0, count);
    }
}

// The first parsed value or report of a real pad opens the send gate. GameController may already hold that pad through
// the fallback (it took the pad because the HID side was silent): it lets go first, so one pad never sends on both paths.
// The gate is per pad: another pad's first value does not make a pad that has said nothing send.
- (void)markHIDGamepadReportSeen {
    if (!self.hidGamepadReportSeen) {
        void (^handler)(void) = self.hidTakesPadHandler;
        if (handler != nil) handler();
        self.hidGamepadReportSeen = YES;
    }
    // The pad takes its number now, after a GameController pad it replaces has let go of its own, so the shortcuts that
    // follow its very first value already speak for this pad and no other.
    HIDPadSlot *pad = self.currentPad;
    if (pad != nil) {
        pad.reportSeen = YES;
        // Only when HID carries the pad: a number held under the GameController driver would be taken from the pads that send.
        if (self.controllerDriver == 0) (void)[self assignPlayerForPad:pad];
    }
}

// ---- One slot per physical HID pad -------------------------------------------------------------------------------
// A pad the HID driver knows how to read gets a slot on its first callback. The slot holds the pad's own Controller
// (buttons, sticks, triggers), its player number (taken from the set GameController's pads use) and whether the host has
// heard of it. The parsers still write to self.controller: runWithPadSlot: points it at the slot's controller for the
// length of one callback. All of it runs on the main thread, where the manager's callbacks run.

static int HIDPadFamilyOfDevice(IOHIDDeviceRef device) {
    if (isXbox(device) || isKingKong(device)) return PAD_FAMILY_XBOX;
    if (isPS4(device)) return PAD_FAMILY_PLAYSTATION;
    if (isNintendo(device)) return PAD_FAMILY_NINTENDO;
    if (isSteamController(device)) return PAD_FAMILY_STEAM;
    return PAD_FAMILY_UNKNOWN;  // a DualSense or anything else: GameController carries it, the HID driver says nothing
}

- (HIDPadSlot *)padSlotForDevice:(IOHIDDeviceRef)device {
    for (HIDPadSlot *slot in self.padSlots) {
        if (slot.device == (uintptr_t)device) return slot;
    }
    const int family = HIDPadFamilyOfDevice(device);
    if (family == PAD_FAMILY_UNKNOWN) return nil;
    HIDPadSlot *slot = [[HIDPadSlot alloc] init];
    slot.device = (uintptr_t)device;
    slot.family = family;
    slot.player = -1;
    slot.controller = [[Controller alloc] init];
    CFTypeRef serial = IOHIDDeviceGetProperty(device, CFSTR(kIOHIDSerialNumberKey));
    slot.memoryKey = [NSString stringWithFormat:@"hid:%04x:%04x:%@", usbIdFromDevice(device, @kIOHIDVendorIDKey),
                      usbIdFromDevice(device, @kIOHIDProductIDKey),
                      (serial != NULL && CFGetTypeID(serial) == CFStringGetTypeID()) ? (__bridge NSString *)serial : @""];
    [self.padSlots addObject:slot];
    Log(LOG_I, @"[controller-hid] pad slot created: %@ family=%d (%lu HID pad(s))", slot.memoryKey, family, (unsigned long)self.padSlots.count);
    return slot;
}

- (HIDPadSlot *)takePadSlotForDevice:(IOHIDDeviceRef)device {
    for (NSUInteger i = 0; i < self.padSlots.count; i++) {
        HIDPadSlot *slot = self.padSlots[i];
        if (slot.device != (uintptr_t)device) continue;
        [self.padSlots removeObjectAtIndex:i];  // not inside a fast enumeration of the array
        return slot;
    }
    return nil;
}

// A pad that is gone: it frees its number, and the host drops its virtual pad.
- (void)retirePadSlot:(HIDPadSlot *)gone {
    if (gone.steamRumbleTimer) dispatch_source_cancel(gone.steamRumbleTimer);
    gone.steamRumbleTimer = nil;
    if (self.mouseOwner == gone.controller) {
        self.mouseOwner = nil;
        [self setGamepadMouseModeActive:NO];
    }
    if (gone.player >= 0) {
        const int player = gone.player;
        gone.player = -1;
        if (self.hidPadReleaseHandler != nil) self.hidPadReleaseHandler(player);
        if (self.controllerDriver == 0 && gone.announced) {
            PML_INPUT_STREAM_CONTEXT input = HIDInputContext(self);
            if (HIDValidateInputContext(input, "hid-pad-removed")) {
                const unsigned mask = [self hidActiveMaskFor:nil];
                [self traceHIDControllerSend:"removal" player:player mask:(int)mask];
                HIDDispatchInput(self, input, ^{
                    LiSendMultiControllerEventCtx(input, player, mask, 0, 0, 0, 0, 0, 0, 0);
                });
            }
        }
    }
    BOOL anySpeaking = NO;
    for (HIDPadSlot *slot in self.padSlots) anySpeaking = anySpeaking || (slot != gone && slot.reportSeen);
    if (!anySpeaking) self.hidGamepadReportSeen = NO;
}

// Runs a callback's body as the pad of `slot`. Gamepad-mouse mode and the Menu long press belong to the stream, not to a
// pad: they are copied in from the base controller and back out.
- (void)runWithPadSlot:(HIDPadSlot *)slot body:(void (^)(void))body {
    if (slot == nil || self.currentPad != nil) {
        body();
        return;
    }
    Controller *base = self.controller;
    Controller *pad = slot.controller;
    const uint32_t savedPhysical = self.controllerShortcutPhysicalButtons;
    pad.isMouseMode = base.isMouseMode;
    pad.lastMouseModeButtonFlags = base.lastMouseModeButtonFlags;
    pad.menuGesture = base.menuGesture;
    self.controllerShortcutPhysicalButtons = slot.physicalButtons;
    self.controller = pad;
    self.currentPad = slot;
    body();
    self.currentPad = nil;
    self.controller = base;
    slot.physicalButtons = self.controllerShortcutPhysicalButtons;
    self.controllerShortcutPhysicalButtons = savedPhysical;
    base.isMouseMode = pad.isMouseMode;
    base.lastMouseModeButtonFlags = pad.lastMouseModeButtonFlags;
    base.menuGesture = pad.menuGesture;
    if (self.mouseOwner == pad) self.mouseStick = NSMakePoint(pad.lastRightStickX, pad.lastRightStickY);
}

// The pad's player number, taken on its first send. NO when none is free.
- (BOOL)assignPlayerForPad:(HIDPadSlot *)pad {
    if (pad.player >= 0) return YES;
    const int number = self.hidPadReserveHandler != nil ? self.hidPadReserveHandler(pad.memoryKey) : (int)[self.padSlots indexOfObject:pad];
    if (number < 0 || number >= DS5_PAD_MAX) {
        static _Atomic CFAbsoluteTime sLastWarn;
        const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - atomic_load(&sLastWarn) >= 5.0) {
            atomic_store(&sLastWarn, now);
            Log(LOG_W, @"[controller-hid] no free player number for HID pad %@: all four are in use", pad.memoryKey);
        }
        return NO;
    }
    pad.player = number;
    pad.controller.playerIndex = number;
    return YES;
}

// The active mask for a packet about `slot`: every number in use, and the pad's own.
- (unsigned)hidActiveMaskFor:(HIDPadSlot *)slot {
    unsigned mask = 0;
    if (self.hidActiveMaskProvider != nil) {
        mask = self.hidActiveMaskProvider();
    } else {
        for (HIDPadSlot *other in self.padSlots) {
            if (other.player >= 0) mask |= 1u << other.player;
        }
    }
    if (slot != nil && slot.player >= 0) mask |= 1u << slot.player;
    return ds5_pad_active_mask(mask);
}

// Stick settings as the GameController path applies them, so one pad behaves the same on either path.
- (xbox_stick_shaping)xboxStickShapingForRightStick:(BOOL)right {
    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_xboxShapingReadAt == 0 || now - _xboxShapingReadAt >= 1.0) {
        _xboxShapingReadAt = now;
        const double deadzone = [SettingsClass controllerDeadzoneFor:self.host.uuid];
        NSDictionary<NSString *, NSNumber *> *calibration = [SettingsClass controllerCalibrationFor:self.host.uuid];
        for (int i = 0; i < 2; i++) {
            NSString *prefix = i == 0 ? @"left" : @"right";
            _xboxShaping[i].deadzone = (float)MIN(0.30, MAX(0.0, deadzone));
            _xboxShaping[i].centre_x = calibration[[prefix stringByAppendingString:@"CenterX"]].floatValue;
            _xboxShaping[i].centre_y = calibration[[prefix stringByAppendingString:@"CenterY"]].floatValue;
            _xboxShaping[i].gain = calibration[[prefix stringByAppendingString:@"Gain"]].floatValue;
        }
    }
    return _xboxShaping[right ? 1 : 0];
}

- (void)sendControllerEvent {
    if (self.currentPad == nil) {
        // Not inside a pad's callback (a setting changed, input resumed): say it for every pad that has spoken.
        for (HIDPadSlot *slot in [self.padSlots copy]) {
            if (!slot.reportSeen) continue;
            [self runWithPadSlot:slot body:^{ [self sendControllerEvent]; }];
        }
        return;
    }
    HIDPadSlot *pad = self.currentPad;
    // No parsed report from this pad yet (or the pad is gone): nothing to say. A packet here would
    // create a virtual pad on the host for a Mac that has none.
    if (!ds5_hid_may_send(pad.reportSeen)) return;
    if (![self assignPlayerForPad:pad]) return;
    uint64_t routing = [self evaluateControllerShortcuts];
    if (self.shouldSendInputEvents) {
        // Capture state
        int playerIndex = pad.player;
        int lastButtonFlags = self.controller.lastButtonFlags;
        uint32_t consumed = ControllerShortcutProtocolMask(ControllerShortcutRouteConsumed(routing));
        uint32_t replayed = ControllerShortcutProtocolMask(ControllerShortcutRouteReplay(routing));
        lastButtonFlags &= ~consumed;
        lastButtonFlags |= replayed & ~(CONTROLLER_SHORTCUT_LEFT_TRIGGER_MARKER | CONTROLLER_SHORTCUT_RIGHT_TRIGGER_MARKER);
        if (ControllerShortcutRouteTouchpad(routing)) lastButtonFlags |= TOUCHPAD_FLAG;
        
        // Guide Button Emulation (Start + Select)
        // If both Start and Select are pressed, convert to Guide
        if ((lastButtonFlags & (PLAY_FLAG | BACK_FLAG)) == (PLAY_FLAG | BACK_FLAG)) {
            lastButtonFlags &= ~(PLAY_FLAG | BACK_FLAG);
            lastButtonFlags |= SPECIAL_FLAG;
        }
        
        unsigned char lastLeftTrigger = self.controller.lastLeftTrigger;
        unsigned char lastRightTrigger = self.controller.lastRightTrigger;
        if (consumed & CONTROLLER_SHORTCUT_LEFT_TRIGGER_MARKER) lastLeftTrigger = 0;
        if (consumed & CONTROLLER_SHORTCUT_RIGHT_TRIGGER_MARKER) lastRightTrigger = 0;
        if (replayed & CONTROLLER_SHORTCUT_LEFT_TRIGGER_MARKER) lastLeftTrigger = 0xFF;
        if (replayed & CONTROLLER_SHORTCUT_RIGHT_TRIGGER_MARKER) lastRightTrigger = 0xFF;
        short lastLeftStickX = self.controller.lastLeftStickX;
        short lastLeftStickY = self.controller.lastLeftStickY;
        short lastRightStickX = self.controller.lastRightStickX;
        short lastRightStickY = self.controller.lastRightStickY;
        
        if (self.controller.isMouseMode) {
            return;
        }

        PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
        if (!inputCtx) {
            return;
        }
        const unsigned activeMask = [self hidActiveMaskFor:pad];
        if (!pad.announced) {
            // The host builds this pad's virtual pad from what it is told here: its real make, never the session's
            // declared type (an Xbox pad is not a PlayStation pad because a DualSense is also connected).
            unsigned wireType = pad_wire_type((pad_family)pad.family, PAD_WIRE_UNKNOWN);
            uint32_t supportedButtons = A_FLAG | B_FLAG | X_FLAG | Y_FLAG | UP_FLAG | DOWN_FLAG | LEFT_FLAG | RIGHT_FLAG |
                                              LB_FLAG | RB_FLAG | PLAY_FLAG | BACK_FLAG | LS_CLK_FLAG | RS_CLK_FLAG | SPECIAL_FLAG | MISC_FLAG;
            uint16_t capabilities = LI_CCAP_ANALOG_TRIGGERS | LI_CCAP_RUMBLE;
            if (pad.family == PAD_FAMILY_STEAM) [self describeSteamPad:pad wireType:&wireType buttons:&supportedButtons capabilities:&capabilities];
            pad.announced = YES;
            Log(LOG_I, @"[controller-send] hid arrival player=%d mask=0x%x type=%u capabilities=%u pad=%@", playerIndex, activeMask, wireType,
                (unsigned)capabilities, pad.memoryKey);
            HIDDispatchInput(self, inputCtx, ^{
                LiSendControllerArrivalEventCtx(inputCtx, (uint8_t)playerIndex, (uint16_t)activeMask, (uint8_t)wireType, supportedButtons, capabilities);
            });
        }
        [self traceHIDControllerSend:"state" player:playerIndex mask:(int)activeMask];
        HIDDispatchInput(self, inputCtx, ^{
            LiSendMultiControllerEventCtx(inputCtx, playerIndex, activeMask, lastButtonFlags, lastLeftTrigger, lastRightTrigger, lastLeftStickX, lastLeftStickY, lastRightStickX, lastRightStickY);
        });
    }
}

- (KeyboardCompatibilityMode)keyboardCompatibilityMode {
    return (KeyboardCompatibilityMode)[SettingsClass keyboardCompatibilityModeFor:self.host.uuid];
}

- (BOOL)usesKeyboardCommandToControlCompatibility {
    KeyboardCompatibilityMode mode = [self keyboardCompatibilityMode];
    return mode == KeyboardCompatibilityModeCommandToControl;
}

- (BOOL)usesKeyboardLeftControlWinSwapCompatibility {
    KeyboardCompatibilityMode mode = [self keyboardCompatibilityMode];
    return mode == KeyboardCompatibilityModeSwapLeftControlAndWin ||
           mode == KeyboardCompatibilityModeHybrid;
}

// Windows key order: the keys beside Control send Win then Alt, like a PC
// keyboard, instead of Option→Alt and Command→Win.
- (BOOL)usesKeyboardOptionCommandSwapCompatibility {
    return [self keyboardCompatibilityMode] == KeyboardCompatibilityModeSwapOptionAndCommand;
}

- (BOOL)usesKeyboardShortcutTranslationCompatibility {
    KeyboardCompatibilityMode mode = [self keyboardCompatibilityMode];
    return mode == KeyboardCompatibilityModeShortcutTranslation ||
           mode == KeyboardCompatibilityModeHybrid;
}

- (void)updateKeyboardPhysicalModifierStateFromEvent:(NSEvent *)event {
    HIDKeyboardPhysicalModifierMask mask = HIDPhysicalModifierMaskForKeyCode(event.keyCode);
    NSEventModifierFlags modifierFlag = HIDModifierFlagForKeyCode(event.keyCode);
    if (mask == 0 || modifierFlag == 0) {
        return;
    }

    NSEventModifierFlags deviceMask = HIDDeviceModifierMaskForKeyCode(event.keyCode);
    BOOL pressed = (deviceMask != 0 && HIDEventCarriesDeviceModifierState(event.modifierFlags))
        ? ((event.modifierFlags & deviceMask) != 0)
        : ((event.modifierFlags & modifierFlag) != 0);
    if (pressed) {
        self.keyboardPhysicalModifierSourceMask |= mask;
    } else {
        self.keyboardPhysicalModifierSourceMask &= ~mask;
        self.keyboardDeferredShortcutTranslationCommandMask &= ~mask;
    }
}

- (BOOL)shouldApplyKeyboardShortcutTranslationForEvent:(NSEvent *)event {
    if (![self usesKeyboardShortcutTranslationCompatibility] || event == nil) {
        return NO;
    }

    if ((event.modifierFlags & NSEventModifierFlagCommand) == 0) {
        return NO;
    }

    if (event.type != NSEventTypeKeyDown && event.type != NSEventTypeKeyUp) {
        return NO;
    }

    if (HIDIsModifierKeyCode(event.keyCode)) {
        return NO;
    }

    return YES;
}

- (NSUInteger)desiredRemoteKeyboardModifierMaskForEvent:(NSEvent *)event {
    NSUInteger physical = HIDEffectivePhysicalModifierMaskForEvent(self.keyboardPhysicalModifierSourceMask, event);
    MLModifierPolicy policy = {
        .swapLeftControlAndWin = [self usesKeyboardLeftControlWinSwapCompatibility],
        .hardMapCommandToControl = [self usesKeyboardCommandToControlCompatibility],
        .translateShortcutCommandToControl = [self shouldApplyKeyboardShortcutTranslationForEvent:event],
        .swapOptionAndCommand = [self usesKeyboardOptionCommandSwapCompatibility],
        .deferredLeftCommandToControl =
            (self.keyboardDeferredShortcutTranslationCommandMask & HIDKeyboardPhysicalModifierMaskLeftCommand) != 0,
        .deferredRightCommandToControl =
            (self.keyboardDeferredShortcutTranslationCommandMask & HIDKeyboardPhysicalModifierMaskRightCommand) != 0,
    };
    return MLDesiredRemoteModifierMask(physical, policy);
}

- (void)syncKeyboardModifierStateForEvent:(NSEvent *)event {
    NSUInteger previous = self.keyboardRemoteModifierMask;
    NSUInteger desired = [self desiredRemoteKeyboardModifierMaskForEvent:event];
    NSUInteger changed = previous ^ desired;
    if (changed == 0) {
        return;
    }

    char modifiers = HIDRemoteModifierFlagsToGenericFlags(desired);
    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    if (!inputCtx) {
        self.keyboardRemoteModifierMask = desired;
        return;
    }

    MLModifierEdgeList edgeList = MLModifierEdges(previous, desired);
    self.keyboardRemoteModifierMask = desired;
    HIDDispatchInput(self, inputCtx, ^{
        for (int i = 0; i < edgeList.count; i++) {
            LiSendKeyboardEventCtx(inputCtx, edgeList.edges[i].vk, edgeList.edges[i].down ? KEY_ACTION_DOWN : KEY_ACTION_UP, modifiers);
        }
    });
}

- (void)flagsChanged:(NSEvent *)event {
    if (!self.shouldSendInputEvents) {
        return;
    }

    [self updateKeyboardPhysicalModifierStateFromEvent:event];
    [self syncKeyboardModifierStateForEvent:event];
}

#pragma mark - Key mapping (position / typed character)

- (BOOL)usesTypedKeyMapping {
    return [SettingsClass keyMappingModeFor:self.host.uuid] == 1;
}

- (void)invalidateTypedKeyCache {
    [_typedVirtualKeyCache removeAllObjects];
    _typedLayoutID = nil;
}

- (void)keyboardInputSourceDidChange:(NSNotification *)note {
    __weak HIDSupport *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf invalidateTypedKeyCache];
    });
}

// Copies the id of the current keyboard layout. Main thread only.
static NSString *HIDCurrentKeyboardLayoutID(void) {
    TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
    if (source == NULL) {
        return nil;
    }
    CFStringRef layoutID = (CFStringRef)TISGetInputSourceProperty(source, kTISPropertyInputSourceID);
    NSString *result = layoutID != NULL ? [(__bridge NSString *)layoutID copy] : nil;
    CFRelease(source);
    return result;
}

// Logs "[keyboard] key mapping=position|typed layout=<id>" once per stream and
// whenever the mode (or, in typed mode, the layout) changes. Main thread only;
// position mode just after the first line does not touch Text Input Services.
- (void)logKeyMappingStateForMode:(NSInteger)mode {
    if (![NSThread isMainThread] || (mode == 0 && _loggedKeyMappingMode == 0)) {
        return;
    }
    NSString *layoutID = (mode == 1 && _typedLayoutID != nil) ? _typedLayoutID : HIDCurrentKeyboardLayoutID();
    if (mode == 1 && _loggedKeyMappingMode == 1 &&
        ((layoutID == nil && _loggedKeyMappingLayoutID == nil) ||
         [layoutID isEqualToString:_loggedKeyMappingLayoutID])) {
        return;
    }
    _loggedKeyMappingMode = mode;
    _loggedKeyMappingLayoutID = [layoutID copy];
    Log(LOG_I, @"[keyboard] key mapping=%s layout=%@", mode == 1 ? "typed" : "position", layoutID ?: @"(unknown)");
}

// Refreshes the cache when the keyboard layout changed. The layout id is
// re-read at most every 250 ms; the input source notification covers the rest.
- (void)refreshTypedKeyCacheIfNeeded {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_typedLayoutID != nil && now - _typedLayoutCheckTime < 0.25) {
        return;
    }
    _typedLayoutCheckTime = now;
    NSString *layoutID = HIDCurrentKeyboardLayoutID();
    if (layoutID == nil) {
        [_typedVirtualKeyCache removeAllObjects];
        _typedLayoutID = nil;
        return;
    }
    if (![layoutID isEqualToString:_typedLayoutID]) {
        [_typedVirtualKeyCache removeAllObjects];
        _typedLayoutID = layoutID;
    }
}

// The A-Z / 0-9 Windows virtual key for the character this Mac key types, without
// modifiers, under the current keyboard layout; 0 when the key is not a
// candidate or its character is not A-Z / 0-9. Main thread only, cached per key.
- (short)typedVirtualKeyForMacKeyCode:(unsigned short)macKeyCode {
    if (!HIDIsTypedMappingCandidateKeyCode(macKeyCode) || ![NSThread isMainThread]) {
        return 0;
    }

    [self refreshTypedKeyCacheIfNeeded];
    NSNumber *cached = _typedVirtualKeyCache[@(macKeyCode)];
    if (cached != nil) {
        return cached.shortValue;
    }

    short virtualKey = 0;
    UniChar character = 0;
    BOOL translated = NO;
    TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
    if (source != NULL) {
        CFDataRef layoutData = (CFDataRef)TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData);
        if (layoutData != NULL) {
            const UCKeyboardLayout *layout = (const UCKeyboardLayout *)CFDataGetBytePtr(layoutData);
            UInt32 deadKeyState = 0;
            UniCharCount length = 0;
            UniChar characters[4] = {0, 0, 0, 0};
            OSStatus status = UCKeyTranslate(layout, macKeyCode, kUCKeyActionDisplay, 0,
                                             LMGetKbdType(), kUCKeyTranslateNoDeadKeysMask,
                                             &deadKeyState, 4, &length, characters);
            if (status == noErr && length == 1) {
                character = characters[0];
                translated = YES;
                virtualKey = HIDVirtualKeyForTypedCharacter(character);
            }
        }
        CFRelease(source);
    }

    _typedVirtualKeyCache[@(macKeyCode)] = @(virtualKey);

    if (virtualKey == 0) {
        // Only letter and digit positions are worth reporting; punctuation
        // positions normally type punctuation.
        short positional = (short)[self.mappings[@(macKeyCode)] shortValue];
        if ((positional >= 'A' && positional <= 'Z') || (positional >= '0' && positional <= '9')) {
            Log(LOG_D, @"[keyboard] typed mapping: key 0x%02x has no A-Z/0-9 character under layout=%@ (%@), using position",
                macKeyCode, _typedLayoutID ?: @"(unknown)",
                translated ? [NSString stringWithFormat:@"U+%04X", character] : @"no translation");
        }
    }
    return virtualKey;
}

// The (VK, flags) pair for a Mac key under the current mapping mode. Position
// mode is exactly the static table with flags 0. Typed mode sends A-Z / 0-9 by
// the character the key types, flagged non-normalized so the host resolves the
// key in its own layout; everything else stays positional with flags 0.
// On Apple ISO keyboards the key left of 1 reports kVK_ISO_Section and the key
// beside the left Shift reports kVK_ANSI_Grave, the reverse of the PC positions
// the table describes. Swap them so each physical key sends its PC equivalent.
static unsigned short HIDPositionalKeyCode(unsigned short macKeyCode) {
    if ((macKeyCode == kVK_ISO_Section || macKeyCode == kVK_ANSI_Grave) &&
        KBGetLayoutType(LMGetKbdType()) == kKeyboardISO) {
        return macKeyCode == kVK_ISO_Section ? kVK_ANSI_Grave : kVK_ISO_Section;
    }
    return macKeyCode;
}

- (uint32_t)keyPairForMacKeyCode:(unsigned short)macKeyCode {
    NSInteger mode = [self usesTypedKeyMapping] ? 1 : 0;
    short virtualKey = mode == 1 ? [self typedVirtualKeyForMacKeyCode:macKeyCode] : 0;
    [self logKeyMappingStateForMode:mode];
    if (virtualKey != 0) {
        return HIDPackKeyPair((short)(0x8000 | virtualKey), SS_KBE_FLAG_NON_NORMALIZED);
    }
    NSNumber *positional = [self.mappings objectForKey:@(HIDPositionalKeyCode(macKeyCode))];
    return HIDPackKeyPair((short)(0x8000 | (positional != nil ? [positional shortValue] : 0)), 0);
}

// The stream window reports every Command edge here before the deferral logic decides what the host sees of it, so a
// held Command is known even while its edge is still held back from the host.
- (void)noteKeyboardCommandEdgeForEvent:(NSEvent *)event {
    if (event.type != NSEventTypeFlagsChanged ||
        (event.keyCode != kVK_Command && event.keyCode != kVK_RightCommand)) {
        return;
    }
    self.keyboardCommandEdgeHeld = (event.modifierFlags & NSEventModifierFlagCommand) != 0;
}

// A key event can claim Command in its flags with no Command edge behind it: another app posts Command+C to read a
// selection and sends no modifier key. Such a Command lasts as long as the event, so it is not held on the host past
// the key up (#144). Platform state cannot tell the two apart, because a posted event updates it too.
- (BOOL)eventCarriesCommandWithoutPhysicalEdge:(NSEvent *)event {
    if ((event.modifierFlags & NSEventModifierFlagCommand) == 0 || self.keyboardCommandEdgeHeld) {
        return NO;
    }
    HIDKeyboardPhysicalModifierMask commandMask =
        HIDKeyboardPhysicalModifierMaskLeftCommand | HIDKeyboardPhysicalModifierMaskRightCommand;
    return (self.keyboardPhysicalModifierSourceMask & commandMask) == 0;
}

- (void)keyDown:(NSEvent *)event {
    if (self.shouldSendInputEvents) {
        [self syncKeyboardModifierStateForEvent:event];
        char modifiers = [self translatedModifierFlagsForEvent:event];
        PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
        if (!HIDValidateInputContext(inputCtx, "keyDown")) {
            return;
        }

        NSNumber *macKey = @(event.keyCode);
        uint32_t pair = 0;
        BOOL hasPair = NO;
        BOOL replacedHeldPair = NO;
        uint32_t previousPair = 0;
        [_pressedKeyPairsLock lock];
        NSNumber *held = _pressedKeyPairs[macKey];
        if (held != nil && event.isARepeat) {
            // Auto-repeat keeps the pair of the original press.
            pair = held.unsignedIntValue;
            hasPair = YES;
        }
        [_pressedKeyPairsLock unlock];
        if (!hasPair) {
            pair = [self keyPairForMacKeyCode:event.keyCode];
            [_pressedKeyPairsLock lock];
            held = _pressedKeyPairs[macKey];
            if (held != nil && held.unsignedIntValue != pair) {
                // A key-up was missed and the pair changed since; release the old one.
                replacedHeldPair = YES;
                previousPair = held.unsignedIntValue;
            }
            _pressedKeyPairs[macKey] = @(pair);
            [_pressedKeyPairsLock unlock];
        }

        short keyCode = HIDKeyPairKeyCode(pair);
        char keyFlags = HIDKeyPairFlags(pair);
        HIDDispatchInput(self, inputCtx, ^{
            if (replacedHeldPair) {
                LiSendKeyboardEvent2Ctx(inputCtx, HIDKeyPairKeyCode(previousPair), KEY_ACTION_UP, 0,
                                        HIDKeyPairFlags(previousPair));
            }
            LiSendKeyboardEvent2Ctx(inputCtx, keyCode, KEY_ACTION_DOWN, modifiers, keyFlags);
        });
    }
}

- (void)keyUp:(NSEvent *)event {
    if (self.shouldSendInputEvents) {
        BOOL eventScopedCommand = [self eventCarriesCommandWithoutPhysicalEdge:event];
        [self syncKeyboardModifierStateForEvent:event];
        char modifiers = [self translatedModifierFlagsForEvent:event];
        PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
        if (!HIDValidateInputContext(inputCtx, "keyUp")) {
            return;
        }

        // Release with exactly the pair the key-down used, even if the layout or
        // the key mapping setting changed while the key was held.
        NSNumber *macKey = @(event.keyCode);
        [_pressedKeyPairsLock lock];
        NSNumber *held = _pressedKeyPairs[macKey];
        [_pressedKeyPairs removeObjectForKey:macKey];
        [_pressedKeyPairsLock unlock];
        uint32_t pair = held != nil ? held.unsignedIntValue : [self keyPairForMacKeyCode:event.keyCode];

        short keyCode = HIDKeyPairKeyCode(pair);
        char keyFlags = HIDKeyPairFlags(pair);
        HIDDispatchInput(self, inputCtx, ^{
            LiSendKeyboardEvent2Ctx(inputCtx, keyCode, KEY_ACTION_UP, modifiers, keyFlags);
        });
        if (eventScopedCommand) {
            // Nothing will report a release for a Command that only this event claimed, so give it back with the key
            // (#144). A Command the stream window saw go down is released by its own edge instead.
            [self syncKeyboardModifierStateForEvent:nil];
        }
    }
}

- (void)sendDirectCapsLockDown:(BOOL)down modifierEvent:(NSEvent *)event {
    // common-c-keyboard-edge-20261120, LiSendKeyboardEventCtx.
    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    if (!HIDValidateInputContext(inputCtx, "direct Caps Lock")) {
        return;
    }
    if (down) [self syncKeyboardModifierStateForEvent:event];
    short keyCode = (short)(0x8000 | [self.mappings[@(kVK_CapsLock)] shortValue]);
    char modifiers = HIDRemoteModifierFlagsToGenericFlags(self.keyboardRemoteModifierMask);
    HIDDispatchInput(self, inputCtx, ^{
        LiSendKeyboardEventCtx(inputCtx, keyCode, down ? KEY_ACTION_DOWN : KEY_ACTION_UP, modifiers);
    });
}

- (BOOL)sendUtf8Text:(NSString *)text {
    if (text.length == 0 || !self.shouldSendInputEvents) {
        return NO;
    }
    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    if (!HIDValidateInputContext(inputCtx, "sendUtf8Text")) {
        return NO;
    }

    // Keep every packet far below the 16-bit control payload limit and never split a character.
    static const NSUInteger maxChunkBytes = 480;
    NSMutableArray<NSData *> *chunks = [NSMutableArray array];
    NSMutableData *current = [NSMutableData data];
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *substring, NSRange range, NSRange enclosingRange, BOOL *stop) {
        NSData *piece = [substring dataUsingEncoding:NSUTF8StringEncoding];
        if (piece.length == 0) {
            return;
        }
        if (current.length + piece.length > maxChunkBytes && current.length > 0) {
            [chunks addObject:[current copy]];
            [current setLength:0];
        }
        [current appendData:piece];
    }];
    if (current.length > 0) {
        [chunks addObject:[current copy]];
    }
    if (chunks.count == 0) {
        return NO;
    }

    HIDDispatchInput(self, inputCtx, ^{
        for (NSData *chunk in chunks) {
            LiSendUtf8TextEventCtx(inputCtx, (const char *)chunk.bytes, (unsigned int)chunk.length);
        }
    });
    return YES;
}

- (void)releaseAllModifierKeys {
    // Send asynchronously to avoid blocking the main thread if the connection is dead
    self.keyboardPhysicalModifierSourceMask = 0;
    self.keyboardRemoteModifierMask = 0;
    self.keyboardDeferredShortcutTranslationCommandMask = 0;
    self.keyboardCommandEdgeHeld = NO;

    // Non-modifier keys still held are released with the exact (VK, flags) pair
    // their key-down used, so a typed-character key cannot stay stuck on the host.
    [_pressedKeyPairsLock lock];
    NSArray<NSNumber *> *heldPairs = _pressedKeyPairs.allValues;
    [_pressedKeyPairs removeAllObjects];
    [_pressedKeyPairsLock unlock];

    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    if (!inputCtx) {
        return;
    }
    HIDDispatchInput(self, inputCtx, ^{
        for (NSNumber *heldPair in heldPairs) {
            uint32_t pair = heldPair.unsignedIntValue;
            LiSendKeyboardEvent2Ctx(inputCtx, HIDKeyPairKeyCode(pair), KEY_ACTION_UP, 0, HIDKeyPairFlags(pair));
        }
        LiSendKeyboardEventCtx(inputCtx, 0x5B, KEY_ACTION_UP, 0);
        LiSendKeyboardEventCtx(inputCtx, 0x5C, KEY_ACTION_UP, 0);
        LiSendKeyboardEventCtx(inputCtx, 0xA0, KEY_ACTION_UP, 0);
        LiSendKeyboardEventCtx(inputCtx, 0xA1, KEY_ACTION_UP, 0);
        LiSendKeyboardEventCtx(inputCtx, 0xA2, KEY_ACTION_UP, 0);
        LiSendKeyboardEventCtx(inputCtx, 0xA3, KEY_ACTION_UP, 0);
        LiSendKeyboardEventCtx(inputCtx, 0xA4, KEY_ACTION_UP, 0);
        LiSendKeyboardEventCtx(inputCtx, 0xA5, KEY_ACTION_UP, 0);
    });
}

- (void)beginDeferredShortcutTranslationCommandHoldForKeyCode:(unsigned short)keyCode {
    HIDKeyboardPhysicalModifierMask mask = HIDPhysicalModifierMaskForKeyCode(keyCode);
    mask &= (HIDKeyboardPhysicalModifierMaskLeftCommand | HIDKeyboardPhysicalModifierMaskRightCommand);
    if (mask == 0) {
        return;
    }

    self.keyboardPhysicalModifierSourceMask |= mask;
    self.keyboardDeferredShortcutTranslationCommandMask |= mask;
    [self syncKeyboardModifierStateForEvent:nil];
}

- (void)endDeferredShortcutTranslationCommandHoldForKeyCode:(unsigned short)keyCode {
    HIDKeyboardPhysicalModifierMask mask = HIDPhysicalModifierMaskForKeyCode(keyCode);
    mask &= (HIDKeyboardPhysicalModifierMaskLeftCommand | HIDKeyboardPhysicalModifierMaskRightCommand);
    if (mask == 0) {
        return;
    }

    self.keyboardPhysicalModifierSourceMask &= ~mask;
    self.keyboardDeferredShortcutTranslationCommandMask &= ~mask;
    [self syncKeyboardModifierStateForEvent:nil];
}

- (void)sendSyntheticRemoteModifierTapForFlags:(NSEventModifierFlags)modifierFlags {
    NSEventModifierFlags relevantFlags = [StreamShortcutProfile relevantModifierFlags:modifierFlags];
    NSUInteger remoteModifierMask = 0;
    if (relevantFlags & NSEventModifierFlagShift) {
        remoteModifierMask |= HIDKeyboardRemoteModifierMaskLeftShift;
    }
    if (relevantFlags & NSEventModifierFlagControl) {
        remoteModifierMask |= HIDKeyboardRemoteModifierMaskLeftControl;
    }
    if (relevantFlags & NSEventModifierFlagOption) {
        remoteModifierMask |= HIDKeyboardRemoteModifierMaskLeftAlt;
    }
    if (relevantFlags & NSEventModifierFlagCommand) {
        remoteModifierMask |= HIDKeyboardRemoteModifierMaskLeftMeta;
    }

    HIDDispatchSyntheticRemoteModifierTap(self, remoteModifierMask, "sendSyntheticRemoteModifierTapForFlags");
}

- (void)sendSyntheticRemoteModifierTapForKeyCode:(unsigned short)keyCode
            preferShortcutTranslationCommandMapping:(BOOL)preferShortcutTranslationCommandMapping {
    NSUInteger remoteModifierMask =
        HIDSyntheticRemoteModifierMaskForKeyCode(self, keyCode, preferShortcutTranslationCommandMapping);
    HIDDispatchSyntheticRemoteModifierTap(self,
                                          remoteModifierMask,
                                          "sendSyntheticRemoteModifierTapForKeyCode");
}

- (void)sendSyntheticRemoteShortcut:(StreamShortcut *)shortcut {
    if (shortcut == nil || shortcut.modifierOnly || shortcut.keyCode == StreamShortcut.noKeyCode) {
        return;
    }

    NSNumber *mappedKey = [self.mappings objectForKey:@(shortcut.keyCode)];
    if (mappedKey == nil) {
        return;
    }

    NSEventModifierFlags modifierFlags = [StreamShortcutProfile relevantModifierFlags:shortcut.modifierFlags];
    NSUInteger remoteModifierMask = 0;
    if (modifierFlags & NSEventModifierFlagShift) {
        remoteModifierMask |= HIDKeyboardRemoteModifierMaskLeftShift;
    }
    if (modifierFlags & NSEventModifierFlagControl) {
        remoteModifierMask |= HIDKeyboardRemoteModifierMaskLeftControl;
    }
    if (modifierFlags & NSEventModifierFlagOption) {
        remoteModifierMask |= HIDKeyboardRemoteModifierMaskLeftAlt;
    }
    if (modifierFlags & NSEventModifierFlagCommand) {
        remoteModifierMask |= HIDKeyboardRemoteModifierMaskLeftMeta;
    }

    char translatedModifiers = HIDRemoteModifierFlagsToGenericFlags(remoteModifierMask);
    // The remote key follows the key mapping mode like a typed key does.
    uint32_t keyPair = [self keyPairForMacKeyCode:(unsigned short)shortcut.keyCode];
    short translatedKeyCode = HIDKeyPairKeyCode(keyPair);
    char translatedKeyFlags = HIDKeyPairFlags(keyPair);

    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    if (!HIDValidateInputContext(inputCtx, "sendSyntheticRemoteShortcut")) {
        return;
    }

    static const HIDKeyboardRemoteModifierMask remoteOrder[] = {
        HIDKeyboardRemoteModifierMaskLeftShift,
        HIDKeyboardRemoteModifierMaskRightShift,
        HIDKeyboardRemoteModifierMaskLeftControl,
        HIDKeyboardRemoteModifierMaskRightControl,
        HIDKeyboardRemoteModifierMaskLeftAlt,
        HIDKeyboardRemoteModifierMaskRightAlt,
        HIDKeyboardRemoteModifierMaskLeftMeta,
        HIDKeyboardRemoteModifierMaskRightMeta,
    };

    HIDDispatchInput(self, inputCtx, ^{
        for (NSUInteger i = 0; i < sizeof(remoteOrder) / sizeof(remoteOrder[0]); i++) {
            HIDKeyboardRemoteModifierMask mask = remoteOrder[i];
            if ((remoteModifierMask & mask) == 0) {
                continue;
            }

            unsigned short modifierKeyCode = HIDRemoteModifierKeyCode(mask);
            if (modifierKeyCode != 0) {
                LiSendKeyboardEventCtx(inputCtx, modifierKeyCode, KEY_ACTION_DOWN, translatedModifiers);
            }
        }

        LiSendKeyboardEvent2Ctx(inputCtx, translatedKeyCode, KEY_ACTION_DOWN, translatedModifiers, translatedKeyFlags);
        LiSendKeyboardEvent2Ctx(inputCtx, translatedKeyCode, KEY_ACTION_UP, translatedModifiers, translatedKeyFlags);

        for (NSInteger i = (NSInteger)(sizeof(remoteOrder) / sizeof(remoteOrder[0])) - 1; i >= 0; i--) {
            HIDKeyboardRemoteModifierMask mask = remoteOrder[(NSUInteger)i];
            if ((remoteModifierMask & mask) == 0) {
                continue;
            }

            unsigned short modifierKeyCode = HIDRemoteModifierKeyCode(mask);
            if (modifierKeyCode != 0) {
                LiSendKeyboardEventCtx(inputCtx, modifierKeyCode, KEY_ACTION_UP, 0);
            }
        }
    });
}

- (short)translateKeyCodeWithEvent:(NSEvent *)event {
    if (![self.mappings objectForKey:@(event.keyCode)]) {
        return 0;
    }
    return [self.mappings[@(event.keyCode)] shortValue];
}

- (char)translatedModifierFlagsForEvent:(NSEvent *)event {
    return HIDRemoteModifierFlagsToGenericFlags([self desiredRemoteKeyboardModifierMaskForEvent:event]);
}

- (BOOL)useGCMouse {
    return [SettingsClass shouldUseGameControllerMouseFor:self.host.uuid];
}

- (BOOL)useCoreHIDMouse {
    return [SettingsClass shouldAllowCoreHIDMouseFor:self.host.uuid];
}

- (BOOL)shouldUseAbsolutePointerPathForCurrentConfiguration {
    NSInteger touchscreenMode = [SettingsClass touchscreenModeFor:self.host.uuid];
    return HIDShouldUseAbsolutePointerPath(self, touchscreenMode);
}

- (BOOL)shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration {
    return HIDShouldUseCoreHIDFreeMouseAbsoluteSync(self);
}

- (BOOL)hasRecentCoreHIDMouseMovement {
    return self.coreHIDMouseDriver != nil &&
           self.coreHIDMouseDriver.secondsSinceLastMovementEvent < 0.25;
}

- (BOOL)hasRecentCoreHIDMouseMovementForAppKitEvent:(NSEvent *)event {
    if (event == nil) {
        return [self hasRecentCoreHIDMouseMovement];
    }
    if (self.coreHIDRecencyEvent == event) {
        return self.coreHIDRecencyEventAnswer;
    }
    BOOL recent = [self hasRecentCoreHIDMouseMovement];
    self.coreHIDRecencyEvent = event;
    self.coreHIDRecencyEventAnswer = recent;
    return recent;
}

- (NSString *)coreHIDDiagnosticSummary {
    CoreHIDMouseDriver *driver = self.coreHIDMouseDriver;
    if (driver == nil) {
        return self.lastCoreHIDDiagnosticSummary ?: @"driver=none";
    }
    BOOL silent = NO;
    @synchronized (self.freeMouseVirtualCursorLock) {
        silent = [self coreHIDSilenceState]->silent;
    }
    return [NSString stringWithFormat:@"%@ delivered=%d silent=%d failed=%d",
            driver.diagnosticSummary,
            self.coreHIDMouseDidDeliverMovement ? 1 : 0,
            silent ? 1 : 0,
            self.coreHIDMouseRuntimeFailed ? 1 : 0];
}

- (NSInteger)controllerDriver {
    // A stream decides once, at its start, who carries the pads that are not DualSense pads (see StreamViewController).
    if (self.controllerDriverOverride >= 0) return self.controllerDriverOverride;
    NSInteger configured = [SettingsClass controllerDriverFor:self.host.uuid];
    // The HID driver has no DualSense parser: DualSense input comes from GameController and the raw HID bridge.
    if (configured == 0) {
        for (GCController *controller in GCController.controllers) {
            if ([controller.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]]) {
                return 1;
            }
        }
    }
    return configured;
}

- (void)refreshMouseInputConfiguration {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshMouseInputConfiguration];
        });
        return;
    }

    for (GCMouse *mouse in GCMouse.mice) {
        [self unregisterMouseCallbacks:mouse];
        [self registerMouseCallbacks:mouse];
    }

    [self tearDownCoreHIDMouseDriver];
    [self setupCoreHIDMouseDriverIfNeeded];
}

- (void)setupCoreHIDMouseDriverIfNeeded {
    if (!self.useCoreHIDMouse) {
        return;
    }

    NSInteger touchscreenMode = [SettingsClass touchscreenModeFor:self.host.uuid];
    BOOL useAbsolutePointerPath = HIDShouldUseAbsolutePointerPath(self, touchscreenMode);
    if (useAbsolutePointerPath) {
        Log(LOG_I, @"CoreHID mouse skipped: absolute pointer path active (mouseMode=%@ touchscreenMode=%ld strategy=%ld)",
            [SettingsClass mouseModeFor:self.host.uuid],
            (long)touchscreenMode,
            (long)[SettingsClass mouseDriverFor:self.host.uuid]);
        return;
    }

    if (self.coreHIDMouseDriver != nil) {
        return;
    }

    self.coreHIDMouseRuntimeFailed = NO;
    self.coreHIDMouseDidDeliverMovement = NO;
    @synchronized (self.freeMouseVirtualCursorLock) {
        MLCoreHIDSilenceReset([self coreHIDSilenceState]);
    }
    self.coreHIDMouseDriver = [[CoreHIDMouseDriver alloc] init];
    self.coreHIDMouseDriver.delegate = self;
    self.coreHIDMouseDriver.maximumReportRate = [SettingsClass coreHIDMaxMouseReportRateFor:self.host.uuid];
    self.coreHIDMouseDriver.requestsListenAccessIfNeeded = NO;
    [SettingsClass updateMouseInputRuntimeStatusFor:self.host.uuid
                                        summaryKey:@"Mouse Runtime Path CoreHID Pending"
                                         detailKey:@"Mouse Runtime Detail CoreHID Pending"];
    Log(LOG_I, @"CoreHID mouse setup: strategy=%ld maxRate=%d requestAccess=%d",
        (long)[SettingsClass mouseDriverFor:self.host.uuid],
        self.coreHIDMouseDriver.maximumReportRate,
        self.coreHIDMouseDriver.requestsListenAccessIfNeeded ? 1 : 0);
    [self.coreHIDMouseDriver start];
}

- (void)tearDownCoreHIDMouseDriver {
    if (self.coreHIDMouseDriver == nil) {
        return;
    }

    self.lastCoreHIDDiagnosticSummary = [self coreHIDDiagnosticSummary];
    [self.coreHIDMouseDriver stop];
    self.coreHIDMouseDriver.delegate = nil;
    self.coreHIDMouseDriver = nil;
    self.coreHIDMouseDidDeliverMovement = NO;
    @synchronized (self.freeMouseVirtualCursorLock) {
        MLCoreHIDSilenceReset([self coreHIDSilenceState]);
    }
    HIDInvalidateCoreHIDFreeMouseAbsoluteSync(self);
}

- (void)dispatchRelativeMouseDeltaX:(CGFloat)deltaX
                             deltaY:(CGFloat)deltaY
                          sourceTag:(NSString *)sourceTag {
    if (deltaX == 0.0 && deltaY == 0.0) {
        return;
    }

    if (!self.shouldSendInputEvents) {
        return;
    }

    if ([self.precisionTouchpad shouldSuppressPointerMotion]) {
        return;
    }

    PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
    if (!HIDValidateInputContext(inputCtx, "dispatchRelativeMouseDelta")) {
        return;
    }

    NSInteger touchscreenMode = [SettingsClass touchscreenModeFor:self.host.uuid];
    if (HIDShouldUseAbsolutePointerPath(self, touchscreenMode)) {
        return;
    }

    BOOL suppressed = HIDShouldSuppressRelativeMouse(self);
    CGFloat sensitivity = HIDPointerSensitivityForHost(self.host);
    short moveX = HIDScaledRelativeDelta(deltaX, sensitivity);
    short moveY = HIDScaledRelativeDelta(deltaY, sensitivity);
    [self recordRelativeInputDiagnosticsFrom:sourceTag
                                   rawDeltaX:deltaX
                                   rawDeltaY:deltaY
                                  sentDeltaX:(suppressed ? 0 : moveX)
                                  sentDeltaY:(suppressed ? 0 : moveY)
                                  suppressed:suppressed];
    if (suppressed || (moveX == 0 && moveY == 0)) {
        return;
    }

    HIDDispatchInput(self, inputCtx, ^{
        LiSendMouseMoveEventCtx(inputCtx, moveX, moveY);
    });
}

- (MLFreeMouseVirtualCursor *)freeMouseVirtualCursorState {
    return &_freeMouseVirtualCursor;
}

- (MLLivePointerMap *)freeMouseLivePointerMapState {
    return &_freeMouseLivePointerMap;
}

- (MLCoreHIDSilence *)coreHIDSilenceState {
    return &_coreHIDSilence;
}

- (void)coreHIDMouseDriver:(CoreHIDMouseDriver *)driver
            didObserveRawDeltaX:(double)deltaX
                      deltaY:(double)deltaY {
    (void)driver;
    if (!self.inputDiagnosticsEnabled || (!isfinite(deltaX) && !isfinite(deltaY))) {
        return;
    }

    @synchronized (self.inputDiagnosticsLock) {
        self.inputDiagnosticsCoreHIDRawEvents += 1;
    }
}

- (void)coreHIDMouseDriver:(CoreHIDMouseDriver *)driver
             didReceiveDeltaX:(double)deltaX
                       deltaY:(double)deltaY {
    (void)driver;
    if (!self.useCoreHIDMouse) {
        return;
    }

    @synchronized (self.freeMouseVirtualCursorLock) {
        MLCoreHIDSilenceNoteDelivery([self coreHIDSilenceState]);
    }
    if (!self.coreHIDMouseDidDeliverMovement) {
        self.coreHIDMouseDidDeliverMovement = YES;
        Log(LOG_I, @"CoreHID mouse active: first movement received");
        [[InputMonitoringPermissionManager sharedManager] noteCoreHIDDidBecomeActive];
        [SettingsClass updateMouseInputRuntimeStatusFor:self.host.uuid
                                            summaryKey:@"Mouse Runtime Path CoreHID Active"
                                             detailKey:@"Mouse Runtime Detail CoreHID Active"];
    }
    if (self.inputDiagnosticsEnabled) {
        @synchronized (self.inputDiagnosticsLock) {
            self.inputDiagnosticsCoreHIDDispatches += 1;
        }
    }
    self.coreHIDMouseRuntimeFailed = NO;
    BOOL dispatchedVirtualFreeMouse = [self dispatchVirtualFreeMouseDeltaX:deltaX
                                                                    deltaY:deltaY
                                                                 sourceTag:@"coreHIDVirtualFreeMouse"];
    if (dispatchedVirtualFreeMouse) {
        HIDInvalidateCoreHIDFreeMouseAbsoluteSync(self);
        [self reconcileFreeMouseVirtualCursorFromLivePointerIfDue];
        return;
    }
    if (HIDShouldUseCoreHIDFreeMouseAbsoluteSync(self) && self.freeMouseAbsoluteSyncHandler != nil) {
        if (!self.coreHIDFreeMouseAbsoluteSyncScheduled) {
            self.coreHIDFreeMouseAbsoluteSyncScheduled = YES;
            uint64_t scheduleToken = ++self.coreHIDFreeMouseAbsoluteSyncToken;
            HIDFreeMouseAbsoluteSyncHandler handler = self.freeMouseAbsoluteSyncHandler;
            __weak typeof(self) weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil ||
                    !strongSelf.coreHIDFreeMouseAbsoluteSyncScheduled ||
                    strongSelf.coreHIDFreeMouseAbsoluteSyncToken != scheduleToken) {
                    return;
                }
                strongSelf.coreHIDFreeMouseAbsoluteSyncScheduled = NO;
                handler();
            });
        }
        return;
    }
    HIDInvalidateCoreHIDFreeMouseAbsoluteSync(self);
    [self dispatchRelativeMouseDeltaX:(CGFloat)deltaX
                               deltaY:(CGFloat)deltaY
                            sourceTag:@"coreHIDMouse"];
}

- (void)coreHIDMouseDriver:(CoreHIDMouseDriver *)driver
         didFailWithReason:(NSString *)reason
                messageKey:(NSString *)messageKey {
    NSString *safeReason = reason.length > 0 ? reason : @"unknown";
    NSString *safeMessage = messageKey.length > 0 ? messageKey : @"CoreHID Mouse input failed.";
    NSInteger configuredStrategy = [SettingsClass mouseDriverFor:self.host.uuid];
    self.coreHIDMouseRuntimeFailed = YES;
    HIDInvalidateCoreHIDFreeMouseAbsoluteSync(self);
    BOOL permissionDenied = [safeReason isEqualToString:@"permission-denied"];
    BOOL permissionUnverified = [safeReason isEqualToString:@"permission-unverified"];
    if (permissionDenied || permissionUnverified) {
        [[InputMonitoringPermissionManager sharedManager] noteCoreHIDSilentWithoutPermissionWithMessage:safeMessage
                                                                                        userChoseCoreHID:configuredStrategy == 2];
    }
    LogLevel level = (configuredStrategy == 3 && (permissionDenied || permissionUnverified)) ? LOG_I : LOG_W;
    Log(level, @"CoreHID mouse fallback: reason=%@ message=%@ (%@)", safeReason, safeMessage, driver.diagnosticSummary ?: @"driver=none");
    NSString *detailKey = @"Mouse Runtime Detail AppKit Fallback Runtime";
    if (permissionDenied || permissionUnverified) {
        detailKey = @"Mouse Runtime Detail AppKit Fallback Permission";
    } else if ([safeReason isEqualToString:@"unsupported-os"]) {
        detailKey = @"Mouse Runtime Detail AppKit Fallback UnsupportedOS";
    }
    [SettingsClass updateMouseInputRuntimeStatusFor:self.host.uuid
                                        summaryKey:@"Mouse Runtime Path AppKit Fallback"
                                         detailKey:detailKey];
}

// AppKit has reported pointer motion for a while and CoreHID none: the hybrid free mouse would only be correcting a
// virtual cursor that never moves. Use the absolute pointer path, as when CoreHID cannot start, and say why: without
// Input Monitoring CoreHID delivers nothing and reports no error.
- (void)markCoreHIDMouseSilent {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self markCoreHIDMouseSilent];
        });
        return;
    }

    CoreHIDMouseDriver *driver = self.coreHIDMouseDriver;
    if (driver == nil || self.coreHIDMouseRuntimeFailed || self.coreHIDMouseDidDeliverMovement) {
        return;
    }

    BOOL accessGranted = driver.isListenAccessGranted;
    NSString *summary = driver.diagnosticSummary;
    self.coreHIDMouseRuntimeFailed = YES;
    HIDInvalidateCoreHIDFreeMouseAbsoluteSync(self);

    NSString *detailKey = @"Mouse Runtime Detail AppKit Fallback Silent";
    if (accessGranted) {
        Log(LOG_W, @"CoreHID mouse fallback: reason=silent message=CoreHID delivered no motion while AppKit saw the pointer move (%@)",
            summary);
    } else {
        detailKey = @"Mouse Runtime Detail AppKit Fallback Permission";
        Log(LOG_W, @"CoreHID mouse fallback: reason=silent-permission message=Input Monitoring is not allowed for this build; allow it in System Settings > Privacy & Security > Input Monitoring (%@)",
            summary);
        [[InputMonitoringPermissionManager sharedManager]
            noteCoreHIDSilentWithoutPermissionWithMessage:@"CoreHID Mouse access denied. Allow Input Monitoring in System Settings."
                                         userChoseCoreHID:[SettingsClass mouseDriverFor:self.host.uuid] == 2];
    }
    [SettingsClass updateMouseInputRuntimeStatusFor:self.host.uuid
                                        summaryKey:@"Mouse Runtime Path AppKit Fallback"
                                         detailKey:detailKey];
}

- (void)handleDpad:(NSInteger)intValue {
    switch (intValue) {
        case 0:
            [self updateButtonFlags:UP_FLAG state:YES];
            break;
        case 1:
            [self updateButtonFlags:UP_FLAG | RIGHT_FLAG state:YES];
            break;
        case 2:
            [self updateButtonFlags:RIGHT_FLAG state:YES];
            break;
        case 3:
            [self updateButtonFlags:DOWN_FLAG | RIGHT_FLAG state:YES];
            break;
        case 4:
            [self updateButtonFlags:DOWN_FLAG state:YES];
            break;
        case 5:
            [self updateButtonFlags:DOWN_FLAG | LEFT_FLAG state:YES];
            break;
        case 6:
            [self updateButtonFlags:LEFT_FLAG state:YES];
            break;
        case 7:
            [self updateButtonFlags:UP_FLAG | LEFT_FLAG state:YES];
            break;

        case 8:
            [self updateButtonFlags:UP_FLAG | RIGHT_FLAG | DOWN_FLAG | LEFT_FLAG state:NO];
            break;

        default:
            break;
    }
}

// ---- Xbox-family pads as HID values (#139) ------------------------------------------------------------------
// The decoding lives in XboxHIDLayout.h (layout chosen from the descriptor the pad declares). This part applies it to
// the shared controller state, opens the HID send gate on the first value of a decoded control, and writes one log line
// per control change naming what it decoded to, so a user's log shows the mapping. Main thread only: the manager's
// callbacks run on the main run loop.

enum { kHIDXboxPadCapacity = 16, kHIDXboxLogWindowSeconds = 60, kHIDXboxLogLineCap = 600 };

typedef struct {
    uintptr_t device;
    xbox_hid_layout layout;
    BOOL kingKong;
    CFAbsoluteTime firstValueAt;
    int linesLogged;
    BOOL controlDown[XBOX_CONTROL_COUNT];
    BOOL haveAxis[XBOX_AXIS_COUNT];
    int lastAxis[XBOX_AXIS_COUNT];
    unsigned hatMask;
    // Stick positions as reported, -1..1 about the declared centre (HID direction: down is positive): left X, left Y,
    // right X, right Y. A stick is shaped from both of its axes together (XboxHIDLayout.h).
    float stickUnit[4];
} HIDXboxPadState;

static HIDXboxPadState sHIDXboxPads[kHIDXboxPadCapacity];
static int sHIDXboxPadCount = 0;

static xbox_descriptor_facts HIDXboxDescriptorFacts(IOHIDDeviceRef device) {
    xbox_descriptor_facts facts = {0, false, false};
    CFArrayRef elements = IOHIDDeviceCopyMatchingElements(device, NULL, kIOHIDOptionsTypeNone);
    if (elements == NULL) return facts;
    for (CFIndex i = 0; i < CFArrayGetCount(elements); i++) {
        IOHIDElementRef element = (IOHIDElementRef)CFArrayGetValueAtIndex(elements, i);
        const IOHIDElementType type = IOHIDElementGetType(element);
        if (type != kIOHIDElementTypeInput_Misc && type != kIOHIDElementTypeInput_Button && type != kIOHIDElementTypeInput_Axis) continue;
        const uint32_t page = IOHIDElementGetUsagePage(element);
        const uint32_t usage = IOHIDElementGetUsage(element);
        if (page == kHIDPage_Button && usage > facts.max_button_usage) facts.max_button_usage = usage;
        if (page == kHIDPage_GenericDesktop && usage == kHIDUsage_GD_Rx) facts.has_rx = true;
        if (page == kHIDPage_GenericDesktop && usage == kHIDUsage_GD_Ry) facts.has_ry = true;
    }
    CFRelease(elements);
    return facts;
}

static const char *HIDXboxFamilyName(BOOL kingKong) { return kingKong ? "kingkong" : "xbox"; }

// The state of one pad, created on first sight; its layout is read from the device once and logged.
static HIDXboxPadState *HIDXboxPadStateFor(IOHIDDeviceRef device, BOOL kingKong) {
    for (int i = 0; i < sHIDXboxPadCount; i++) {
        if (sHIDXboxPads[i].device == (uintptr_t)device) return &sHIDXboxPads[i];
    }
    if (sHIDXboxPadCount >= kHIDXboxPadCapacity) sHIDXboxPadCount = kHIDXboxPadCapacity - 1;  // reuse the last slot
    HIDXboxPadState *pad = &sHIDXboxPads[sHIDXboxPadCount++];
    memset(pad, 0, sizeof *pad);
    pad->device = (uintptr_t)device;
    pad->kingKong = kingKong;
    const xbox_descriptor_facts facts = HIDXboxDescriptorFacts(device);
    pad->layout = kingKong ? xbox_layout_kingkong() : xbox_layout_from_descriptor(facts);
    Log(LOG_I, @"[hid-pad] %s vid=0x%04x pid=0x%04x layout: buttons=%s axes=%s (descriptor declares button usages up to %u, Rx=%d Ry=%d)%s",
        HIDXboxFamilyName(kingKong), usbIdFromDevice(device, @kIOHIDVendorIDKey), usbIdFromDevice(device, @kIOHIDProductIDKey),
        xbox_button_layout_name(pad->layout.buttons), xbox_axis_layout_name(pad->layout.axes), facts.max_button_usage,
        facts.has_rx ? 1 : 0, facts.has_ry ? 1 : 0, kingKong ? " (fixed for this model)" : "");
    return pad;
}

static void HIDXboxForgetDevice(IOHIDDeviceRef device) {
    for (int i = 0; i < sHIDXboxPadCount; i++) {
        if (sHIDXboxPads[i].device != (uintptr_t)device) continue;
        sHIDXboxPads[i] = sHIDXboxPads[sHIDXboxPadCount - 1];
        sHIDXboxPadCount--;
        return;
    }
}

static int HIDXboxFlagForControl(xbox_control control) {
    switch (control) {
        case XBOX_CONTROL_A: return A_FLAG;
        case XBOX_CONTROL_B: return B_FLAG;
        case XBOX_CONTROL_X: return X_FLAG;
        case XBOX_CONTROL_Y: return Y_FLAG;
        case XBOX_CONTROL_LB: return LB_FLAG;
        case XBOX_CONTROL_RB: return RB_FLAG;
        case XBOX_CONTROL_VIEW: return BACK_FLAG;
        case XBOX_CONTROL_MENU: return PLAY_FLAG;
        case XBOX_CONTROL_GUIDE: return SPECIAL_FLAG;
        case XBOX_CONTROL_SHARE: return MISC_FLAG;
        case XBOX_CONTROL_LS: return LS_CLK_FLAG;
        case XBOX_CONTROL_RS: return RS_CLK_FLAG;
        default: return 0;
    }
}

// Control lines are logged for the first minute of a pad's input and whenever input diagnostics are on, up to a cap.
static BOOL HIDXboxShouldLog(HIDSupport *self, HIDXboxPadState *pad, CFAbsoluteTime now) {
    if (self.inputDiagnosticsEnabled) return YES;
    return now - pad->firstValueAt <= kHIDXboxLogWindowSeconds && pad->linesLogged < kHIDXboxLogLineCap;
}

static void HIDHandleXboxFamilyValue(HIDSupport *self, IOHIDDeviceRef device, IOHIDElementRef element, uint32_t page,
                                     uint32_t usage, CFIndex value, BOOL kingKong) {
    HIDXboxPadState *pad = HIDXboxPadStateFor(device, kingKong);
    xbox_usage_meaning meaning = xbox_decode_usage(pad->layout, page, usage);
    if (kingKong && page == kHIDPage_Button && usage == 133) meaning.control = XBOX_CONTROL_GUIDE;
    if (!xbox_usage_recognised(meaning)) return;

    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (pad->firstValueAt == 0) pad->firstValueAt = now;
    const char *family = HIDXboxFamilyName(kingKong);
    // A value of a decoded control from a real pad: from here on the HID driver carries it, and GameController must not.
    if (!self.hidGamepadReportSeen) {
        Log(LOG_I, @"[hid-pad] %s: the HID driver carries this pad from its first decoded value (page=0x%x usage=0x%x raw=%ld)", family, page, usage,
            (long)value);
    }
    [self markHIDGamepadReportSeen];
    const BOOL log = HIDXboxShouldLog(self, pad, now);

    if (meaning.control != XBOX_CONTROL_NONE) {
        const BOOL down = value != 0;
        if (pad->controlDown[meaning.control] == down) return;
        pad->controlDown[meaning.control] = down;
        [self updateButtonFlags:HIDXboxFlagForControl(meaning.control) state:down];
        if (log) {
            pad->linesLogged++;
            Log(LOG_I, @"[hid-pad] %s %s %s (page=0x%x usage=0x%x raw=%ld)", family, xbox_control_name(meaning.control), down ? "down" : "up", page, usage,
                (long)value);
        }
        return;
    }

    const int64_t low = IOHIDElementGetLogicalMin(element);
    const int64_t high = IOHIDElementGetLogicalMax(element);
    int decoded = 0;
    switch (meaning.axis) {
        case XBOX_AXIS_LEFT_X:
        case XBOX_AXIS_LEFT_Y:
        case XBOX_AXIS_RIGHT_X:
        case XBOX_AXIS_RIGHT_Y: {
            // Both axes of the stick are taken together: scaled about the true centre of the declared range, then a radial
            // dead zone and the unit circle, the same shaping the GameController path applies (see XboxHIDLayout.h).
            const int slot = meaning.axis == XBOX_AXIS_LEFT_X ? 0 : meaning.axis == XBOX_AXIS_LEFT_Y ? 1 : meaning.axis == XBOX_AXIS_RIGHT_X ? 2 : 3;
            const BOOL right = slot >= 2;
            pad->stickUnit[slot] = xbox_axis_unit(value, low, high);
            const xbox_stick_out shaped =
                xbox_stick_shape(pad->stickUnit[right ? 2 : 0], pad->stickUnit[right ? 3 : 1], [self xboxStickShapingForRightStick:right]);
            if (right) {
                self.controller.lastRightStickX = shaped.x;
                self.controller.lastRightStickY = shaped.y;
            } else {
                self.controller.lastLeftStickX = shaped.x;
                self.controller.lastLeftStickY = shaped.y;
            }
            decoded = (slot & 1) ? shaped.y : shaped.x;
            break;
        }
        case XBOX_AXIS_LEFT_TRIGGER:
            decoded = xbox_trigger_value(value, low, high);
            self.controller.lastLeftTrigger = (unsigned char)decoded;
            break;
        case XBOX_AXIS_RIGHT_TRIGGER:
            decoded = xbox_trigger_value(value, low, high);
            self.controller.lastRightTrigger = (unsigned char)decoded;
            break;
        case XBOX_AXIS_HAT: {
            const unsigned mask = xbox_hat_mask(value, low, high);
            if (mask == pad->hatMask) return;
            pad->hatMask = mask;
            // The four directions are set together: moving from up to right must release up.
            [self updateButtonFlags:UP_FLAG | RIGHT_FLAG | DOWN_FLAG | LEFT_FLAG state:NO];
            if (mask & XBOX_DPAD_UP) [self updateButtonFlags:UP_FLAG state:YES];
            if (mask & XBOX_DPAD_RIGHT) [self updateButtonFlags:RIGHT_FLAG state:YES];
            if (mask & XBOX_DPAD_DOWN) [self updateButtonFlags:DOWN_FLAG state:YES];
            if (mask & XBOX_DPAD_LEFT) [self updateButtonFlags:LEFT_FLAG state:YES];
            if (log) {
                pad->linesLogged++;
                Log(LOG_I, @"[hid-pad] %s dpad %s%s%s%s%s (page=0x%x usage=0x%x raw=%ld)", family, mask == 0 ? "neutral" : "",
                    (mask & XBOX_DPAD_UP) ? "up " : "", (mask & XBOX_DPAD_RIGHT) ? "right " : "", (mask & XBOX_DPAD_DOWN) ? "down " : "",
                    (mask & XBOX_DPAD_LEFT) ? "left " : "", page, usage, (long)value);
            }
            return;
        }
        default:
            return;
    }
    const BOOL isTrigger = meaning.axis == XBOX_AXIS_LEFT_TRIGGER || meaning.axis == XBOX_AXIS_RIGHT_TRIGGER;
    if (log && xbox_axis_should_log(pad->lastAxis[meaning.axis], decoded, isTrigger ? XBOX_TRIGGER_LOG_STEP : XBOX_STICK_LOG_STEP,
                                    pad->haveAxis[meaning.axis])) {
        pad->haveAxis[meaning.axis] = YES;
        pad->lastAxis[meaning.axis] = decoded;
        pad->linesLogged++;
        Log(LOG_I, @"[hid-pad] %s %s = %d (page=0x%x usage=0x%x raw=%ld range=%lld..%lld)", family, xbox_axis_name(meaning.axis), decoded, page, usage,
            (long)value, (long long)low, (long long)high);
    }
}

// ---- HID delivery diagnostics (#139) -------------------------------------------------------------------------
// A pad GameController lists while IOHIDManager says nothing about it needs a log that tells the causes apart: Input
// Monitoring not granted, the manager or device failing to open, a firmware whose HID layout differs, or values that
// arrive but no parser sets the send gate. Everything below only logs; none of it changes what is sent.

static const char *HIDAccessName(IOHIDAccessType access) {
    switch (access) {
        case kIOHIDAccessTypeGranted: return "granted";
        case kIOHIDAccessTypeDenied: return "denied";
        default: return "unknown";
    }
}

static long HIDDeviceNumberProperty(IOHIDDeviceRef device, CFStringRef key) {
    CFTypeRef value = IOHIDDeviceGetProperty(device, key);
    long number = -1;
    if (value != NULL && CFGetTypeID(value) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)value, kCFNumberLongType, &number);
    return number;
}

// "0x045e", or "?" when the device has no such property (a built-in or virtual device).
static NSString *HIDDeviceHexProperty(IOHIDDeviceRef device, CFStringRef key) {
    const long number = HIDDeviceNumberProperty(device, key);
    return number < 0 ? @"?" : [NSString stringWithFormat:@"0x%04lx", number];
}

static NSString *HIDDeviceStringProperty(IOHIDDeviceRef device, CFStringRef key) {
    CFTypeRef value = IOHIDDeviceGetProperty(device, key);
    return (value != NULL && CFGetTypeID(value) == CFStringGetTypeID()) ? (__bridge NSString *)value : @"?";
}

static NSString *HIDHexString(const uint8_t *bytes, CFIndex length, CFIndex limit) {
    NSMutableString *hex = [NSMutableString stringWithCapacity:(NSUInteger)MIN(length, limit) * 2];
    for (CFIndex i = 0; i < length && i < limit; i++) [hex appendFormat:@"%02x", bytes[i]];
    if (length > limit) [hex appendString:@"..."];
    return hex;
}

// The input usages the device declares: the Button page as a list ("1,2,4,5,7,8,11"), every other page as page:usage.
// The button numbering tells a controller whose face buttons are usages 1-4 from one whose are 1,2,4,5.
static NSString *HIDInputUsageSummary(IOHIDDeviceRef device) {
    CFArrayRef elements = IOHIDDeviceCopyMatchingElements(device, NULL, kIOHIDOptionsTypeNone);
    if (elements == NULL) return @"buttons=[] other=[]";
    NSMutableIndexSet *buttons = [NSMutableIndexSet indexSet];
    NSMutableArray<NSString *> *others = [NSMutableArray array];
    for (id object in (__bridge NSArray *)elements) {
        IOHIDElementRef element = (__bridge IOHIDElementRef)object;
        const IOHIDElementType type = IOHIDElementGetType(element);
        if (type != kIOHIDElementTypeInput_Button && type != kIOHIDElementTypeInput_Misc && type != kIOHIDElementTypeInput_Axis) continue;
        const uint32_t page = IOHIDElementGetUsagePage(element);
        const uint32_t usage = IOHIDElementGetUsage(element);
        if (page == kHIDPage_Button) {
            [buttons addIndex:usage];
        } else {
            NSString *entry = [NSString stringWithFormat:@"%x:%x", page, usage];
            if (![others containsObject:entry]) [others addObject:entry];
        }
    }
    CFRelease(elements);
    NSMutableArray<NSString *> *buttonList = [NSMutableArray array];
    [buttons enumerateIndexesUsingBlock:^(NSUInteger usage, BOOL *stop) {
        if (buttonList.count < 40) [buttonList addObject:[NSString stringWithFormat:@"%lu", (unsigned long)usage]];
    }];
    // A keyboard or media device declares hundreds of array usages; a pad has a few dozen at most.
    const NSUInteger otherTotal = others.count;
    if (otherTotal > 32) [others removeObjectsInRange:NSMakeRange(32, otherTotal - 32)];
    return [NSString stringWithFormat:@"buttons=[%@] other=[%@%@]", [buttonList componentsJoinedByString:@","], [others componentsJoinedByString:@","],
            otherTotal > 32 ? [NSString stringWithFormat:@",+%lu", (unsigned long)(otherTotal - 32)] : @""];
}

static const char *HIDParserName(IOHIDDeviceRef device) {
    if (isXbox(device)) return "xbox-values";
    if (isKingKong(device)) return "kingkong-values";
    if (isPS4(device)) return "ps4-reports";
    if (isPlayStation(device)) return "ds5-reports";
    if (isNintendo(device)) return "switch-reports";
    if (isSteamController(device)) return "steam-reports";
    return "none";
}

// Every device the manager matches, once: identity, transport, the declared input usages, the raw descriptor, and what
// opening the device returns (the manager opens matched devices itself; opening again is a no-op that repeats its result).
static void HIDLogMatchedDevice(IOHIDDeviceRef device) {
    const IOReturn openResult = IOHIDDeviceOpen(device, kIOHIDOptionsTypeNone);
    NSString *descriptorHex = @"unavailable";
    long descriptorLength = -1;
    CFTypeRef descriptor = IOHIDDeviceGetProperty(device, CFSTR(kIOHIDReportDescriptorKey));
    if (descriptor != NULL && CFGetTypeID(descriptor) == CFDataGetTypeID()) {
        descriptorLength = (long)CFDataGetLength((CFDataRef)descriptor);
        descriptorHex = HIDHexString(CFDataGetBytePtr((CFDataRef)descriptor), CFDataGetLength((CFDataRef)descriptor), 640);
    }
    NSString *vendor = HIDDeviceHexProperty(device, CFSTR(kIOHIDVendorIDKey));
    NSString *product = HIDDeviceHexProperty(device, CFSTR(kIOHIDProductIDKey));
    Log(openResult == kIOReturnSuccess ? LOG_I : LOG_W,
        @"[hid-diag] matched vid=%@ pid=%@ version=%@ transport=%@ product=\"%@\" primary=%lx:%lx parser=%s deviceOpen=0x%x descriptor=%ld bytes, %@",
        vendor, product, HIDDeviceHexProperty(device, CFSTR(kIOHIDVersionNumberKey)), HIDDeviceStringProperty(device, CFSTR(kIOHIDTransportKey)),
        HIDDeviceStringProperty(device, CFSTR(kIOHIDProductKey)), HIDDeviceNumberProperty(device, CFSTR(kIOHIDPrimaryUsagePageKey)),
        HIDDeviceNumberProperty(device, CFSTR(kIOHIDPrimaryUsageKey)), HIDParserName(device), (unsigned)openResult, descriptorLength,
        HIDInputUsageSummary(device));
    Log(LOG_I, @"[hid-diag] descriptor vid=%@ pid=%@: %@", vendor, product, descriptorHex);
}

// The first value of each (device, page, usage), up to a fixed budget: which usages a pad really sends. Main thread only.
static void HIDLogFirstValue(IOHIDDeviceRef device, uint32_t page, uint32_t usage, CFIndex value) {
    enum { kBudget = 96 };
    static uintptr_t sDevice[kBudget];
    static uint64_t sKey[kBudget];
    static int sCount = 0;
    const uint64_t key = ((uint64_t)page << 32) | usage;
    for (int i = 0; i < sCount; i++) {
        if (sDevice[i] == (uintptr_t)device && sKey[i] == key) return;
    }
    if (sCount >= kBudget) {
        if (sCount == kBudget) {
            sCount++;
            Log(LOG_I, @"[hid-diag] first-value log budget used up");
        }
        return;
    }
    sDevice[sCount] = (uintptr_t)device;
    sKey[sCount] = key;
    sCount++;
    Log(LOG_I, @"[hid-diag] first value vid=%@ pid=%@ page=0x%x usage=0x%x value=%ld",
        HIDDeviceHexProperty(device, CFSTR(kIOHIDVendorIDKey)), HIDDeviceHexProperty(device, CFSTR(kIOHIDProductIDKey)),
        page, usage, (long)value);
}

// The first raw input report of each device: report id, length and the leading bytes. Main thread only.
static void HIDLogFirstReport(IOHIDDeviceRef device, uint32_t reportID, const uint8_t *report, CFIndex length) {
    static uintptr_t sDevice[16];
    static int sCount = 0;
    for (int i = 0; i < sCount; i++) {
        if (sDevice[i] == (uintptr_t)device) return;
    }
    if (sCount >= 16) return;
    sDevice[sCount++] = (uintptr_t)device;
    Log(LOG_I, @"[hid-diag] first report vid=%@ pid=%@ id=0x%x length=%ld bytes=%@",
        HIDDeviceHexProperty(device, CFSTR(kIOHIDVendorIDKey)), HIDDeviceHexProperty(device, CFSTR(kIOHIDProductIDKey)),
        reportID, (long)length, HIDHexString(report, length, 32));
}

void myHIDCallback(void* context, IOReturn result, void* sender, IOHIDValueRef value) {
    IOHIDElementRef elem = IOHIDValueGetElement(value);
    uint32_t usagePage = IOHIDElementGetUsagePage(elem);
    uint32_t usage = IOHIDElementGetUsage(elem);
    CFIndex intValue = IOHIDValueGetIntegerValue(value);
    
    HIDSupport *self = (__bridge HIDSupport *)context;
    
    IOHIDDeviceRef device = (IOHIDDeviceRef)sender;
    self.hidInputValueCount += 1;
    HIDLogFirstValue(device, usagePage, usage, intValue);
    
    // Xbox and KingKong pads arrive as values. The layout is read from the descriptor (XboxHIDLayout.h); the first value
    // of a decoded control opens the send gate, which before #139 was set only by the PlayStation and Switch report parsers.
    // The value is that pad's: it runs with the controller and the player number of the pad it came from.
    HIDPadSlot *slot = [self padSlotForDevice:device];
    [self runWithPadSlot:slot body:^{
        if (isXbox(device)) {
            HIDHandleXboxFamilyValue(self, device, elem, usagePage, usage, intValue, NO);
        } else if (isKingKong(device)) {
            HIDHandleXboxFamilyValue(self, device, elem, usagePage, usage, intValue, YES);
        }
        // A Steam Controller is read from its reports; its values say nothing more.
        if (slot != nil && slot.family != PAD_FAMILY_STEAM && self.controllerDriver == 0) {
            [self sendControllerEvent];
        }
    }];
}

// The trackpads and the motion sensors, for a pad announced with them. Input that is paused, or used as a mouse, lets go of
// what the host holds.
static void HIDSendSteamExtras(HIDSupport *self, HIDPadSlot *pad, const steam_state *state) {
    if (!pad.steamExtras || !pad.announced || pad.player < 0 || !state->full) return;
    PML_INPUT_STREAM_CONTEXT input = HIDInputContext(self);
    if (!HIDValidateInputContext(input, "steam-extras")) return;
    const uint8_t player = (uint8_t)pad.player;
    const BOOL paused = !self.shouldSendInputEvents || self.controller.isMouseMode;

    const steam_state last = pad.steamState;
    const uint32_t touchButtons[2] = {STEAM_LEFT_PAD_TOUCH, STEAM_RIGHT_PAD_TOUCH};
    for (uint32_t i = 0; i < 2; i++) {
        const unsigned bit = 1u << i;
        const BOOL wasDown = (pad.steamTouches & bit) != 0;
        const BOOL down = !paused && (state->buttons & touchButtons[i]) != 0;
        if (!down && !wasDown) continue;
        if (down && wasDown && memcmp(&state->pads[i], &last.pads[i], sizeof(steam_pad)) == 0) continue;
        const uint8_t event = !down ? LI_TOUCH_EVENT_UP : wasDown ? LI_TOUCH_EVENT_MOVE : LI_TOUCH_EVENT_DOWN;
        const steam_touch touch = steam_touch_from_pad(down ? state->pads[i] : last.pads[i], i == 1);
        pad.steamTouches = down ? (pad.steamTouches | bit) : (pad.steamTouches & ~bit);
        HIDDispatchInput(self, input, ^{
            LiSendControllerTouchEventCtx(input, player, event, i, touch.x, touch.y, down ? touch.pressure : 0.0f);
        });
    }

    const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (pad.accelRateHz > 0 && !paused && now - pad.lastAccelSent >= 0.9 / pad.accelRateHz) {
        float accel[3];
        steam_motion(state->accel, STEAM_ACCEL_FULL_SCALE, accel);
        const float x = accel[0], y = accel[1], z = accel[2];
        pad.lastAccelSent = now;
        HIDDispatchInput(self, input, ^{ LiSendControllerMotionEventCtx(input, player, LI_MOTION_TYPE_ACCEL, x, y, z); });
    }
    // The host keeps the last rotation rate it was given, so a pause says zero once.
    const BOOL sendGyro = pad.gyroRateHz > 0 && (paused ? pad.gyroMoving : now - pad.lastGyroSent >= 0.9 / pad.gyroRateHz);
    if (sendGyro) {
        float gyro[3] = {0};
        if (!paused) steam_motion(state->gyro, STEAM_GYRO_FULL_SCALE * self.steamGyroSensitivity, gyro);
        const float x = gyro[0], y = gyro[1], z = gyro[2];
        pad.lastGyroSent = now;
        pad.gyroMoving = !paused;
        HIDDispatchInput(self, input, ^{ LiSendControllerMotionEventCtx(input, player, LI_MOTION_TYPE_GYRO, x, y, z); });
    }
}

static void HIDHandleSteamReport(HIDSupport *self, IOHIDDeviceRef device, const uint8_t *report, CFIndex length) {
    HIDPadSlot *pad = self.currentPad;
    if (pad == nil || length <= 0) return;
    if (steam_is_puck(usbIdFromDevice(device, @kIOHIDProductIDKey))) {
        const steam_wireless wireless = steam_parse_wireless(report, (size_t)length);
        if (wireless != STEAM_WIRELESS_NONE) Log(LOG_I, @"[controller-hid] Steam Controller puck: %s", wireless == STEAM_WIRELESS_CONNECT ? "connected" : "disconnected");
        if (wireless == STEAM_WIRELESS_DISCONNECT) {
            [self resetSteamPad:pad];
            return;
        }
    }
    steam_state state = {0};
    if (!steam_parse_state(report, (size_t)length, &state)) return;

    const struct { uint32_t button; int flag; } map[] = {
        {STEAM_BUTTON_A, A_FLAG}, {STEAM_BUTTON_B, B_FLAG}, {STEAM_BUTTON_X, X_FLAG}, {STEAM_BUTTON_Y, Y_FLAG},
        {STEAM_BUTTON_LB, LB_FLAG}, {STEAM_BUTTON_RB, RB_FLAG}, {STEAM_BUTTON_LS, LS_CLK_FLAG}, {STEAM_BUTTON_RS, RS_CLK_FLAG},
        {STEAM_BUTTON_UP, UP_FLAG}, {STEAM_BUTTON_DOWN, DOWN_FLAG}, {STEAM_BUTTON_LEFT, LEFT_FLAG}, {STEAM_BUTTON_RIGHT, RIGHT_FLAG},
        {STEAM_BUTTON_BACK, BACK_FLAG}, {STEAM_BUTTON_START, PLAY_FLAG}, {STEAM_BUTTON_GUIDE, SPECIAL_FLAG}, {STEAM_BUTTON_QAM, MISC_FLAG},
        {STEAM_BUTTON_R4, PADDLE1_FLAG}, {STEAM_BUTTON_L4, PADDLE2_FLAG}, {STEAM_BUTTON_R5, PADDLE3_FLAG}, {STEAM_BUTTON_L5, PADDLE4_FLAG},
        {STEAM_LEFT_PAD_CLICK | STEAM_RIGHT_PAD_CLICK, TOUCHPAD_FLAG},
    };
    // Shortcuts are evaluated on every button: the whole report is in place first, and releases go before presses, so no
    // combination is seen that the controller never reported.
    uint32_t mapped = 0, pressed = 0;
    for (size_t i = 0; i < sizeof(map) / sizeof(map[0]); i++) {
        mapped |= (uint32_t)map[i].flag;
        if ((state.buttons & map[i].button) != 0) pressed |= (uint32_t)map[i].flag;
    }
    self.controllerShortcutPhysicalButtons = (self.controllerShortcutPhysicalButtons & ~mapped) | pressed;
    self.controller.lastLeftTrigger = state.left_trigger;
    self.controller.lastRightTrigger = state.right_trigger;
    for (int pass = 0; pass < 2; pass++) {
        for (size_t i = 0; i < sizeof(map) / sizeof(map[0]); i++) {
            const BOOL set = (pressed & (uint32_t)map[i].flag) != 0;
            if (set == (pass == 1)) [self updateButtonFlags:map[i].flag state:set];
        }
    }
    // xbox_stick_shape takes HID's vertical axis, up low; this controller has up high.
    const xbox_stick_out left = xbox_stick_shape(xbox_axis_unit(state.left_x, INT16_MIN, INT16_MAX),
        -xbox_axis_unit(state.left_y, INT16_MIN, INT16_MAX), [self xboxStickShapingForRightStick:NO]);
    const xbox_stick_out right = xbox_stick_shape(xbox_axis_unit(state.right_x, INT16_MIN, INT16_MAX),
        -xbox_axis_unit(state.right_y, INT16_MIN, INT16_MAX), [self xboxStickShapingForRightStick:YES]);
    self.controller.lastLeftStickX = left.x;
    self.controller.lastLeftStickY = left.y;
    self.controller.lastRightStickX = right.x;
    self.controller.lastRightStickY = right.y;

    const BOOL first = !pad.reportSeen;
    [self markHIDGamepadReportSeen];
    if (first) {
        [self sendSteamSettings];
    }
    const steam_state last = pad.steamState;
    if (self.controllerDriver == 0) {
        if (first || steam_gamepad_changed(&state, &last)) [self sendControllerEvent];
        HIDSendSteamExtras(self, pad, &state);
    }
    pad.steamState = state;
}

static void HIDHandleReport(HIDSupport *self, IOHIDDeviceRef device, IOHIDReportType type, uint32_t reportID, uint8_t *report,
                            CFIndex reportLength) {
    self.hidInputReportCount += 1;
    HIDLogFirstReport(device, reportID, report, reportLength);
    if (isSteamController(device)) {
        HIDHandleSteamReport(self, device, report, reportLength);
        return;
    }
    if (!isPlayStation(device) && !isNintendo(device)) {
        return;
    };
    
    if (isPS4(device)) {
        PS4StatePacket_t *state = (PS4StatePacket_t *)report;
        switch (report[0]) {
            case k_EPS4ReportIdUsbState:
                state = (PS4StatePacket_t *)(report + 1);
                break;
            case k_EPS4ReportIdBluetoothState1:
            case k_EPS4ReportIdBluetoothState2:
            case k_EPS4ReportIdBluetoothState3:
            case k_EPS4ReportIdBluetoothState4:
            case k_EPS4ReportIdBluetoothState5:
            case k_EPS4ReportIdBluetoothState6:
            case k_EPS4ReportIdBluetoothState7:
            case k_EPS4ReportIdBluetoothState8:
            case k_EPS4ReportIdBluetoothState9:
                // Bluetooth state packets have two additional bytes at the beginning, the first notes if HID is present.
                if (report[1] & 0x80) {
                    state = (PS4StatePacket_t *)(report + 3);
                }
                break;
            default:
                NSLog(@"Unknown PS4 packet: 0x%hhu", report[0]);
                break;
        }
                
        
        UInt8 abxy = state->rgucButtonsHatAndCounter[0] >> 4;
        [self updateButtonFlags:X_FLAG state:(abxy & 0x01) != 0];
        [self updateButtonFlags:A_FLAG state:(abxy & 0x02) != 0];
        [self updateButtonFlags:B_FLAG state:(abxy & 0x04) != 0];
        [self updateButtonFlags:Y_FLAG state:(abxy & 0x08) != 0];
        
        [self handleDpad:state->rgucButtonsHatAndCounter[0] & 0x0F];

        UInt8 otherButtons = state->rgucButtonsHatAndCounter[1];
        [self updateButtonFlags:LB_FLAG state:(otherButtons & 0x01) != 0];
        [self updateButtonFlags:RB_FLAG state:(otherButtons & 0x02) != 0];
        [self updateButtonFlags:BACK_FLAG state:(otherButtons & 0x10) != 0];
        [self updateButtonFlags:PLAY_FLAG state:(otherButtons & 0x20) != 0];
        [self updateButtonFlags:LS_CLK_FLAG state:(otherButtons & 0x40) != 0];
        [self updateButtonFlags:RS_CLK_FLAG state:(otherButtons & 0x80) != 0];

        [self updateButtonFlags:SPECIAL_FLAG state:(state->rgucButtonsHatAndCounter[2] & 0x01) != 0];
        
        self.controller.lastLeftTrigger = state->ucTriggerLeft;
        self.controller.lastRightTrigger = state->ucTriggerRight;

        self.controller.lastLeftStickX = (state->ucLeftJoystickX - 128) * 255 + 1;
        self.controller.lastLeftStickY = (state->ucLeftJoystickY - 128) * -255;
        self.controller.lastRightStickX = (state->ucRightJoystickX - 128) * 255 + 1;
        self.controller.lastRightStickY = (state->ucRightJoystickY - 128) * -255;
        
        [self markHIDGamepadReportSeen];
        if (self.controllerDriver == 0) {

            if (self.lastPS4State.rgucButtonsHatAndCounter[0] != state->rgucButtonsHatAndCounter[0] ||
                self.lastPS4State.rgucButtonsHatAndCounter[1] != state->rgucButtonsHatAndCounter[1] ||
                self.lastPS4State.rgucButtonsHatAndCounter[2] != state->rgucButtonsHatAndCounter[2] ||
                self.lastPS4State.ucTriggerLeft != state->ucTriggerLeft ||
                self.lastPS4State.ucTriggerRight != state->ucTriggerRight ||
                self.lastPS4State.ucLeftJoystickX != state->ucLeftJoystickX ||
                self.lastPS4State.ucLeftJoystickY != state->ucLeftJoystickY ||
                self.lastPS4State.ucRightJoystickX != state->ucRightJoystickX ||
                self.lastPS4State.ucRightJoystickY != state->ucRightJoystickY ||
                0)
            {
                [self sendControllerEvent];
                self.lastPS4State = *state;
            }
        }
    } else if (isNintendo(device)) {
        if (self.waitingForVibrationEnable) {
            if (TICKS_PASSED([self.ticks getTicks], self.startedWaitingForVibrationEnable + 100)) {
                self.vibrationEnableResponded = NO;
                self.waitingForVibrationEnable = NO;
                dispatch_semaphore_signal(self.hidReadSemaphore);
            }
            if (report[0] == k_eSwitchInputReportIDs_SubcommandReply) {
                SwitchSubcommandInputPacket_t *reply = (SwitchSubcommandInputPacket_t *)&report[1];
                if (reply->ucSubcommandID == k_eSwitchSubcommandIDs_EnableVibration && (reply->ucSubcommandAck & 0x80)) {
                    self.vibrationEnableResponded = YES;
                    self.waitingForVibrationEnable = NO;
                    dispatch_semaphore_signal(self.hidReadSemaphore);
                }
            }
        } else {
            if (report[0] == k_eSwitchInputReportIDs_SimpleControllerState) {
                SwitchSimpleStatePacket_t *packet = (SwitchSimpleStatePacket_t *)&report[1];
                
                SInt16 axis;
                
                UInt8 buttons = packet->rgucButtons[0];
                [self updateButtonFlags:Y_FLAG state:(buttons & 0x08) != 0];
                [self updateButtonFlags:B_FLAG state:(buttons & 0x02) != 0];
                [self updateButtonFlags:A_FLAG state:(buttons & 0x01) != 0];
                [self updateButtonFlags:X_FLAG state:(buttons & 0x04) != 0];
                [self updateButtonFlags:LB_FLAG state:(buttons & 0x10) != 0];
                [self updateButtonFlags:RB_FLAG state:(buttons & 0x20) != 0];
                axis = (buttons & 0x40) ? 32767 : -32768;
                self.controller.lastLeftTrigger = axis;
                axis = (buttons & 0x80) ? 32767 : -32768;
                self.controller.lastRightTrigger = axis;
                
                UInt8 otherButtons = packet->rgucButtons[1];
                [self updateButtonFlags:BACK_FLAG state:(otherButtons & 0x01) != 0];
                [self updateButtonFlags:PLAY_FLAG state:(otherButtons & 0x02) != 0];
                [self updateButtonFlags:LS_CLK_FLAG state:(otherButtons & 0x04) != 0];
                [self updateButtonFlags:RS_CLK_FLAG state:(otherButtons & 0x08) != 0];
                
                [self updateButtonFlags:SPECIAL_FLAG state:(otherButtons & 0x10) != 0];
                
                [self handleDpad:packet->ucStickHat];

                axis = (short)(packet->sJoystickLeft[0] - INT_MAX);
                self.controller.lastLeftStickX = axis;
                axis = (short)(packet->sJoystickLeft[1] - INT_MAX);
                self.controller.lastLeftStickY = axis;
                axis = (short)(packet->sJoystickRight[0] - INT_MAX);
                self.controller.lastRightStickX = axis;
                axis = (short)(packet->sJoystickRight[1] - INT_MAX);
                self.controller.lastRightStickY = axis;
                
                [self markHIDGamepadReportSeen];
                if (self.controllerDriver == 0) {
                    
                    if (self.lastSimpleSwitchState.rgucButtons[0] != packet->rgucButtons[0] ||
                        self.lastSimpleSwitchState.rgucButtons[1] != packet->rgucButtons[1] ||
                        self.lastSimpleSwitchState.ucStickHat != packet->ucStickHat ||
                        self.lastSimpleSwitchState.sJoystickLeft[0] != packet->sJoystickLeft[0] ||
                        self.lastSimpleSwitchState.sJoystickLeft[1] != packet->sJoystickLeft[1] ||
                        self.lastSimpleSwitchState.sJoystickRight[0] != packet->sJoystickRight[0] ||
                        self.lastSimpleSwitchState.sJoystickRight[1] != packet->sJoystickRight[1] ||
                        0)
                    {
                        [self sendControllerEvent];
                        self.lastSimpleSwitchState = *packet;
                    }
                }
            } else if (report[0] == k_eSwitchInputReportIDs_FullControllerState) {
                SwitchStatePacket_t *packet = (SwitchStatePacket_t *)&report[1];
                
                SInt16 axis;
                
                UInt8 buttons = packet->controllerState.rgucButtons[0];
                [self updateButtonFlags:Y_FLAG state:(buttons & 0x02) != 0];
                [self updateButtonFlags:B_FLAG state:(buttons & 0x08) != 0];
                [self updateButtonFlags:A_FLAG state:(buttons & 0x04) != 0];
                [self updateButtonFlags:X_FLAG state:(buttons & 0x01) != 0];
                [self updateButtonFlags:RB_FLAG state:(buttons & 0x40) != 0];
                axis = (buttons & 0x80) ? 32767 : -32768;
                self.controller.lastRightTrigger = axis;
                
                UInt8 otherButtons = packet->controllerState.rgucButtons[1];
                [self updateButtonFlags:BACK_FLAG state:(otherButtons & 0x01) != 0];
                [self updateButtonFlags:PLAY_FLAG state:(otherButtons & 0x02) != 0];
                [self updateButtonFlags:LS_CLK_FLAG state:(otherButtons & 0x08) != 0];
                [self updateButtonFlags:RS_CLK_FLAG state:(otherButtons & 0x04) != 0];
                
                [self updateButtonFlags:SPECIAL_FLAG state:(otherButtons & 0x10) != 0];
                
                UInt8 otherOtherButtons = packet->controllerState.rgucButtons[2];
                [self updateButtonFlags:DOWN_FLAG state:(otherOtherButtons & 0x01) != 0];
                [self updateButtonFlags:UP_FLAG state:(otherOtherButtons & 0x02) != 0];
                [self updateButtonFlags:RIGHT_FLAG state:(otherOtherButtons & 0x04) != 0];
                [self updateButtonFlags:LEFT_FLAG state:(otherOtherButtons & 0x08) != 0];
                [self updateButtonFlags:LB_FLAG state:(otherOtherButtons & 0x40) != 0];
                axis = (otherOtherButtons & 0x80) ? 32767 : -32768;
                self.controller.lastLeftTrigger = axis;
                
                axis = packet->controllerState.rgucJoystickLeft[0] | ((packet->controllerState.rgucJoystickLeft[1] & 0xF) << 8);
                self.controller.lastLeftStickX = MAX(MIN((axis - 2048) * 24, INT16_MAX), INT16_MIN);
                axis = ((packet->controllerState.rgucJoystickLeft[1] & 0xF0) >> 4) | (packet->controllerState.rgucJoystickLeft[2] << 4);
                self.controller.lastLeftStickY = MAX(MIN((axis - 2048) * 24, INT16_MAX), INT16_MIN);
                axis = packet->controllerState.rgucJoystickRight[0] | ((packet->controllerState.rgucJoystickRight[1] & 0xF) << 8);
                self.controller.lastRightStickX = MAX(MIN((axis - 2048) * 24, INT16_MAX), INT16_MIN);
                axis = ((packet->controllerState.rgucJoystickRight[1] & 0xF0) >> 4) | (packet->controllerState.rgucJoystickRight[2] << 4);
                self.controller.lastRightStickY = MAX(MIN((axis - 2048) * 24, INT16_MAX), INT16_MIN);
                
                [self markHIDGamepadReportSeen];
                if (self.controllerDriver == 0) {
                    
                    if (self.lastSwitchState.controllerState.rgucButtons[0] != packet->controllerState.rgucButtons[0] ||
                        self.lastSwitchState.controllerState.rgucButtons[1] != packet->controllerState.rgucButtons[1] ||
                        self.lastSwitchState.controllerState.rgucButtons[2] != packet->controllerState.rgucButtons[2] ||
                        self.lastSwitchState.controllerState.rgucJoystickLeft[0] != packet->controllerState.rgucJoystickLeft[0] ||
                        self.lastSwitchState.controllerState.rgucJoystickLeft[1] != packet->controllerState.rgucJoystickLeft[1] ||
                        self.lastSwitchState.controllerState.rgucJoystickRight[0] != packet->controllerState.rgucJoystickRight[0] ||
                        self.lastSwitchState.controllerState.rgucJoystickRight[1] != packet->controllerState.rgucJoystickRight[1] ||
                        0)
                    {
                        [self sendControllerEvent];
                        self.lastSwitchState = *packet;
                    }
                }
            }
        }
    }
}

void myHIDReportCallback (
                          void * _Nullable        context,
                          IOReturn                result,
                          void * _Nullable        sender,
                          IOHIDReportType         type,
                          uint32_t                reportID,
                          uint8_t *               report,
                          CFIndex                 reportLength) {
    HIDSupport *self = (__bridge HIDSupport *)context;
    IOHIDDeviceRef device = (IOHIDDeviceRef)sender;
    // A report is that pad's: it runs with the controller and the player number of the pad it came from.
    [self runWithPadSlot:[self padSlotForDevice:device] body:^{
        HIDHandleReport(self, device, type, reportID, report, reportLength);
    }];
}

void myHIDDeviceMatchingCallback(void * _Nullable        context,
                                IOReturn                result,
                                void * _Nullable        sender,
                                IOHIDDeviceRef          device) {
    HIDSupport *self = (__bridge HIDSupport *)context;

    @synchronized(self) { self.hidGamepadDeviceCount += 1; }
    HIDLogMatchedDevice(device);
    if (isXbox(device)) (void)HIDXboxPadStateFor(device, NO);
    else if (isKingKong(device)) (void)HIDXboxPadStateFor(device, YES);
    (void)[self padSlotForDevice:device];
    if (isSteamController(device)) [self startSteamSettingsTimer];
    [self rumbleSync];
}

void myHIDDeviceRemovalCallback(void * _Nullable        context,
                                IOReturn                result,
                                void * _Nullable        sender,
                                IOHIDDeviceRef          device) {
    HIDSupport *self = (__bridge HIDSupport *)context;

    Log(LOG_I, @"[hid-diag] removed vid=%@ pid=%@", HIDDeviceHexProperty(device, CFSTR(kIOHIDVendorIDKey)),
        HIDDeviceHexProperty(device, CFSTR(kIOHIDProductIDKey)));
    HIDXboxForgetDevice(device);
    @synchronized(self) {
        if (self.hidGamepadDeviceCount > 0) self.hidGamepadDeviceCount -= 1;
    }
    [self.gamepadMenuTimer invalidate];
    self.gamepadMenuTimer = nil;
    self.gamepadMenuPressed = NO;
    self.controller.menuGesture = (ControllerMenuGesture){0};
    // The pad that went away frees its own number and its own virtual pad on the host; the others stay.
    HIDPadSlot *gone = [self takePadSlotForDevice:device];
    if (gone != nil) [self retirePadSlot:gone];
}


- (void)refreshGamepadMouseModeConfiguration {
    BOOL mouseEnabled = [SettingsClass gamepadMouseModeFor:self.host.uuid];
    BOOL mouseChanged = mouseEnabled != self.gamepadMouseModeEnabled;
    BOOL gestureEnabled = [SettingsClass gamepadMouseModeLongPressMenuFor:self.host.uuid];
    if (mouseEnabled != self.gamepadMouseModeEnabled ||
        gestureEnabled != self.gamepadMouseModeLongPressMenuEnabled) {
        ControllerMenuGesture gesture = self.controller.menuGesture;
        ControllerMenuGestureInterrupt(&gesture, self.gamepadMenuPressed);
        self.controller.menuGesture = gesture;
        [self.gamepadMenuTimer invalidate];
        self.gamepadMenuTimer = nil;
    }
    self.gamepadMouseModeEnabled = mouseEnabled;
    self.gamepadMouseModeLongPressMenuEnabled = gestureEnabled;
    if (mouseChanged && !mouseEnabled) [self setGamepadMouseModeActive:NO];
    if (self.controllerDriver == 0) [self sendControllerEvent];
}

- (void)refreshControllerShortcutOutput {
    // HIDSupport also lives alongside the GameController backend; it must not
    // send gamepad packets unless HID owns gamepad input.
    if (self.controllerDriver == 0) [self sendControllerEvent];
}
- (void)toggleControllerMouseModeForPlayer:(unsigned short)player {
    for (HIDPadSlot *slot in self.padSlots) {
        if (slot.player != player) continue;
        self.menuOwner = slot.controller;
        [self setGamepadMouseModeActive:!self.controller.isMouseMode];
        return;
    }
}


- (void)setGamepadMouseModeActive:(BOOL)active {
    if (self.controller.isMouseMode == active) return;
    BOOL resumePad = !active && self.mouseOwner != nil;
    PML_INPUT_STREAM_CONTEXT input = HIDInputContext(self);
    int heldMouseButtons = self.controller.lastMouseModeButtonFlags;
    if (input && self.shouldSendInputEvents) {
        // Mouse mode silences every pad, so each pad the host knows lets go of what it holds.
        NSMutableArray<NSNumber *> *players = [NSMutableArray array];
        if (active && ds5_hid_may_send(self.hidGamepadReportSeen)) {
            for (HIDPadSlot *slot in self.padSlots) {
                if (slot.reportSeen && slot.player >= 0 && slot.announced) [players addObject:@(slot.player)];
            }
        }
        const unsigned activeMask = [self hidActiveMaskFor:self.currentPad];
        HIDDispatchInput(self, input, ^{
            if (heldMouseButtons & A_FLAG)
                LiSendMouseButtonEventCtx(input, BUTTON_ACTION_RELEASE, BUTTON_LEFT);
            if (heldMouseButtons & B_FLAG)
                LiSendMouseButtonEventCtx(input, BUTTON_ACTION_RELEASE, BUTTON_RIGHT);
            for (NSNumber *player in players)
                LiSendMultiControllerEventCtx(input, player.shortValue, activeMask, 0, 0, 0, 0, 0, 0, 0);
        });
    }
    self.mouseOwner = active ? (self.menuOwner ?: self.currentPad.controller) : nil;
    Controller *owner = self.mouseOwner;
    self.mouseStick = NSMakePoint(owner.lastRightStickX, owner.lastRightStickY);
    self.controller.isMouseMode = active;
    self.controller.lastMouseModeButtonFlags = 0;
    if (!active) self.controller.lastButtonFlags |= heldMouseButtons & (A_FLAG | B_FLAG);
    self.controller.primaryTouchActive = NO;
    self.controller.secondaryTouchActive = NO;
    self.controller.trackpadMouseAccumulatedX = 0;
    self.controller.trackpadMouseAccumulatedY = 0;
    self.controller.trackpadScrollAccumulatedY = 0;
    self.controller.trackpadMouseButton = 0;
    [[NSNotificationCenter defaultCenter] postNotificationName:HIDMouseModeToggledNotification
        object:nil userInfo:@{@"enabled": @(active)}];
    if (resumePad && self.controllerDriver == 0) [self sendControllerEvent];
}

- (void)updateGamepadMenuGesture {
    // With the shortcut runtime attached, Menu long-press is one of its bindings.
    BOOL enabled = self.controllerShortcutHandler == nil && self.gamepadMouseModeLongPressMenuEnabled &&
        self.controllerDriver == 0 && self.shouldSendInputEvents;
    ControllerMenuGesture gesture = self.controller.menuGesture;
    double now = NSProcessInfo.processInfo.systemUptime;
    BOOL toggle = ControllerMenuGestureUpdate(&gesture, enabled, self.gamepadMenuPressed, now);
    self.controller.menuGesture = gesture;
    if (!gesture.tracking || gesture.consumed || gesture.blockedUntilRelease) {
        [self.gamepadMenuTimer invalidate];
        self.gamepadMenuTimer = nil;
    } else if (self.gamepadMenuTimer == nil) {
        // Some HID devices send only button edges. A one-shot timer also
        // completes their hold without requiring another device report.
        __weak HIDSupport *weakSelf = self;
        self.gamepadMenuTimer = [NSTimer timerWithTimeInterval:MAX(0.001, 2.0 - (now - gesture.began))
            repeats:NO block:^(NSTimer *timer) {
                HIDSupport *strongSelf = weakSelf;
                strongSelf.gamepadMenuTimer = nil;
                [strongSelf updateGamepadMenuGesture];
            }];
        [[NSRunLoop mainRunLoop] addTimer:self.gamepadMenuTimer forMode:NSRunLoopCommonModes];
    }
    if (toggle) {
        self.controller.lastButtonFlags &= ~PLAY_FLAG;
        [self setGamepadMouseModeActive:!self.controller.isMouseMode];
    }
}

- (void)updateButtonFlags:(int)flag state:(BOOL)set {
    if (set) self.controllerShortcutPhysicalButtons |= flag;
    else self.controllerShortcutPhysicalButtons &= ~flag;
    uint64_t routing = [self evaluateControllerShortcuts];
    if (ControllerShortcutProtocolMask(ControllerShortcutRouteConsumed(routing)) & flag) set = NO;
    if (flag == PLAY_FLAG) {
        if (set) self.menuOwner = self.controller;
        self.gamepadMenuPressed = set;
        [self updateGamepadMenuGesture];
        set = set && !self.controller.menuGesture.consumed;
    }
    
    // Mouse Click Logic
    if (self.controller.isMouseMode) {
        if (self.controller != self.mouseOwner) return;
        if (flag == A_FLAG) {
            // Left Click
            BOOL wasPressed = (self.controller.lastMouseModeButtonFlags & A_FLAG) != 0;
            if (set == wasPressed) return;
            if (set) self.controller.lastMouseModeButtonFlags |= A_FLAG;
            else self.controller.lastMouseModeButtonFlags &= ~A_FLAG;
            if (set) {
                 PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
                 if (!inputCtx) {
                     return;
                 }
                HIDDispatchInput(self, inputCtx, ^{ LiSendMouseButtonEventCtx(inputCtx, BUTTON_ACTION_PRESS, BUTTON_LEFT); });
            } else {
                 PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
                 if (!inputCtx) {
                     return;
                 }
                 HIDDispatchInput(self, inputCtx, ^{ LiSendMouseButtonEventCtx(inputCtx, BUTTON_ACTION_RELEASE, BUTTON_LEFT); });
            }
            return; // Don't set flag
        }
        if (flag == B_FLAG) {
            // Right Click
            BOOL wasPressed = (self.controller.lastMouseModeButtonFlags & B_FLAG) != 0;
            if (set == wasPressed) return;
            if (set) self.controller.lastMouseModeButtonFlags |= B_FLAG;
            else self.controller.lastMouseModeButtonFlags &= ~B_FLAG;
            if (set) {
                 PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
                 if (!inputCtx) {
                     return;
                 }
                 HIDDispatchInput(self, inputCtx, ^{ LiSendMouseButtonEventCtx(inputCtx, BUTTON_ACTION_PRESS, BUTTON_RIGHT); });
            } else {
                 PML_INPUT_STREAM_CONTEXT inputCtx = HIDInputContext(self);
                 if (!inputCtx) {
                     return;
                 }
                 HIDDispatchInput(self, inputCtx, ^{ LiSendMouseButtonEventCtx(inputCtx, BUTTON_ACTION_RELEASE, BUTTON_RIGHT); });
            }
            return; // Don't set flag
        }
    }

    if (set) {
        self.controller.lastButtonFlags |= flag;
    } else {
        self.controller.lastButtonFlags &= ~flag;
    }
    
    // Gamepad Quit Combo (Start + Select + LB + RB)
    int quitCombo = PLAY_FLAG | BACK_FLAG | LB_FLAG | RB_FLAG;
    if (self.controllerShortcutHandler == nil && (self.controller.lastButtonFlags & quitCombo) == quitCombo) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:HIDGamepadQuitNotification object:nil];
        });
        self.controller.lastButtonFlags = 0;
    }
}

- (NSString *)hidDiagnosticSummary {
    return [NSString stringWithFormat:@"HID side: Input Monitoring (ListenEvent)=%s, IOHIDManagerOpen=0x%x, matched devices=%ld, input values=%lu, input reports=%lu, parsed report seen=%d",
            HIDAccessName(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)), (unsigned)self.hidManagerOpenResult,
            (long)self.hidGamepadDeviceCount, (unsigned long)self.hidInputValueCount, (unsigned long)self.hidInputReportCount,
            self.hidGamepadReportSeen ? 1 : 0];
}

// Turns off the Steam Controller's own mouse and keyboard, and keeps them off for as long as the manager runs.
- (void)startSteamSettingsTimer {
    [self sendSteamSettings];
    if (self.steamSettingsTimer != nil) return;
    __weak HIDSupport *weakSelf = self;
    self.steamSettingsTimer = [NSTimer timerWithTimeInterval:STEAM_SETTINGS_INTERVAL_SECONDS repeats:YES block:^(NSTimer *timer) {
        [weakSelf sendSteamSettings];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.steamSettingsTimer forMode:NSRunLoopCommonModes];
}

// The trackpads and the motion sensors make the host emulate a PlayStation pad, which changes what a game shows. They are
// announced only when that is the host controller type the user chose.
- (void)describeSteamPad:(HIDPadSlot *)pad wireType:(unsigned *)wireType buttons:(uint32_t *)buttons capabilities:(uint16_t *)capabilities {
    *buttons |= PADDLE1_FLAG | PADDLE2_FLAG | PADDLE3_FLAG | PADDLE4_FLAG;
    const NSInteger type = [SettingsClass controllerVirtualTypeFor:self.host.uuid];
    pad.steamExtras = type == 2 || type == 3;  // DualShock 4, DualSense
    if (!pad.steamExtras) return;
    *wireType = PAD_WIRE_PLAYSTATION;
    *buttons |= TOUCHPAD_FLAG;
    *capabilities |= LI_CCAP_TOUCHPAD;
    if ([SettingsClass controllerMotionModeFor:self.host.uuid] == 2) return;  // off
    *capabilities |= LI_CCAP_ACCEL | LI_CCAP_GYRO;
    const float sensitivity = [[SettingsClass dualSenseClientValuesFor:self.host.uuid][@"gyroSensitivity"] floatValue];
    self.steamGyroSensitivity = sensitivity > 0.0f ? sensitivity : 1.0f;
}

- (void)setMotionEventState:(unsigned short)controllerNumber motionType:(unsigned char)motionType reportRateHz:(unsigned short)reportRateHz {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (HIDPadSlot *slot in self.padSlots) {
            if (!slot.steamExtras || slot.player != controllerNumber) continue;
            if (motionType == LI_MOTION_TYPE_GYRO) slot.gyroRateHz = reportRateHz;
            else if (motionType == LI_MOTION_TYPE_ACCEL) slot.accelRateHz = reportRateHz;
            Log(LOG_I, @"[controller-hid] host motion request player=%hu type=%u rate=%huHz", controllerNumber, (unsigned)motionType, reportRateHz);
            [self sendSteamSettings];
        }
    });
}

// The controller left its puck: its interface stays, ready for the next one.
- (void)resetSteamPad:(HIDPadSlot *)pad {
    if (!pad.reportSeen) return;
    [self retirePadSlot:pad];
    self.controllerShortcutPhysicalButtons = 0;
    pad.controller.lastButtonFlags = 0;
    pad.controller.lastLeftTrigger = pad.controller.lastRightTrigger = 0;
    pad.controller.lastLeftStickX = pad.controller.lastLeftStickY = 0;
    pad.controller.lastRightStickX = pad.controller.lastRightStickY = 0;
    if (self.menuOwner == pad.controller) {
        [self.gamepadMenuTimer invalidate];
        self.gamepadMenuTimer = nil;
        self.gamepadMenuPressed = NO;
        self.menuOwner = nil;
        pad.controller.menuGesture = (ControllerMenuGesture){0};
    }
    pad.announced = pad.reportSeen = pad.steamExtras = pad.gyroMoving = NO;
    pad.steamState = (steam_state){0};
    pad.steamTouches = 0;
    pad.gyroRateHz = pad.accelRateHz = 0;
}

- (void)sendSteamSettings {
    if (self.hidManager == NULL || self.controllerDriver != 0) return;
    if (self.steamSettingsQueue == nil) self.steamSettingsQueue = dispatch_queue_create("steamSettingsQueue", nil);
    NSSet *devices = CFBridgingRelease(IOHIDManagerCopyDevices(self.hidManager));
    for (id object in devices) {
        IOHIDDeviceRef device = (__bridge IOHIDDeviceRef)object;
        if (!isSteamController(device)) continue;
        HIDPadSlot *slot = [self padSlotForDevice:device];
        // An interface of a puck with no controller behind it has nobody to answer.
        if (!slot.reportSeen && steam_is_puck(usbIdFromDevice(device, @kIOHIDProductIDKey))) continue;
        const steam_imu imu = !slot.steamExtras ? STEAM_IMU_KEEP : slot.gyroRateHz > 0 || slot.accelRateHz > 0 ? STEAM_IMU_ON : STEAM_IMU_OFF;
        // Over Bluetooth the call waits for the controller, so it stays off the main thread.
        dispatch_async(self.steamSettingsQueue, ^{
            uint8_t report[STEAM_SETTINGS_REPORT_LENGTH];
            steam_build_settings(report, imu);
            const IOReturn result = IOHIDDeviceSetReport((__bridge IOHIDDeviceRef)object, kIOHIDReportTypeFeature, report[0], report, sizeof(report));
            if (result != kIOReturnSuccess) Log(LOG_W, @"[controller-hid] Steam Controller settings report failed: 0x%x", (unsigned)result);
        });
    }
}

- (void)setupHidManager {
    // Asked before the open: the open itself requests access on the process's behalf when it was never decided (IOHIDLib.h).
    const IOHIDAccessType listenAccess = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent);
    self.hidManager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    const IOReturn openResult = IOHIDManagerOpen(self.hidManager, kIOHIDOptionsTypeNone);
    self.hidManagerOpenResult = (int)openResult;
    Log(openResult == kIOReturnSuccess ? LOG_I : LOG_W,
        @"[hid-diag] IOHIDManagerOpen=0x%x, Input Monitoring (ListenEvent) before open=%s, after open=%s",
        (unsigned)openResult, HIDAccessName(listenAccess), HIDAccessName(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)));
    
    NSArray *matches = @[
                         @{@kIOHIDDeviceUsagePageKey: @(kHIDPage_GenericDesktop), @kIOHIDDeviceUsageKey: @(kHIDUsage_GD_Joystick)},
                         @{@kIOHIDDeviceUsagePageKey: @(kHIDPage_GenericDesktop), @kIOHIDDeviceUsageKey: @(kHIDUsage_GD_GamePad)},
                         @{@kIOHIDDeviceUsagePageKey: @(kHIDPage_GenericDesktop), @kIOHIDDeviceUsageKey: @(kHIDUsage_GD_MultiAxisController)},
                         // The Steam Controller declares itself as a mouse.
                         @{@kIOHIDVendorIDKey: @(STEAM_VENDOR_ID), @kIOHIDProductIDKey: @(STEAM_PRODUCT_USB), @kIOHIDDeviceUsagePageKey: @(STEAM_USAGE_PAGE)},
                         @{@kIOHIDVendorIDKey: @(STEAM_VENDOR_ID), @kIOHIDProductIDKey: @(STEAM_PRODUCT_BLE)},
                         @{@kIOHIDVendorIDKey: @(STEAM_VENDOR_ID), @kIOHIDProductIDKey: @(STEAM_PRODUCT_PUCK), @kIOHIDDeviceUsagePageKey: @(STEAM_USAGE_PAGE)},
                         @{@kIOHIDVendorIDKey: @(STEAM_VENDOR_ID), @kIOHIDProductIDKey: @(STEAM_PRODUCT_PUCK_NEREID), @kIOHIDDeviceUsagePageKey: @(STEAM_USAGE_PAGE)},
                         ];
    IOHIDManagerSetDeviceMatchingMultiple(self.hidManager, (__bridge CFArrayRef)matches);
    
    IOHIDManagerRegisterInputValueCallback(self.hidManager, myHIDCallback, (__bridge void * _Nullable)(self));
    IOHIDManagerRegisterInputReportCallback(self.hidManager, myHIDReportCallback, (__bridge void * _Nullable)(self));
    IOHIDManagerRegisterDeviceMatchingCallback(self.hidManager, myHIDDeviceMatchingCallback, (__bridge void * _Nullable)(self));
    IOHIDManagerRegisterDeviceRemovalCallback(self.hidManager, myHIDDeviceRemovalCallback, (__bridge void * _Nullable)(self));
    
    IOHIDManagerScheduleWithRunLoop(self.hidManager, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
    
    self.rumbleSemaphore = dispatch_semaphore_create(0);
    self.rumbleQueue = dispatch_queue_create("rumbleQueue", nil);
    
    self.enableVibrationQueue = dispatch_queue_create("enableVibrationQueue", nil);

    self.hidReadSemaphore = dispatch_semaphore_create(0);

    __weak typeof(self) weakSelf = self;
    dispatch_async(self.rumbleQueue, ^{
        [weakSelf runRumbleLoop];
    });

    IOHIDDeviceRef device = [self getFirstDevice];
    if (device != nil) {
        if (isNintendo(device)) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), self.enableVibrationQueue, ^{
                if (![self setVibrationEnabled:1]) {
                    NSLog(@"Couldn't enable vibration");
                }
            });
        }
    }
}

- (void)tearDownHidManager {
    // Ensure we're on the main thread for RunLoop operations
    if (![NSThread isMainThread]) {
        dispatch_sync(dispatch_get_main_queue(), ^{
            [self tearDownHidManagerOnMainThread];
        });
    } else {
        [self tearDownHidManagerOnMainThread];
    }
}

- (void)tearDownHidManagerOnMainThread {
    [self.steamSettingsTimer invalidate];
    self.steamSettingsTimer = nil;
    for (HIDPadSlot *slot in self.padSlots) {
        if (slot.steamRumbleTimer) dispatch_source_cancel(slot.steamRumbleTimer);
        slot.steamRumbleTimer = nil;
    }
    [self.gamepadMenuTimer invalidate];
    self.gamepadMenuTimer = nil;
    self.gamepadMenuPressed = NO;
    self.controller.menuGesture = (ControllerMenuGesture){0};
    [self tearDownCoreHIDMouseDriver];

    [[NSNotificationCenter defaultCenter] removeObserver:self.mouseConnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:self.mouseDisconnectObserver];
    self.mouseConnectObserver = nil;
    self.mouseDisconnectObserver = nil;

    for (GCMouse *mouse in GCMouse.mice) {
        [self unregisterMouseCallbacks:mouse];
    }

    if (self.displayLink != NULL) {
        CVDisplayLinkStop(self.displayLink);
        CVDisplayLinkRelease(self.displayLink);
        self.displayLink = NULL;
    }

    self.closeRumble = YES;
    self.isRumbleTimer = NO;
    dispatch_semaphore_signal(self.rumbleSemaphore);

    self.rumbleQueue = nil;

    if (self.hidManager != NULL) {
        IOHIDManagerUnscheduleFromRunLoop(self.hidManager, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
        IOHIDManagerClose(self.hidManager, kIOHIDOptionsTypeNone);
        CFRelease(self.hidManager);
        self.hidManager = NULL;
    }
}


@end
