#import "TemporaryHost.h"
#import "prefix.h"
#include <stdarg.h>
#include <stdio.h>

@implementation TemporaryHost
@end

void Log(LogLevel level, NSString *fmt, ...) {
    if (getenv("WOLTEST_VERBOSE") == NULL) return;
    va_list args;
    va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    fprintf(stderr, "  [log %d] %s\n", (int)level, line.UTF8String);
}
