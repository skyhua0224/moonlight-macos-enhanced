// Runs the real +[WakeOnLanManager wakeHost:] against UDP listeners on the wake ports and measures how long it takes
// from the call (the click on Wake) to the first packet arriving, for the address shapes the app really stores.
// getaddrinfo is replaced by stubs/slowdns.c, which makes every non-numeric name wait SLOWDNS_MS, as an unanswered
// DNS query does. The wake packets stay on this Mac (127.0.0.1 and the local broadcast), so no capture right is needed.
#import "TemporaryHost.h"
#import "WakeOnLanManager.h"
#include <arpa/inet.h>
#include <netdb.h>
#include <netinet/in.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

static const int kPorts[] = {7, 9, 47998, 47999, 48000};
#define NPORTS 5
static int gSock4[NPORTS];
static int gSock6 = -1;
static int gFailures = 0;
// Some hosts (CI runners among them) do not loop a 255.255.255.255 datagram back to a local listener; the broadcast
// checks are skipped there and reported as SKIP, the unicast and timing checks still run.
static BOOL gBroadcastLoops = NO;

static double nowMs(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return tv.tv_sec * 1000.0 + tv.tv_usec / 1000.0;
}

static int listenOn(int family, int port) {
    int s = socket(family, SOCK_DGRAM, 0);
    int yes = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &yes, sizeof(yes));
    if (family == AF_INET) {
        struct sockaddr_in a = {.sin_len = sizeof(a), .sin_family = AF_INET, .sin_port = htons(port)};
        a.sin_addr.s_addr = htonl(INADDR_ANY);
        if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0) { perror("bind4"); exit(2); }
    } else {
        setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &yes, sizeof(yes));
        struct sockaddr_in6 a = {.sin6_len = sizeof(a), .sin6_family = AF_INET6, .sin6_port = htons(port), .sin6_addr = in6addr_any};
        if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0) { perror("bind6"); exit(2); }
    }
    return s;
}

typedef struct { double firstMs; char from[64]; int count; int loopback; int payloadOk; } Seen;

// Waits until `limitMs` after t0 for the first packet, then 300 ms more to count the rest.
static Seen collect(double t0, double limitMs, NSData *expected) {
    Seen seen = {-1, "", 0, 0, 1};
    double deadline = t0 + limitMs;
    while (nowMs() < deadline) {
        fd_set set; FD_ZERO(&set); int maxfd = 0;
        for (int i = 0; i < NPORTS; i++) { FD_SET(gSock4[i], &set); if (gSock4[i] > maxfd) maxfd = gSock4[i]; }
        FD_SET(gSock6, &set); if (gSock6 > maxfd) maxfd = gSock6;
        struct timeval tv = {0, 20000};
        if (select(maxfd + 1, &set, NULL, NULL, &tv) <= 0) continue;
        int fds[NPORTS + 1];
        for (int i = 0; i < NPORTS; i++) fds[i] = gSock4[i];
        fds[NPORTS] = gSock6;
        for (int i = 0; i <= NPORTS; i++) {
            if (!FD_ISSET(fds[i], &set)) continue;
            unsigned char buf[512];
            struct sockaddr_storage from; socklen_t fl = sizeof(from);
            ssize_t n = recvfrom(fds[i], buf, sizeof(buf), 0, (struct sockaddr *)&from, &fl);
            if (n < 0) continue;
            if (seen.count == 0) {
                seen.firstMs = nowMs() - t0;
                getnameinfo((struct sockaddr *)&from, fl, seen.from, sizeof(seen.from), NULL, 0, NI_NUMERICHOST);
                deadline = nowMs() + 300;
            }
            seen.count++;
            char who[64];
            getnameinfo((struct sockaddr *)&from, fl, who, sizeof(who), NULL, 0, NI_NUMERICHOST);
            if (strcmp(who, "127.0.0.1") == 0 || strcmp(who, "::1") == 0) seen.loopback++;
            if ((NSUInteger)n != expected.length || memcmp(buf, expected.bytes, expected.length) != 0) seen.payloadOk = 0;
        }
    }
    return seen;
}

static NSData *expectedPayload(void) {
    NSMutableData *d = [NSMutableData data];
    for (int i = 0; i < 6; i++) { uint8_t ff = 0xFF; [d appendBytes:&ff length:1]; }
    uint8_t mac[6] = {0x00, 0x11, 0x22, 0x33, 0x44, 0x55};
    for (int i = 0; i < 16; i++) [d appendBytes:mac length:6];
    return d;
}

static void skip(NSString *what) { printf("  SKIP %s (broadcast does not loop back on this host)\n", what.UTF8String); }

// Sends one broadcast datagram to port 9 and reports whether the local listener sees it within 500 ms.
static BOOL probeBroadcastLoopback(void) {
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    int yes = 1;
    setsockopt(s, SOL_SOCKET, SO_BROADCAST, &yes, sizeof(yes));
    struct sockaddr_in to = {.sin_len = sizeof(to), .sin_family = AF_INET, .sin_port = htons(9)};
    to.sin_addr.s_addr = htonl(INADDR_BROADCAST);
    const char probe[] = "alk-broadcast-probe";
    sendto(s, probe, sizeof(probe), 0, (struct sockaddr *)&to, sizeof(to));
    close(s);
    BOOL seen = NO;
    double deadline = nowMs() + 500;
    while (nowMs() < deadline) {
        fd_set set; FD_ZERO(&set); FD_SET(gSock4[1], &set);
        struct timeval tv = {0, 20000};
        if (select(gSock4[1] + 1, &set, NULL, NULL, &tv) <= 0) continue;
        char buf[64];
        if (recv(gSock4[1], buf, sizeof(buf), 0) > 0) seen = YES;
    }
    return seen;
}

static void check(BOOL ok, NSString *what) {
    printf("  %s %s\n", ok ? "PASS" : "FAIL", what.UTF8String);
    if (!ok) gFailures++;
}

static void run(NSString *name, NSString *local, NSString *external, NSString *address, NSString *v6,
                double firstWithinMs, double returnWithinMs, int unicastPackets) {
    TemporaryHost *host = [[TemporaryHost alloc] init];
    host.mac = @"00:11:22:33:44:55";
    host.localAddress = local; host.externalAddress = external; host.address = address; host.ipv6Address = v6;
    printf("%s\n  local=%s external=%s address=%s ipv6=%s\n", name.UTF8String, (local ?: @"-").UTF8String,
           (external ?: @"-").UTF8String, (address ?: @"-").UTF8String, (v6 ?: @"-").UTF8String);
    NSData *expected = expectedPayload();
    double t0 = nowMs();
    // The app calls this from a global queue for most buttons, from the main thread for the offline overlay.
    [WakeOnLanManager wakeHost:host];
    double returned = nowMs() - t0;
    Seen seen = collect(t0, 40000, expected);
    printf("  wakeHost returned after %.0f ms; first packet %s after %.0f ms (from %s), %d packets\n", returned,
           seen.count ? "arrived" : "never arrived", seen.firstMs, seen.count ? seen.from : "-", seen.count);
    NSString *firstWhat = [NSString stringWithFormat:@"first packet within %.0f ms of the click", firstWithinMs];
    if (unicastPackets == 0 && !gBroadcastLoops) skip(firstWhat);  // only the broadcast could arrive here
    else check(seen.count > 0 && seen.firstMs <= firstWithinMs, firstWhat);
    check(returned <= returnWithinMs, [NSString stringWithFormat:@"wakeHost does not block its caller for more than %.0f ms", returnWithinMs]);
    // Sent to 127.0.0.1 / ::1 itself: one packet per wake port, not one per socket type. The broadcast copies
    // (source = the address of this Mac) vary with how the interface loops them back, so they only have to exist.
    check(seen.loopback == unicastPackets, [NSString stringWithFormat:@"exactly %d packets to the stored address (one per wake port)", unicastPackets]);
    if (gBroadcastLoops) check(seen.count > seen.loopback, @"the broadcast was sent as well");
    else skip(@"the broadcast was sent as well");
    check(seen.count == 0 || seen.payloadOk, @"every packet is 6x FF + 16x MAC");
}

int main(void) {
    @autoreleasepool {
        for (int i = 0; i < NPORTS; i++) gSock4[i] = listenOn(AF_INET, kPorts[i]);
        gSock6 = listenOn(AF_INET6, 9);
        gBroadcastLoops = probeBroadcastLoopback();
        printf("broadcast loopback: %s\n", gBroadcastLoops ? "yes" : "no");
        printf("SLOWDNS_MS=%s\n", getenv("SLOWDNS_MS") ?: "(unset)");
        // What the app stores for a host reached on a custom port: the "address:port" string.
        run(@"A. ported addresses (as stored for a host on a custom port)", @"127.0.0.1:47989", @"127.0.0.1:47989",
            @"127.0.0.1:47989", nil, 1500, 1500, 5);
        // No literal to send to: only the broadcast can wake it, and it must not wait for the name lookup.
        run(@"B. a name that does not resolve, plus the broadcast", nil, nil, @"wolhost.example:47989", nil, 1500, 1500, 0);
        run(@"C. no port (the unchanged case)", @"127.0.0.1", nil, nil, nil, 1500, 1500, 5);
        run(@"D. bracketed IPv6 with a port", nil, nil, nil, @"[::1]:47989", 1500, 1500, 1);  // the IPv6 listener sits on port 9 only
        printf(gFailures ? "FAIL: %d check(s) failed\n" : "PASS: all wake checks passed\n", gFailures);
    }
    return gFailures ? 1 : 0;
}
