// Apple Music lookup (plan step 5, iOS): amp-api songs by ISRC and artists by ID, run after the Spotify lookups
// of one response. Results stay in process memory; a failure passes through, except in strict mode, where an
// unfinished or failed step blocks the response.

static NSString *const kJPTAppleTokenKey = @"JPOriginalTitlesAppleToken";
#ifdef JPT_APPLE_TEST_LIMIT
static const double kJPTAppleStepLimit = JPT_APPLE_TEST_LIMIT;
#else
static const double kJPTAppleStepLimit = 5;
#endif
#ifdef JPT_APPLE_TEST_TIMEOUT
static const double kJPTAppleRequestTimeout = JPT_APPLE_TEST_TIMEOUT;
#else
static const double kJPTAppleRequestTimeout = 3;
#endif
static const NSUInteger kJPTAppleConcurrency = 40, kJPTAppleBatch = 25;

static NSMutableDictionary<NSString *, NSArray<JPTAppleSong *> *> *gAppleSongs;   // "item|ISRC" -> songs (empty: none)
static NSMutableDictionary<NSString *, JPTAppleArtist *> *gAppleArtists;          // Apple artist ID -> data
static NSMutableSet<NSString *> *gAppleArtistFetched;                             // "ID|en", "ID|ja", "ID|<item>"

static NSObject *JPTAppleLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSObject new]; gAppleSongs = [NSMutableDictionary dictionary];
        gAppleArtists = [NSMutableDictionary dictionary]; gAppleArtistFetched = [NSMutableSet set];
    });
    return lock;
}

// Clears the in-memory Apple results (plugin cache reset happens at launch; this serves tests and settings).
static void JPTClearAppleCache(void) {
    @synchronized (JPTAppleLock()) { [gAppleSongs removeAllObjects]; [gAppleArtists removeAllObjects]; [gAppleArtistFetched removeAllObjects]; }
    @synchronized (JPTLanguagePrefs.class) { [gAppleTitles removeAllObjects]; [gAppleAlbums removeAllObjects]; }
}

@interface JPTAppleRun : NSObject
@property (atomic) BOOL stopped, finished, failed;
@property (atomic) NSUInteger requests;
@end
@implementation JPTAppleRun
@end

// amp-api requests time out after 3 s; the token download (a multi-megabyte script) gets 20 s.
static NSURLSession *JPTAppleSessionFor(BOOL token) {
    static NSURLSession *sessions[2];
    static dispatch_once_t once;
    dispatch_once(&once, ^{ for (int i = 0; i < 2; i++) {
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        double timeout = i ? 20 : kJPTAppleRequestTimeout;
        config.timeoutIntervalForRequest = timeout; config.timeoutIntervalForResource = timeout;
        config.HTTPCookieStorage = nil; config.URLCredentialStorage = nil; config.URLCache = nil; config.HTTPShouldSetCookies = NO;
        config.HTTPMaximumConnectionsPerHost = kJPTAppleConcurrency;
#ifdef JPT_APPLE_TEST_PROTOCOL
        config.protocolClasses = @[NSClassFromString(@"JPTAppleTestProtocol")];
#endif
        sessions[i] = [NSURLSession sessionWithConfiguration:config];
    } });
    return sessions[token ? 1 : 0];
}
static NSOperationQueue *JPTAppleQueue(void) {
    static NSOperationQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = [NSOperationQueue new]; queue.maxConcurrentOperationCount = kJPTAppleConcurrency; });
    return queue;
}

// Synchronous fetch used on the Apple queue; returns the body of any HTTP response.
static NSData *JPTAppleFetchWith(NSURLRequest *request, NSInteger *status, BOOL token) {
    __block NSData *body = nil; __block NSInteger code = 0;
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    [[JPTAppleSessionFor(token) dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        code = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        if (!error) body = data;
        dispatch_semaphore_signal(finished);
    }] resume];
    dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
    if (status) *status = code;
    return body;
}
static NSData *JPTAppleFetch(NSURLRequest *request, NSInteger *status) { return JPTAppleFetchWith(request, status, NO); }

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
    NSData *html = JPTAppleFetchWith(page, &status, YES);   // the 404 page answers with HTTP 404 and names the script
    NSString *text = html ? [[NSString alloc] initWithData:html encoding:NSUTF8StringEncoding] : nil;
    NSRegularExpression *scriptPattern = [NSRegularExpression regularExpressionWithPattern:@"/assets/index~[^\"']*\\.js" options:0 error:nil];
    NSTextCheckingResult *script = text ? [scriptPattern firstMatchInString:text options:0 range:NSMakeRange(0, text.length)] : nil;
    if (!script) return nil;
    NSURL *url = [NSURL URLWithString:[@"https://music.apple.com" stringByAppendingString:[text substringWithRange:script.range]]];
    NSMutableURLRequest *request = url ? [NSMutableURLRequest requestWithURL:url] : nil;
    request.HTTPShouldHandleCookies = NO;
    NSData *js = request ? JPTAppleFetchWith(request, &status, YES) : nil;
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
        NSString *token = JPTAppleDownloadToken();
        JPTLog(@"apple token download %@", token ? @"ok" : @"failed");
        if (token) { gAppleToken = token; [NSUserDefaults.standardUserDefaults setObject:token forKey:kJPTAppleTokenKey]; }
        return token;
    }
}

#pragma mark - Requests

// amp-api GET; 401 renews the token once; 403 or 429 stops the rest of this response's Apple requests.
// 404 is a completed answer; any other failure marks the run failed (strict mode blocks on it).
static void JPTAppleGet(JPTAppleRun *run, NSString *path, void (^done)(NSData *)) {
    [JPTAppleQueue() addOperationWithBlock:^{
        if (run.stopped || run.finished) { done(nil); return; }
        NSData *body = nil;
        NSString *rejected = nil;
        BOOL failed = YES;
        for (int attempt = 0; attempt < 2 && !run.stopped && !run.finished; attempt++) {
            NSString *token = JPTAppleToken(rejected);
            if (!token) { JPTLog(@"apple token unavailable"); break; }
            NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[@"https://amp-api.music.apple.com/v1/" stringByAppendingString:path]]];
            request.HTTPShouldHandleCookies = NO;
            [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
            [request setValue:@"https://music.apple.com" forHTTPHeaderField:@"Origin"];
            [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
            NSInteger status = 0;
            run.requests++;
            body = JPTAppleFetch(request, &status);
            if (status != 200) body = nil;
            if (status == 200 || status == 404) { failed = NO; break; }
            if (status == 403 || status == 429) { run.stopped = YES; JPTLog(@"apple HTTP %ld: stop", (long)status); break; }
            if (status != 401) { JPTLog(@"apple request failed HTTP %ld", (long)status); break; }
            rejected = token;
        }
        if (failed) run.failed = YES;
        done(body);
    }];
}

static NSString *JPTAppleJoined(NSArray<NSString *> *values) {
    NSMutableArray *encoded = [NSMutableArray array];
    for (NSString *value in values)
        [encoded addObject:[value stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet] ?: @""];
    return [encoded componentsJoinedByString:@","];
}

// Songs for ISRCs in one list item's storefront, cached per item and ISRC (including "none").
static void JPTAppleFetchSongs(JPTAppleRun *run, NSString *item, NSArray<NSString *> *isrcs, dispatch_group_t group) {
    NSArray *store = JPTAppleStore(item);
    for (NSUInteger offset = 0; offset < isrcs.count; offset += kJPTAppleBatch) {
        NSArray *batch = [isrcs subarrayWithRange:NSMakeRange(offset, MIN(kJPTAppleBatch, isrcs.count - offset))];
        NSString *path = [NSString stringWithFormat:@"catalog/%@/songs?filter%%5Bisrc%%5D=%@&include=albums&l=%@", store[0], JPTAppleJoined(batch), store[1]];
        dispatch_group_enter(group);
        JPTAppleGet(run, path, ^(NSData *body) {
            NSDictionary *songs = body ? JPTAppleParseSongs(body, batch) : nil;
            if (body && !songs) run.failed = YES;
            if (songs) @synchronized (JPTAppleLock()) {
                for (NSString *isrc in songs) gAppleSongs[[NSString stringWithFormat:@"%@|%@", item, isrc]] = songs[isrc];
            }
            dispatch_group_leave(group);
        });
    }
}

// Artist fields: "en" (Japan, l=en-US), "ja" (Japan, l=ja with top songs) or a list item's storefront name.
static void JPTAppleFetchArtists(JPTAppleRun *run, NSString *field, NSArray<NSString *> *identifiers, dispatch_group_t group) {
    NSArray *store = [field isEqualToString:@"en"] ? @[@"jp", @"en-US"] : JPTAppleStore(field);
    for (NSUInteger offset = 0; offset < identifiers.count; offset += kJPTAppleBatch) {
        NSArray *batch = [identifiers subarrayWithRange:NSMakeRange(offset, MIN(kJPTAppleBatch, identifiers.count - offset))];
        NSString *path = [NSString stringWithFormat:@"catalog/%@/artists?ids=%@&l=%@%@", store[0], JPTAppleJoined(batch), store[1],
                          [field isEqualToString:@"ja"] ? @"&views=top-songs" : @""];
        dispatch_group_enter(group);
        JPTAppleGet(run, path, ^(NSData *body) {
            NSDictionary *found = body ? JPTAppleParseArtists(body) : nil;
            if (body && !found) run.failed = YES;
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
            dispatch_group_leave(group);
        });
    }
}

static NSArray<JPTAppleSong *> *JPTAppleCachedSongs(NSString *item, NSString *isrc) {
    @synchronized (JPTAppleLock()) { return gAppleSongs[[NSString stringWithFormat:@"%@|%@", item, isrc.uppercaseString]]; }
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
    NSMutableArray<NSArray *> *titleJobs = [NSMutableArray array], *artistJobs = [NSMutableArray array];
    for (NSString *uri in [uris.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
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
        if (!JPTAppleArtistEntry(own.performanceLanguages, prefs)) continue;
        for (NSArray<NSString *> *artist in JPTNamedArtists(preferred, names).artists) {
            if (JPTHasCJK(artist[0]) || JPTHasCJK(names[artist[1]]) || JPTTaggedArtist(artist[1])) continue;
            NSString *latin = artist[0].length ? artist[0] : nil;
            for (NSArray<NSString *> *mine in own.artists) if (!latin && [mine[1] isEqualToString:artist[1]] && mine[0].length && !JPTHasCJK(mine[0])) latin = mine[0];
            if (!latin) @synchronized (JPTLanguagePrefs.class) { latin = gArtistLatin[artist[1]]; }
            // Evidence is the client's own recording (an adopted original carries no ISRC of its own)
            if (latin.length) [artistJobs addObject:@[own, artist[1], latin]];
        }
    }
    if (!titleJobs.count && !artistJobs.count) { done(nil); return; }

    JPTAppleRun *run = [JPTAppleRun new];
    NSDate *started = NSDate.date;
    __block BOOL completed = NO;
    NSObject *gate = [NSObject new];
    void (^finish)(BOOL) = ^(BOOL apply) {
        @synchronized (gate) { if (completed) return; completed = YES; run.finished = YES; }
        if (!apply) JPTLog(@"apple step limit reached after %.2f s; delivered without Apple names", -started.timeIntervalSinceNow);
        NSError *error = !apply ? JPTLookupFailureError(JPTLookupExhausted, @"Apple Music lookup did not finish in time")
            : run.failed ? JPTLookupFailureError(JPTLookupExhausted, @"Apple Music lookup failed") : nil;
        done(error);
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kJPTAppleStepLimit * NSEC_PER_SEC)),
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
    dispatch_group_t songs = dispatch_group_create();
    for (NSString *item in wanted) JPTAppleFetchSongs(run, item, wanted[item].array, songs);
    dispatch_group_notify(songs, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (run.finished) return;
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
            JPTLog(@"apple step %.2f s: %lu requests, titles %lu/%lu, artists %lu/%lu%@", -started.timeIntervalSinceNow,
                   (unsigned long)run.requests, (unsigned long)adoptedTitles, (unsigned long)titleJobs.count,
                   (unsigned long)adopted.count, (unsigned long)artistJobs.count, run.stopped ? @", stopped" : @"");
            finish(YES);
        });
    });
}
