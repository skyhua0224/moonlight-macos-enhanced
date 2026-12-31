#import "HIDSupport_Internal.h"
#import "PadIdentity.h"

@implementation HIDSupport (SteamSettings)

- (BOOL)needsSteamSettings:(HIDPadSlot *)slot {
    if (!self.inputContext || self.controllerDriver != 0 || self.steamSleeping || slot.family != PAD_FAMILY_STEAM) return NO;
    return slot.reportSeen || !steam_is_puck(usbIdFromDevice((IOHIDDeviceRef)slot.device, @kIOHIDProductIDKey));
}

- (void)steamPowerChanged:(NSNotification *)notification {
    self.steamSleeping = [notification.name isEqualToString:NSWorkspaceWillSleepNotification];
    if (self.steamSleeping) {
        for (HIDPadSlot *slot in self.padSlots) {
            if (slot.family == PAD_FAMILY_STEAM && slot.reportSeen)
                [self runWithPadSlot:slot body:^{ [self resetSteamPad:slot]; }];
        }
    }
    [self sendSteamSettings];
}

- (void)sendSteamSettings {
    BOOL active = NO;
    for (HIDPadSlot *slot in self.padSlots) {
        if (slot.family != PAD_FAMILY_STEAM) continue;
        slot.steamWrite = nil;
        if (!self.hidManager || ![self needsSteamSettings:slot]) continue;
        active = YES;
        if (!self.steamSettingsQueue) self.steamSettingsQueue = dispatch_queue_create("steamSettingsQueue", nil);
        const steam_imu imu = !slot.steamExtras ? STEAM_IMU_KEEP : slot.gyroRateHz || slot.accelRateHz ? STEAM_IMU_ON : STEAM_IMU_OFF;
        id object = (__bridge id)(IOHIDDeviceRef)slot.device;
        slot.steamWrite = [NSObject new];
        __weak NSObject *pending = slot.steamWrite;
        dispatch_async(self.steamSettingsQueue, ^{
            if (!pending) return;
            uint8_t report[STEAM_SETTINGS_REPORT_LENGTH];
            steam_build_settings(report, imu);
            const IOReturn result = IOHIDDeviceSetReport((__bridge IOHIDDeviceRef)object, kIOHIDReportTypeFeature, report[0], report, sizeof(report));
            if (result != kIOReturnSuccess) Log(LOG_W, @"[controller-hid] Steam Controller settings report failed: 0x%x", (unsigned)result);
        });
    }
    if (!active) {
        [self.steamSettingsTimer invalidate];
        self.steamSettingsTimer = nil;
    } else if (!self.steamSettingsTimer) {
        __weak HIDSupport *weakSelf = self;
        self.steamSettingsTimer = [NSTimer timerWithTimeInterval:STEAM_SETTINGS_INTERVAL_SECONDS repeats:YES block:^(NSTimer *timer) {
            [weakSelf sendSteamSettings];
        }];
        [[NSRunLoop mainRunLoop] addTimer:self.steamSettingsTimer forMode:NSRunLoopCommonModes];
    }
}

@end
