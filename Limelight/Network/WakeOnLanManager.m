//
//  WakeOnLanManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/2/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "WakeOnLanManager.h"
#import "Utils.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <netdb.h>

@implementation WakeOnLanManager

#define NUM_PORTS 5
static const int ports[NUM_PORTS] = {7, 9, 47998, 47999, 48000};

+ (void) populateAddress:(struct sockaddr_storage*)addr withPort:(unsigned short)port {
    if (addr->ss_family == AF_INET) {
        struct sockaddr_in *sin = (struct sockaddr_in*)addr;
        sin->sin_port = htons(port);
    }
    else if (addr->ss_family == AF_INET6) {
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6*)addr;
        sin6->sin6_port = htons(port);
    }
}

// Sends the magic packet to every address of an already resolved list, on every wake port. A socket is created
// per address because the addresses of one name may belong to different families.
+ (void) sendPayload:(NSData*)payload toAddresses:(struct addrinfo*)res {
    for (struct addrinfo *curr = res; curr != NULL; curr = curr->ai_next) {
        int wolSocket = socket(curr->ai_family, SOCK_DGRAM, IPPROTO_UDP);
        if (wolSocket < 0) {
            Log(LOG_E, @"Failed to create WOL socket");
            continue;
        }

        int val = 1;
        setsockopt(wolSocket, SOL_SOCKET, SO_BROADCAST, &val, sizeof(val));

        struct sockaddr_storage addr;
        memset(&addr, 0, sizeof(addr));
        memcpy(&addr, curr->ai_addr, curr->ai_addrlen);

        for (int j = 0; j < NUM_PORTS; j++) {
            [WakeOnLanManager populateAddress:&addr withPort:ports[j]];
            long err = sendto(wolSocket,
                              [payload bytes],
                              [payload length],
                              0,
                              (struct sockaddr*)&addr,
                              curr->ai_addrlen);
            Log(LOG_I, @"Sending WOL packet returned: %ld", err);
        }

        close(wolSocket);
    }
}

// The stored addresses may carry a port ("192.168.1.5:47989", "[fe80::1]:47989"). getaddrinfo takes only a host:
// handed the whole string it treats it as a name and asks DNS, which can take many seconds to give up.
+ (NSString*) hostPartOfStoredAddress:(NSString*)stored {
    if (stored.length == 0) {
        return nil;
    }
    NSString *hostPart = nil;
    [Utils parseAddress:stored intoHost:&hostPart andPort:nil];
    return hostPart.length > 0 ? hostPart : nil;
}

// A numeric address (IPv4, IPv6 with or without a zone) needs no lookup at all; NULL means "this is a name".
+ (struct addrinfo*) numericAddressesFor:(NSString*)host {
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_DGRAM;  // without it every address comes back once per socket type: three packets each
    hints.ai_flags = AI_NUMERICHOST;
    if (getaddrinfo(host.UTF8String, NULL, &hints, &res) != 0 || res == NULL) {
        return NULL;
    }
    return res;
}

+ (void) wakeHost:(TemporaryHost*)host {
    NSData* wolPayload = [WakeOnLanManager createPayload:host];

    // The broadcast needs no lookup, so it goes out first: waking a host must not wait for names that may never
    // answer, and the host's own addresses are often unreachable while it sleeps anyway.
    struct addrinfo *broadcast = [WakeOnLanManager numericAddressesFor:@"255.255.255.255"];
    if (broadcast != NULL) {
        [WakeOnLanManager sendPayload:wolPayload toAddresses:broadcast];
        freeaddrinfo(broadcast);
    }

    NSMutableOrderedSet<NSString*> *targets = [NSMutableOrderedSet orderedSet];
    NSArray<NSString*> *stored = @[host.localAddress ?: @"", host.externalAddress ?: @"",
                                   host.address ?: @"", host.ipv6Address ?: @""];
    for (NSString *storedAddress in stored) {
        NSString *hostPart = [WakeOnLanManager hostPartOfStoredAddress:storedAddress];
        if (hostPart != nil) {
            [targets addObject:hostPart];
        }
    }

    for (NSString *target in targets) {
        struct addrinfo *numeric = [WakeOnLanManager numericAddressesFor:target];
        if (numeric != NULL) {
            [WakeOnLanManager sendPayload:wolPayload toAddresses:numeric];
            freeaddrinfo(numeric);
            continue;
        }
        // A name: resolve it off the caller's thread (the offline overlay calls this on the main thread) and send
        // when the answer comes, however late it is.
        NSString *name = [target copy];
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            struct addrinfo hints, *res = NULL;
            memset(&hints, 0, sizeof(hints));
            hints.ai_family = AF_UNSPEC;
            hints.ai_socktype = SOCK_DGRAM;
            hints.ai_flags = AI_ADDRCONFIG;
            if (getaddrinfo(name.UTF8String, NULL, &hints, &res) != 0 || res == NULL) {
                Log(LOG_E, @"Failed to resolve WOL address");
                return;
            }
            [WakeOnLanManager sendPayload:wolPayload toAddresses:res];
            freeaddrinfo(res);
        });
    }
}

+ (NSData*) createPayload:(TemporaryHost*)host {
    NSMutableData* payload = [[NSMutableData alloc] initWithCapacity:102];

    // 6 bytes of FF
    UInt8 header = 0xFF;
    for (int i = 0; i < 6; i++) {
        [payload appendBytes:&header length:1];
    }

    // 16 repitiions of MAC address
    NSData* macAddress = [self macStringToBytes:host.mac];
    for (int j = 0; j < 16; j++) {
        [payload appendData:macAddress];
    }

    return payload;
}

+ (NSData*) macStringToBytes:(NSString*)mac {
    NSString* macString = [mac stringByReplacingOccurrencesOfString:@":" withString:@""];
    Log(LOG_D, @"MAC: %@", macString);
    return [Utils hexToBytes:macString];
}

@end
