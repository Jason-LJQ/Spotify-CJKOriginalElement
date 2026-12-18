// Offline A/B replay (plan section 9.1): runs one plugin build through its real request and delegate hooks on
// recorded Spotify and Apple responses. Responses missing from the cache are fetched live once and recorded, so a
// second run (and the other build) replays the same bytes.
// Build: clang -fobjc-arc -O2 -framework Foundation -lz -lsqlite3 -DJPT_SOURCE='"<dir>/JPOriginalTitles.m"' [-DJPT_CANDIDATE]
// Run:   ab_replay <cache dir> <requests file> <client Accept-Language> <output dir>
//        env AB_SPOTIFY_TOKEN_FILE, AB_APPLE_TOKEN_FILE (live recording), AB_OFFLINE=1 (fail on cache miss),
//        AB_APPLE_FAIL=timeout|401|429|malformed (failure injection). Settings via NSUserDefaults arguments.
#define JPT_MANAGEMENT_TEST 1
#define JPT_LOOKUP_TEST_PROTOCOL 1
#define JPT_LOOKUP_TEST_TIMEOUT 300
#ifdef JPT_CANDIDATE
#define JPT_APPLE_TEST_PROTOCOL 1
#ifdef AB_RECORD
// Recording waits for live answers; replays use the shipping limits.
#define JPT_APPLE_TEST_LIMIT 600
#define JPT_APPLE_TEST_TIMEOUT 120
#endif
#define JPT_CURRENT_DEFAULTS 1
#endif
#include JPT_SOURCE

static NSMutableDictionary<NSString *, NSData *> *gSpotify;        // "lang|uri|kind" -> entry bytes (empty: absent)
static NSMutableDictionary<NSString *, NSDictionary *> *gApple;    // URL -> {status, body}
static NSString *gSpotifyToken, *gCacheDir;
static BOOL gOffline, gDirty;
static NSUInteger gLive, gMisses;
static NSUInteger gSpotifyCalls, gAppleCalls; // transport calls, for per-response request counts (plan 9.3)

static NSData *Sync(NSURLRequest *request, NSInteger *status) {
    static NSURLSession *plain;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.timeoutIntervalForRequest = 60; config.HTTPCookieStorage = nil;
        plain = [NSURLSession sessionWithConfiguration:config];
    });
    __block NSData *body = nil; __block NSInteger code = 0;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[plain dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        body = data; code = [(NSHTTPURLResponse *)response statusCode]; dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (status) *status = code;
    return body;
}

// Live Apple fetches go through curl: a local firewall holds new binaries' connections to Apple hosts.
static NSData *Curl(NSURLRequest *request, NSInteger *status) {
    NSString *file = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSMutableArray *args = [@[@"-s", @"-g", @"--max-time", @"60", @"-o", file, @"-w", @"%{http_code}"] mutableCopy];
    [request.allHTTPHeaderFields enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) {
        [args addObject:@"-H"]; [args addObject:[NSString stringWithFormat:@"%@: %@", k, v]];
    }];
    [args addObject:request.URL.absoluteString];
    NSTask *task = [NSTask new]; task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/curl"]; task.arguments = args;
    NSPipe *pipe = [NSPipe pipe]; task.standardOutput = pipe;
    if (![task launchAndReturnError:nil]) { if (status) *status = 0; return nil; }
    NSData *out = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (status) *status = [[[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] integerValue];
    NSData *body = [NSData dataWithContentsOfFile:file];
    [NSFileManager.defaultManager removeItemAtPath:file error:nil];
    return body;
}

static NSData *RequestBody(NSURLRequest *request) {
    NSData *input = request.HTTPBody;
    if (!input && request.HTTPBodyStream) {
        NSInputStream *stream = request.HTTPBodyStream; [stream open]; NSMutableData *buffer = [NSMutableData data]; uint8_t bytes[8192];
        for (int idle = 0; idle < 2000; ) {
            NSStreamStatus status = stream.streamStatus;
            if (status == NSStreamStatusAtEnd || status == NSStreamStatusError || status == NSStreamStatusClosed) break;
            NSInteger n = stream.hasBytesAvailable || status == NSStreamStatusOpen ? [stream read:bytes maxLength:sizeof(bytes)] : 0;
            if (n > 0) { [buffer appendBytes:bytes length:n]; idle = 0; }
            else if (n < 0) break;
            else { if (status == NSStreamStatusOpen && !stream.hasBytesAvailable && buffer.length) break; usleep(1000); idle++; }
        }
        [stream close]; input = buffer;
    }
    NSString *encoding = [request valueForHTTPHeaderField:@"Content-Encoding"];
    if (encoding.length && [encoding caseInsensitiveCompare:@"gzip"] == NSOrderedSame) input = JPTGunzip(input);
    return input;
}

@interface JPTTestTransportProtocol : NSURLProtocol
@end
@implementation JPTTestTransportProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return [request.URL.host hasSuffix:@"spotify.com"]; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)deliver:(NSArray *)result {
    if (result.count == 1) { [self.client URLProtocol:self didFailWithError:result[0]]; return; }
    [self reply:[result[0] integerValue] body:result[1]];
}
- (void)startLoading {
    NSThread *thread = NSThread.currentThread;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *result = [self produce];
        [self performSelector:@selector(deliver:) onThread:thread withObject:result waitUntilDone:NO modes:@[NSRunLoopCommonModes]];
    });
}
- (void)reply:(NSInteger)status body:(NSData *)body {
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:@{}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    if (body.length) [self.client URLProtocol:self didLoadData:body];
    [self.client URLProtocolDidFinishLoading:self];
}
- (NSArray *)produce {
    @synchronized (NSNull.null) { gSpotifyCalls++; }
    if (![self.request.URL.path hasSuffix:@"/extended-metadata/v0/extended-metadata"]) return @[@503, [NSData data]];
    NSData *input = RequestBody(self.request);
    NSString *lang = [self.request valueForHTTPHeaderField:@"Accept-Language"] ?: @"";
    NSData *header = nil;
    NSMutableArray<NSArray *> *wanted = [NSMutableArray array];   // @[uri, kind]
    JPTReader r = JPTReaderMake(input.bytes, input.length); JPTField f; BOOL ok;
    while (JPTNext(&r, &f, &ok)) {
        if (f.field == 1 && f.wire == 2) header = [NSData dataWithBytes:f.data length:f.len];
        if (f.field != 2 || f.wire != 2) continue;
        NSString *uri = JPTSubString(&f, 1);
        JPTReader er = JPTReaderMake(f.data, f.len); JPTField ef; BOOL eok;
        while (JPTNext(&er, &ef, &eok)) if (ef.field == 2 && ef.wire == 2) {
            JPTReader qr = JPTReaderMake(ef.data, ef.len); JPTField qf; BOOL qok;
            while (JPTNext(&qr, &qf, &qok)) if (qf.field == 1 && qf.wire == 0 && uri) [wanted addObject:@[uri, @(qf.varint)]];
        }
    }
    if (getenv("AB_DEBUG")) fprintf(stderr, "spotify %s raw %lu stream %d enc %s body %lu wanted %lu lang %s\n", self.request.URL.path.UTF8String, (unsigned long)self.request.HTTPBody.length, self.request.HTTPBodyStream != nil, [[self.request valueForHTTPHeaderField:@"Content-Encoding"] ?: @"-" UTF8String], (unsigned long)input.length, (unsigned long)wanted.count, lang.UTF8String);
    NSString *(^key)(NSArray *) = ^NSString *(NSArray *item) { return [NSString stringWithFormat:@"%@|%@|%@", lang, item[0], item[1]]; };
    NSMutableArray *missing = [NSMutableArray array];
    @synchronized (gSpotify) { for (NSArray *item in wanted) if (!gSpotify[key(item)]) [missing addObject:item]; }
    if (missing.count) {
        @synchronized (gSpotify) { gMisses += missing.count; }
        if (gOffline || !gSpotifyToken) return @[[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil]];
        NSMutableData *body = [NSMutableData data];
        if (header) JPTWriteData(body, 1, header);
        NSMutableDictionary<NSString *, NSMutableArray *> *byURI = [NSMutableDictionary dictionary];
        NSMutableArray *order = [NSMutableArray array];
        for (NSArray *item in missing) { if (!byURI[item[0]]) { byURI[item[0]] = [NSMutableArray array]; [order addObject:item[0]]; } [byURI[item[0]] addObject:item[1]]; }
        for (NSString *uri in order) {
            NSMutableData *entity = [NSMutableData data]; JPTWriteString(entity, 1, uri);
            for (NSNumber *kind in byURI[uri]) { NSMutableData *query = [NSMutableData data]; JPTWriteVarint(query, 1 << 3); JPTWriteVarint(query, kind.unsignedLongLongValue); JPTWriteData(entity, 2, query); }
            JPTWriteData(body, 2, entity);
        }
        NSMutableURLRequest *live = [NSMutableURLRequest requestWithURL:self.request.URL];
        live.HTTPMethod = @"POST"; live.HTTPBody = body; live.HTTPShouldHandleCookies = NO;
        [live setValue:[@"Bearer " stringByAppendingString:gSpotifyToken] forHTTPHeaderField:@"Authorization"];
        [live setValue:@"application/protobuf" forHTTPHeaderField:@"Content-Type"];
        [live setValue:@"application/protobuf" forHTTPHeaderField:@"Accept"];
        if (lang.length) [live setValue:lang forHTTPHeaderField:@"Accept-Language"];
        NSInteger status = 0; NSData *answer = nil;
        for (int attempt = 0; attempt < 4 && status != 200; attempt++) {
            if (attempt) [NSThread sleepForTimeInterval:2 * attempt];
            answer = Sync(live, &status);
        }
        if (status != 200) { fprintf(stderr, "live Spotify HTTP %ld\n", (long)status); return @[@(status ?: 503), [NSData data]]; }
        NSMutableDictionary *found = [NSMutableDictionary dictionary];
        JPTReader ar = JPTReaderMake(answer.bytes, answer.length); JPTField af; BOOL aok;
        while (JPTNext(&ar, &af, &aok)) {
            if (af.field != 2 || af.wire != 2) continue;
            uint64_t kind = JPTArrayKind(&af);
            JPTReader xr = JPTReaderMake(af.data, af.len); JPTField xf; BOOL xok;
            while (JPTNext(&xr, &xf, &xok)) if (xf.field == 3 && xf.wire == 2) {
                NSString *uri = JPTSubString(&xf, 2);
                if (uri) found[[NSString stringWithFormat:@"%@|%@|%llu", lang, uri, kind]] = [NSData dataWithBytes:xf.data length:xf.len];
            }
        }
        @synchronized (gSpotify) {
            for (NSArray *item in missing) gSpotify[key(item)] = found[key(item)] ?: [NSData data];
            gLive++; gDirty = YES;
        }
    }
    // One array per kind, entries in request order
    NSMutableArray *kinds = [NSMutableArray array]; NSMutableDictionary *entries = [NSMutableDictionary dictionary];
    @synchronized (gSpotify) {
        for (NSArray *item in wanted) {
            NSData *entry = gSpotify[key(item)];
            if (!entry.length) continue;
            if (!entries[item[1]]) { entries[item[1]] = [NSMutableArray array]; [kinds addObject:item[1]]; }
            [entries[item[1]] addObject:entry];
        }
    }
    NSMutableData *out = [NSMutableData data];
    for (NSNumber *kind in kinds) {
        NSMutableData *array = [NSMutableData data]; JPTWriteVarint(array, 2 << 3); JPTWriteVarint(array, kind.unsignedLongLongValue);
        for (NSData *entry in entries[kind]) JPTWriteData(array, 3, entry);
        JPTWriteData(out, 2, array);
    }
    return @[@200, out];
}
- (void)stopLoading {}
@end

@interface JPTAppleTestProtocol : NSURLProtocol
@end
@implementation JPTAppleTestProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return [request.URL.host hasSuffix:@"apple.com"]; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)deliver:(NSArray *)result {
    if (result.count == 1) { [self.client URLProtocol:self didFailWithError:result[0]]; return; }
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:[result[0] integerValue] HTTPVersion:@"HTTP/2" headerFields:@{}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    if ([result[1] length]) [self.client URLProtocol:self didLoadData:result[1]];
    [self.client URLProtocolDidFinishLoading:self];
}
- (void)startLoading {
    NSThread *thread = NSThread.currentThread;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *result = [self produce];
        [self performSelector:@selector(deliver:) onThread:thread withObject:result waitUntilDone:NO modes:@[NSRunLoopCommonModes]];
    });
}
- (NSArray *)produce {
    @synchronized (NSNull.null) { gAppleCalls++; }
    if (getenv("AB_APPLE_URLS")) fprintf(stderr, "apple %s\n", self.request.URL.absoluteString.UTF8String);
    NSString *fail = NSProcessInfo.processInfo.environment[@"AB_APPLE_FAIL"];
    NSInteger status = 200; NSData *body = nil;
    if ([fail isEqualToString:@"timeout"]) {
        return @[[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil]];
    } else if ([fail isEqualToString:@"401"] || [fail isEqualToString:@"429"] || [fail isEqualToString:@"403"]) {
        status = fail.integerValue; body = [NSData data];
    } else if ([fail isEqualToString:@"malformed"]) {
        body = [@"<html>error</html>" dataUsingEncoding:NSUTF8StringEncoding];
    } else {
        NSString *key = self.request.URL.absoluteString; NSDictionary *cached;
        @synchronized (gApple) { cached = gApple[key]; }
        if (!cached) {
            if (gOffline) return @[[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil]];
            // A fresh request: a copy of the protocol's request is routed back to the (blocked) custom-protocol thread
            NSMutableURLRequest *live = [NSMutableURLRequest requestWithURL:self.request.URL];
            live.HTTPShouldHandleCookies = NO;
            [self.request.allHTTPHeaderFields enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) { [live setValue:v forHTTPHeaderField:k]; }];
            NSInteger code = 0; NSData *data = nil;
            for (int attempt = 0; attempt < 4; attempt++) {
                if (attempt) [NSThread sleepForTimeInterval:2 * attempt];
                data = Curl(live, &code);
                if (code == 200 || code == 404) break;
            }
            if (getenv("AB_DEBUG")) fprintf(stderr, "apple live %ld %lu %s\n", (long)code, (unsigned long)data.length, key.UTF8String);
            cached = @{@"status": @(code), @"body": data ?: [NSData data]};
            @synchronized (gApple) { gApple[key] = cached; gLive++; gDirty = YES; }
        }
        status = [cached[@"status"] integerValue]; body = cached[@"body"];
    }
    return @[@(status), body ?: [NSData data]];
}
- (void)stopLoading {}
@end

// The class name the plugin hooks; it only collects what the plugin delivers.
@interface SPTCoreURLSessionDataDelegate : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSMutableData *data;
@property (nonatomic, strong) NSError *error;
@property (nonatomic, strong) dispatch_semaphore_t done;
@end
@implementation SPTCoreURLSessionDataDelegate
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data { [self.data appendData:data]; }
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error { self.error = error; dispatch_semaphore_signal(self.done); }
@end

static NSData *ClientBody(NSArray<NSString *> *uris, NSArray<NSNumber *> *kinds) {
    NSMutableData *header = [NSMutableData data], *body = [NSMutableData data];
    JPTWriteString(header, 1, @"US"); JPTWriteString(header, 2, @"premium");
    JPTWriteData(body, 1, header);
    for (NSString *uri in uris) {
        NSMutableData *entity = [NSMutableData data]; JPTWriteString(entity, 1, uri);
        for (NSNumber *kind in kinds) { NSMutableData *query = [NSMutableData data]; JPTWriteVarint(query, 1 << 3); JPTWriteVarint(query, kind.unsignedLongLongValue); JPTWriteData(entity, 2, query); }
        JPTWriteData(body, 2, entity);
    }
    return body;
}

static void SaveCaches(void) {
    if (!gDirty) return;
    @synchronized (gSpotify) {
        [[NSPropertyListSerialization dataWithPropertyList:gSpotify format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil]
            writeToFile:[gCacheDir stringByAppendingPathComponent:@"spotify.plist"] atomically:YES];
    }
    @synchronized (gApple) {
        [[NSPropertyListSerialization dataWithPropertyList:gApple format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil]
            writeToFile:[gCacheDir stringByAppendingPathComponent:@"apple.plist"] atomically:YES];
    }
    gDirty = NO;
}
static NSMutableDictionary *LoadCache(NSString *name) {
    NSData *data = [NSData dataWithContentsOfFile:[gCacheDir stringByAppendingPathComponent:name]];
    id plist = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainers format:NULL error:nil] : nil;
    return [plist isKindOfClass:NSMutableDictionary.class] ? plist : [NSMutableDictionary dictionary];
}

int main(int argc, const char *argv[]) { @autoreleasepool {
    if (argc < 5) { fprintf(stderr, "usage: ab_replay <cache dir> <requests> <accept-language> <out dir>\n"); return 2; }
    gCacheDir = @(argv[1]);
    NSString *requests = [NSString stringWithContentsOfFile:@(argv[2]) encoding:NSUTF8StringEncoding error:nil];
    NSString *clientLang = @(argv[3]), *outDir = @(argv[4]);
    [NSFileManager.defaultManager createDirectoryAtPath:outDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSDictionary *env = NSProcessInfo.processInfo.environment;
    gOffline = [env[@"AB_OFFLINE"] isEqualToString:@"1"];
    if (env[@"AB_SPOTIFY_TOKEN_FILE"]) gSpotifyToken = [[NSString stringWithContentsOfFile:env[@"AB_SPOTIFY_TOKEN_FILE"] encoding:NSUTF8StringEncoding error:nil] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    gSpotify = LoadCache(@"spotify.plist"); gApple = LoadCache(@"apple.plist");
    gJPTAnonymousToken = @"replay-anonymous"; gJPTAnonymousExpiry = NSDate.date.timeIntervalSince1970 + 86400;
#ifdef JPT_CANDIDATE
    NSString *appleToken = env[@"AB_APPLE_TOKEN_FILE"] ? [[NSString stringWithContentsOfFile:env[@"AB_APPLE_TOKEN_FILE"] encoding:NSUTF8StringEncoding error:nil]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
    // Replay never downloads a token: the recorded URLs do not depend on it.
    gAppleTokenLoaded = YES; gAppleTokenStoredAtLaunch = YES; gAppleTokenDownloads = 99;
    gAppleToken = appleToken.length ? appleToken : @"eyJhbGciOiJFUzI1NiJ9.eyJleHAiOjQxMDI0NDQ4MDB9.cmVwbGF5LXRva2VuLXJlcGxheS10b2tlbg";
#endif
    JPTInitializeNetwork();
    SPTCoreURLSessionDataDelegate *delegate = [SPTCoreURLSessionDataDelegate new];
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.protocolClasses = @[JPTTestTransportProtocol.class];
    config.timeoutIntervalForRequest = 900; config.timeoutIntervalForResource = 900;
    if (getenv("AB_LOG")) { atomic_store(&gJPTLogging, true); fprintf(stderr, "log %s\n", JPTLogPath().UTF8String); }
    NSOperationQueue *queue = [NSOperationQueue new]; queue.maxConcurrentOperationCount = 1;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config delegate:delegate delegateQueue:queue];
    NSUInteger index = 0, failures = 0;
    NSDate *started = NSDate.date;
    NSMutableArray *timings = [NSMutableArray array], *spotifyCounts = [NSMutableArray array], *appleCounts = [NSMutableArray array];
    for (NSString *line in [requests componentsSeparatedByString:@"\n"]) {
        NSArray *parts = [line componentsSeparatedByString:@"\t"];
        if (parts.count != 2) continue;
        NSMutableArray *kinds = [NSMutableArray array];
        for (NSString *kind in [parts[0] componentsSeparatedByString:@","]) [kinds addObject:@(kind.integerValue)];
        NSArray *uris = [parts[1] componentsSeparatedByString:@" "];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://spclient.wg.spotify.com/extended-metadata/v0/extended-metadata"]];
        request.HTTPMethod = @"POST"; request.HTTPBody = ClientBody(uris, kinds);
        [request setValue:[@"Bearer " stringByAppendingString:gSpotifyToken ?: @"replay"] forHTTPHeaderField:@"Authorization"];
        [request setValue:clientLang forHTTPHeaderField:@"Accept-Language"];
        [request setValue:@"application/protobuf" forHTTPHeaderField:@"Content-Type"];
        delegate.data = [NSMutableData data]; delegate.error = nil; delegate.done = dispatch_semaphore_create(0);
        NSDate *t0 = NSDate.date;
        NSUInteger spotifyBefore, appleBefore; @synchronized (NSNull.null) { spotifyBefore = gSpotifyCalls; appleBefore = gAppleCalls; }
        NSURLSessionDataTask *task = [session dataTaskWithRequest:request];
        if (getenv("AB_DEBUG")) fprintf(stderr, "client body %lu task body %lu stream %d\n", (unsigned long)request.HTTPBody.length,
                                        (unsigned long)task.originalRequest.HTTPBody.length, task.originalRequest.HTTPBodyStream != nil);
        [task resume];
        if (dispatch_semaphore_wait(delegate.done, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_SEC))) { fprintf(stderr, "request %lu timed out\n", (unsigned long)index); return 3; }
        [timings addObject:@(-t0.timeIntervalSinceNow)];
        @synchronized (NSNull.null) { [spotifyCounts addObject:@(gSpotifyCalls - spotifyBefore - 1)]; [appleCounts addObject:@(gAppleCalls - appleBefore)]; }
        if (delegate.error) { failures++; fprintf(stderr, "request %lu error %s\n", (unsigned long)index, delegate.error.localizedDescription.UTF8String); }
        [delegate.data writeToFile:[outDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%04lu.bin", (unsigned long)index]] atomically:YES];
        index++;
        if (index % 10 == 0) SaveCaches();
    }
    SaveCaches();
    NSMutableDictionary *report = [@{@"requests": @(index), @"failures": @(failures), @"live": @(gLive), @"misses": @(gMisses),
                                     @"seconds": @(-started.timeIntervalSinceNow), @"timings": timings, @"spotifyLookups": spotifyCounts, @"appleRequests": appleCounts, @"artistNames": JPTArtistNamesSnapshot()} mutableCopy];
#ifdef JPT_CANDIDATE
    NSMutableDictionary *titles = [NSMutableDictionary dictionary], *songs = [NSMutableDictionary dictionary], *artists = [NSMutableDictionary dictionary];
    @synchronized (JPTLanguagePrefs.class) { for (NSString *uri in gAppleTitles) titles[uri] = gAppleTitles[uri]; }
    @synchronized (JPTAppleLock()) {
        for (NSString *k in gAppleSongs) {
            NSMutableArray *list = [NSMutableArray array];
            for (JPTAppleSong *s in gAppleSongs[k]) [list addObject:@{@"name": s.name ?: @"", @"locale": s.locale ?: @"", @"ms": @(s.duration), @"artists": s.artistIDs ?: @[],
                                                                       @"albums": s.albums ?: @[]}];
            songs[k] = list;
        }
        for (NSString *k in gAppleArtists) {
            JPTAppleArtist *a = gAppleArtists[k];
            artists[k] = @{@"en": a.english ?: @"", @"names": a.names ?: @{}, @"top": a.topLocales ?: @[]};
        }
    }
    report[@"appleTitles"] = titles; report[@"appleSongs"] = songs; report[@"appleArtists"] = artists;
    NSMutableDictionary *tracks = [NSMutableDictionary dictionary];
    NSDictionary *snapshot = JPTOriginalSnapshot();
    for (NSString *uri in titles) {
        JPTTrackInfo *t = snapshot[uri];
        if (t) tracks[uri] = @{@"isrc": t.isrc ?: @"", @"ms": @(t.duration / 2), @"f22": t.performanceLanguages ?: @[], @"name": t.name ?: @""};
    }
    report[@"appleTracks"] = tracks;
#endif
    NSData *json = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys | NSJSONWritingPrettyPrinted error:nil];
    [json writeToFile:[outDir stringByAppendingPathComponent:@"report.json"] atomically:YES];
    printf("requests %lu failures %lu live %lu misses %lu seconds %.1f\n", (unsigned long)index, (unsigned long)failures,
           (unsigned long)gLive, (unsigned long)gMisses, -started.timeIntervalSinceNow);
    return 0;
} }
