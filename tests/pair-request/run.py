#!/usr/bin/env python3
"""Exercise the first pairing request without a network connection."""
from pathlib import Path
import re
import subprocess
import tempfile

network = Path(__file__).resolve().parents[2] / 'Limelight/Network'
pair = (network / 'PairManager.m').read_text()
http = (network / 'HttpManager.m').read_text()


def method(source, signature):
    start = source.index(signature)
    return source[start:source.index(chr(10) + "}", start) + 2]


start = pair.index('    NSData* salt =', pair.index('- (void) initiatePairWithPin:'))
request = pair[start:pair.index('    if (![self verifyResponseStatus:', start)]
program = r'''#import <Foundation/Foundation.h>
#define EXTRA_LONG_TIMEOUT_SEC 60
#define Log(...) ((void)0)
#define HttpResponse NSObject
#define HttpRequest Probe
#define Utils Probe
@interface Probe : NSObject {
    NSString *_baseHTTPURL, *_clientUniqueId, *_deviceName;
    NSData *_clientCert;
    Probe *_httpManager;
}
@end
@implementation Probe
+ (NSData *)randomBytes:(NSUInteger)n { return [NSMutableData dataWithLength:n]; }
+ (id)requestForResponse:(id)response withUrlRequest:(NSURLRequest *)req { return req; }
- (void)executeRequestSynchronously:(NSURLRequest *)req {
    NSURLComponents *url = [NSURLComponents componentsWithURL:req.URL resolvingAgainstBaseURL:NO];
    NSArray *items = [url.queryItems filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"name == 'salt'"]];
    NSString *value = [items.firstObject value];
    if (items.count != 1 || ![value length] || ![[NSPredicate predicateWithFormat:@"SELF MATCHES '[0-9A-Fa-f]{32}'"] evaluateWithObject:value]) {
        fprintf(stderr, "invalid salt length: %lu\n", (unsigned long)value.length);
        exit(1);
    }
}
''' + method(http, '- (NSString*) bytesToHex:') + method(http, '- (NSURLRequest*) createRequestFromString:') + method(http, '- (NSURLRequest*) newPairRequest:') + method(pair, '- (NSData*) concatData:')
if '- (NSData*) saltPIN:' in pair:
    program += method(pair, '- (NSData*) saltPIN:')
program += '''
- (void)run {
    _httpManager = self;
    _baseHTTPURL = @"https://example.invalid";
    NSString *PIN = @"0123";
''' + request + '''
}
@end
int main(void) { @autoreleasepool { [[Probe new] run]; } }
'''
with tempfile.TemporaryDirectory() as tmp:
    exe = Path(tmp) / 'probe'
    subprocess.run(['clang', '-fobjc-arc', '-framework', 'Foundation', '-x', 'objective-c', '-', '-o', exe],
                   input=program, text=True, check=True)
    subprocess.run([exe], check=True)
assert not re.search(r'Log\([^;]*\b(?:PIN|salt|saltedPIN)\b', pair, re.I), 'pairing secret in log'
for line in http.splitlines():
    if 'Log(' in line and re.search(r'[, ](?:request(?:\.request\.URL)?|response|error)\);', line):
        assert 'if (!pairing)' in line, 'unfiltered HTTP log: ' + line
# The parser also reads pairing answers: it may not write their fields anywhere.
parser = (network / 'HttpResponse.m').read_text()
assert not re.search(r'Log\([^;]*_elements', parser), 'parsed answer in log'
