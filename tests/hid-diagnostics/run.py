#!/usr/bin/env python3
"""HID delivery diagnostics (#139): does the log a user sends say what IOHIDManager saw?

Extracts the real diagnostics helpers from Limelight/Input/HIDSupport.m (and the VID/PID predicates from
HIDSupport_Internal.h) into a small harness, runs them against every HID device this Mac has and against a made-up
value/report stream, and checks the lines they write:
  * one "[hid-diag] matched vid=0x.... pid=0x.... version=... transport=... product=... primary=... parser=... deviceOpen=0x.. descriptor=N bytes, buttons=[..] other=[..]"
    line and one descriptor line per device, with the device-open result;
  * the first value of each (device, page, usage) and the first report of each device are logged once, not on every callback.

  python3 tests/hid-diagnostics/run.py [--root <tree>]
Needs macOS. With no HID device on the machine the device checks are skipped (reported, not failed).
"""
import argparse
import subprocess
import sys
import tempfile
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("--root", default=str(Path(__file__).resolve().parents[2]))
args = parser.parse_args()
root = Path(args.root)

hid = (root / "Limelight/Input/HIDSupport.m").read_text()
header = (root / "Limelight/Input/HIDSupport_Internal.h").read_text()
steam_layout = (root / "Limelight/Input/SteamHIDLayout.h").read_text().replace("#pragma once\n", "")

begin = hid.index("// ---- HID delivery diagnostics (#139)")
end = hid.index("void myHIDCallback(")
helpers = hid[begin:end]
ids_begin = header.index("static inline UInt16 usbIdFromDevice")
ids_end = header.index("static inline PML_INPUT_STREAM_CONTEXT")
predicates = header[ids_begin:ids_end]

harness = r'''
#import <Foundation/Foundation.h>
#import <IOKit/hid/IOHIDLib.h>
#import <IOKit/hidsystem/IOHIDLib.h>

typedef enum { LOG_D, LOG_I, LOG_W, LOG_E } LogLevel;
static NSMutableArray<NSString *> *gLog;
void Log(LogLevel level, NSString *fmt, ...) {
    va_list args; va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    [gLog addObject:line];
}

''' + steam_layout + predicates + helpers + r'''
static int failures = 0;
#define CHECK(cond) do { if (!(cond)) { printf("    FAIL: %s\n", #cond); failures++; } } while (0)

static int count(NSString *needle) {
    int n = 0;
    for (NSString *line in gLog) if ([line containsString:needle]) n++;
    return n;
}

int main(void) {
    @autoreleasepool {
        gLog = [NSMutableArray array];
        IOHIDManagerRef manager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
        IOHIDManagerSetDeviceMatching(manager, NULL);
        const IOReturn opened = IOHIDManagerOpen(manager, kIOHIDOptionsTypeNone);
        printf("IOHIDManagerOpen=0x%x, Input Monitoring=%s\n", (unsigned)opened, HIDAccessName(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)));
        NSArray *devices = CFBridgingRelease(IOHIDManagerCopyDevices(manager) ? (CFArrayRef)CFSetCopyValuesArray : NULL);
        (void)devices;
        CFSetRef set = IOHIDManagerCopyDevices(manager);
        NSMutableArray *list = [NSMutableArray array];
        if (set != NULL) {
            CFIndex n = CFSetGetCount(set);
            const void **values = malloc(sizeof(void *) * (size_t)n);
            CFSetGetValues(set, values);
            for (CFIndex i = 0; i < n; i++) [list addObject:(__bridge id)values[i]];
            free(values);
            CFRelease(set);
        }
        printf("%lu HID device(s)\n", (unsigned long)list.count);
        IOHIDDeviceRef first = NULL;
        for (id object in list) {
            IOHIDDeviceRef device = (__bridge IOHIDDeviceRef)object;
            if (first == NULL) first = device;
            HIDLogMatchedDevice(device);
        }
        for (NSString *line in gLog) printf("    log: %s\n", line.UTF8String);
        if (list.count == 0) {
            printf("SKIP: no HID device here, device lines not checked\n");
        } else {
            CHECK(count(@"[hid-diag] matched vid=") == (int)list.count);
            CHECK(count(@"[hid-diag] descriptor vid=") == (int)list.count);
            CHECK(count(@" deviceOpen=0x") == (int)list.count);
            CHECK(count(@" transport=") == (int)list.count);
            CHECK(count(@" buttons=[") == (int)list.count);
            CHECK(count(@" parser=") == (int)list.count);
            for (NSString *line in gLog) {
                CHECK(![line.lowercaseString containsString:@"serial"]);   // no serial number or other per-unit identifier
                CHECK(line.length < 2000);                                  // a keyboard's hundreds of usages are summarised
            }
        }

        // Value and report logging: once per (device, page, usage) and once per device, whatever the callback rate.
        if (first != NULL) {
            gLog = [NSMutableArray array];
            for (int i = 0; i < 1000; i++) HIDLogFirstValue(first, 0x01, 0x30, i);
            HIDLogFirstValue(first, 0x09, 0x04, 1);
            HIDLogFirstValue(first, 0x01, 0x30, 5);
            CHECK(count(@"[hid-diag] first value") == 2);
            uint8_t report[40]; for (int i = 0; i < 40; i++) report[i] = (uint8_t)i;
            for (int i = 0; i < 1000; i++) HIDLogFirstReport(first, 1, report, 40);
            CHECK(count(@"[hid-diag] first report") == 1);
            CHECK(count(@"bytes=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f...") == 1);   // 32 bytes, then "..."
            for (NSString *line in gLog) printf("    log: %s\n", line.UTF8String);
        }
        CHECK(strcmp(HIDAccessName(kIOHIDAccessTypeGranted), "granted") == 0);
        CHECK(strcmp(HIDAccessName(kIOHIDAccessTypeDenied), "denied") == 0);
        CHECK(strcmp(HIDAccessName(kIOHIDAccessTypeUnknown), "unknown") == 0);
        IOHIDManagerClose(manager, kIOHIDOptionsTypeNone);
        printf(failures ? "FAIL: %d check(s) failed\n" : "PASS: HID diagnostics\n", failures);
    }
    return failures ? 1 : 0;
}
'''
# the made-up line above that bridges a CFSetCopyValuesArray is not needed
harness = harness.replace("        NSArray *devices = CFBridgingRelease(IOHIDManagerCopyDevices(manager) ? (CFArrayRef)CFSetCopyValuesArray : NULL);\n        (void)devices;\n", "")

with tempfile.TemporaryDirectory() as tmp:
    out = Path(tmp) / "hid-diagnostics"
    source = Path(tmp) / "harness.m"
    source.write_text(harness)
    cmd = ["xcrun", "clang", "-fobjc-arc", "-Wno-deprecated-declarations", "-framework", "Foundation", "-framework", "IOKit",
           "-o", str(out), str(source)]
    built = subprocess.run(cmd, capture_output=True, text=True)
    if built.returncode != 0:
        sys.stdout.write(built.stderr)
        sys.exit(2)
    sys.exit(subprocess.run([str(out)]).returncode)
