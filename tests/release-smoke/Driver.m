
#import "DiscoveryManager.h"
#import "PairManager.h"
#import "CryptoManager.h"
#import "IdManager.h"
#import "AppListResponse.h"

@interface ReleaseSmoke : NSObject <PairCallback>
@property(nonatomic, strong) HttpManager *manager;
@end

@implementation ReleaseSmoke

static void milestone(NSString *name) {
    NSString *path = [NSProcessInfo.processInfo.environment[@"SMOKE_DIR"] stringByAppendingPathComponent:name];
    if (![[NSData data] writeToFile:path atomically:YES]) exit(20);
}

+ (void)load {
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidFinishLaunchingNotification
                                                   object:nil queue:nil usingBlock:^(NSNotification *note) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            AppDelegateForAppKit *delegate = (id)NSApp.delegate;
            if (!delegate.hostsWindow.isVisible || !delegate.hostsWindow.contentViewController.view.window) exit(23);
            [delegate.welcomePermissionsWC.window close];
            milestone(@"hosts");
            [delegate showPreferencesForHost:nil];
            [SmokePanes visit:^{
                milestone(@"settings");
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    [[ReleaseSmoke new] discover];
                });
            }];
        });
    }];
}

- (void)discover {
    DiscoveryManager *discovery = [[DiscoveryManager alloc] initWithHosts:@[] andCallback:nil];
    NSString *address = @"127.0.0.1:57989";
    [discovery discoverHost:address withCallback:^(TemporaryHost *host, NSString *error) {
        if (error || ![host.name isEqualToString:@"Gaming-PC-cap1"] || host.serverCert) exit(24);
        milestone(@"discovery");
        self.manager = [[HttpManager alloc] initWithHost:address uniqueId:[IdManager getUniqueId] serverCert:nil];
        NSData *certificate = [CryptoManager readCertFromFile];
        if (!certificate.length) exit(25);
        [[[PairManager alloc] initWithManager:self.manager clientCert:certificate callback:self] start];
    }];
}

- (void)startPairing:(NSString *)pin {
    NSString *path = [NSProcessInfo.processInfo.environment[@"SMOKE_DIR"] stringByAppendingPathComponent:@"pin"];
    if (![pin writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]) exit(26);
}

- (void)alreadyPaired { exit(27); }
- (void)pairFailed:(NSString *)message { exit(28); }

- (void)pairSuccessful:(NSData *)serverCert {
    if (!serverCert.length) exit(29);
    milestone(@"paired");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        AppListResponse *response = [AppListResponse new];
        [self.manager executeRequestSynchronously:[HttpRequest requestForResponse:response
                                                                  withUrlRequest:[self.manager newAppListRequest]]];
        if (![response isStatusOk] || ![response getAppList].count) exit(30);
        milestone(@"applist");
        dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
    });
}
@end
