// Apple step against a local URLProtocol: requests, concurrency limit, stop on 429/403, waiting limit, token renewal,
// malformed responses. No request leaves the machine.
#define JPT_MANAGEMENT_TEST 1
#define JPT_CURRENT_DEFAULTS 1
#define JPT_APPLE_TEST_PROTOCOL 1
#define JPT_APPLE_TEST_LIMIT 1.0
#include "../JPOriginalTitles.m"

static NSUInteger checks, failures;
static void Check(BOOL condition, NSString *label) {
    checks++; failures += !condition;
    printf("%s %s\n", condition ? "PASS" : "FAIL", label.UTF8String);
}

typedef NSArray *(^JPTTestHandler)(NSURLRequest *request);   // @[status, body] or nil to hold
static JPTTestHandler gHandler;
static NSMutableArray *gRequests, *gHeld;
static NSUInteger gActive, gPeak;

@interface JPTAppleTestProtocol : NSURLProtocol
@end
@implementation JPTAppleTestProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return [request.URL.host hasSuffix:@"music.apple.com"]; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)answer:(NSArray *)reply {
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:[reply[0] integerValue] HTTPVersion:@"HTTP/2" headerFields:@{}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:reply[1]];
    [self.client URLProtocolDidFinishLoading:self];
    @synchronized (gRequests) { gActive--; }
}
- (void)startLoading {
    NSArray *reply;
    @synchronized (gRequests) { [gRequests addObject:self.request]; gActive++; gPeak = MAX(gPeak, gActive); reply = gHandler(self.request); if (!reply) [gHeld addObject:self]; }
    if (reply) [self answer:reply];
}
- (void)stopLoading {}
@end

static NSData *JSON(id object) { return [NSJSONSerialization dataWithJSONObject:object options:0 error:nil]; }
static NSString *B64(NSString *text) {
    NSString *s = [[text dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
    return [[[s stringByReplacingOccurrencesOfString:@"+" withString:@"-"] stringByReplacingOccurrencesOfString:@"/" withString:@"_"] stringByReplacingOccurrencesOfString:@"=" withString:@""];
}
static NSString *JWT(NSString *tag) {
    return [NSString stringWithFormat:@"%@.%@.%@", B64(@"{\"alg\":\"ES256\",\"typ\":\"JWT\",\"kid\":\"TESTKEY\"}"),
            B64([NSString stringWithFormat:@"{\"iss\":\"%@\",\"exp\":%.0f,\"iat\":1}", tag, NSDate.date.timeIntervalSince1970 + 86400]),
            @"c2lnbmF0dXJlLXNpZ25hdHVyZS1zaWduYXR1cmU"];
}
static NSString *Query(NSURLRequest *request, NSString *name) {
    for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:request.URL resolvingAgainstBaseURL:NO].queryItems)
        if ([item.name isEqualToString:name]) return item.value;
    return nil;
}

// Apple catalogue used by the default handler
static NSArray *Catalogue(NSURLRequest *request) {
    NSString *path = request.URL.path;
    if ([path hasSuffix:@"/songs"]) {
        NSMutableArray *data = [NSMutableArray array];
        for (NSString *isrc in [Query(request, @"filter[isrc]") componentsSeparatedByString:@","]) {
            if (![isrc hasPrefix:@"JPX"]) continue;
            [data addObject:@{@"attributes": @{@"name": [@"ファンサ" stringByAppendingString:[isrc substringFromIndex:8]], @"isrc": isrc,
                @"durationInMillis": @252000, @"audioLocale": @"ja", @"discNumber": @1, @"trackNumber": @1},
                @"relationships": @{@"artists": @{@"data": @[@{@"id": @"55"}]},
                                    @"albums": @{@"data": @[@{@"attributes": @{@"name": @"ファンサ - Single", @"upc": @"123", @"trackCount": @1}}]}}}];
        }
        return @[@200, JSON(@{@"data": data})];
    }
    if ([path hasSuffix:@"/artists"]) {
        NSString *l = Query(request, @"l");
        NSString *name = [l isEqualToString:@"ja"] ? @"ハコニワリリィ" : @"HaKoniwalily";
        NSMutableDictionary *artist = [@{@"id": @"55", @"attributes": @{@"name": name}} mutableCopy];
        if (Query(request, @"views")) artist[@"views"] = @{@"top-songs": @{@"data": @[@{@"attributes": @{@"audioLocale": @"ja"}}]}};
        return @[@200, JSON(@{@"data": @[artist]})];
    }
    return @[@404, [NSData data]];
}

static NSDictionary *Tracks(NSUInteger count) {
    NSMutableDictionary *tracks = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < count; i++) {
        JPTTrackInfo *info = [JPTTrackInfo new];
        info.name = @"Fansa"; info.originalTitle = @"Fansa"; info.performanceLanguages = @[@"ja"];
        info.isrc = [NSString stringWithFormat:@"JPX00000%04lu", (unsigned long)i]; info.duration = 252000 * 2; info.disc = 2; info.number = 2;
        info.artists = [@[@[@"HaKoniwalily", @"spotify:artist:hakoniwalily"]] mutableCopy];
        tracks[[NSString stringWithFormat:@"spotify:track:t%04lu", (unsigned long)i]] = info;
    }
    return tracks;
}

static void Reset(JPTTestHandler handler) {
    JPTClearAppleCache();
    @synchronized (JPTStorageLock()) { gArtistNames = [NSMutableDictionary dictionary]; }
    @synchronized (gRequests) { [gRequests removeAllObjects]; [gHeld removeAllObjects]; gActive = 0; gPeak = 0; gHandler = handler; }
}
static NSError *gStepError;
static double Run(NSDictionary *tracks, double wait) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSDate *start = NSDate.date;
    gStepError = nil;
    JPTAppleStep([NSSet setWithArray:tracks.allKeys], tracks, ^(NSError *error) { gStepError = error; dispatch_semaphore_signal(done); });
    long timedOut = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)));
    return timedOut ? -1 : -start.timeIntervalSinceNow;
}
static void ReleaseHeld(JPTTestHandler handler) {
    NSArray *held; @synchronized (gRequests) { held = [gHeld copy]; [gHeld removeAllObjects]; }
    for (JPTAppleTestProtocol *protocol in held) [protocol answer:handler(protocol.request)];
}

int main(void) { @autoreleasepool {
    gRequests = [NSMutableArray array]; gHeld = [NSMutableArray array];
    JPTLanguagePrefs *prefs = [JPTLanguagePrefs new];
    prefs.order = @[@"zh-Hans", @"ja"]; prefs.apple = YES; prefs.foreignTracks = YES;
    JPTSetPrefs(prefs);
    gAppleTokenLoaded = YES; gAppleTokenStoredAtLaunch = YES; gAppleToken = JWT(@"first");

    // 1. Titles and artist names end to end
    Reset(^NSArray *(NSURLRequest *r) { return Catalogue(r); });
    NSDictionary *one = Tracks(1);
    double elapsed = Run(one, 5);
    NSURLRequest *first = gRequests.firstObject;
    Check(elapsed >= 0 && !gStepError, @"step completes without an error");
    Check([[JPTAppleTitle(@"spotify:track:t0000") firstObject] isEqualToString:@"ファンサ0000"], @"title adopted from the Japan storefront");
    Check([JPTArtistNamesSnapshot()[@"spotify:artist:hakoniwalily"] isEqualToString:@"ハコニワリリィ"], @"artist name adopted by English-name pairing");
    Check([first.URL.path isEqualToString:@"/v1/catalog/jp/songs"] && [Query(first, @"l") isEqualToString:@"ja"] && [Query(first, @"include") isEqualToString:@"albums"],
          @"ja song queries only the Japan storefront with albums");
    Check([[first valueForHTTPHeaderField:@"Origin"] isEqualToString:@"https://music.apple.com"]
          && [[first valueForHTTPHeaderField:@"Authorization"] hasPrefix:@"Bearer eyJ"] && ![first valueForHTTPHeaderField:@"Cookie"],
          @"requests carry Origin and the web token, no cookies");
    NSUInteger artistRequests = 0; NSMutableSet *artistLanguages = [NSMutableSet set];
    for (NSURLRequest *r in gRequests) if ([r.URL.path hasSuffix:@"/artists"]) { artistRequests++; [artistLanguages addObject:Query(r, @"l")]; }
    Check(artistRequests == 3 && [artistLanguages isEqualToSet:[NSSet setWithArray:@[@"en-US", @"ja", @"zh-Hans-CN"]]],
          @"artists: English, Japanese with top songs, and each other enabled item once");
    NSUInteger before = gRequests.count;
    Run(one, 5);
    Check(gRequests.count == before, @"a second response with the same tracks sends nothing");

    // 2. Apple off
    Reset(^NSArray *(NSURLRequest *r) { return Catalogue(r); });
    prefs.apple = NO; JPTSetPrefs(prefs);
    elapsed = Run(one, 2);
    Check(elapsed >= 0 && elapsed < 0.1 && gRequests.count == 0 && !JPTAppleTitle(@"spotify:track:t0000") && !gStepError, @"Apple off sends nothing and reports no error");
    prefs.apple = YES; JPTSetPrefs(prefs);

    // 3. Concurrency limit of 40 (50 song batches)
    Reset(^NSArray *(NSURLRequest *r) { return nil; });
    NSDictionary *many = Tracks(50 * 25);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    JPTAppleStep([NSSet setWithArray:many.allKeys], many, ^(NSError *error) { dispatch_semaphore_signal(done); });
    [NSThread sleepForTimeInterval:0.5];
    NSUInteger heldCount; @synchronized (gRequests) { heldCount = gHeld.count; }
    Check(heldCount == 40 && gPeak == 40, @"at most 40 requests in flight");
    gHandler = ^NSArray *(NSURLRequest *r) { return Catalogue(r); };
    ReleaseHeld(gHandler);
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    [NSThread sleepForTimeInterval:0.5];
    NSUInteger songRequests = 0;
    for (NSURLRequest *r in gRequests) {
        if (![r.URL.path hasSuffix:@"/songs"]) continue;
        songRequests++;
        if ([Query(r, @"filter[isrc]") componentsSeparatedByString:@","].count > 25) songRequests = 1000;
    }
    Check(songRequests == 50 && gPeak <= 40, @"25 ISRCs per request; all batches sent after release");

    // 4. 429 stops the rest of this response
    Reset(^NSArray *(NSURLRequest *r) { return nil; });
    done = dispatch_semaphore_create(0);
    __block NSError *stopError = nil;
    JPTAppleStep([NSSet setWithArray:many.allKeys], many, ^(NSError *error) { stopError = error; dispatch_semaphore_signal(done); });
    [NSThread sleepForTimeInterval:0.3];
    gHandler = ^NSArray *(NSURLRequest *r) { return @[@429, [NSData data]]; };
    ReleaseHeld(gHandler);
    long late = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    [NSThread sleepForTimeInterval:0.3];
    Check(!late && gRequests.count == 40 && !JPTAppleTitle(@"spotify:track:t0000"), @"429: queued requests are not sent; delivered without Apple names");
    Check(stopError != nil, @"429 is reported as a failure (strict mode blocks)");
    Reset(^NSArray *(NSURLRequest *r) { return @[@403, [NSData data]]; });
    Run(many, 3); [NSThread sleepForTimeInterval:0.3];
    Check(gRequests.count <= 40 && gStepError, @"403 also stops and is reported");

    // 5. Waiting limit
    Reset(^NSArray *(NSURLRequest *r) { return nil; });
    elapsed = Run(one, 3);
    Check(elapsed >= 0.9 && elapsed < 1.5 && !JPTAppleTitle(@"spotify:track:t0000"), @"limit reached: delivered without Apple names");
    Check(gStepError != nil, @"limit reached is reported as a failure (strict mode blocks)");
    NSUserDefaults *strictDefaults = [[NSUserDefaults alloc] initWithSuiteName:@"jpt.apple.network.strict"];
    JPTSetStrictMode(strictDefaults, NO); BOOL defaultBlocks = JPTBlockDelivery(gStepError, nil);
    JPTSetStrictMode(strictDefaults, YES); BOOL strictBlocks = JPTBlockDelivery(gStepError, nil);
    JPTSetStrictMode(strictDefaults, NO); [strictDefaults removePersistentDomainForName:@"jpt.apple.network.strict"];
    Check(!defaultBlocks && strictBlocks, @"the Apple failure blocks delivery only in strict mode");
    ReleaseHeld(^NSArray *(NSURLRequest *r) { return Catalogue(r); });
    [NSThread sleepForTimeInterval:0.3];
    Check(JPTAppleCachedSongs(@"ja", @"JPX000000000").count == 1 && !JPTAppleTitle(@"spotify:track:t0000"),
          @"late results fill the cache but change nothing already delivered");
    gHandler = ^NSArray *(NSURLRequest *r) { return Catalogue(r); };
    NSUInteger sent = gRequests.count;
    elapsed = Run(one, 3);
    for (NSUInteger i = sent; i < gRequests.count; i++) if ([[gRequests[i] URL].path hasSuffix:@"/songs"]) elapsed = -2;
    Check(elapsed >= 0 && [[JPTAppleTitle(@"spotify:track:t0000") firstObject] isEqualToString:@"ファンサ0000"] && !gStepError, @"the next response uses the cached songs");

    // 6. 401 renews the token once from the web player's script
    NSString *renewed = JWT(@"renewed");
    gAppleTokenStoredAtLaunch = NO; gAppleTokenDownloads = 0;
    Reset(^NSArray *(NSURLRequest *r) {
        if ([r.URL.host isEqualToString:@"music.apple.com"]) {
            if ([r.URL.path isEqualToString:@"/404"]) return @[@404, [@"<script src=\"/assets/index~abc123.js\"></script>" dataUsingEncoding:NSUTF8StringEncoding]];
            if ([r.URL.path isEqualToString:@"/assets/index~abc123.js"]) return @[@200, [[NSString stringWithFormat:@"var a=\"%@\";", renewed] dataUsingEncoding:NSUTF8StringEncoding]];
        }
        if (![[r valueForHTTPHeaderField:@"Authorization"] hasSuffix:renewed]) return @[@401, [NSData data]];
        return Catalogue(r);
    });
    Run(one, 5);
    Check([gAppleToken isEqualToString:renewed] && [[JPTAppleTitle(@"spotify:track:t0000") firstObject] isEqualToString:@"ファンサ0000"],
          @"401: token renewed from the 404 page script and the request retried");
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kJPTAppleTokenKey];
    gHandler = ^NSArray *(NSURLRequest *r) { return @[@401, [NSData data]]; };
    JPTClearAppleCache(); [gRequests removeAllObjects];
    elapsed = Run(one, 5);
    NSUInteger downloads = 0;
    for (NSURLRequest *r in gRequests) downloads += [r.URL.host isEqualToString:@"music.apple.com"];
    Check(elapsed >= 0 && !JPTAppleTitle(@"spotify:track:t0000") && downloads <= 2, @"a rejected token is renewed at most once more per process");
    Check(gStepError != nil, @"a token that stays rejected is reported as a failure");

    // 7. Malformed responses pass through
    gAppleToken = JWT(@"third"); gAppleTokenDownloads = 9;
    Reset(^NSArray *(NSURLRequest *r) { return @[@200, [@"<html>maintenance</html>" dataUsingEncoding:NSUTF8StringEncoding]]; });
    elapsed = Run(one, 3);
    Check(elapsed >= 0 && !JPTAppleTitle(@"spotify:track:t0000") && !JPTArtistNamesSnapshot()[@"spotify:artist:hakoniwalily"], @"malformed JSON: nothing adopted");
    Check(gStepError != nil, @"malformed JSON is reported as a failure");

    // 7b. No match is a completed answer, not a failure
    gAppleToken = JWT(@"fourth");
    Reset(^NSArray *(NSURLRequest *r) { return [r.URL.path hasSuffix:@"/songs"] ? @[@200, JSON(@{@"data": @[]})] : @[@404, [NSData data]]; });
    elapsed = Run(one, 3);
    Check(elapsed >= 0 && !JPTAppleTitle(@"spotify:track:t0000") && !gStepError, @"Apple without the song: nothing adopted, no failure");

    // 9. Concurrent 401s on one token renew it once and every batch is retried with the new token
    NSString *stale = JWT(@"stale"), *fresh = JWT(@"fresh");
    gAppleToken = stale; gAppleTokenStoredAtLaunch = YES; gAppleTokenDownloads = 0;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kJPTAppleTokenKey];
    Reset(^NSArray *(NSURLRequest *r) {
        if ([r.URL.host isEqualToString:@"music.apple.com"]) {
            if ([r.URL.path isEqualToString:@"/404"]) return @[@404, [@"<script src=\"/assets/index~fresh.js\"></script>" dataUsingEncoding:NSUTF8StringEncoding]];
            return @[@200, [[NSString stringWithFormat:@"var a=\"%@\";", fresh] dataUsingEncoding:NSUTF8StringEncoding]];
        }
        if ([[r valueForHTTPHeaderField:@"Authorization"] hasSuffix:stale]) return nil;   // held, answered 401 together
        return Catalogue(r);
    });
    NSDictionary *hundred = Tracks(100);
    done = dispatch_semaphore_create(0);
    __block NSError *renewError = nil;
    JPTAppleStep([NSSet setWithArray:hundred.allKeys], hundred, ^(NSError *error) { renewError = error; dispatch_semaphore_signal(done); });
    for (int i = 0; i < 50; i++) { NSUInteger n; @synchronized (gRequests) { n = gHeld.count; } if (n == 4) break; [NSThread sleepForTimeInterval:0.02]; }
    @synchronized (gRequests) { heldCount = gHeld.count; }
    ReleaseHeld(^NSArray *(NSURLRequest *r) { return @[@401, [NSData data]]; });
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    NSUInteger adopted = 0, scripts = 0;
    for (NSUInteger i = 0; i < 100; i++) adopted += JPTAppleTitle([NSString stringWithFormat:@"spotify:track:t%04lu", (unsigned long)i]) != nil;
    for (NSURLRequest *r in gRequests) scripts += [r.URL.path hasPrefix:@"/assets/"];
    Check(heldCount == 4 && scripts == 1 && adopted == 100 && [gAppleToken isEqualToString:fresh] && !renewError,
          @"four concurrent 401s: one download, all 100 titles adopted with the new token");

    // 10. A token download does not hold up readers of the Apple result cache, and an unavailable token is a failure
    gAppleToken = nil; gAppleTokenStoredAtLaunch = NO; gAppleTokenDownloads = 0;
    Reset(^NSArray *(NSURLRequest *r) { return [r.URL.host isEqualToString:@"music.apple.com"] ? nil : Catalogue(r); });
    done = dispatch_semaphore_create(0);
    __block NSError *tokenError = nil;
    JPTAppleStep([NSSet setWithArray:one.allKeys], one, ^(NSError *error) { tokenError = error; dispatch_semaphore_signal(done); });
    for (int i = 0; i < 50; i++) { NSUInteger n; @synchronized (gRequests) { n = gHeld.count; } if (n == 1) break; [NSThread sleepForTimeInterval:0.02]; }
    NSDate *readStart = NSDate.date;
    JPTAppleCachedSongs(@"ja", @"JPX000000000");
    double readTime = -readStart.timeIntervalSinceNow;
    Check(readTime < 0.1, @"reading the Apple result cache does not wait for a token download");
    ReleaseHeld(^NSArray *(NSURLRequest *r) { return @[@404, [@"<html></html>" dataUsingEncoding:NSUTF8StringEncoding]]; });
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    Check(tokenError != nil, @"no token available is reported as a failure (strict mode blocks)");

    // 8. Tracks that do not enter send nothing
    Reset(^NSArray *(NSURLRequest *r) { return Catalogue(r); });
    NSMutableDictionary *skip = [NSMutableDictionary dictionary];
    JPTTrackInfo *named = [JPTTrackInfo new]; named.name = @"既に日本語"; named.performanceLanguages = @[@"ja"]; named.isrc = @"JPX000000001"; named.duration = 2;
    named.artists = [@[@[@"米津玄師", @"spotify:artist:y"]] mutableCopy];
    JPTTrackInfo *noIsrc = [JPTTrackInfo new]; noIsrc.name = @"Fansa"; noIsrc.performanceLanguages = @[@"ja"]; noIsrc.duration = 2; noIsrc.artists = [NSMutableArray array];
    JPTTrackInfo *korean = [JPTTrackInfo new]; korean.name = @"Love"; korean.performanceLanguages = @[@"ko"]; korean.isrc = @"KRX000000001"; korean.duration = 2;
    korean.artists = [@[@[@"IU", @"spotify:artist:iu"]] mutableCopy];
    skip[@"spotify:track:named"] = named; skip[@"spotify:track:noisrc"] = noIsrc; skip[@"spotify:track:korean"] = korean;
    elapsed = Run(skip, 2);
    Check(elapsed >= 0 && gRequests.count == 0 && !gStepError, @"CJK titles and artists, missing ISRC, and Korean songs without ko send nothing");

    printf("%lu checks, %lu failures\n", (unsigned long)checks, (unsigned long)failures);
    return failures ? 1 : 0;
} }
