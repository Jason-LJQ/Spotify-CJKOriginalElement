// Apple Music lookup (plan step 5, iOS): amp-api songs by ISRC and artists by ID, run after the Spotify lookups
// of one response. Results stay in process memory; a failure passes through, except in strict mode, where an
// unfinished or failed step blocks the response.

static NSString *const kJPTAppleTokenKey = @"JPOriginalTitlesAppleToken";
#ifdef JPT_APPLE_TEST_LIMIT
#define JPT_APPLE_LIMIT JPT_APPLE_TEST_LIMIT
#else
#define JPT_APPLE_LIMIT 5
#endif
// Steps that look up album entities (a cold Apple start can take most of 5 s) get 8 s.
static const double kJPTAppleStepLimit = JPT_APPLE_LIMIT, kJPTAppleAlbumStepLimit = JPT_APPLE_LIMIT * 1.6;
#ifdef JPT_APPLE_TEST_TIMEOUT
static const double kJPTAppleRequestTimeout = JPT_APPLE_TEST_TIMEOUT;
#else
static const double kJPTAppleRequestTimeout = 3;
#endif
static const NSUInteger kJPTAppleConcurrency = 40, kJPTAppleBatch = 25;

static NSMutableDictionary<NSString *, NSArray<JPTAppleSong *> *> *gAppleSongs;   // "item|ISRC" -> songs (empty: none)
static NSMutableDictionary<NSString *, JPTAppleArtist *> *gAppleArtists;          // Apple artist ID -> data
static NSMutableSet<NSString *> *gAppleArtistFetched;                             // "ID|en", "ID|ja", "ID|<item>"
@class JPTAppleFlight;
static NSMutableDictionary<NSString *, JPTAppleFlight *> *gAppleFlights;                  // in-flight items, see JPTAppleJoinFlights

static NSObject *JPTAppleLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSObject new]; gAppleSongs = [NSMutableDictionary dictionary]; gAppleFlights = [NSMutableDictionary dictionary];
        gAppleArtists = [NSMutableDictionary dictionary]; gAppleArtistFetched = [NSMutableSet set];
    });
    return lock;
}

// Clears the in-memory Apple results (plugin cache reset happens at launch; this serves tests and settings).
static void JPTClearAppleCache(void) {
    @synchronized (JPTAppleLock()) { [gAppleSongs removeAllObjects]; [gAppleArtists removeAllObjects]; [gAppleArtistFetched removeAllObjects]; [gAppleFlights removeAllObjects]; }
    @synchronized (JPTLanguagePrefs.class) { [gAppleTitles removeAllObjects]; [gAppleAlbums removeAllObjects]; }
}

@interface JPTAppleRun : NSObject
@property (atomic) BOOL stopped, finished, failed;
@property (atomic) NSUInteger requests;
@property (atomic) BOOL album;               // the step looks up album entities
@property (atomic, strong) NSDate *deadline;
@end
@implementation JPTAppleRun
@end

// A request shared by several steps: it ends only when all of them have, keeps the first step's limits, and records
// failure for the waiters to judge instead of failing the first step directly.
@interface JPTAppleSharedRun : JPTAppleRun
@property (nonatomic, strong) JPTAppleRun *owner;
@property (nonatomic, strong) NSMutableArray<JPTAppleRun *> *runs;   // guarded by self
@property (atomic) BOOL sharedFailed;
@end
@implementation JPTAppleSharedRun
- (BOOL)finished { @synchronized (self) { for (JPTAppleRun *run in self.runs) if (!run.finished && !run.stopped) return NO; } return YES; }
- (BOOL)stopped { return self.owner.stopped; }
- (void)setStopped:(BOOL)stopped { self.owner.stopped = stopped; }
- (BOOL)album { return self.owner.album; }
- (NSDate *)deadline { return self.owner.deadline; }
- (NSUInteger)requests { return self.owner.requests; }
- (void)setRequests:(NSUInteger)requests { self.owner.requests = requests; }
- (BOOL)failed { return self.sharedFailed; }
- (void)setFailed:(BOOL)failed { self.sharedFailed = failed; }
@end

// One in-flight Apple item ("songs|<item>|ISRC" or "artists|<field>|ID") and the steps waiting on it.
@interface JPTAppleWaiter : NSObject
@property (nonatomic, strong) JPTAppleRun *run;
@property (nonatomic, strong) dispatch_group_t group;
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic) BOOL optional;
@end
@implementation JPTAppleWaiter
@end
@interface JPTAppleFlight : NSObject
@property (nonatomic) BOOL optional;
@property (nonatomic, strong) JPTAppleSharedRun *shared;
@property (nonatomic, strong) NSMutableArray<JPTAppleWaiter *> *waiters;
@end
@implementation JPTAppleFlight
@end

// Items already in flight are joined (the group waits for them); the rest are returned to be fetched. Name lookups
// join only name lookups, so a note request never stands in for one.
static NSArray<NSString *> *JPTAppleJoinFlights(JPTAppleRun *run, NSString *prefix, NSArray<NSString *> *ids, BOOL optional, dispatch_group_t group) {
    NSMutableArray *fresh = [NSMutableArray array];
    NSUInteger joined = 0;
    @synchronized (JPTAppleLock()) {
        for (NSString *identifier in ids) {
            JPTAppleFlight *flight = gAppleFlights[[prefix stringByAppendingString:identifier]];
            if (!flight || (flight.optional && !optional)) { [fresh addObject:identifier]; continue; }
            @synchronized (flight.shared) { [flight.shared.runs addObject:run]; }
            JPTAppleWaiter *waiter = [JPTAppleWaiter new];
            waiter.run = run; waiter.group = group; waiter.identifier = identifier; waiter.optional = optional;
            dispatch_group_enter(group); joined++;
            [flight.waiters addObject:waiter];
        }
    }
    if (joined) JPTLog(@"apple join %@ %lu in flight", prefix, (unsigned long)joined);
    return fresh;
}
static NSDictionary<NSString *, JPTAppleFlight *> *JPTAppleOpenFlights(JPTAppleSharedRun *shared, NSString *prefix, NSArray<NSString *> *batch, BOOL optional) {
    NSMutableDictionary *flights = [NSMutableDictionary dictionary];
    @synchronized (JPTAppleLock()) {
        for (NSString *identifier in batch) {
            JPTAppleFlight *flight = [JPTAppleFlight new];
            flight.optional = optional; flight.shared = shared; flight.waiters = [NSMutableArray array];
            flights[identifier] = flight; gAppleFlights[[prefix stringByAppendingString:identifier]] = flight;
        }
    }
    return flights;
}
// After a shared request: waiters of a success read the cache; waiters of a failure ask once more on their own
// (one request per step, never joining again), so one failed request does not fail every step that shared it.
static void JPTAppleCloseFlights(NSString *prefix, NSDictionary<NSString *, JPTAppleFlight *> *flights, BOOL failed,
                                 void (^refetch)(JPTAppleRun *run, NSArray<NSString *> *ids, BOOL optional, dispatch_group_t group)) {
    NSMutableArray<JPTAppleWaiter *> *waiters = [NSMutableArray array];
    @synchronized (JPTAppleLock()) {
        for (NSString *identifier in flights) {
            NSString *key = [prefix stringByAppendingString:identifier];
            if (gAppleFlights[key] == flights[identifier]) [gAppleFlights removeObjectForKey:key];
            [waiters addObjectsFromArray:flights[identifier].waiters];
        }
    }
    if (failed) {
        NSMutableArray<NSMutableArray<JPTAppleWaiter *> *> *buckets = [NSMutableArray array];
        for (JPTAppleWaiter *waiter in waiters) {
            NSMutableArray *bucket = nil;
            for (NSMutableArray<JPTAppleWaiter *> *b in buckets)
                if (b[0].run == waiter.run && b[0].group == waiter.group && b[0].optional == waiter.optional) { bucket = b; break; }
            if (!bucket) { bucket = [NSMutableArray array]; [buckets addObject:bucket]; }
            [bucket addObject:waiter];
        }
        for (NSArray<JPTAppleWaiter *> *bucket in buckets) {
            JPTAppleRun *run = bucket[0].run;
            if (run.finished || run.stopped) continue;
            JPTLog(@"apple retry %@ %lu after a shared request failed", prefix, (unsigned long)bucket.count);
            refetch(run, [bucket valueForKey:@"identifier"], bucket[0].optional, bucket[0].group);
        }
    }
    for (JPTAppleWaiter *waiter in waiters) dispatch_group_leave(waiter.group);
}
static JPTAppleSharedRun *JPTAppleShare(JPTAppleRun *run) {
    JPTAppleSharedRun *shared = [JPTAppleSharedRun new];
    shared.owner = run; shared.runs = [NSMutableArray arrayWithObject:run];
    return shared;
}

enum { JPTAppleSessionAPI, JPTAppleSessionToken, JPTAppleSessionAlbum };
// amp-api requests time out after 3 s; the token download (a multi-megabyte script) gets 20 s; album steps' requests
// may use the rest of the step (each request sets its own timeout).
static NSURLSession *JPTAppleSessionFor(int kind) {
    static NSURLSession *sessions[3];
    static dispatch_once_t once;
    dispatch_once(&once, ^{ for (int i = 0; i < 3; i++) {
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        double timeout = i == JPTAppleSessionToken ? 20 : i == JPTAppleSessionAlbum ? kJPTAppleAlbumStepLimit : kJPTAppleRequestTimeout;
        config.timeoutIntervalForRequest = timeout; config.timeoutIntervalForResource = timeout;
        config.HTTPCookieStorage = nil; config.URLCredentialStorage = nil; config.URLCache = nil; config.HTTPShouldSetCookies = NO;
        config.HTTPMaximumConnectionsPerHost = kJPTAppleConcurrency;
#ifdef JPT_APPLE_TEST_PROTOCOL
        config.protocolClasses = @[NSClassFromString(@"JPTAppleTestProtocol")];
#endif
        sessions[i] = [NSURLSession sessionWithConfiguration:config];
    } });
    return sessions[kind];
}
static NSOperationQueue *JPTAppleQueue(void) {
    static NSOperationQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = [NSOperationQueue new]; queue.maxConcurrentOperationCount = kJPTAppleConcurrency; });
    return queue;
}

// Synchronous fetch used on the Apple queue; returns the body of any HTTP response.
static NSData *JPTAppleFetchWith(NSURLRequest *request, NSInteger *status, int kind) {
    __block NSData *body = nil; __block NSInteger code = 0;
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    [[JPTAppleSessionFor(kind) dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        code = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        if (!error) body = data;
        dispatch_semaphore_signal(finished);
    }] resume];
    dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
    if (status) *status = code;
    return body;
}
static NSData *JPTAppleFetch(NSURLRequest *request, NSInteger *status) { return JPTAppleFetchWith(request, status, JPTAppleSessionAPI); }

#pragma mark - Token

// Expiry (exp) of a JWT, 0 when unreadable.
static NSTimeInterval JPTAppleTokenExpiry(NSString *token) {
    NSArray *parts = [token componentsSeparatedByString:@"."];
    if (parts.count != 3) return 0;
    NSString *payload = [[parts[1] stringByReplacingOccurrencesOfString:@"-" withString:@"+"] stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    while (payload.length % 4) payload = [payload stringByAppendingString:@"="];
    NSData *json = [[NSData alloc] initWithBase64EncodedString:payload options:0];
    NSDictionary *claims = json ? JPTJSONDict([NSJSONSerialization JSONObjectWithData:json options:0 error:nil]) : nil;
    return [claims[@"exp"] isKindOfClass:NSNumber.class] ? [claims[@"exp"] doubleValue] : 0;
}
static BOOL JPTAppleTokenUsable(NSString *token) {
    return token.length && JPTAppleTokenExpiry(token) > NSDate.date.timeIntervalSince1970 + 60;
}

// The web player's token: the 404 page names the main script, which embeds the JWT.
static NSString *JPTAppleDownloadToken(void) {
    NSMutableURLRequest *page = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://music.apple.com/404"]];
    page.HTTPShouldHandleCookies = NO;
    NSInteger status = 0;
    NSData *html = JPTAppleFetchWith(page, &status, JPTAppleSessionToken);   // the 404 page answers with HTTP 404 and names the script
    NSString *text = html ? [[NSString alloc] initWithData:html encoding:NSUTF8StringEncoding] : nil;
    NSRegularExpression *scriptPattern = [NSRegularExpression regularExpressionWithPattern:@"/assets/index~[^\"']*\\.js" options:0 error:nil];
    NSTextCheckingResult *script = text ? [scriptPattern firstMatchInString:text options:0 range:NSMakeRange(0, text.length)] : nil;
    if (!script) return nil;
    NSURL *url = [NSURL URLWithString:[@"https://music.apple.com" stringByAppendingString:[text substringWithRange:script.range]]];
    NSMutableURLRequest *request = url ? [NSMutableURLRequest requestWithURL:url] : nil;
    request.HTTPShouldHandleCookies = NO;
    NSData *js = request ? JPTAppleFetchWith(request, &status, JPTAppleSessionToken) : nil;
    if (status != 200) js = nil;
    NSString *source = js ? [[NSString alloc] initWithData:js encoding:NSUTF8StringEncoding] : nil;
    NSRegularExpression *jwt = [NSRegularExpression regularExpressionWithPattern:@"eyJ[A-Za-z0-9_-]{20,}\\.[A-Za-z0-9_-]{20,}\\.[A-Za-z0-9_-]{20,}" options:0 error:nil];
    for (NSTextCheckingResult *hit in source ? [jwt matchesInString:source options:0 range:NSMakeRange(0, source.length)] : @[]) {
        NSString *token = [source substringWithRange:hit.range];
        if (JPTAppleTokenUsable(token)) return token;
    }
    return nil;
}

static NSString *gAppleToken;
static NSUInteger gAppleTokenDownloads;
static BOOL gAppleTokenStoredAtLaunch, gAppleTokenLoaded;

// The token has its own lock, so a download never holds up readers of the Apple result cache.
static NSObject *JPTAppleTokenLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

// Called on the Apple queue. A stored token is reused until it expires or is rejected; a new one is downloaded
// at most once per process after the first (plan: refetched once per process). `rejected` is the token a request
// was refused with: only that token is dropped, so concurrent refusals of one token renew it once. Downloads run
// one at a time; other requests wait for the result.
static NSString *JPTAppleToken(NSString *rejected) {
    @synchronized (JPTAppleTokenLock()) {
        if (!gAppleTokenLoaded) {
            gAppleTokenLoaded = YES;
            NSString *stored = [NSUserDefaults.standardUserDefaults stringForKey:kJPTAppleTokenKey];
            gAppleTokenStoredAtLaunch = stored.length > 0;
            if (JPTAppleTokenUsable(stored)) gAppleToken = stored;
        }
        if (rejected && [rejected isEqualToString:gAppleToken]) gAppleToken = nil;
        if (JPTAppleTokenUsable(gAppleToken)) return gAppleToken;
        if (gAppleTokenDownloads >= (gAppleTokenStoredAtLaunch ? 1 : 2)) return nil;
        gAppleTokenDownloads++;
        NSDate *started = NSDate.date;
        NSString *token = JPTAppleDownloadToken();
        JPTLog(@"apple token download %@ in %.0f ms (download %lu, stored at launch %d)", token ? @"ok" : @"failed",
               -started.timeIntervalSinceNow * 1000, (unsigned long)gAppleTokenDownloads, gAppleTokenStoredAtLaunch);
        if (token) { gAppleToken = token; [NSUserDefaults.standardUserDefaults setObject:token forKey:kJPTAppleTokenKey]; }
        return token;
    }
}

#pragma mark - Requests

// amp-api GET; 401 renews the token once; 403 or 429 stops the rest of this response's Apple requests.
// 404 is a completed answer; any other failure marks the run failed (strict mode blocks on it). In album steps a
// request may use the rest of the step, and one transport failure or server error is retried while time is left.
// Short form of an amp-api path for the log: storefront, resource and item count.
static NSString *JPTAppleLogPath(NSString *path) {
    NSArray *parts = [[path componentsSeparatedByString:@"?"].firstObject componentsSeparatedByString:@"/"];
    NSRange ids = [path rangeOfString:@"%5D="]; if (ids.location == NSNotFound) ids = [path rangeOfString:@"ids="];
    NSString *list = ids.location == NSNotFound ? @"" : [[path substringFromIndex:NSMaxRange(ids)] componentsSeparatedByString:@"&"].firstObject;
    return [NSString stringWithFormat:@"%@/%@ x%lu", parts.count > 1 ? parts[1] : @"?", parts.lastObject ?: @"?",
            (unsigned long)(list.length ? [list componentsSeparatedByString:@","].count : 0)];
}

// Optional requests (title notes only) queue behind the rest, use the short session, are not retried and never
// mark the run failed.
static void JPTAppleGet(JPTAppleRun *run, NSString *path, BOOL optional, void (^done)(NSData *)) {
    NSDate *queued = NSDate.date;
    NSBlockOperation *operation = [NSBlockOperation blockOperationWithBlock:^{
        if (run.stopped || run.finished) {
            JPTLog(@"apple skip %@ (%@, queued %.0f ms)", JPTAppleLogPath(path), run.stopped ? @"stopped" : @"step ended", -queued.timeIntervalSinceNow * 1000);
            done(nil); return;
        }
        NSDate *picked = NSDate.date;
        NSData *body = nil;
        NSString *rejected = nil;
        BOOL failed = YES, retried = NO;
        for (int attempt = 0; attempt < 2 && !run.stopped && !run.finished; attempt++) {
            NSDate *tokenStart = NSDate.date;
            NSString *token = JPTAppleToken(rejected);
            if (-tokenStart.timeIntervalSinceNow > 0.05) JPTLog(@"apple token wait %.0f ms", -tokenStart.timeIntervalSinceNow * 1000);
            if (!token) { JPTLog(@"apple token unavailable"); break; }
            NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[@"https://amp-api.music.apple.com/v1/" stringByAppendingString:path]]];
            request.HTTPShouldHandleCookies = NO;
            [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
            [request setValue:@"https://music.apple.com" forHTTPHeaderField:@"Origin"];
            [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
            NSInteger status = 0;
            run.requests++;
            NSDate *sent = NSDate.date;
            if (run.album && !optional) {
                request.timeoutInterval = MAX(run.deadline.timeIntervalSinceNow, 0.1);
                body = JPTAppleFetchWith(request, &status, JPTAppleSessionAlbum);
            } else {
                body = JPTAppleFetch(request, &status);
            }
            JPTLog(@"apple GET %@: HTTP %ld, %lu bytes, %.0f ms (queued %.0f ms)", JPTAppleLogPath(path), (long)status,
                   (unsigned long)body.length, -sent.timeIntervalSinceNow * 1000, [picked timeIntervalSinceDate:queued] * 1000);
            if (status != 200) body = nil;
            if (status == 200 || status == 404) { failed = NO; break; }
            if (status == 403 || status == 429) { run.stopped = YES; JPTLog(@"apple HTTP %ld: stop", (long)status); break; }
            if (run.album && !optional && !retried && (status == 0 || status >= 500) && run.deadline.timeIntervalSinceNow > 0.5) {
                retried = YES; attempt--;
                JPTLog(@"apple request failed HTTP %ld: retry", (long)status);
                continue;
            }
            if (status != 401) { JPTLog(@"apple request failed HTTP %ld", (long)status); break; }
            rejected = token;
        }
        if (failed && !optional) run.failed = YES;
        done(body);
    }];
    // Name lookups go ahead of queued note requests.
    if (optional) operation.queuePriority = NSOperationQueuePriorityVeryLow;
    [JPTAppleQueue() addOperation:operation];
}

static NSString *JPTAppleJoined(NSArray<NSString *> *values) {
    NSMutableArray *encoded = [NSMutableArray array];
    for (NSString *value in values)
        [encoded addObject:[value stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet] ?: @""];
    return [encoded componentsJoinedByString:@","];
}

// Songs for ISRCs in one list item's storefront, cached per item and ISRC (including "none").
static void JPTAppleFetchSongsJoining(JPTAppleRun *run, NSString *item, NSArray<NSString *> *isrcs, BOOL optional, dispatch_group_t group, BOOL join) {
    NSArray *store = JPTAppleStore(item);
    NSString *prefix = [NSString stringWithFormat:@"songs|%@|", item];
    // ISRCs another step is already fetching are waited for, not asked again
    if (join) isrcs = JPTAppleJoinFlights(run, prefix, isrcs, optional, group);
    for (NSUInteger offset = 0; offset < isrcs.count; offset += kJPTAppleBatch) {
        NSArray *batch = [isrcs subarrayWithRange:NSMakeRange(offset, MIN(kJPTAppleBatch, isrcs.count - offset))];
        NSString *path = [NSString stringWithFormat:@"catalog/%@/songs?filter%%5Bisrc%%5D=%@&include=albums&l=%@", store[0], JPTAppleJoined(batch), store[1]];
        JPTAppleSharedRun *shared = JPTAppleShare(run);
        NSDictionary *flights = JPTAppleOpenFlights(shared, prefix, batch, optional);
        dispatch_group_enter(group);
        JPTAppleGet(shared, path, optional, ^(NSData *body) {
            NSDictionary *songs = body ? JPTAppleParseSongs(body, batch) : nil;
            BOOL failed = shared.sharedFailed || (body && !songs);
            if (failed && !optional) run.failed = YES;
            if (songs) @synchronized (JPTAppleLock()) {
                for (NSString *isrc in songs) gAppleSongs[[NSString stringWithFormat:@"%@|%@", item, isrc]] = songs[isrc];
            }
            JPTAppleCloseFlights(prefix, flights, failed, ^(JPTAppleRun *other, NSArray *ids, BOOL otherOptional, dispatch_group_t otherGroup) {
                JPTAppleFetchSongsJoining(other, item, ids, otherOptional, otherGroup, NO);
            });
            dispatch_group_leave(group);
        });
    }
}
static void JPTAppleFetchSongs(JPTAppleRun *run, NSString *item, NSArray<NSString *> *isrcs, BOOL optional, dispatch_group_t group) {
    JPTAppleFetchSongsJoining(run, item, isrcs, optional, group, YES);
}

// Artist fields: "en" (Japan, l=en-US), "ja" (Japan, l=ja with top songs) or a list item's storefront name.
static void JPTAppleFetchArtistsJoining(JPTAppleRun *run, NSString *field, NSArray<NSString *> *identifiers, dispatch_group_t group, BOOL join) {
    NSArray *store = [field isEqualToString:@"en"] ? @[@"jp", @"en-US"] : JPTAppleStore(field);
    NSString *prefix = [NSString stringWithFormat:@"artists|%@|", field];
    if (join) identifiers = JPTAppleJoinFlights(run, prefix, identifiers, NO, group);
    for (NSUInteger offset = 0; offset < identifiers.count; offset += kJPTAppleBatch) {
        NSArray *batch = [identifiers subarrayWithRange:NSMakeRange(offset, MIN(kJPTAppleBatch, identifiers.count - offset))];
        NSString *path = [NSString stringWithFormat:@"catalog/%@/artists?ids=%@&l=%@%@", store[0], JPTAppleJoined(batch), store[1],
                          [field isEqualToString:@"ja"] ? @"&views=top-songs" : @""];
        JPTAppleSharedRun *shared = JPTAppleShare(run);
        NSDictionary *flights = JPTAppleOpenFlights(shared, prefix, batch, NO);
        dispatch_group_enter(group);
        JPTAppleGet(shared, path, NO, ^(NSData *body) {
            NSDictionary *found = body ? JPTAppleParseArtists(body) : nil;
            BOOL failed = shared.sharedFailed || (body && !found);
            if (failed) run.failed = YES;
            if (found) @synchronized (JPTAppleLock()) {
                for (NSString *identifier in batch) {
                    JPTAppleArtist *artist = gAppleArtists[identifier];
                    if (!artist) { artist = [JPTAppleArtist new]; artist.names = [NSMutableDictionary dictionary]; gAppleArtists[identifier] = artist; }
                    NSDictionary *entry = found[identifier];
                    NSString *name = entry[@"name"] ?: @"";
                    if ([field isEqualToString:@"en"]) artist.english = name;
                    else artist.names[field] = name;
                    if ([field isEqualToString:@"ja"]) { artist.topLocales = entry[@"top"] ?: @[]; artist.hasTop = YES; }
                    [gAppleArtistFetched addObject:[NSString stringWithFormat:@"%@|%@", identifier, field]];
                }
            }
            JPTAppleCloseFlights(prefix, flights, failed, ^(JPTAppleRun *other, NSArray *ids, BOOL otherOptional, dispatch_group_t otherGroup) {
                JPTAppleFetchArtistsJoining(other, field, ids, otherGroup, NO);
            });
            dispatch_group_leave(group);
        });
    }
}
static void JPTAppleFetchArtists(JPTAppleRun *run, NSString *field, NSArray<NSString *> *identifiers, dispatch_group_t group) {
    JPTAppleFetchArtistsJoining(run, field, identifiers, group, YES);
}

static NSArray<JPTAppleSong *> *JPTAppleCachedSongs(NSString *item, NSString *isrc) {
    @synchronized (JPTAppleLock()) { return gAppleSongs[[NSString stringWithFormat:@"%@|%@", item, isrc.uppercaseString]]; }
}

#pragma mark - Album work

// Apple work in flight per album URI. A step registers the albums it may name and releases them when it ends; album
// responses wait only for registered work, never for requests that have not started, and the wait is a callback.
@interface JPTAppleAlbumWork : NSObject
@property (nonatomic) NSUInteger pending, albumJobs;
@property (nonatomic, strong) NSMutableArray<dispatch_block_t> *waiters;
@end
@implementation JPTAppleAlbumWork
@end
static NSMutableDictionary<NSString *, JPTAppleAlbumWork *> *gAppleAlbumWork;
static NSObject *JPTAppleAlbumWorkLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; gAppleAlbumWork = [NSMutableDictionary dictionary]; });
    return lock;
}
static JPTAppleAlbumWork *JPTAppleAlbumWorkFor(NSString *album) {
    JPTAppleAlbumWork *work = gAppleAlbumWork[album];
    if (!work) { work = [JPTAppleAlbumWork new]; work.waiters = [NSMutableArray array]; gAppleAlbumWork[album] = work; }
    return work;
}
// Claims album jobs (one per album at a time) and registers pending work; returns the albums claimed.
static NSSet<NSString *> *JPTAppleBeginAlbums(NSSet<NSString *> *jobs, NSSet<NSString *> *pending) {
    NSMutableSet *claimed = [NSMutableSet set];
    @synchronized (JPTAppleAlbumWorkLock()) {
        for (NSString *album in jobs) {
            JPTAppleAlbumWork *work = JPTAppleAlbumWorkFor(album);
            if (work.albumJobs) continue;
            work.albumJobs++; work.pending++; [claimed addObject:album];
        }
        for (NSString *album in pending) JPTAppleAlbumWorkFor(album).pending++;
    }
    return claimed;
}
static void JPTAppleEndAlbums(NSSet<NSString *> *jobs, NSSet<NSString *> *pending) {
    NSMutableArray<dispatch_block_t> *ready = [NSMutableArray array];
    @synchronized (JPTAppleAlbumWorkLock()) {
        NSMutableArray *all = [jobs.allObjects mutableCopy]; [all addObjectsFromArray:pending.allObjects];
        for (NSString *album in all) {
            JPTAppleAlbumWork *work = gAppleAlbumWork[album];
            if (!work.pending) continue;
            work.pending--;
            if ([jobs containsObject:album] && work.albumJobs) work.albumJobs--;
            if (work.pending) continue;
            [ready addObjectsFromArray:work.waiters];
            [gAppleAlbumWork removeObjectForKey:album];
        }
    }
    // Waiters run outside the lock
    for (dispatch_block_t waiter in ready) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), waiter);
}
static BOOL JPTAppleAlbumClaimed(NSString *album) {
    @synchronized (JPTAppleAlbumWorkLock()) { return gAppleAlbumWork[album].albumJobs > 0; }
}

// Calls ready once the Apple work registered for these albums has ended, or at the album step limit; at once when there is none.
static void JPTAppleAwaitAlbums(NSSet<NSString *> *uris, void (^ready)(void)) {
    NSMutableArray *open = [NSMutableArray array];
    for (NSString *uri in uris) if ([uri hasPrefix:@"spotify:album:"] && !JPTAppleAlbumName(uri)) [open addObject:uri];
    NSObject *gate = [NSObject new];
    __block NSUInteger remaining = 0; __block BOOL fired = NO;
    NSDate *waitStart = NSDate.date;
    void (^fire)(void) = ^{
        @synchronized (gate) { if (fired) return; fired = YES; }
        if (-waitStart.timeIntervalSinceNow > 0.01) JPTLog(@"album wait ended after %.0f ms", -waitStart.timeIntervalSinceNow * 1000);
        ready();
    };
    dispatch_block_t arrived = ^{ BOOL last; @synchronized (gate) { last = remaining && --remaining == 0; } if (last) fire(); };
    @synchronized (JPTAppleAlbumWorkLock()) {
        for (NSString *album in open) {
            JPTAppleAlbumWork *work = gAppleAlbumWork[album];
            if (!work.pending) continue;
            @synchronized (gate) { remaining++; }
            [work.waiters addObject:arrived];
        }
    }
    BOOL none; @synchronized (gate) { none = remaining == 0; }
    if (none) { fire(); return; }
    JPTLog(@"album responses wait for Apple work on %lu albums", (unsigned long)remaining);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kJPTAppleAlbumStepLimit * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), fire);
}

static const NSUInteger kJPTAppleAlbumTracks = 25;

// An album that may still take an Apple name: known with its tracks, no Apple name yet, Spotify name without CJK.
static JPTAlbumInfo *JPTAppleOpenAlbum(NSString *uri, NSDictionary<NSString *, JPTTrackInfo *> *snapshot) {
    JPTAlbumInfo *album = [snapshot[uri] isKindOfClass:JPTAlbumInfo.class] ? (JPTAlbumInfo *)snapshot[uri] : nil;
    if (!album.trackURIs.count || JPTAppleAlbumName(uri) || JPTHasCJK(JPTPreferredAlbum(uri, snapshot).name)) return nil;
    return album;
}

// Tracks an album entity contributes as title-only jobs: its own tracks with a recording, in disc and track order.
static NSArray<NSString *> *JPTAppleAlbumTracks(NSString *uri, NSDictionary<NSString *, JPTTrackInfo *> *snapshot) {
    JPTAlbumInfo *album = JPTAppleOpenAlbum(uri, snapshot);
    if (!album) return @[];
    NSMutableArray *tracks = [NSMutableArray array];
    for (NSString *track in album.trackURIs) {
        JPTTrackInfo *info = snapshot[track];
        if ([info isKindOfClass:JPTAlbumInfo.class] || ![info.albumURI isEqualToString:uri]) continue;
        if (info.isrc.length && info.duration && !JPTHasCJK(info.name) && !JPTAppleTitle(track)) [tracks addObject:track];
    }
    [tracks sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        JPTTrackInfo *x = snapshot[a], *y = snapshot[b];
        if (x.disc != y.disc) return x.disc < y.disc ? NSOrderedAscending : NSOrderedDescending;
        if (x.number != y.number) return x.number < y.number ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];
    return tracks.count > kJPTAppleAlbumTracks ? [tracks subarrayWithRange:NSMakeRange(0, kJPTAppleAlbumTracks)] : tracks;
}

#pragma mark - Step

static void JPTAppleRunStep(NSSet<NSString *> *, NSDictionary<NSString *, JPTTrackInfo *> *, void (^)(NSError *));
// uris: response tracks; tracks: the client's own TRACK_V4 (empty for search, which uses the lookup cache).
// done receives an error when the step did not finish in time or a request failed; callers block only in strict mode.
// The step runs off Spotify's network callback threads.
static void JPTAppleStep(NSSet<NSString *> *uris, NSDictionary<NSString *, JPTTrackInfo *> *tracks, void (^done)(NSError *)) {
    if (!JPTPrefs().apple) { done(nil); return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ JPTAppleRunStep(uris, tracks, done); });
}
static void JPTAppleRunStep(NSSet<NSString *> *uris, NSDictionary<NSString *, JPTTrackInfo *> *tracks, void (^done)(NSError *)) {
    JPTLanguagePrefs *prefs = JPTPrefs();
    NSDictionary *snapshot = JPTOriginalSnapshot(), *names = JPTArtistNamesSnapshot();
    NSDictionary *source = tracks.count ? tracks : snapshot;
    // Album entities: their own tracks enter as title-only jobs, so the album name is known before the album is delivered
    NSMutableDictionary<NSString *, NSArray<NSString *> *> *albumTracks = [NSMutableDictionary dictionary];
    for (NSString *uri in uris) {
        if (![uri hasPrefix:@"spotify:album:"] || JPTAppleAlbumClaimed(uri)) continue;
        NSArray *own = JPTAppleAlbumTracks(uri, snapshot);
        if (own.count) albumTracks[uri] = own;
    }
    NSSet<NSString *> *claimed = albumTracks.count ? JPTAppleBeginAlbums([NSSet setWithArray:albumTracks.allKeys], nil) : [NSSet set];
    NSMutableSet<NSString *> *candidates = [uris mutableCopy], *titleOnly = [NSMutableSet set];
    for (NSString *album in claimed) for (NSString *track in albumTracks[album]) if (![uris containsObject:track]) [titleOnly addObject:track];
    [candidates unionSet:titleOnly];
    NSMutableArray<NSArray *> *titleJobs = [NSMutableArray array], *artistJobs = [NSMutableArray array];
    for (NSString *uri in [candidates.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
        if (![uri hasPrefix:@"spotify:track:"]) continue;
        JPTTrackInfo *own = source[uri] ?: snapshot[uri];
        JPTTrackInfo *preferred = JPTPreferredInfoMode(uri, source, snapshot, names, NO);
        if (!own || !preferred || !own.isrc.length || !own.duration) continue;
        if (!preferred.isrc.length) {
            // An adopted original carries no recording fields; the client's own track is the same recording
            preferred = JPTCopyInfo(preferred);
            preferred.isrc = own.isrc; preferred.duration = own.duration; preferred.disc = own.disc; preferred.number = own.number;
        }
        NSArray *stores = JPTAppleTitleStores(own.performanceLanguages, prefs);
        if (stores.count && !JPTHasCJK(own.name) && !JPTHasCJK(preferred.name) && !JPTAppleTitle(uri))
            [titleJobs addObject:@[uri, preferred, stores]];
        if ([titleOnly containsObject:uri] || !JPTAppleArtistEntry(own.performanceLanguages, prefs)) continue;
        for (NSArray<NSString *> *artist in JPTNamedArtists(preferred, names).artists) {
            if (JPTHasCJK(artist[0]) || JPTHasCJK(names[artist[1]]) || JPTTaggedArtist(artist[1])) continue;
            NSString *latin = artist[0].length ? artist[0] : nil;
            for (NSArray<NSString *> *mine in own.artists) if (!latin && [mine[1] isEqualToString:artist[1]] && mine[0].length && !JPTHasCJK(mine[0])) latin = mine[0];
            if (!latin) @synchronized (JPTLanguagePrefs.class) { latin = gArtistLatin[artist[1]]; }
            // Evidence is the client's own recording (an adopted original carries no ISRC of its own)
            if (latin.length) [artistJobs addObject:@[own, artist[1], latin]];
        }
    }
    // Title notes: names Spotify already sends in CJK look for an Apple name in list order, then the US storefront
    NSMutableArray<NSArray *> *noteJobs = [NSMutableArray array];   // @[URI, Spotify name, recording, album?]
    NSArray<NSString *> *noteStores = JPTTitleNotesEnabled() ? JPTNoteStores(prefs) : @[];
    if (noteStores.count) {
        NSMutableSet *noted = [NSMutableSet set];
        void (^note)(NSString *, NSString *, JPTTrackInfo *, BOOL) = ^(NSString *uri, NSString *base, JPTTrackInfo *info, BOOL album) {
            if (!uri.length || [noted containsObject:uri] || !base.length || !JPTHasCJK(JPTAppleTitleBody(base))) return;
            if (!info.isrc.length || !info.duration || [JPTTitleNoteRecord(uri)[0] isEqualToString:base]) return;
            [noted addObject:uri]; [noteJobs addObject:@[uri, base, info, @(album)]];
        };
        for (NSString *uri in [uris.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
            JPTTrackInfo *own = source[uri] ?: snapshot[uri];
            if ([uri hasPrefix:@"spotify:track:"] && ![own isKindOfClass:JPTAlbumInfo.class]) {
                note(uri, own.name, own, NO);
                if (own.albumURI.length) note(own.albumURI, own.albumName, own, YES);
            } else if ([own isKindOfClass:JPTAlbumInfo.class]) {
                // An album entry uses one of its own recordings
                for (NSString *track in [((JPTAlbumInfo *)own).trackURIs.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
                    JPTTrackInfo *info = source[track] ?: snapshot[track];
                    if ([info isKindOfClass:JPTAlbumInfo.class] || !info.isrc.length || !info.duration) continue;
                    note(uri, own.name, info, YES); break;
                }
            }
        }
    }
    if (!titleJobs.count && !artistJobs.count && !noteJobs.count) { JPTAppleEndAlbums(claimed, nil); done(nil); return; }
    // Albums this step may name; album responses for them wait until it ends
    NSMutableSet<NSString *> *pending = [NSMutableSet set];
    for (NSArray *job in titleJobs) {
        NSString *album = [job[1] albumURI];
        if (album.length && ![claimed containsObject:album] && JPTAppleOpenAlbum(album, snapshot)) [pending addObject:album];
    }
    JPTAppleBeginAlbums(nil, pending);

    JPTAppleRun *run = [JPTAppleRun new];
    NSDate *started = NSDate.date;
    double limit = claimed.count ? kJPTAppleAlbumStepLimit : kJPTAppleStepLimit;
    run.album = claimed.count > 0; run.deadline = [started dateByAddingTimeInterval:limit];
    __block BOOL completed = NO;
    NSObject *gate = [NSObject new];
    void (^finish)(BOOL) = ^(BOOL apply) {
        @synchronized (gate) { if (completed) return; completed = YES; run.finished = YES; }
        JPTAppleEndAlbums(claimed, pending);
        if (!apply) JPTLog(@"apple step limit reached after %.2f s with %lu requests sent; delivered without Apple names", -started.timeIntervalSinceNow, (unsigned long)run.requests);
        NSError *error = !apply ? JPTLookupFailureError(JPTLookupExhausted, @"Apple Music lookup did not finish in time")
            : run.failed ? JPTLookupFailureError(JPTLookupExhausted, @"Apple Music lookup failed") : nil;
        done(error);
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(limit * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ finish(NO); });

    // Phase 1: songs for every storefront a title may use, and Japan songs as artist evidence.
    NSMutableDictionary<NSString *, NSMutableOrderedSet *> *wanted = [NSMutableDictionary dictionary];
    void (^want)(NSString *, NSString *) = ^(NSString *item, NSString *isrc) {
        if (!isrc.length || JPTAppleCachedSongs(item, isrc)) return;
        if (!wanted[item]) wanted[item] = [NSMutableOrderedSet orderedSet];
        [wanted[item] addObject:isrc.uppercaseString];
    };
    for (NSArray *job in titleJobs) for (NSString *item in job[2]) want(item, [job[1] isrc]);
    for (NSArray *job in artistJobs) want(@"ja", [job[0] isrc]);
    // Note-only ISRCs go in their own requests, so names never wait on or fail with them.
    NSMutableDictionary<NSString *, NSMutableOrderedSet *> *optional = [NSMutableDictionary dictionary];
    for (NSArray *job in noteJobs) for (NSString *item in noteStores) {
        NSString *isrc = [job[2] isrc].uppercaseString;
        if (!isrc.length || JPTAppleCachedSongs(item, isrc) || [wanted[item] containsObject:isrc]) continue;
        if (!optional[item]) optional[item] = [NSMutableOrderedSet orderedSet];
        [optional[item] addObject:isrc];
    }
    NSMutableArray *plan = [NSMutableArray array];
    for (NSString *item in wanted) [plan addObject:[NSString stringWithFormat:@"%@ %lu", item, (unsigned long)wanted[item].count]];
    for (NSString *item in optional) [plan addObject:[NSString stringWithFormat:@"%@ %lu notes", item, (unsigned long)optional[item].count]];
    JPTLog(@"apple step start: %lu URIs, titles %lu, artists %lu, notes %lu, songs to fetch {%@}, limit %.0f s",
           (unsigned long)uris.count, (unsigned long)titleJobs.count, (unsigned long)artistJobs.count, (unsigned long)noteJobs.count,
           [plan componentsJoinedByString:@", "], limit);
    // Notes use whatever storefronts answered; one still open is retried when the URI comes back.
    void (^recordNotes)(void) = ^{
        NSDictionary *latest = JPTOriginalSnapshot();
        NSMutableDictionary<NSString *, NSArray<NSString *> *> *records = [NSMutableDictionary dictionary];
        NSUInteger found = 0;
        for (NSArray *job in noteJobs) {
            NSString *uri = job[0], *base = job[1]; JPTTrackInfo *info = job[2]; BOOL album = [job[3] boolValue];
            NSMutableDictionary *byStore = [NSMutableDictionary dictionary];
            for (NSString *item in noteStores) { NSArray *cached = JPTAppleCachedSongs(item, info.isrc); if (cached) byStore[item] = cached; }
            JPTAlbumInfo *albumInfo = [latest[album ? uri : info.albumURI] isKindOfClass:JPTAlbumInfo.class] ? latest[album ? uri : info.albumURI] : nil;
            BOOL complete = YES;
            NSString *text = JPTChooseNote(base, info, noteStores, byStore, albumInfo.upc, album ? albumInfo.trackURIs.count : 0, album, &complete);
            if (text || complete) records[uri] = @[base, text ?: @""];
            found += text != nil;
            JPTLog(@"title note %@: %@ -> %@", uri, base, text ?: complete ? @"(none)" : @"(not answered; retried later)");
        }
        if (!JPTRecordTitleNotes(records)) JPTLog(@"WARNING title notes kept in memory only: %@", gJPTStorageError ?: @"write failed");
        JPTLog(@"title notes %lu/%lu, %lu recorded", (unsigned long)found, (unsigned long)noteJobs.count, (unsigned long)records.count);
    };
    dispatch_group_t songs = dispatch_group_create(), noteSongs = dispatch_group_create();
    for (NSString *item in wanted) JPTAppleFetchSongs(run, item, wanted[item].array, NO, songs);
    for (NSString *item in optional) JPTAppleFetchSongs(run, item, optional[item].array, YES, noteSongs);
    dispatch_group_notify(songs, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (run.finished) return;
        JPTLog(@"apple songs done in %.0f ms", -started.timeIntervalSinceNow * 1000);
        // Phase 2: artists of title candidates (language evidence) and of artist evidence songs (names).
        NSMutableDictionary<NSString *, NSMutableOrderedSet *> *fields = [NSMutableDictionary dictionary];
        void (^need)(NSString *, NSString *) = ^(NSString *identifier, NSString *field) {
            @synchronized (JPTAppleLock()) { if ([gAppleArtistFetched containsObject:[NSString stringWithFormat:@"%@|%@", identifier, field]]) return; }
            if (!fields[field]) fields[field] = [NSMutableOrderedSet orderedSet];
            [fields[field] addObject:identifier];
        };
        for (NSArray *job in titleJobs) for (NSString *item in job[2]) for (JPTAppleSong *song in JPTAppleCachedSongs(item, [job[1] isrc]))
            if (JPTAppleDurationMatches(song, job[1]) && JPTHasCJK(song.name)) for (NSString *identifier in song.artistIDs) need(identifier, @"ja");
        for (NSArray *job in artistJobs) for (JPTAppleSong *song in JPTAppleCachedSongs(@"ja", [job[0] isrc])) {
            if (!JPTAppleDurationMatches(song, job[0])) continue;
            for (NSString *identifier in song.artistIDs) {
                need(identifier, @"en"); need(identifier, @"ja");
                for (NSString *item in prefs.order) if (![item isEqualToString:@"ja"]) need(identifier, item);
            }
        }
        dispatch_group_t artistGroup = dispatch_group_create();
        for (NSString *field in fields) JPTAppleFetchArtists(run, field, fields[field].array, artistGroup);
        dispatch_group_notify(artistGroup, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @synchronized (gate) { if (completed) return; }
            NSDictionary *artists;
            @synchronized (JPTAppleLock()) {
                NSMutableDictionary *copy = [NSMutableDictionary dictionary];
                for (NSString *identifier in gAppleArtists) {
                    JPTAppleArtist *source = gAppleArtists[identifier], *artist = [JPTAppleArtist new];
                    artist.english = source.english; artist.names = [source.names mutableCopy];
                    artist.topLocales = source.topLocales; artist.hasTop = source.hasTop; copy[identifier] = artist;
                }
                artists = copy;
            }
            NSDictionary *latest = JPTOriginalSnapshot();
            NSUInteger adoptedTitles = 0;
            for (NSArray *job in titleJobs) {
                NSString *uri = job[0]; JPTTrackInfo *info = job[1];
                NSMutableDictionary *byStore = [NSMutableDictionary dictionary];
                for (NSString *item in job[2]) byStore[item] = JPTAppleCachedSongs(item, info.isrc) ?: @[];
                JPTAlbumInfo *album = [latest[info.albumURI] isKindOfClass:JPTAlbumInfo.class] ? latest[info.albumURI] : nil;
                NSArray *choice = JPTAppleChooseTitle(info, job[2], byStore, artists, album.upc, prefs);
                if (!choice) continue;
                JPTAppleSong *song = choice[0];
                NSString *albumName = JPTAppleAlbumFor(song, info, album.upc, album.trackURIs.count,
                                                       album.originalTitle.length ? album.originalTitle : album.name);
                albumName = JPTAppleAlbumDisplayName(albumName);
                JPTRecordAppleTitle(uri, song.name, info.albumURI, albumName);
                adoptedTitles++;
                JPTLog(@"apple title %@: %@ -> %@ (%@, %@, %@) album %@", uri, info.name, song.name, choice[1], song.isrc,
                       song.locale ?: @"-", albumName ?: @"(unchanged)");
            }
            NSMutableDictionary *adopted = [NSMutableDictionary dictionary];
            NSDictionary *current = JPTArtistNamesSnapshot();
            for (NSArray *job in artistJobs) {
                NSString *artistURI = job[1];
                if (adopted[artistURI] || JPTHasCJK(current[artistURI])) continue;
                NSMutableArray *evidence = [NSMutableArray array];
                for (JPTAppleSong *song in JPTAppleCachedSongs(@"ja", [job[0] isrc])) if (JPTAppleDurationMatches(song, job[0])) [evidence addObject:song];
                NSArray *choice = JPTAppleChooseArtistName(JPTApplePairArtist(job[2], evidence, artists), artists, prefs);
                if (!choice) continue;
                adopted[artistURI] = choice[0];
                JPTRecordArtistAlternates(artistURI, choice[1]);
                JPTRecordLatinArtist(artistURI, job[2]);
                JPTLog(@"apple artist %@: %@ -> %@", artistURI, job[2], choice[0]);
            }
            JPTMergeArtistNames(adopted);
            // Note-only requests may hold the step until shortly before its limit, never past it.
            NSObject *noteGate = [NSObject new];
            __block BOOL notesDone = NO;
            dispatch_block_t wrapUp = ^{
                @synchronized (noteGate) { if (notesDone) return; notesDone = YES; }
                @synchronized (gate) { if (completed) return; }
                if (noteJobs.count) recordNotes();
                JPTLog(@"apple step %.2f s: %lu requests, titles %lu/%lu, artists %lu/%lu, notes %lu%@%@", -started.timeIntervalSinceNow,
                       (unsigned long)run.requests, (unsigned long)adoptedTitles, (unsigned long)titleJobs.count,
                       (unsigned long)adopted.count, (unsigned long)artistJobs.count, (unsigned long)noteJobs.count,
                       run.stopped ? @", stopped" : @"", run.failed ? @", some requests failed" : @"");
                finish(YES);
            };
            dispatch_queue_t utility = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
            dispatch_group_notify(noteSongs, utility, wrapUp);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(run.deadline.timeIntervalSinceNow - 0.5, 0) * NSEC_PER_SEC)), utility, wrapUp);
        });
    });
}
