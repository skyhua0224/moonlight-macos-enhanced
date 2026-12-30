from pathlib import Path
import subprocess
import tempfile

network = Path(__file__).resolve().parents[2] / 'Limelight/Network'
source = (network / 'LatencyProbe.m').read_text()
schedule = source[source.index('static NSLock *sRttLock'):source.index('+ (NSString *)streamKeyForHost:')]
fixture = '''
#import "LatencyProbe.h"
#import "HostPathRank.h"
#define Log(...) ((void)0)
static double now;
static int attempts;
static BOOL success;
static NSNumber *probe(NSString *address) {
    return [LatencyProbe appRttMsForAddress:address hostUUID:@"A" probeTotalMs:1];
}
@interface Utils : NSObject
@end
@implementation Utils
+ (void)parseAddress:(NSString *)address intoHost:(NSString **)host andPort:(NSString **)port {
    *host = address;
}
@end
void host_app_rtt_set_active(int active) {}
int host_app_rtt_display_ms(int us) { return 8; }
int host_app_rtt_measure(const char *host, int port, int samples, int timeout, HostAppRtt *out) {
    attempts++;
    assert(attempts < 20);
    assert(!probe(@"other"));
    *out = (HostAppRtt){0};
    return success ? 0 : -1;
}
@implementation LatencyProbe
''' + schedule.replace('NSProcessInfo.processInfo.systemUptime', 'now') + '''
@end
int main(void) {
    @autoreleasepool {
        assert(!probe(@"first") && attempts == 0);
        [LatencyProbe setHostPageActive:YES];
        int expected = 0;
        for (NSNumber *delay in @[@30, @60, @120, @240, @300, @300]) {
            assert(!probe(@"first") && attempts == ++expected);
            [LatencyProbe setHostPageActive:NO];
            now += delay.intValue - 1;
            [LatencyProbe setHostPageActive:YES];
            assert(!probe(@"other") && attempts == expected);
            now++;
        }
        success = YES;
        assert(probe(@"first").intValue == 8 && attempts == ++expected);
        now += 14;
        assert(!probe(@"other") && attempts == expected);
        assert(probe(@"first").intValue == 8 && attempts == expected);
        now++;
        assert(probe(@"other").intValue == 8 && attempts == ++expected);
    }
}
'''
with tempfile.TemporaryDirectory() as temp:
    binary = Path(temp) / 'schedule'
    subprocess.run(['clang', '-fobjc-arc', '-Wno-incomplete-implementation', '-I', network,
                    '-framework', 'Foundation', '-x', 'objective-c', '-', '-o', binary],
                   input=fixture, text=True, check=True)
    subprocess.run([binary], check=True)
