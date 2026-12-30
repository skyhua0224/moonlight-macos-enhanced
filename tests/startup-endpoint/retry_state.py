"""Execute the production error and retry handlers on an isolated main run loop."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]


def method(source, signature):
    start = source.index(signature)
    end = source.index('{', start) + 1
    depth = 1
    while depth:
        if source[end] == '{': depth += 1
        elif source[end] == '}': depth -= 1
        end += 1
    return source[start:end]


window = (root/'Limelight/macOS/ViewControllers/StreamViewController+WindowModes.m').read_text()
diag = (root/'Limelight/macOS/ViewControllers/StreamViewController+Diagnostics.m').read_text()
program = r'''
#import <Foundation/Foundation.h>
#include <assert.h>
#define LOG_W 1
#define Log(...) ((void)0)
#define MLString(key,comment) key
@interface HID : NSObject
- (void)releaseAllModifierKeys;
@end
@implementation HID
- (void)releaseAllModifierKeys {}
@end
@interface Delegate : NSObject
- (void)appDidQuit:(id)app;
@end
@implementation Delegate
- (void)appDidQuit:(id)app {}
@end
static NSString *failure;
@interface StreamFailureNotice : NSObject
@end
@implementation StreamFailureNotice
+ (void)showWithTitle:(NSString *)title message:(NSString *)message buttonTitle:(NSString *)button {
 assert(!failure); failure=message;
}
@end
@interface Stream : NSObject
@property HID *hidSupport;
@property Delegate *delegate;
@property id app;
@property BOOL reconnectInProgress,stopStreamInProgress;
@property int stops,hiddenReconnects,retries,closes;
- (void)closeWindowFromMainQueueWithMessage:(NSString *)message;
- (void)handleTimeoutReconnect:(id)sender;
@end
@implementation Stream
- (void)tearDownControllerSupportOnMainThreadIfNeeded {}
- (void)uncaptureMouseWithCode:(NSString *)code reason:(NSString *)reason {}
- (void)hideReconnectOverlay { self.hiddenReconnects++; }
- (void)hideConnectionTimeoutOverlay {}
- (void)beginStopStreamIfNeededWithReason:(NSString *)reason {
 assert([reason isEqual:@"start-failed"]); self.stops++; self.stopStreamInProgress=YES;
}
- (void)requestSafeCloseOfStreamWindow { self.closes++; }
- (void)attemptReconnectWithReason:(NSString *)reason { self.retries++; self.reconnectInProgress=YES; }
''' + method(window, '- (void)closeWindowFromMainQueueWithMessage:') + '\n' + method(diag, '- (void)handleTimeoutReconnect:') + r'''
@end
static void waitForClose(Stream *s) {
 NSDate *deadline=[NSDate dateWithTimeIntervalSinceNow:1];
 while (!s.closes && deadline.timeIntervalSinceNow>0) {
  [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
 }
 assert(s.closes==1);
}
int main(void) { @autoreleasepool {
 Stream *s=[Stream new];s.hidSupport=[HID new];s.delegate=[Delegate new];
 [s handleTimeoutReconnect:nil];assert(s.retries==1 && s.reconnectInProgress);
 [s handleTimeoutReconnect:nil];assert(s.retries==1);
 [s closeWindowFromMainQueueWithMessage:@"Request timed out"];waitForClose(s);
 assert(!s.reconnectInProgress && s.hiddenReconnects==1 && s.stops==1);
 assert([failure isEqual:@"Request timed out"]);
 [s handleTimeoutReconnect:nil];assert(s.retries==1);
 failure=nil;s=[Stream new];
 [s closeWindowFromMainQueueWithMessage:nil];waitForClose(s);
 assert(!failure && !s.stops);
 puts("PASS: failed reconnect reports the reason, stops and closes");
 puts("PASS: duplicate/shutdown retry guards and normal window close are preserved");
} }
'''
with tempfile.TemporaryDirectory(prefix='moonlight-retry-state-') as tmp:
    path = Path(tmp)
    (path/'test.m').write_text(program)
    subprocess.run(['clang','-fobjc-arc','-fblocks','-framework','Foundation',str(path/'test.m'),'-o',str(path/'test')],check=True)
    subprocess.run([str(path/'test')],check=True)
