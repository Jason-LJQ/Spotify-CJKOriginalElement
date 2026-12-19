// Spotify lookups by language list: title query languages and artist lookup rounds through the real batching engine.
#define JPT_MANAGEMENT_TEST 1
#define JPT_CURRENT_DEFAULTS 1
#define JPT_LOOKUP_TEST_PROTOCOL 1
#include "../JPOriginalTitles.m"

static NSUInteger checks, failures;
static void Check(BOOL condition, NSString *label) {
    checks++; failures += !condition;
    printf("%s %s\n", condition ? "PASS" : "FAIL", label.UTF8String);
}

static NSMutableDictionary<NSString *, NSDictionary *> *gNames;   // language -> URI -> name (missing: 404)
static NSMutableArray<NSString *> *gLog;                           // "language uri" for account requests

static NSMutableDictionary<NSString *, NSData *> *gGids;
static NSString *URI(NSString *kind, NSUInteger value) {
    uint8_t gid[16] = {0}; gid[14] = value >> 8; gid[15] = value;
    NSString *uri = [NSString stringWithFormat:@"spotify:%@:%@", kind, JPTBase62(gid, 16)];
    if (!gGids) gGids = [NSMutableDictionary dictionary];
    gGids[uri] = [NSData dataWithBytes:gid length:16];
    return uri;
}
static void Number(NSMutableData *data, uint32_t field, uint64_t value) { JPTWriteVarint(data, (uint64_t)field << 3); JPTWriteVarint(data, value); }
static NSData *Entity(NSString *uri, NSString *name) {
    NSMutableData *data = [NSMutableData data];
    JPTWriteData(data, 1, gGids[uri]); JPTWriteString(data, 2, name);
    return data;
}
static NSData *Entry(NSString *uri, NSUInteger kind, NSData *value) {
    NSMutableData *h = [NSMutableData data], *entry = [NSMutableData data], *any = [NSMutableData data], *array = [NSMutableData data], *out = [NSMutableData data];
    Number(h, 1, value ? 200 : 404); JPTWriteData(entry, 1, h); JPTWriteString(entry, 2, uri);
    if (value) { JPTWriteData(any, 2, value); JPTWriteData(entry, 3, any); }
    Number(array, 2, kind); JPTWriteData(array, 3, entry); JPTWriteData(out, 2, array);
    return out;
}

@interface JPTTestTransportProtocol : NSURLProtocol
@end
@implementation JPTTestTransportProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return YES; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)startLoading {
    NSData *input = self.request.HTTPBody;
    if (!input && self.request.HTTPBodyStream) {
        NSInputStream *stream = self.request.HTTPBodyStream; [stream open]; NSMutableData *buffer = [NSMutableData data]; uint8_t bytes[4096]; NSInteger n;
        while ((n = [stream read:bytes maxLength:sizeof(bytes)]) > 0) [buffer appendBytes:bytes length:n];
        [stream close]; input = buffer;
    }
    NSString *language = [self.request valueForHTTPHeaderField:@"Accept-Language"] ?: @"?";
    BOOL account = [[self.request valueForHTTPHeaderField:@"Authorization"] isEqualToString:@"Bearer personal-account"];
    NSMutableData *result = [NSMutableData data];
    JPTReader r = JPTReaderMake(input.bytes, input.length); JPTField f; BOOL ok;
    while (JPTNext(&r, &f, &ok)) if (f.field == 2 && f.wire == 2) {
        NSString *uri = JPTSubString(&f, 1); NSUInteger kind = 0;
        JPTReader er = JPTReaderMake(f.data, f.len); JPTField ef; BOOL eok;
        while (JPTNext(&er, &ef, &eok)) if (ef.field == 2) { JPTReader qr = JPTReaderMake(ef.data, ef.len); JPTField qf; BOOL qok; while (JPTNext(&qr, &qf, &qok)) if (qf.field == 1) kind = qf.varint; }
        if (!uri) continue;
        if (account) @synchronized (gLog) { [gLog addObject:[NSString stringWithFormat:@"%@ %@", language, uri]]; }
        NSString *name = nil;
        @synchronized (gLog) { name = gNames[language][uri]; }
        [result appendData:Entry(uri, kind, name ? Entity(uri, name) : nil)];
    }
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:nil];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:result]; [self.client URLProtocolDidFinishLoading:self];
}
- (void)stopLoading {}
@end

static NSURLRequest *Owner(void) {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://spclient.wg.spotify.com/extended-metadata/v0/extended-metadata"]];
    request.HTTPMethod = @"POST"; request.timeoutInterval = 2;
    [request setValue:@"Bearer personal-account" forHTTPHeaderField:@"Authorization"];
    return JPTBeginResolution(request);
}
static void Reset(JPTLanguagePrefs *prefs) {
    JPTSetPrefs(prefs);
    gOriginalCache = [NSMutableDictionary dictionary]; gReverseOriginals = [NSMutableDictionary dictionary];
    @synchronized (JPTStorageLock()) { gArtistNames = [NSMutableDictionary dictionary]; gArtistChecked = [NSMutableSet set]; }
    @synchronized (gLog) { [gLog removeAllObjects]; }
}
static void Artists(NSDictionary *contexts) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLRequest *owner = Owner();
    JPTFetchArtistContexts(owner, NSData.data, contexts, ^(NSError *error) { dispatch_semaphore_signal(done); });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC))) { printf("FAIL timeout\n"); exit(2); }
}
static NSArray *Requests(NSString *uri) {
    NSMutableArray *out = [NSMutableArray array];
    @synchronized (gLog) { for (NSString *line in gLog) if ([line hasSuffix:uri]) [out addObject:[line componentsSeparatedByString:@" "][0]]; }
    return out;
}
static JPTLanguagePrefs *P(NSArray *order, BOOL strict) {
    JPTLanguagePrefs *prefs = [JPTLanguagePrefs new]; prefs.order = order; prefs.strictOrder = strict; prefs.apple = NO; return prefs;
}
static JPTTrackInfo *T(NSString *name, NSArray *languages, NSString *canonical) {
    JPTTrackInfo *info = [JPTTrackInfo new]; info.name = name; info.performanceLanguages = languages; info.canonicalURI = canonical;
    info.artists = [NSMutableArray array]; return info;
}

int main(void) { @autoreleasepool {
    gLog = [NSMutableArray array]; gNames = [NSMutableDictionary dictionary];
    NSString *sakana = URI(@"artist", 1), *ikimono = URI(@"artist", 2), *empty = URI(@"artist", 3), *latin = URI(@"artist", 4), *iu = URI(@"artist", 5), *none = URI(@"artist", 6), *western = URI(@"artist", 7);
    gNames[@"zh-Hans"] = @{sakana: @"魚韻", ikimono: @"生物股長", empty: @"", latin: @"Suzuki", iu: @"IU", western: @"Queen"};
    gNames[@"ja"] = @{sakana: @"サカナクション", ikimono: @"いきものがかり", empty: @"空", latin: @"鈴木", iu: @"アイユ", western: @"クイーン"};
    gNames[@"ko"] = @{iu: @"아이유"};
    JPTLanguagePrefs *def = P(@[@"zh-Hans", @"ja"], NO);

    Reset(def);
    Artists(@{sakana: @(JPTTrackLanguageJa), ikimono: @(JPTTrackLanguageJa), empty: @(JPTTrackLanguageNone), latin: @(JPTTrackLanguageNone), none: @(JPTTrackLanguageJa),
              western: @(JPTTrackLanguageNone)});
    NSDictionary *names = JPTArtistNamesSnapshot();
    Check([names[ikimono] isEqualToString:@"いきものがかり"] && [Requests(ikimono) isEqualToArray:@[@"ja"]], @"ja song: the ja name is taken first and no other language is asked");
    Check([names[sakana] isEqualToString:@"魚韻"] && [Requests(sakana) isEqualToArray:@[@"ja", @"zh-Hans"]], @"ja song: a katakana-only ja name falls back to the next item");
    Check(!names[empty] && [Requests(empty) isEqualToArray:@[@"zh-Hans"]], @"an empty name stops without a change");
    Check([names[latin] isEqualToString:@"鈴木"] && [Requests(latin) isEqualToArray:@[@"zh-Hans", @"ja"]], @"untagged: list order; a Latin name moves on");
    Check(!names[none] && ![gArtistChecked containsObject:none] && [Requests(none) isEqualToArray:@[@"ja"]],
          @"a missing artist (404) stops at the first item, as before");
    Check(!names[western] && [gArtistChecked containsObject:western] && [Requests(western) isEqualToArray:@[@"zh-Hans", @"ja"]],
          @"no acceptable name in any item marks the artist checked after the last item");
    Check([JPTTaggedArtist(ikimono) isEqualToString:@"いきものがかり"], @"names from tagged songs are remembered for untagged songs");
    Artists(@{sakana: @(JPTTrackLanguageJa), latin: @(JPTTrackLanguageNone)});
    Check([Requests(sakana) count] == 2 && [Requests(latin) count] == 2, @"known artists are not asked again");

    // Default list with "follow list order" on is the earlier lookup
    Reset(P(@[@"zh-Hans", @"ja"], YES));
    Artists(@{sakana: @(JPTTrackLanguageJa), ikimono: @(JPTTrackLanguageJa), latin: @(JPTTrackLanguageNone)});
    names = JPTArtistNamesSnapshot();
    Check([names[sakana] isEqualToString:@"魚韻"] && [names[ikimono] isEqualToString:@"生物股長"] && [Requests(ikimono) isEqualToArray:@[@"zh-Hans"]]
          && [names[latin] isEqualToString:@"鈴木"], @"follow list on: zh-Hans first for every artist, then ja (earlier behaviour)");
    Check(!JPTTaggedArtist(ikimono), @"follow list on: no tagged-song override");

    // Korean
    Reset(P(@[@"zh-Hans", @"ja", @"ko"], NO));
    Artists(@{iu: @(JPTTrackLanguageKo)});
    Check([JPTArtistNamesSnapshot()[iu] isEqualToString:@"아이유"] && [Requests(iu) isEqualToArray:@[@"ko"]], @"Korean song: ko first, Hangul name taken");
    Reset(P(@[@"zh-Hans", @"ja", @"ko"], NO));
    Artists(@{iu: @(JPTTrackLanguageNone)});
    Check(!JPTArtistNamesSnapshot()[iu] && [Requests(iu) isEqualToArray:@[@"zh-Hans", @"ja", @"ko"]], @"untagged song: katakana and Hangul-only names are not taken");

    // Artist name notes on: every language in one round, the name by the artist's order, notes in list order
    JPTLanguagePrefs *notes = P(@[@"zh-Hans", @"ja"], NO); notes.bracket = YES;
    Reset(notes);
    Artists(@{ikimono: @(JPTTrackLanguageJa), sakana: @(JPTTrackLanguageJa), latin: @(JPTTrackLanguageNone), western: @(JPTTrackLanguageNone)});
    names = JPTArtistNamesSnapshot();
    Check([names[ikimono] isEqualToString:@"いきものがかり"] && [[NSSet setWithArray:Requests(ikimono)] isEqualToSet:[NSSet setWithArray:@[@"ja", @"zh-Hans"]]],
          @"notes on: the ja song's artist is asked in every language at once and keeps the ja name");
    Check([JPTBracketArtistName(ikimono, names[ikimono], nil) isEqualToString:@"いきものがかり (生物股長)"], @"notes on: the other acceptable name becomes the note");
    Check([names[sakana] isEqualToString:@"魚韻"] && [JPTBracketArtistName(sakana, names[sakana], nil) isEqualToString:@"魚韻"],
          @"notes on: a katakana-only ja name is neither the name nor a note");
    Check([names[latin] isEqualToString:@"鈴木"] && !names[western] && [gArtistChecked containsObject:western], @"notes on: same names and checks as the rounds");
    NSUInteger rounds = 0; @synchronized (gLog) { rounds = gLog.count; }
    Check(rounds == 8, @"notes on: each artist once per language");
    JPTSetPrefs(def);

    // Title query languages
    JPTSetPrefs(def);
    NSString *jaTrack = URI(@"track", 1), *undTrack = URI(@"track", 2), *zhTrack = URI(@"track", 3), *romanized = URI(@"track", 4), *canonical = URI(@"track", 5);
    NSDictionary *tracks = @{jaTrack: T(@"Kimi", @[@"ja"], nil), undTrack: T(@"Inst", @[@"zxx"], nil), zhTrack: T(@"Ai", @[@"cmn"], nil),
                             romanized: T(@"Romaji", @[@"ja"], canonical)};
    NSSet *uris = [NSSet setWithArray:tracks.allKeys];
    NSDictionary *groups = JPTMissingOriginalGroups(tracks, uris, @{}, @"zh-Hans", YES);
    Check([groups[@"ja"] isEqualToSet:[NSSet setWithArray:@[jaTrack, romanized, canonical]]] && !groups[@"zh-Hans"],
          @"Chinese client: ja songs and their canonical releases are fetched in ja; untagged and Chinese songs use the client response");
    groups = JPTMissingOriginalGroups(tracks, uris, @{}, nil, YES);
    Check([groups[@"zh-Hans"] isEqualToSet:[NSSet setWithArray:@[undTrack, zhTrack]]] && [groups[@"ja"] count] == 3, @"English client: every song is fetched once in its title language");
    groups = JPTMissingOriginalGroups(tracks, uris, @{}, @"ja", YES);
    Check([groups[@"zh-Hans"] isEqualToSet:[NSSet setWithArray:@[undTrack, zhTrack]]] && [groups[@"ja"] isEqualToSet:[NSSet setWithObject:canonical]],
          @"Japanese client: ja songs use the client response; others are fetched in zh-Hans");
    JPTSetPrefs(P(@[@"zh-Hans", @"ja"], YES));
    groups = JPTMissingOriginalGroups(tracks, uris, @{}, @"zh-Hans", YES);
    Check(groups.count == 1 && [groups[@"zh-Hans"] isEqualToSet:[NSSet setWithObject:canonical]], @"follow list on with a Chinese client: only canonical releases, in zh-Hans (earlier behaviour)");
    groups = JPTMissingOriginalGroups(tracks, uris, tracks, nil, NO);
    Check(groups.count == 1 && [groups[@"zh-Hans"] isEqualToSet:[NSSet setWithObject:canonical]], @"search: tracks already fetched are not fetched again in another language");

    printf("%lu checks, %lu failures\n", (unsigned long)checks, (unsigned long)failures);
    return failures ? 1 : 0;
} }
