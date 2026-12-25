// Hold real URLSession requests to verify the lookup scheduling limit (kJPTLookupConcurrency at a time).
#define JPT_MANAGEMENT_TEST 1
#define JPT_LOOKUP_TEST_PROTOCOL 1
#include "../JPOriginalTitles.m"

static NSMutableArray *held;
static NSUInteger active, peak, checks;
static dispatch_semaphore_t started, completed;

@interface JPTTestTransportProtocol : NSURLProtocol
@end
@implementation JPTTestTransportProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return [request.URL.host isEqualToString:@"jpt.invalid"]; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)startLoading {
    @synchronized (held) { [held addObject:self]; active++; peak = MAX(peak, active); }
    dispatch_semaphore_signal(started);
}
- (void)stopLoading {}
@end

static void Check(BOOL value, NSString *label) {
    if (!value) { fprintf(stderr, "FAIL %s\n", label.UTF8String); exit(1); }
    checks++; printf("PASS %s\n", label.UTF8String);
}
static void Submit(NSUInteger number) {
    NSString *url = [NSString stringWithFormat:@"https://jpt.invalid/account/%lu", (unsigned long)number];
    NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:url]];
    JPTLookupRequest(request, JPTBeginResolution(request), ^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || [(NSHTTPURLResponse *)response statusCode] != 200) exit(2);
        dispatch_semaphore_signal(completed);
    });
}
static void ReleaseOne(void) {
    JPTTestTransportProtocol *protocol = nil;
    @synchronized (held) { protocol = held.firstObject; if (protocol) { [held removeObjectAtIndex:0]; active--; } }
    Check(protocol != nil, @"a held request can finish");
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:protocol.request.URL statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:nil];
    [protocol.client URLProtocol:protocol didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [protocol.client URLProtocolDidFinishLoading:protocol];
}
static BOOL Wait(dispatch_semaphore_t semaphore, double seconds) {
    return dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC))) == 0;
}
int main(void) { @autoreleasepool {
    held = [NSMutableArray array]; completed = dispatch_semaphore_create(0); started = dispatch_semaphore_create(0);
    const NSUInteger limit = (NSUInteger)kJPTLookupConcurrency, total = limit + 2;
    Check(limit == 12, @"the lookup limit is twelve");
    for (NSUInteger i = 0; i < total; i++) Submit(i);
    for (NSUInteger i = 0; i < limit; i++) Check(Wait(started, 2), @"requests up to the limit start");
    Check(!Wait(started, 0.15), @"the next request waits at the limit");
    @synchronized (held) { Check(active == limit, @"the limit of requests is active"); }
    ReleaseOne();
    Check(Wait(started, 2), @"finishing one request starts a queued one");
    Check(!Wait(started, 0.1), @"only one queued request starts per finished request");
    ReleaseOne();
    Check(Wait(started, 2), @"the last queued request starts");
    for (NSUInteger i = 0; i < limit; i++) ReleaseOne();
    for (NSUInteger i = 0; i < total; i++) Check(Wait(completed, 2), @"request completion is delivered");
    Check(peak == limit, @"observed peak concurrency equals the limit");
    printf("%lu checks passed\n", (unsigned long)checks); return 0;
} }
