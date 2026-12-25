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
static void WaitHeld(NSUInteger count) {
    for (int i = 0; i < 100; i++) { NSUInteger n; @synchronized (gRequests) { n = gHeld.count; } if (n >= count) return; [NSThread sleepForTimeInterval:0.02]; }
}

// Album entity whose own tracks (ISRC JPX00000<first...>) are in the original cache; returns the client's album metadata.
static NSDictionary *Album(NSString *uri, NSUInteger first, NSUInteger count, NSString *name) {
    JPTAlbumInfo *album = [JPTAlbumInfo new];
    album.name = name; album.upc = @"123";
    NSMutableSet *uris = [NSMutableSet set];
    @synchronized (gOriginalCache) {
        for (NSUInteger i = first; i < first + count; i++) {
            JPTTrackInfo *info = [JPTTrackInfo new];
            info.name = @"Fansa"; info.performanceLanguages = @[@"ja"]; info.albumURI = uri; info.albumName = name;
            info.isrc = [NSString stringWithFormat:@"JPX00000%04lu", (unsigned long)i]; info.duration = 252000 * 2;
            info.disc = 2; info.number = (i - first + 1) * 2;
            info.artists = [@[@[@"HaKoniwalily", @"spotify:artist:hakoniwalily"]] mutableCopy];
            NSString *track = [NSString stringWithFormat:@"spotify:track:t%04lu", (unsigned long)i];
            gOriginalCache[track] = info; [uris addObject:track];
        }
        album.trackURIs = uris; gOriginalCache[uri] = album;
    }
    return @{uri: album};
}
static NSSet *AskedISRCs(void) {
    NSMutableSet *asked = [NSMutableSet set];
    @synchronized (gRequests) {
        for (NSURLRequest *r in gRequests) if ([r.URL.path hasSuffix:@"/songs"])
            [asked addObjectsFromArray:[Query(r, @"filter[isrc]") componentsSeparatedByString:@","]];
    }
    return asked;
}
static BOOL Registered(NSString *album) {
    @synchronized (JPTAppleAlbumWorkLock()) { return gAppleAlbumWork[album] != nil; }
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

    // 11. An album entity alone looks up its own tracks (titles only) and has the album name before it is delivered
    gOriginalCache = [NSMutableDictionary dictionary];
    gAppleToken = JWT(@"album"); gAppleTokenStoredAtLaunch = YES;
    Reset(^NSArray *(NSURLRequest *r) { return Catalogue(r); });
    NSDictionary *albumA = Album(@"spotify:album:aaaa", 0, 1, @"Fansa");
    elapsed = Run(albumA, 5);
    Check(elapsed >= 0 && !gStepError && [JPTAppleAlbumName(@"spotify:album:aaaa") isEqualToString:@"ファンサ"]
          && [[JPTAppleTitle(@"spotify:track:t0000") firstObject] isEqualToString:@"ファンサ0000"],
          @"album entity alone: Apple album name and its track title from the album's own tracks");
    BOOL nameRequests = NO;
    for (NSURLRequest *r in gRequests) if ([r.URL.path hasSuffix:@"/artists"] && ![Query(r, @"l") isEqualToString:@"ja"]) nameRequests = YES;
    Check(!nameRequests && !JPTArtistNamesSnapshot()[@"spotify:artist:hakoniwalily"], @"album tracks are title-only: no artist-name requests or names");
    Check(!Registered(@"spotify:album:aaaa"), @"nothing stays registered after the step");
    NSUInteger sentBefore = gRequests.count;
    elapsed = Run(albumA, 2);
    Check(elapsed >= 0 && elapsed < 0.2 && gRequests.count == sentBefore, @"an album that already has its Apple name sends nothing");

    // 12. At most 25 tracks per album, first in disc and track order; CJK album names send nothing
    Reset(^NSArray *(NSURLRequest *r) { return Catalogue(r); });
    Run(Album(@"spotify:album:bbbb", 100, 30, @"Big"), 5);
    NSMutableSet *first25 = [NSMutableSet set];
    for (NSUInteger i = 100; i < 125; i++) [first25 addObject:[NSString stringWithFormat:@"JPX00000%04lu", (unsigned long)i]];
    Check([AskedISRCs() isEqualToSet:first25], @"a 30-track album asks for its first 25 tracks only");
    Reset(^NSArray *(NSURLRequest *r) { return Catalogue(r); });
    elapsed = Run(Album(@"spotify:album:cccc", 200, 1, @"ファンサ"), 2);
    Check(elapsed >= 0 && gRequests.count == 0 && !gStepError, @"an album whose Spotify name has CJK sends nothing");

    // 13. An album response waits for a running track step on the same album, then has the name
    Reset(^NSArray *(NSURLRequest *r) { return nil; });
    Album(@"spotify:album:dddd", 300, 2, @"Fansa");
    NSString *trackD = @"spotify:track:t0300";
    dispatch_semaphore_t trackDone = dispatch_semaphore_create(0), albumReady = dispatch_semaphore_create(0);
    JPTAppleStep([NSSet setWithObject:trackD], @{trackD: gOriginalCache[trackD]}, ^(NSError *error) { dispatch_semaphore_signal(trackDone); });
    WaitHeld(1);
    __block BOOL waitedOut = NO;
    JPTAppleAwaitAlbums([NSSet setWithObject:@"spotify:album:dddd"], ^{ waitedOut = YES; dispatch_semaphore_signal(albumReady); });
    [NSThread sleepForTimeInterval:0.2];
    Check(!waitedOut, @"the album response waits while a track step for the same album runs");
    gHandler = ^NSArray *(NSURLRequest *r) { return Catalogue(r); };
    ReleaseHeld(gHandler);
    long timedOut = dispatch_semaphore_wait(albumReady, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    dispatch_semaphore_wait(trackDone, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC));
    Check(!timedOut && [JPTAppleAlbumName(@"spotify:album:dddd") isEqualToString:@"ファンサ"], @"released when the track step ends, with the album name");

    // 14. Two responses for one album: one album job; the second sends nothing and waits for it
    Reset(^NSArray *(NSURLRequest *r) { return nil; });
    NSDictionary *albumE = Album(@"spotify:album:eeee", 400, 1, @"Fansa");
    dispatch_semaphore_t firstDone = dispatch_semaphore_create(0), secondDone = dispatch_semaphore_create(0);
    JPTAppleStep([NSSet setWithObject:@"spotify:album:eeee"], albumE, ^(NSError *error) { dispatch_semaphore_signal(firstDone); });
    WaitHeld(1);
    NSUInteger sentFirst = gRequests.count;
    __block BOOL secondOut = NO;
    JPTAppleStep([NSSet setWithObject:@"spotify:album:eeee"], albumE, ^(NSError *error) {
        JPTAppleAwaitAlbums([NSSet setWithObject:@"spotify:album:eeee"], ^{ secondOut = YES; dispatch_semaphore_signal(secondDone); });
    });
    [NSThread sleepForTimeInterval:0.2];
    Check(gRequests.count == sentFirst && !secondOut, @"the second response for the album sends nothing and waits");
    gHandler = ^NSArray *(NSURLRequest *r) { return Catalogue(r); };
    ReleaseHeld(gHandler);
    timedOut = dispatch_semaphore_wait(secondDone, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    dispatch_semaphore_wait(firstDone, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC));
    Check(!timedOut && [JPTAppleAlbumName(@"spotify:album:eeee") isEqualToString:@"ファンサ"], @"the second response is released with the first one's album name");

    // 15. Limits: an album step that never answers ends at the album step limit (1.6x) with a failure; a wait never outlasts it
    Reset(^NSArray *(NSURLRequest *r) { return nil; });
    NSDictionary *albumF = Album(@"spotify:album:ffff", 500, 1, @"Fansa");
    dispatch_semaphore_t limitDone = dispatch_semaphore_create(0);
    __block NSError *ownError = nil;
    NSDate *limitStart = NSDate.date;
    JPTAppleStep([NSSet setWithObject:@"spotify:album:ffff"], albumF, ^(NSError *error) {
        ownError = error;
        JPTAppleAwaitAlbums([NSSet setWithObject:@"spotify:album:ffff"], ^{ dispatch_semaphore_signal(limitDone); });
    });
    timedOut = dispatch_semaphore_wait(limitDone, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    elapsed = -limitStart.timeIntervalSinceNow;
    Check(!timedOut && elapsed >= 1.5 && elapsed < 2.1 && ownError && !JPTAppleAlbumName(@"spotify:album:ffff") && !Registered(@"spotify:album:ffff"),
          @"album step without answers: ends at the album limit, reports a failure (strict mode blocks), releases its album");
    ReleaseHeld(^NSArray *(NSURLRequest *r) { return @[@404, [NSData data]]; });
    JPTAppleBeginAlbums(nil, [NSSet setWithObject:@"spotify:album:gggg"]);
    limitStart = NSDate.date;
    JPTAppleAwaitAlbums([NSSet setWithObject:@"spotify:album:gggg"], ^{ dispatch_semaphore_signal(limitDone); });
    timedOut = dispatch_semaphore_wait(limitDone, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    elapsed = -limitStart.timeIntervalSinceNow;
    JPTAppleEndAlbums(nil, [NSSet setWithObject:@"spotify:album:gggg"]);
    Check(!timedOut && elapsed >= 1.5 && elapsed < 2.1, @"a wait on work that never ends is released at the album limit");
    limitStart = NSDate.date;
    JPTAppleAwaitAlbums([NSSet setWithObjects:@"spotify:album:zzzz", @"spotify:track:t0000", nil], ^{ dispatch_semaphore_signal(limitDone); });
    timedOut = dispatch_semaphore_wait(limitDone, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC));
    Check(!timedOut && -limitStart.timeIntervalSinceNow < 0.1, @"no registered work: released at once");

    // 16. Saturation: album responses and a large track step with every Apple request held all finish by the limit
    Reset(^NSArray *(NSURLRequest *r) { return nil; });
    dispatch_group_t all = dispatch_group_create();
    dispatch_group_enter(all);
    JPTAppleStep([NSSet setWithArray:many.allKeys], many, ^(NSError *error) { dispatch_group_leave(all); });
    for (NSUInteger i = 0; i < 12; i++) {
        NSString *uri = [NSString stringWithFormat:@"spotify:album:s%03lu", (unsigned long)(i % 6)];
        NSDictionary *album = Album(uri, 2000 + (i % 6) * 10, 10, @"Fansa");
        dispatch_group_enter(all);
        JPTAppleStep([NSSet setWithObject:uri], album, ^(NSError *error) {
            JPTAppleAwaitAlbums([NSSet setWithObject:uri], ^{ dispatch_group_leave(all); });
        });
    }
    limitStart = NSDate.date;
    timedOut = dispatch_group_wait(all, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    elapsed = -limitStart.timeIntervalSinceNow;
    BOOL leftover = NO;
    for (NSUInteger i = 0; i < 6; i++) leftover |= Registered([NSString stringWithFormat:@"spotify:album:s%03lu", (unsigned long)i]);
    Check(!timedOut && elapsed < 2.2 && !leftover, @"saturated Apple queue: every album response is released by the album limit, nothing stays registered");
    ReleaseHeld(^NSArray *(NSURLRequest *r) { return @[@404, [NSData data]]; });

    // 17. Album steps retry one server error per request; track steps do not (unchanged)
    NSMutableSet *failedOnce = [NSMutableSet set];
    JPTTestHandler flaky = ^NSArray *(NSURLRequest *r) {
        if (![failedOnce containsObject:r.URL.absoluteString]) { [failedOnce addObject:r.URL.absoluteString]; return @[@503, [NSData data]]; }
        return Catalogue(r);
    };
    Reset(flaky);
    elapsed = Run(Album(@"spotify:album:hhhh", 600, 1, @"Fansa"), 3);
    songRequests = 0;
    for (NSURLRequest *r in gRequests) if ([r.URL.path hasSuffix:@"/songs"]) songRequests++;
    Check(elapsed >= 0 && !gStepError && songRequests == 2 && [JPTAppleAlbumName(@"spotify:album:hhhh") isEqualToString:@"ファンサ"],
          @"album step: a 503 is retried once, then the album name is adopted without a failure");
    [failedOnce removeAllObjects];
    Reset(flaky);
    elapsed = Run(Tracks(1), 3);
    songRequests = 0;
    for (NSURLRequest *r in gRequests) if ([r.URL.path hasSuffix:@"/songs"]) songRequests++;
    Check(elapsed >= 0 && gStepError && songRequests == 1 && !JPTAppleTitle(@"spotify:track:t0000"),
          @"track step: a 503 is not retried and is reported as a failure");
    Reset(^NSArray *(NSURLRequest *r) { return @[@503, [NSData data]]; });
    elapsed = Run(Album(@"spotify:album:iiii", 700, 1, @"Fansa"), 3);
    songRequests = 0;
    for (NSURLRequest *r in gRequests) if ([r.URL.path hasSuffix:@"/songs"]) songRequests++;
    Check(elapsed >= 0 && elapsed < 1.0 && gStepError && songRequests == 2 && !JPTAppleAlbumName(@"spotify:album:iiii"),
          @"album step: a second 503 fails the step at once (strict mode blocks)");

    // 18. Steps asking for the same songs at the same time share one request; its answer and failure reach both
    for (int round = 0; round < 2; round++) {
        __block BOOL holding = YES;
        Reset(^NSArray *(NSURLRequest *r) { return holding && [r.URL.path hasSuffix:@"/songs"] ? nil : Catalogue(r); });
        NSDictionary *tracks = Tracks(3);
        dispatch_group_t both = dispatch_group_create();
        __block NSError *firstError = nil, *secondError = nil;
        dispatch_group_enter(both);
        JPTAppleStep([NSSet setWithArray:tracks.allKeys], tracks, ^(NSError *error) { firstError = error; dispatch_group_leave(both); });
        WaitHeld(1);
        NSUInteger alone; @synchronized (gRequests) { alone = gRequests.count; }
        dispatch_group_enter(both);
        JPTAppleStep([NSSet setWithArray:tracks.allKeys], tracks, ^(NSError *error) { secondError = error; dispatch_group_leave(both); });
        [NSThread sleepForTimeInterval:0.1];
        NSUInteger shared; @synchronized (gRequests) { shared = gRequests.count; }
        holding = NO;
        ReleaseHeld(round ? ^NSArray *(NSURLRequest *r) { return @[@503, [NSData data]]; } : ^NSArray *(NSURLRequest *r) { return Catalogue(r); });
        BOOL timedOut = dispatch_group_wait(both, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0;
        if (!round) Check(!timedOut && alone >= 1 && shared == alone && !firstError && !secondError
                          && [[JPTAppleTitle(@"spotify:track:t0000") firstObject] isEqualToString:@"ファンサ0000"],
                          [NSString stringWithFormat:@"a second step joins the songs request in flight (%lu requests, not %lu)", (unsigned long)shared, (unsigned long)(alone * 2)]);
        else {
            NSUInteger after; @synchronized (gRequests) { after = gRequests.count; }
            Check(!timedOut && shared == alone && firstError && !secondError && after > alone && [[JPTAppleTitle(@"spotify:track:t0000") firstObject] isEqualToString:@"ファンサ0000"],
                  @"a failed shared request fails its own step; a step waiting on it asks once more on its own");
        }
    }

    printf("%lu checks, %lu failures\n", (unsigned long)checks, (unsigned long)failures);
    return failures ? 1 : 0;
} }
