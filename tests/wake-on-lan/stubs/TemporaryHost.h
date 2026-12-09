#import <Foundation/Foundation.h>

// Only the fields WakeOnLanManager reads.
@interface TemporaryHost : NSObject
@property(atomic, nullable, retain) NSString *address;
@property(atomic, nullable, retain) NSString *externalAddress;
@property(atomic, nullable, retain) NSString *localAddress;
@property(atomic, nullable, retain) NSString *ipv6Address;
@property(atomic, nullable, retain) NSString *mac;
@end
