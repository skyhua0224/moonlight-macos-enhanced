from pathlib import Path
import subprocess
import tempfile

network = Path(__file__).resolve().parents[2] / 'Limelight/Network'
source = (network / 'LatencyProbe.m').read_text()
ranking = (network / 'HostPathRank.c').read_text()
schedule = source[source.index('static NSLock *sRttLock'):source.index('+ (NSString *)streamKeyForHost:')]
fixture = '''
#import "LatencyProbe.h"
#import "HostPathRank.h"
''' + next(line for line in ranking.splitlines() if line.startswith('static const int kSwitchImprovementMs')) + '''
''' + ranking[ranking.index('int host_path_rank_key('):ranking.index('void host_path_probe_order(')] + '''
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
int host_app_rtt_display_ms(int us) { return us / 1000; }
int host_app_rtt_measure(const char *host, int port, int samples, int timeout, HostAppRtt *out) {
    attempts++;
    assert(attempts < 20);
    probe(@"other");
    *out = (HostAppRtt){.median_us = strcmp(host, "first") == 0 ? 60000 : 5000};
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
            assert(!probe(@"first"));
            assert(!probe(@"other") && attempts == ++expected);
            [LatencyProbe setHostPageActive:NO];
            now += delay.intValue - 1;
            [LatencyProbe setHostPageActive:YES];
            assert(!probe(@"other") && attempts == expected);
            now++;
        }
        success = YES;
        for (int round = 0; round < 12; round++) {
            NSNumber *first = probe(@"first");
            NSNumber *other = probe(@"other");
            if (round % 3 == 0) expected++;
            assert(attempts == expected);
            if (round >= 3) {
                assert(first.intValue == 60 && other.intValue == 5);
                HostPathSample paths[] = {{.reachable = 1, .rtt_ms = first.intValue},
                                          {.reachable = 1, .rtt_ms = other.intValue}};
                HostPathScore scores[2] = {0};
                assert(host_path_select(paths, scores, 2, 0) == 1);
            }
            now += 5;
        }
        probe(@"first");
        assert(attempts == ++expected);
        // the other address goes silent right after being seen: it costs one round, not the whole host
        now += 15;
        probe(@"first");
        now += 5;
        assert(probe(@"first").intValue == 60 && attempts == ++expected);
    }
}
'''
with tempfile.TemporaryDirectory() as temp:
    binary = Path(temp) / 'schedule'
    subprocess.run(['clang', '-fobjc-arc', '-Wno-incomplete-implementation', '-I', network,
                    '-framework', 'Foundation', '-x', 'objective-c', '-', '-o', binary],
                   input=fixture, text=True, check=True)
    subprocess.run([binary], check=True)
