// Stands in for a resolver that does not answer. The lab Mac sits behind a fake-ip DNS that answers every
// name at once, so the multi-second lookups that blocked the wake packets cannot be seen there. Any name that
// is not a numeric address (and was not asked for with AI_NUMERICHOST) waits SLOWDNS_MS and then fails, the way a
// DNS server that drops "192.168.1.5:47989" does. SLOWDNS_LOG=1 prints every lookup.
#include <arpa/inet.h>
#include <netdb.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int slow_getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res) {
    unsigned char buffer[sizeof(struct in6_addr)];
    int numeric = node != NULL && (inet_pton(AF_INET, node, buffer) == 1 || inet_pton(AF_INET6, node, buffer) == 1);
    int numericOnly = hints != NULL && (hints->ai_flags & AI_NUMERICHOST) != 0;
    if (node != NULL && !numeric && !numericOnly) {
        const char *ms = getenv("SLOWDNS_MS");
        if (getenv("SLOWDNS_LOG")) fprintf(stderr, "  [dns] lookup \"%s\" blocks %s ms\n", node, ms ? ms : "0");
        if (ms) usleep((useconds_t)atoi(ms) * 1000);
        return EAI_NONAME;
    }
    return getaddrinfo(node, service, hints, res);
}

__attribute__((used)) static struct { const void *replacement; const void *replacee; } interposers[]
    __attribute__((section("__DATA,__interpose"))) = {
        { (const void *)slow_getaddrinfo, (const void *)getaddrinfo },
};
