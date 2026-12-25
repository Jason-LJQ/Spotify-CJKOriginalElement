// Title notes (v8.1): storefront script rules, first-match choice, Apple step jobs against a local URLProtocol,
// SQLite persistence and Name｜Note display in metadata and search responses. No request leaves the machine.
#define JPT_MANAGEMENT_TEST 1
#define JPT_CURRENT_DEFAULTS 1
#define JPT_APPLE_TEST_PROTOCOL 1
#define JPT_APPLE_TEST_LIMIT 2.0
#include "../JPOriginalTitles.m"

static NSUInteger checks, failures;
static void Check(BOOL condition, NSString *label) {
    checks++; failures += !condition;
    printf("%s %s\n", condition ? "PASS" : "FAIL", label.UTF8String);
}

#pragma mark - Local Apple catalogue

static NSMutableArray<NSURLRequest *> *gRequests;
static NSDictionary<NSString *, NSDictionary<NSString *, NSArray *> *> *gCatalogue;   // storefront -> ISRC -> @[name, album, upc]
static NSSet<NSString *> *gFailing;                                                    // storefronts answering 500
static NSSet<NSString *> *gSilent;                                                     // storefronts that never answer

@interface JPTAppleTestProtocol : NSURLProtocol
@end
@implementation JPTAppleTestProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return [request.URL.host hasSuffix:@"music.apple.com"]; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)startLoading {
    @synchronized (gRequests) { [gRequests addObject:self.request]; }
    NSInteger status = 200; NSData *body = [NSData data];
    NSString *path = self.request.URL.path;
    if ([path hasSuffix:@"/songs"]) {
        NSString *store = path.pathComponents.count > 3 ? path.pathComponents[3] : @"";
        if ([gSilent containsObject:store]) return;
        if ([gFailing containsObject:store]) status = 500;
        else {
            NSString *list = nil;
            for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:self.request.URL resolvingAgainstBaseURL:NO].queryItems)
                if ([item.name isEqualToString:@"filter[isrc]"]) list = item.value;
            NSMutableArray *data = [NSMutableArray array];
            for (NSString *isrc in [list componentsSeparatedByString:@","]) {
                NSArray *song = gCatalogue[store][isrc];
                if (!song) continue;
                [data addObject:@{@"attributes": @{@"name": song[0], @"isrc": isrc, @"durationInMillis": @200000, @"audioLocale": @"ja",
                                                   @"discNumber": @1, @"trackNumber": @1},
                                  @"relationships": @{@"artists": @{@"data": @[]},
                                                      @"albums": @{@"data": @[@{@"attributes": @{@"name": song[1], @"upc": song[2], @"trackCount": @1}}]}}}];
            }
            body = [NSJSONSerialization dataWithJSONObject:@{@"data": data} options:0 error:nil];
        }
    } else status = 404;
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:status HTTPVersion:@"HTTP/2" headerFields:@{}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:body];
    [self.client URLProtocolDidFinishLoading:self];
}
- (void)stopLoading {}
@end

static NSString *B64(NSString *text) {
    NSString *s = [[text dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
    return [[[s stringByReplacingOccurrencesOfString:@"+" withString:@"-"] stringByReplacingOccurrencesOfString:@"/" withString:@"_"] stringByReplacingOccurrencesOfString:@"=" withString:@""];
}
static NSString *JWT(void) {
    return [NSString stringWithFormat:@"%@.%@.%@", B64(@"{\"alg\":\"ES256\",\"typ\":\"JWT\"}"),
            B64([NSString stringWithFormat:@"{\"exp\":%.0f}", NSDate.date.timeIntervalSince1970 + 86400]), @"c2lnbmF0dXJlLXNpZ25hdHVyZQ"];
}

static JPTTrackInfo *Track(NSString *name, NSString *isrc, NSString *album, NSString *albumName) {
    JPTTrackInfo *info = [JPTTrackInfo new];
    info.name = name; info.isrc = isrc; info.duration = 200000 * 2; info.disc = 2; info.number = 2; info.performanceLanguages = @[@"ja"];
    info.albumURI = album; info.albumName = albumName; info.artists = [NSMutableArray array];
    return info;
}
static JPTAppleSong *Song(NSString *name, double ms, NSString *album, NSString *upc) {
    JPTAppleSong *song = [JPTAppleSong new];
    song.name = name; song.duration = ms; song.disc = 1; song.number = 1; song.artistIDs = @[];
    song.albums = @[@{@"name": album ?: @"", @"upc": upc ?: @"", @"trackCount": @1}];
    return song;
}
static NSString *Note(NSString *base, NSDictionary *byStore, NSArray *stores, BOOL *complete) {
    BOOL done = NO;
    NSString *note = JPTChooseNote(base, Track(base, @"X", nil, nil), stores, byStore, nil, 0, NO, &done);
    if (complete) *complete = done;
    return note;
}
static NSError *gStepError;
static void RunStep(NSDictionary *tracks, NSSet *uris) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    gStepError = nil;
    JPTAppleStep(uris ?: [NSSet setWithArray:tracks.allKeys], tracks, ^(NSError *error) { gStepError = error; dispatch_semaphore_signal(done); });
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
}
static NSUInteger SongRequests(NSString *store) {
    NSUInteger n = 0;
    @synchronized (gRequests) { for (NSURLRequest *r in gRequests) if ([r.URL.path hasSuffix:[NSString stringWithFormat:@"/%@/songs", store]]) n++; }
    return n;
}
static void Reset(void) {
    JPTClearAppleCache(); JPTStorageClear();
    @synchronized (JPTStorageLock()) { gTitleNotes = nil; }
    @synchronized (gRequests) { [gRequests removeAllObjects]; }
    gFailing = [NSSet set]; gSilent = [NSSet set];
}

#pragma mark - Protobuf builders

static NSData *Response(NSString *uri, NSData *value, uint64_t kind) {
    NSMutableData *header = [NSMutableData data]; JPTWriteVarint(header, 8); JPTWriteVarint(header, 200);
    NSMutableData *any = [NSMutableData data]; JPTWriteData(any, 2, value);
    NSMutableData *entry = [NSMutableData data]; JPTWriteData(entry, 1, header); JPTWriteString(entry, 2, uri); JPTWriteData(entry, 3, any);
    NSMutableData *array = [NSMutableData data]; JPTWriteVarint(array, 16); JPTWriteVarint(array, kind); JPTWriteData(array, 3, entry);
    NSMutableData *body = [NSMutableData data]; JPTWriteData(body, 2, array); return body;
}
static NSString *FirstValueString(NSData *body, uint32_t field, uint32_t sub) {
    __block NSString *found = nil;
    JPTReader r = JPTReaderMake(body.bytes, body.length); JPTField f; BOOL ok;
    while (JPTNext(&r, &f, &ok)) {
        if (f.field != 2 || f.wire != 2) continue;
        JPTReader ar = JPTReaderMake(f.data, f.len); JPTField af; BOOL aok;
        while (JPTNext(&ar, &af, &aok)) {
            NSString *uri = nil; uint64_t status = 0; JPTField value = {0};
            if (af.field != 3 || !JPTParseEntry(&af, &uri, &status, &value)) continue;
            JPTReader vr = JPTReaderMake(value.data, value.len); JPTField vf; BOOL vok;
            while (JPTNext(&vr, &vf, &vok)) {
                if (vf.field != field || vf.wire != 2) continue;
                found = sub ? JPTSubString(&vf, sub) : JPTString(&vf);
            }
        }
    }
    return found;
}

int main(void) {
    @autoreleasepool {
        gRequests = [NSMutableArray array];
        [NSUserDefaults.standardUserDefaults setObject:JWT() forKey:@"JPOriginalTitlesAppleToken"];

        // Storefront scripts
        Check(JPTNoteScriptFits(@"zh-Hans", @"能看见海的街道"), @"Chinese storefront takes a Han name");
        Check(!JPTNoteScriptFits(@"zh-TW", @"初恋モーメント"), @"Chinese storefront rejects kana");
        Check(!JPTNoteScriptFits(@"zh-Hans", @"Ifuudoudou (feat. 東雲彰人)"), @"Han only in a feat. part is not a Chinese name");
        Check(JPTNoteScriptFits(@"zh-TW", @"初戀Moment 動畫《容易對付的惡魔大人》片頭曲"), @"Han with Latin and no kana is Chinese");
        Check(JPTNoteScriptFits(@"ja", @"夢のカリフォルニア") && !JPTNoteScriptFits(@"ja", @"平行线"), @"Japanese storefront needs kana");
        Check(JPTNoteScriptFits(@"ko", @"주점 「마왕.」") && !JPTNoteScriptFits(@"ko", @"Tiramisu Cake"), @"Korean storefront needs Hangul");
        Check(JPTNoteScriptFits(@"us", @"Gunjou") && JPTNoteScriptFits(@"us", @"The Blessing"), @"US storefront takes romanizations and translations");
        Check(!JPTNoteScriptFits(@"us", @"夜に駆ける") && !JPTNoteScriptFits(@"us", @"!!"), @"US storefront rejects CJK and empty bodies");

        // New names only
        Check(!JPTNoteIsNew(@"小清新与小情绪", @"小清新與小情緒"), @"Traditional and Simplified glyphs are the same name");
        Check(!JPTNoteIsNew(@"ラブ・ドラマティック", @"ラブ・ドラマティック (feat. Rikka Ihara)"), @"the same name plus a credit is not new");
        Check(!JPTNoteIsNew(@"紅日 - 電視劇「他來自天堂」主題曲", @"红日"), @"a shorter form of the same name is not new");
        Check(!JPTNoteIsNew(@"I Wanna Know (feat. 蔡依林)", @"I Wanna Know (feat. Jolin Tsai)"), @"the same title body is not new");
        Check(JPTNoteIsNew(@"祝福", @"The Blessing") && JPTNoteIsNew(@"群青", @"Gunjou"), @"translations and romanizations are new");

        // First match in storefront order
        NSArray *order = @[@"zh-Hans", @"zh-TW", @"ja", @"us"];
        BOOL complete = NO;
        NSString *note = Note(@"祝福", @{@"zh-Hans": @[Song(@"祝福", 200000, nil, nil)], @"zh-TW": @[], @"ja": @[Song(@"祝福", 200000, nil, nil)],
                                          @"us": @[Song(@"The Blessing", 200000, nil, nil)]}, order, &complete);
        Check([note isEqual:@"The Blessing"] && complete, @"English comes last when earlier storefronts add nothing");
        note = Note(@"海の見える街", @{@"zh-Hans": @[Song(@"能看见海的街道", 200000, nil, nil)], @"zh-TW": @[Song(@"能看見海的街道", 200000, nil, nil)],
                                        @"ja": @[], @"us": @[Song(@"A Town with an Ocean View", 200000, nil, nil)]}, order, NULL);
        Check([note isEqual:@"能看见海的街道"], @"only the first fitting name is taken");
        note = Note(@"初恋モーメント", @{@"zh-Hans": @[Song(@"Hatsukoi Moment", 200000, nil, nil)], @"zh-TW": @[Song(@"初戀Moment 動畫《容易對付的惡魔大人》片頭曲", 200000, nil, nil)],
                                          @"ja": @[], @"us": @[Song(@"Hatsukoi Moment", 200000, nil, nil)]}, order, NULL);
        Check([note isEqual:@"初戀Moment 動畫《容易對付的惡魔大人》片頭曲"], @"a Latin name in a Chinese storefront waits for the US storefront");
        note = Note(@"群青", @{@"zh-TW": @[], @"ja": @[], @"us": @[Song(@"Gunjou", 200000, nil, nil)]}, order, &complete);
        Check(!note && !complete, @"an unanswered storefront before any note leaves the choice open");
        note = Note(@"祝福", @{@"zh-Hans": @[], @"zh-TW": @[], @"ja": @[], @"us": @[Song(@"The Blessing", 260000, nil, nil)]}, order, &complete);
        Check(!note && complete, @"a recording of another length is ignored and no note is a finished answer");

        // Album names: same UPC, Apple suffix dropped; without UPC or track count the album stays open
        JPTTrackInfo *albumTrack = Track(@"祝福", @"X", @"spotify:album:a", @"祝福");
        note = JPTChooseNote(@"祝福", albumTrack, @[@"us"], @{@"us": @[Song(@"The Blessing", 200000, @"The Blessing - Single", @"111")]}, @"111", 1, YES, &complete);
        Check([note isEqual:@"The Blessing"], @"album note uses the same-UPC album without the Single suffix");
        note = JPTChooseNote(@"祝福", albumTrack, @[@"us"], @{@"us": @[Song(@"The Blessing", 200000, @"The Blessing - Single", @"111")]}, @"222", 0, YES, &complete);
        Check(!note && complete, @"another UPC gives no album note");
        note = JPTChooseNote(@"祝福", albumTrack, @[@"us"], @{@"us": @[Song(@"The Blessing", 200000, @"The Blessing", @"111")]}, nil, 0, YES, &complete);
        Check(!note && !complete, @"an album without UPC or track count stays open");

        // Apple step: notes look up the list storefronts and the US storefront for CJK names only
        atomic_store(&gJPTTitleNotes, true);
        [NSUserDefaults.standardUserDefaults setObject:@[@{@"code": @"zh-Hans", @"enabled": @YES}, @{@"code": @"zh-TW", @"enabled": @NO},
            @{@"code": @"zh-HK", @"enabled": @NO}, @{@"code": @"ja", @"enabled": @YES}, @{@"code": @"ko", @"enabled": @NO}] forKey:kJPTLanguageListKey];
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:kJPTAppleLookupKey];
        JPTSetPrefs(JPTPrefsFromDefaults(NSUserDefaults.standardUserDefaults));
        gCatalogue = @{@"cn": @{@"JPN000000001": @[@"祝福", @"祝福", @"111"]},
                       @"jp": @{@"JPN000000001": @[@"祝福", @"祝福", @"111"]},
                       @"us": @{@"JPN000000001": @[@"The Blessing", @"The Blessing - Single", @"111"], @"JPN000000002": @[@"Into the Night", @"Into the Night", @"9"]}};
        Reset();
        NSString *track = @"spotify:track:blessing", *english = @"spotify:track:english", *album = @"spotify:album:blessing";
        JPTAlbumInfo *albumInfo = [JPTAlbumInfo new]; albumInfo.name = @"祝福"; albumInfo.upc = @"111"; albumInfo.trackURIs = [NSSet setWithObject:track];
        JPTTrackInfo *englishTrack = Track(@"Into the Night", @"JPN000000002", nil, nil);
        if (!gOriginalCache) gOriginalCache = [NSMutableDictionary dictionary];
        @synchronized (gOriginalCache) { gOriginalCache[album] = albumInfo; }
        RunStep(@{track: Track(@"祝福", @"JPN000000001", album, @"祝福"), english: englishTrack}, [NSSet setWithObjects:track, english, nil]);
        Check([JPTTitleNoteRecord(track) isEqual:(@[@"祝福", @"The Blessing"])], @"track note recorded for the Spotify name");
        Check([JPTTitleNoteRecord(album) isEqual:(@[@"祝福", @"The Blessing"])], @"album note recorded from the same-UPC album");
        Check(!JPTTitleNoteRecord(english), @"Latin names do not look for notes");
        Check(SongRequests(@"cn") == 1 && SongRequests(@"jp") == 2 && SongRequests(@"us") == 1 && SongRequests(@"tw") == 0,
              @"notes ask each enabled storefront and the US storefront, in requests apart from name lookups");
        NSUInteger before = gRequests.count;
        JPTClearAppleCache();
        RunStep(@{track: Track(@"祝福", @"JPN000000001", album, @"祝福")}, nil);
        Check(gRequests.count == before, @"a recorded note is not looked up again");

        // Persistence and plugin reset
        @synchronized (JPTStorageLock()) { gTitleNotes = nil; }
        Check([JPTTitleNoteRecord(track)[1] isEqual:@"The Blessing"], @"notes reload from SQLite");
        Check([JPTStorageSummary() containsString:@"2 title notes"], @"management summary counts notes");

        // Display
        NSData *value = [NSMutableData data]; JPTWriteString((NSMutableData *)value, 2, @"祝福");
        NSMutableData *parent = [NSMutableData data]; JPTWriteString(parent, 1, @"祝福"); JPTWriteString(parent, 2, album);
        NSMutableData *identity = [value mutableCopy]; JPTWriteData(identity, 4, parent);
        NSData *shown = JPTPresentNotes(Response(track, identity, kKindIdentityTrait), NO);
        Check([FirstValueString(shown, 2, 0) isEqual:@"祝福\uFF5CThe Blessing"], @"IdentityTrait title shows Name｜Note");
        Check([FirstValueString(shown, 4, 1) isEqual:@"祝福\uFF5CThe Blessing"], @"IdentityTrait parent album shows its note");
        uint8_t gid[16] = {0};
        NSString *gidAlbum = [@"spotify:album:" stringByAppendingString:JPTBase62(gid, 16)];
        JPTRecordTitleNotes(@{gidAlbum: @[@"アルバム", @"Album"]});
        NSMutableData *albumRef = [NSMutableData data]; JPTWriteData(albumRef, 1, [NSData dataWithBytes:gid length:16]); JPTWriteString(albumRef, 2, @"アルバム");
        NSMutableData *trackValue = [value mutableCopy]; JPTWriteData(trackValue, 3, albumRef);
        shown = JPTPresentNotes(Response(track, trackValue, kKindTrackV4), NO);
        Check([FirstValueString(shown, 2, 0) isEqual:@"祝福\uFF5CThe Blessing"] && [FirstValueString(shown, 3, 2) isEqual:@"アルバム\uFF5CAlbum"],
              @"TRACK_V4 title and album entity show notes");
        NSMutableData *albumValue = [NSMutableData data]; JPTWriteString(albumValue, 2, @"祝福");
        Check([FirstValueString(JPTPresentNotes(Response(album, albumValue, kKindAlbumV4), NO), 2, 0) isEqual:@"祝福\uFF5CThe Blessing"], @"ALBUM_V4 name shows its note");
        NSMutableData *other = [NSMutableData data]; JPTWriteString(other, 2, @"別の名前");
        NSData *unchanged = Response(track, other, kKindTrackV4);
        Check([JPTPresentNotes(unchanged, NO) isEqualToData:unchanged], @"a name other than the recorded Spotify name is delivered as is");
        NSData *noted = JPTPresentNotes(Response(track, identity, kKindIdentityTrait), NO);
        Check([JPTPresentNotes(noted, NO) isEqualToData:noted], @"a noted name never takes a second note");
        NSMutableData *entity = [NSMutableData data], *search = [NSMutableData data], *searchTrack = [NSMutableData data], *searchAlbum = [NSMutableData data];
        JPTWriteString(searchAlbum, 1, album); JPTWriteString(searchAlbum, 2, @"祝福"); JPTWriteData(searchTrack, 3, searchAlbum);
        JPTWriteString(entity, 1, track); JPTWriteString(entity, 2, @"祝福"); JPTWriteData(entity, 5, searchTrack); JPTWriteData(search, 1, entity);
        NSData *searchShown = JPTPresentNotes(search, YES);
        JPTReader sr = JPTReaderMake(searchShown.bytes, searchShown.length); JPTField sf; BOOL sok; NSString *searchName = nil, *searchAlbumName = nil;
        while (JPTNext(&sr, &sf, &sok)) if (sf.field == 1) {
            searchName = JPTSubString(&sf, 2);
            JPTReader er = JPTReaderMake(sf.data, sf.len); JPTField ef; BOOL eok;
            while (JPTNext(&er, &ef, &eok)) if (ef.field == 5) {
                JPTReader tr = JPTReaderMake(ef.data, ef.len); JPTField tf; BOOL tok;
                while (JPTNext(&tr, &tf, &tok)) if (tf.field == 3) searchAlbumName = JPTSubString(&tf, 2);
            }
        }
        Check([searchName isEqual:@"祝福\uFF5CThe Blessing"] && [searchAlbumName isEqual:@"祝福\uFF5CThe Blessing"], @"search track row and its album show notes");
        atomic_store(&gJPTTitleNotes, false);
        NSData *raw = Response(track, identity, kKindIdentityTrait);
        Check([JPTPresentNotes(raw, NO) isEqualToData:raw], @"turning title notes off delivers names as is");
        atomic_store(&gJPTTitleNotes, true);

        // Failures and unanswered storefronts are not recorded; turning notes off stops their requests
        Reset(); gFailing = [NSSet setWithObject:@"cn"];
        RunStep(@{track: Track(@"祝福", @"JPN000000001", album, @"祝福")}, nil);
        Check(!JPTTitleNoteRecord(track), @"a failed earlier storefront records nothing");
        Check(!gStepError, @"a failed note-only request never fails the step (strict mode does not block on notes)");
        Reset(); gFailing = [NSSet setWithObject:@"us"];
        RunStep(@{track: Track(@"祝福", @"JPN000000001", album, @"祝福"), english: englishTrack}, [NSSet setWithObjects:track, english, nil]);
        Check(!gStepError && !JPTTitleNoteRecord(track) && SongRequests(@"jp") == 2, @"note-only ISRCs use their own requests and a failed US storefront leaves the note open");
        Reset(); gSilent = [NSSet setWithObject:@"us"];
        NSDate *heldStart = NSDate.date;
        RunStep(@{track: Track(@"祝福", @"JPN000000001", album, @"祝福")}, nil);
        double held = -heldStart.timeIntervalSinceNow;
        Check(!gStepError && held < kJPTAppleStepLimit && !JPTTitleNoteRecord(track),
              [NSString stringWithFormat:@"a silent note storefront ends the step before its limit without failing it (%.2f s)", held]);
        Reset(); atomic_store(&gJPTTitleNotes, false);
        RunStep(@{track: Track(@"祝福", @"JPN000000001", album, @"祝福")}, nil);
        Check(gRequests.count == 0 && !JPTTitleNoteRecord(track), @"title notes off sends no note requests");
        Check(JPTStorageClear() && !JPTTitleNoteRecord(album), @"plugin reset clears notes");

        printf("%s %lu checks, %lu failed\n", failures ? "FAIL" : "PASS", (unsigned long)checks, (unsigned long)failures);
        return failures ? 1 : 0;
    }
}
