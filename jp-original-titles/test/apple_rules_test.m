// Language list, Apple Music name rules and their use in the rewrites (synthetic data only).
#define JPT_TEST 1
#define JPT_CURRENT_DEFAULTS 1
#include "../JPOriginalTitles.m"

static NSUInteger checks, failures;
static void Check(BOOL condition, NSString *label) {
    checks++; failures += !condition;
    printf("%s %s\n", condition ? "PASS" : "FAIL", label.UTF8String);
}

static JPTLanguagePrefs *P(NSArray *order, BOOL strict) {
    JPTLanguagePrefs *prefs = [JPTLanguagePrefs new];
    prefs.order = order; prefs.strictOrder = strict; prefs.apple = YES; prefs.foreignTracks = YES;
    return prefs;
}
static JPTTrackInfo *T(NSString *name, NSArray *languages, uint64_t ms) {
    JPTTrackInfo *info = [JPTTrackInfo new];
    info.name = name; info.performanceLanguages = languages ?: @[]; info.duration = ms * 2; info.isrc = @"JPX000000001";
    info.disc = 2; info.number = 6; info.artists = [NSMutableArray array];
    return info;
}
static JPTAppleSong *S(NSString *name, NSString *locale, double ms, NSArray *artists, NSArray *albums) {
    JPTAppleSong *song = [JPTAppleSong new];
    song.name = name; song.locale = locale; song.duration = ms; song.artistIDs = artists ?: @[]; song.albums = albums ?: @[];
    song.isrc = @"JPX000000001"; song.disc = 1; song.number = 3;
    return song;
}
static JPTAppleArtist *A(NSString *english, NSDictionary *names, NSArray *top) {
    JPTAppleArtist *artist = [JPTAppleArtist new];
    artist.english = english; artist.names = [names mutableCopy] ?: [NSMutableDictionary dictionary];
    artist.topLocales = top; artist.hasTop = top != nil;
    return artist;
}

// Minimal protobuf builders (same layout as track_v4_test.m)
static void Number(NSMutableData *data, uint32_t field, uint64_t value) { JPTWriteVarint(data, (uint64_t)field << 3); JPTWriteVarint(data, value); }
static NSData *GID(uint8_t seed) { uint8_t b[16]; for (int i = 0; i < 16; i++) b[i] = seed + i; return [NSData dataWithBytes:b length:16]; }
static NSString *URI(NSString *kind, uint8_t seed) { NSData *g = GID(seed); return [NSString stringWithFormat:@"spotify:%@:%@", kind, JPTBase62(g.bytes, g.length)]; }
static NSData *Entity(uint8_t seed, NSString *name) { NSMutableData *d = [NSMutableData data]; JPTWriteData(d, 1, GID(seed)); JPTWriteString(d, 2, name); return d; }
static NSData *Track(uint8_t seed, NSString *name, NSString *album, NSArray *artists, NSString *language) {
    NSMutableData *d = [NSMutableData data];
    JPTWriteData(d, 1, GID(seed)); JPTWriteString(d, 2, name); JPTWriteData(d, 3, Entity(seed + 1, album));
    for (NSUInteger i = 0; i < artists.count; i++) JPTWriteData(d, 4, Entity(seed + 2 + i, artists[i]));
    Number(d, 5, 6); Number(d, 6, 2); Number(d, 7, 480000);
    NSMutableData *isrc = [NSMutableData data]; JPTWriteString(isrc, 1, @"isrc"); JPTWriteString(isrc, 2, @"JPX000000001");
    JPTWriteData(d, 10, isrc);
    if (language) JPTWriteString(d, 22, language);
    JPTWriteString(d, 27, name);
    return d;
}
static NSData *Album(uint8_t seed, NSString *name, NSString *upc) {
    NSMutableData *d = [NSMutableData data];
    JPTWriteData(d, 1, GID(seed)); JPTWriteString(d, 2, name);
    NSMutableData *external = [NSMutableData data]; JPTWriteString(external, 1, @"upc"); JPTWriteString(external, 2, upc);
    JPTWriteData(d, 10, external); JPTWriteString(d, 18, name);
    return d;
}
static NSData *Entry(NSString *uri, NSData *payload) {
    NSMutableData *header = [NSMutableData data], *any = [NSMutableData data], *entry = [NSMutableData data];
    Number(header, 1, 200);
    JPTWriteString(any, 1, @"type.googleapis.com/fixture"); JPTWriteData(any, 2, payload);
    JPTWriteData(entry, 1, header); JPTWriteString(entry, 2, uri); JPTWriteData(entry, 3, any);
    return entry;
}
static NSData *Array(uint64_t kind, NSArray<NSData *> *entries) {
    NSMutableData *a = [NSMutableData data]; Number(a, 2, kind);
    for (NSData *e in entries) JPTWriteData(a, 3, e);
    return a;
}
static NSData *Response(NSArray<NSData *> *arrays) {
    NSMutableData *d = [NSMutableData data];
    for (NSData *a in arrays) JPTWriteData(d, 2, a);
    return d;
}
static NSData *JSON(id object) { return [NSJSONSerialization dataWithJSONObject:object options:0 error:nil]; }

int main(void) { @autoreleasepool {
    NSString *symbols = @"$・¥・€ - Death Hardcore Remix";
    NSString *english = [@"Special Ending Theme " stringByAppendingString:symbols];
    NSString *japanese = [@"特殊エンディングテーマ " stringByAppendingString:symbols];
    Check(!JPTHasCJK(symbols) && !JPTHasKatakana(symbols), @"middle dots do not count as kana");
    Check(!JPTHasCJK(@"A･B") && !JPTHasKatakana(@"A･B"), @"halfwidth middle dot");
    Check(!JPTHasCJK(@"゠ーｰﾞﾟ゛゜\u3099\u309A") && !JPTHasHiragana(@"゛゜\u3099\u309A")
          && !JPTHasKatakana(@"゠ーｰﾞﾟ"), @"standalone kana marks do not identify a script");
    Check(JPTHasCJK(@"カ・ナ") && JPTHasCJK(@"ｶﾞｰ") && JPTHasCJK(@"か\u3099") && JPTHasCJK(@"ㇰ")
          && JPTHasCJK(@"歌") && JPTHasCJK(@"한"), @"letters still count with or without marks");
    Check(JPTUpgradesName(english, japanese) && !JPTUpgradesName(japanese, english), @"one-way album upgrade with shared punctuation");
    JPTAlbumInfo *intl = [JPTAlbumInfo new], *jp = [JPTAlbumInfo new];
    intl.name = english; intl.canonicalURI = @"spotify:album:jp"; jp.name = japanese;
    Check(JPTPreferredAlbum(@"spotify:album:intl", @{@"spotify:album:intl": intl, intl.canonicalURI: jp}) == jp,
          @"linked Japanese album wins over Latin title with middle dots");
    // Language list storage
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:@"jpt.apple.rules.test"];
    [defaults removePersistentDomainForName:@"jpt.apple.rules.test"];
    JPTLanguagePrefs *prefs = JPTPrefsFromDefaults(defaults);
    Check([prefs.order isEqualToArray:@[@"zh-Hans", @"ja"]] && prefs.apple && !prefs.strictOrder && prefs.foreignTracks
          && !prefs.bracket && !prefs.transcriptions, @"defaults: zh-Hans then ja, Apple on, follow list off, other-language songs on");
    [defaults setObject:@[@{@"code": @"ja", @"enabled": @NO}] forKey:kJPTLanguageListKey];
    Check([JPTPrefsFromDefaults(defaults).order isEqualToArray:@[@"zh-Hans", @"ja"]], @"an incomplete stored list falls back to the default");
    NSArray *none = @[@{@"code": @"ja", @"enabled": @NO}, @{@"code": @"ko", @"enabled": @NO}, @{@"code": @"zh-Hans", @"enabled": @NO},
                      @{@"code": @"zh-TW", @"enabled": @NO}, @{@"code": @"zh-HK", @"enabled": @NO}];
    [defaults setObject:none forKey:kJPTLanguageListKey];
    Check([JPTPrefsFromDefaults(defaults).order isEqualToArray:@[@"zh-Hans", @"ja"]], @"a list with nothing enabled falls back to the default");
    NSArray *custom = @[@{@"code": @"ja", @"enabled": @YES}, @{@"code": @"ko", @"enabled": @YES}, @{@"code": @"zh-Hans", @"enabled": @NO},
                        @{@"code": @"zh-TW", @"enabled": @YES}, @{@"code": @"zh-HK", @"enabled": @NO}];
    JPTSaveLanguageSetting(defaults, kJPTLanguageListKey, custom);
    Check([JPTPrefs().order isEqualToArray:@[@"ja", @"ko", @"zh-TW"]], @"saving the list applies the enabled items in user order at once");
    Check(!JPTSettingPreselectsPluginReset(kJPTAppleLookupKey) && JPTSettingPreselectsPluginReset(kJPTLanguageListKey)
          && JPTSettingPreselectsPluginReset(kJPTBracketNamesKey) && JPTSettingPreselectsPluginReset(kJPTStrictOrderKey),
          @"Apple switch preselects metadata only; language settings also preselect the plugin cache");
    [defaults removePersistentDomainForName:@"jpt.apple.rules.test"];

    // Spotify title and artist query languages
    JPTLanguagePrefs *def = P(@[@"zh-Hans", @"ja"], NO), *strict = P(@[@"zh-Hans", @"ja"], YES);
    Check([JPTTitleLanguage(@[@"ja"], def) isEqualToString:@"ja"], @"title: ja-tagged song uses ja when follow list is off");
    Check([JPTTitleLanguage(@[@"ja"], strict) isEqualToString:@"zh-Hans"], @"title: follow list on uses the first item");
    Check([JPTTitleLanguage(@[@"und"], def) isEqualToString:@"zh-Hans"] && [JPTTitleLanguage(@[], def) isEqualToString:@"zh-Hans"]
          && [JPTTitleLanguage(@[@"zxx"], def) isEqualToString:@"zh-Hans"], @"title: untagged songs use the first item");
    Check([JPTTitleLanguage(@[@"ko"], def) isEqualToString:@"zh-Hans"], @"title: Korean song without the ko item uses the first item");
    Check([JPTTitleLanguage(@[@"ko"], P(@[@"zh-Hans", @"ja", @"ko"], NO)) isEqualToString:@"ko"], @"title: Korean song uses ko when enabled");
    Check([JPTTitleLanguage(@[@"cmn"], P(@[@"ja", @"zh-TW", @"zh-Hans"], NO)) isEqualToString:@"zh-TW"], @"title: Chinese song uses the first Chinese item");
    Check([JPTTitleLanguage(@[@"en"], P(@[@"ja", @"zh-Hans"], NO)) isEqualToString:@"ja"], @"title: foreign-tagged songs use the first item");
    Check([JPTArtistLanguageOrder(JPTTrackLanguageNone, strict) isEqualToArray:@[@"zh-Hans", @"ja"]]
          && [JPTArtistLanguageOrder(JPTTrackLanguageJa, strict) isEqualToArray:@[@"zh-Hans", @"ja"]],
          @"artist: default list with follow list on is the earlier zh-Hans then ja lookup");
    Check([JPTArtistLanguageOrder(JPTTrackLanguageJa, def) isEqualToArray:@[@"ja", @"zh-Hans"]], @"artist: ja song tries ja first, then the rest");
    Check([JPTArtistLanguageOrder(JPTTrackLanguageZh, P(@[@"ja", @"zh-TW", @"ko", @"zh-Hans"], NO)) isEqualToArray:@[@"zh-TW", @"zh-Hans", @"ja", @"ko"]],
          @"artist: Chinese song tries the Chinese items in list order first");
    Check(JPTLanguagesCompatible(@"zh-Hans", @"zh-HK") && !JPTLanguagesCompatible(@"zh-Hans", @"ja") && [JPTClientItem(@"zh-Hant-TW") isEqualToString:@"zh-Hans"]
          && !JPTClientItem(@"en-US"), @"a Chinese client covers every Chinese item; other clients cover none or their own");
    Check(JPTAcceptsSpotifyName(@"生物股長", @"zh-Hans", NO, def) && JPTAcceptsSpotifyName(@"いきものがかり", @"ja", NO, def)
          && JPTAcceptsSpotifyName(@"米津玄師", @"ja", NO, def) && !JPTAcceptsSpotifyName(@"サカナクション", @"ja", NO, def)
          && !JPTAcceptsSpotifyName(@"Sakanaction", @"zh-Hans", NO, def), @"Spotify names: Chinese any CJK, ja only kanji or hiragana");
    Check(JPTAcceptsSpotifyName(@"아이유", @"ko", YES, def) && !JPTAcceptsSpotifyName(@"아이유", @"ko", NO, def),
          @"Spotify names: Hangul-only ko names only for Korean songs");
    JPTLanguagePrefs *transcribe = P(@[@"zh-Hans", @"ja"], NO); transcribe.transcriptions = YES;
    Check(JPTAcceptsSpotifyName(@"サカナクション", @"ja", NO, transcribe), @"Accept Transcriptions takes katakana-only ja names");

    // Embedded artist names follow the artist rules of the track
    JPTSetPrefs(def);
    JPTTrackInfo *ja = T(@"Kimi", @[@"ja"], 240000);
    ja.artists = [@[@[@"小仓唯", @"spotify:artist:a"], @[@"Latin", @"spotify:artist:b"]] mutableCopy];
    JPTSanitizeArtists(ja, @"zh-Hans");
    Check([ja.artists[0][0] isEqualToString:@""] && [ja.artists[1][0] isEqualToString:@"Latin"],
          @"sanitize: a zh-Hans name of a ja song is dropped when follow list is off; Latin names stay");
    JPTTrackInfo *jaKana = T(@"Kimi", @[@"ja"], 240000); jaKana.artists = [@[@[@"サカナクション", @"spotify:artist:c"]] mutableCopy];
    JPTSanitizeArtists(jaKana, @"ja");
    Check([jaKana.artists[0][0] isEqualToString:@""], @"sanitize: a katakana-only ja name is dropped (the artist lookup decides)");
    JPTSetPrefs(strict);
    JPTTrackInfo *jaStrict = T(@"Kimi", @[@"ja"], 240000); jaStrict.artists = [@[@[@"小仓唯", @"spotify:artist:a"]] mutableCopy];
    JPTSanitizeArtists(jaStrict, @"zh-Hans");
    Check([jaStrict.artists[0][0] isEqualToString:@"小仓唯"], @"sanitize: default list with follow list on keeps the zh-Hans name (earlier behaviour)");

    // Apple title stores (entry gate)
    Check([JPTAppleTitleStores(@[@"ja"], def) isEqualToArray:@[@"ja"]], @"Apple title: ja song uses only the Japan storefront");
    Check([JPTAppleTitleStores(@[@"ja"], P(@[@"zh-Hans"], NO)) isEqualToArray:@[]], @"Apple title: ja song without ja enabled gets no Apple title");
    Check([JPTAppleTitleStores(@[@"cmn"], def) isEqualToArray:@[@"zh-Hans", @"ja"]], @"Apple title: Chinese song uses Chinese storefronts, then Japan");
    Check(!JPTAppleTitleStores(@[@"cmn"], P(@[@"ja"], NO)), @"Apple title: Chinese song without a Chinese item does not enter");
    Check(!JPTAppleTitleStores(@[@"ko"], def) && [JPTAppleTitleStores(@[@"ko"], P(@[@"zh-Hans", @"ko"], NO)) isEqualToArray:@[@"ko"]],
          @"Apple title: Korean song needs the ko item and uses only Korea");
    Check([JPTAppleTitleStores(@[@"und"], def) isEqualToArray:@[@"zh-Hans", @"ja"]] && [JPTAppleTitleStores(@[], def) isEqualToArray:@[@"zh-Hans", @"ja"]],
          @"Apple title: untagged songs use the list order");
    Check([JPTAppleTitleStores(@[@"ja"], strict) isEqualToArray:@[@"zh-Hans", @"ja"]], @"Apple title: follow list on uses the list for tagged songs");
    Check([JPTAppleTitleStores(@[@"en"], P(@[@"ja", @"zh-TW", @"zh-Hans"], NO)) isEqualToArray:@[@"zh-TW", @"zh-Hans"]],
          @"Apple title: foreign-tagged songs use only Chinese storefronts");
    JPTLanguagePrefs *noForeign = P(@[@"zh-Hans", @"ja"], NO); noForeign.foreignTracks = NO;
    Check(!JPTAppleTitleStores(@[@"en"], noForeign) && !JPTAppleTitleStores(@[@"en"], P(@[@"ja"], NO)),
          @"Apple title: foreign-tagged songs need the switch and a Chinese item");
    Check(JPTAppleArtistEntry(@[@"ja"], def) && !JPTAppleArtistEntry(@[@"en"], def), @"Apple artist names skip foreign-tagged songs");

    // Title body and separators
    Check(!JPTHasCJK(JPTAppleTitleBody(@"Against the Tide(游戏《鸣潮》原声音乐)")), @"title body: translated bracket note is not the body");
    Check(!JPTHasCJK(JPTAppleTitleBody(@"O.C. -Optimum Combination- -Side Rae- (From 애니메이션)")), @"title body: spaced dash separates");
    Check([JPTAppleTitleBody(@"ファンサ (feat. ハコニワリリィ) [Cover]") isEqualToString:@"ファンサ"], @"title body: CJK body before the bracket");
    Check([JPTAppleTitleBody(@"君が好き～Ver.2") isEqualToString:@"君が好き"] && [JPTAppleTitleBody(@"Re:ゼロ") isEqualToString:@"Re:ゼロ"],
          @"title body: wave dash separates; a colon without spaces does not");

    // Candidates
    NSDictionary *artists = @{@"jp1": A(@"Kana", @{@"ja": @"かな"}, @[@"ja", @"ja"]), @"en1": A(@"West", @{}, @[@"en", @"en"])};
    JPTTrackInfo *song = T(@"Fansa", @[@"ja"], 252000); song.originalTitle = @"Fansa";
    Check(JPTAppleTitleCandidates(@[S(@"ファンサ", @"ja", 253900, @[@"en1"], nil)], song, artists, def).count == 1,
          @"candidate: katakana title with Apple locale ja, duration within 2 s");
    Check(JPTAppleTitleCandidates(@[S(@"ファンサ", @"ja", 254100, nil, nil)], song, artists, def).count == 0, @"candidate: duration over 2 s is rejected");
    Check(JPTAppleTitleCandidates(@[S(@"ファンサ", @"en", 252000, @[@"en1"], nil)], song, artists, def).count == 0,
          @"candidate: katakana title without Japanese evidence is rejected");
    Check(JPTAppleTitleCandidates(@[S(@"ファンサ", @"zxx", 252000, @[@"jp1"], nil)], song, artists, def).count == 1,
          @"candidate: katakana zxx title is accepted from a Japanese artist");
    Check(JPTAppleTitleCandidates(@[S(@"君が好き", @"zxx", 252000, nil, nil)], song, artists, def).count == 1, @"candidate: kanji or hiragana need no evidence");
    Check(JPTAppleTitleCandidates(@[S(@"Fansa (ファンサ)", @"ja", 252000, nil, nil)], song, artists, def).count == 0,
          @"candidate: a name starting with the Spotify base title is rejected");
    Check(JPTAppleTitleCandidates(@[S(@"사랑", @"ja", 252000, nil, nil)], song, artists, def).count == 0
          && JPTAppleTitleCandidates(@[S(@"사랑", @"ko", 252000, nil, nil)], song, artists, def).count == 1, @"candidate: Hangul-only needs ko evidence");
    Check(JPTAppleTitleCandidates(@[S(@"ファンサ", @"en", 252000, nil, nil)], song, artists, transcribe).count == 1,
          @"candidate: Accept Transcriptions skips the language evidence");

    // Pick order
    NSArray *albumsA = @[@{@"name": @"A", @"upc": @"111", @"trackCount": @1}], *albumsB = @[@{@"name": @"B", @"upc": @"222", @"trackCount": @1}];
    JPTAppleSong *p1 = S(@"甲", @"ja", 0, nil, albumsA), *p2 = S(@"乙", @"ja", 0, nil, albumsB), *p3 = S(@"乙", @"ja", 0, nil, albumsB);
    Check(JPTApplePick(@[p1, p2, p3], @"111") == p1, @"pick: same UPC first");
    Check(JPTApplePick(@[p1, p2, p3], @"999") == p2, @"pick: then the most common name");
    Check(JPTApplePick(@[p1, p2], nil) == p1, @"pick: then the first");

    // Foreign-tagged tracks
    JPTTrackInfo *foreign = T(@"TIE HUA FEI", @[@"en"], 200000);
    NSDictionary *gameArtists = @{@"g": A(@"HOYO-MiX", @{}, @[@"en", @"zh-CN"]), @"w": A(@"Lionel", @{}, @[@"en", @"en"])};
    NSDictionary *byStore = @{@"zh-Hans": @[S(@"铁花飞", @"zh-CN", 200000, @[@"g"], nil)]};
    Check([[JPTAppleChooseTitle(foreign, @[@"zh-Hans"], byStore, gameArtists, nil, def)[0] name] isEqualToString:@"铁花飞"],
          @"foreign: Han name from a Chinese storefront by an artist with CJK songs is accepted");
    Check(!JPTAppleChooseTitle(foreign, @[@"zh-Hans"], @{@"zh-Hans": @[S(@"铁花飞", @"en", 200000, @[@"w"], nil)]}, gameArtists, nil, def),
          @"foreign: artist with only English top songs is rejected");
    Check(!JPTAppleChooseTitle(foreign, @[@"zh-Hans"], @{@"zh-Hans": @[S(@"テイハ", @"ja", 200000, @[@"g"], nil)]}, gameArtists, nil, def),
          @"foreign: names without Han are rejected");
    // Several candidates: those without Han are dropped before the pick; the artist check uses the song picked
    NSDictionary *twoArtists = @{@"g": gameArtists[@"g"], @"w": gameArtists[@"w"]};
    JPTAppleSong *byWestern = S(@"铁花飞", @"en", 200000, @[@"w"], nil), *byComposer = S(@"铁花飞", @"zh-CN", 200000, @[@"g"], @[@{@"name": @"x", @"upc": @"777", @"trackCount": @1}]);
    Check(JPTAppleChooseTitle(foreign, @[@"zh-Hans"], @{@"zh-Hans": @[byWestern, byComposer]}, twoArtists, @"777", def)[0] == byComposer,
          @"foreign: the artist check applies to the candidate picked (same UPC), not the first candidate");
    JPTAppleSong *kana = S(@"テイハ", @"ja", 200000, @[@"g"], @[@{@"name": @"x", @"upc": @"777", @"trackCount": @1}]);
    JPTAppleSong *han = S(@"铁花飞", @"zh-CN", 200000, @[@"g"], nil);
    Check(JPTAppleChooseTitle(foreign, @[@"zh-Hans", @"zh-TW"], @{@"zh-Hans": @[kana, han]}, twoArtists, @"777", def)[0] == han,
          @"foreign: a picked name without Han no longer skips the other Han candidates of the storefront");
    Check(!JPTAppleChooseTitle(foreign, @[@"zh-Hans"], @{@"zh-Hans": @[S(@"铁花飞", @"zh-CN", 200000, @[@"w"], @[@{@"name": @"x", @"upc": @"777", @"trackCount": @1}]),
          S(@"铁花飞", @"zh-CN", 200000, @[@"g"], nil)]}, twoArtists, @"777", def),
          @"foreign: the picked candidate by an artist without CJK songs is rejected");

    // Katakana and Hangul evidence: any artist of the song, judged separately
    NSDictionary *mixed = @{@"c": A(@"Chen", @{}, @[@"zh-CN", @"zh-CN", @"zh-CN", @"ja", @"en"]), @"j": A(@"Sato", @{}, @[@"ja", @"ja"]),
                            @"k": A(@"Kim", @{}, @[@"ko", @"ko"])};
    JPTTrackInfo *inst = T(@"Inst", @[@"zxx"], 200000);
    Check(JPTAppleTitleCandidates(@[S(@"インスト", @"zxx", 200000, @[@"c", @"j"], nil)], inst, mixed, def).count == 1,
          @"katakana: a second artist who mainly sings Japanese is enough");
    Check(!JPTAppleTitleCandidates(@[S(@"インスト", @"zxx", 200000, @[@"c", @"k"], nil)], inst, mixed, def).count,
          @"katakana: a Korean artist is no Japanese evidence");
    Check(JPTAppleTitleCandidates(@[S(@"인스트", @"zxx", 200000, @[@"c", @"k"], nil)], inst, mixed, def).count == 1
          && !JPTAppleTitleCandidates(@[S(@"인스트", @"zxx", 200000, @[@"c", @"j"], nil)], inst, mixed, def).count,
          @"Hangul: needs an artist who mainly sings Korean");

    // CJK artist by ja, zh, yue and ko together; the name order still follows a single main language
    NSDictionary *split = @{@"m": A(@"Mei", @{@"ja": @"メイ", @"zh-Hans": @"梅"}, @[@"zh-CN", @"zh-CN", @"zh-CN", @"zh-CN", @"ja", @"ja", @"ja", @"ja", @"en", @"en"])};
    Check([JPTAppleChooseArtistName(@[@"m"], split, def)[0] isEqualToString:@"梅"],
          @"artist: 4 Chinese, 4 Japanese, 2 English top songs is a CJK artist; no single main language, so list order");
    Check(!JPTAppleChooseArtistName(@[@"m"], @{@"m": A(@"Mei", @{@"ja": @"メイ", @"zh-Hans": @"梅"}, @[@"zh-CN", @"ja", @"en", @"en", @"en"])}, def),
          @"artist: under half CJK top songs is not a CJK artist");
    Check(![JPTAppleChooseArtistName(@[@"m"], split, def)[1] containsObject:@"メイ"],
          @"artist: a katakana name still needs a Japanese artist (half of the songs in ja)");

    NSDictionary *jaSinger = @{@"js": A(@"Singer", @{@"ja": @"歌手"}, @[@"ja", @"ja"])};
    Check([JPTAppleChooseTitle(T(@"X", @[@"und"], 200000), @[@"zh-Hans", @"ja"],
          @{@"zh-Hans": @[S(@"X Remix", @"en", 200000, @[@"js"], nil)], @"ja": @[S(@"恋", @"ja", 200000, @[@"js"], nil)]}, jaSinger, nil, def)[1] isEqualToString:@"ja"],
          @"stores: the first storefront with a qualified candidate wins");

    // Untagged tracks (und, zxx, missing) need a CJK artist like foreign-labelled ones: classical recordings stay
    NSDictionary *orchestra = @{@"bpo": A(@"Berliner Philharmoniker", @{@"ja": @"ベルリン・フィルハーモニー管弦楽団"}, @[@"zxx", @"de-DE", @"zxx"]),
                                @"hvk": A(@"Herbert von Karajan", @{@"ja": @"ヘルベルト・フォン・カラヤン"}, @[@"zxx", @"zxx"])};
    NSDictionary *classical = @{@"ja": @[S(@"交響曲 第5番 ハ短調 作品67 《運命》: 第1楽章: Allegro con brio", @"zxx", 200000, @[@"bpo", @"hvk"], nil)]};
    BOOL classicalStays = YES;
    for (NSArray *languages in @[@[@"und"], @[@"zxx"], @[]])
        classicalStays = classicalStays && !JPTAppleChooseTitle(T(@"Symphony No. 5", languages, 200000), @[@"ja"], classical, orchestra, nil, def);
    Check(classicalStays, @"untagged: und, zxx or missing with only non-CJK artists keeps the Spotify title");
    Check(!JPTAppleChooseTitle(T(@"Symphony No. 5", @[@"zxx"], 200000), @[@"ja"], classical, @{}, nil, def),
          @"untagged: artists without top songs are not CJK artists");
    NSDictionary *mixedOrchestra = [orchestra mutableCopy]; ((NSMutableDictionary *)mixedOrchestra)[@"js"] = jaSinger[@"js"];
    NSDictionary *withSinger = @{@"ja": @[S(@"運命", @"zxx", 200000, @[@"bpo", @"js"], nil)]};
    Check([[JPTAppleChooseTitle(T(@"Fate", @[@"zxx"], 200000), @[@"ja"], withSinger, mixedOrchestra, nil, def)[0] name] isEqualToString:@"運命"],
          @"untagged: one artist singing ja is enough");
    Check([[JPTAppleChooseTitle(T(@"Fate", @[@"ja"], 200000), @[@"ja"], classical, orchestra, nil, def)[0] name] hasPrefix:@"交響曲"],
          @"tagged ja: no artist check");

    // Album names
    JPTAppleSong *withAlbums = S(@"恋", @"ja", 0, nil, @[@{@"name": @"恋の歌", @"upc": @"4988", @"trackCount": @12},
                                                          @{@"name": @"恋 - Single", @"upc": @"4989", @"trackCount": @1}]);
    JPTTrackInfo *albumTrack = T(@"Koi", @[@"ja"], 200000); albumTrack.disc = 2; albumTrack.number = 6;
    Check([JPTAppleAlbumFor(withAlbums, albumTrack, @"4988", 0, @"Koi no Uta") isEqualToString:@"恋の歌"], @"album: same UPC");
    Check([JPTAppleAlbumFor(withAlbums, albumTrack, @"0000", 12, @"Koi no Uta") isEqualToString:@"恋の歌"], @"album: unique track count with the same disc and position");
    Check(!JPTAppleAlbumFor(withAlbums, albumTrack, @"0000", 10, @"Koi no Uta"), @"album: track count differs");
    albumTrack.number = 8;
    Check(!JPTAppleAlbumFor(withAlbums, albumTrack, @"0000", 12, @"Koi no Uta"), @"album: position differs");
    Check(!JPTAppleAlbumFor(S(@"恋", @"ja", 0, nil, @[@{@"name": @"Koi no Uta 恋", @"upc": @"1", @"trackCount": @1}]), albumTrack, @"1", 0, @"Koi no Uta"),
          @"album: a name starting with the Spotify base title is rejected");
    Check(!JPTAppleAlbumFor(S(@"恋", @"ja", 0, nil, @[@{@"name": @"Love Songs", @"upc": @"1", @"trackCount": @1}]), albumTrack, @"1", 0, @"X"),
          @"album: a name without CJK is rejected");
    Check([JPTAppleAlbumDisplayName(@"恋 - Single") isEqualToString:@"恋"] && [JPTAppleAlbumDisplayName(@"ビュティホ - EP") isEqualToString:@"ビュティホ"]
          && [JPTAppleAlbumDisplayName(@"恋 - Single Edition") isEqualToString:@"恋 - Single Edition"]
          && [JPTAppleAlbumDisplayName(@"恋") isEqualToString:@"恋"],
          @"album: only a trailing \" - Single\" or \" - EP\" is removed");

    // Artist pairing and names
    NSDictionary *pool = @{@"1": A(@"Beyoncé", @{@"ja": @"ビヨンセ"}, @[@"en"]), @"2": A(@"TUYU", @{@"ja": @"ツユ", @"zh-Hans": @"TUYU"}, @[@"ja", @"ja"]),
                           @"3": A(@"KanoeRana", @{@"ja": @"カノエラナ", @"zh-Hans": @"鹿江罗奈"}, @[@"ja", @"ja", @"en"]),
                           @"4": A(@"Yuika", @{@"ja": @"ゆいか"}, @[@"en", @"en"]), @"5": A(@"Willim", @{@"ja": @"Willim", @"zh-Hans": @"繆維霖"}, @[@"zh-TW", @"zh-TW"]),
                           @"6": A(@"Wonder Girls", @{@"ja": @"ワンダーガールズ", @"ko": @"원더걸스", @"zh-Hans": @"奇迹女孩"}, @[@"ko", @"ko"])};
    NSArray *evidence = @[S(@"x", @"ja", 0, @[@"3", @"2", @"1"], nil)];
    Check([JPTApplePairArtist(@"Beyonce", evidence, pool) isEqualToArray:@[@"1"]], @"pairing: diacritics are ignored");
    Check([JPTApplePairArtist(@"tuyu", evidence, pool) isEqualToArray:@[@"2"]] && !JPTApplePairArtist(@"Someone", evidence, pool).count,
          @"pairing: case-insensitive; no match gives nothing");
    Check([JPTAppleChooseArtistName(@[@"2"], pool, def)[0] isEqualToString:@"ツユ"], @"artist: Japanese artist takes the ja name");
    Check(!JPTAppleChooseArtistName(@[@"1"], pool, def), @"artist: katakana name of a non-CJK artist is rejected");
    Check([JPTAppleChooseArtistName(@[@"4"], pool, def)[0] isEqualToString:@"ゆいか"], @"artist: hiragana in the ja name makes a Japanese artist");
    Check([JPTAppleChooseArtistName(@[@"3"], pool, def)[0] isEqualToString:@"カノエラナ"], @"artist: follow list off uses the main language");
    Check([JPTAppleChooseArtistName(@[@"3"], pool, strict)[0] isEqualToString:@"鹿江罗奈"], @"artist: follow list on uses list order");
    Check([JPTAppleChooseArtistName(@[@"3"], pool, def)[1] isEqualToArray:@[@"鹿江罗奈", @"カノエラナ"]], @"artist: alternates in list order");
    Check([JPTAppleChooseArtistName(@[@"5"], pool, def)[0] isEqualToString:@"繆維霖"], @"artist: Chinese artist takes the Chinese name");
    Check(!JPTAppleChooseArtistName(@[@"6"], pool, def) && [JPTAppleChooseArtistName(@[@"6"], pool, P(@[@"zh-Hans", @"ja", @"ko"], NO))[0] isEqualToString:@"원더걸스"],
          @"artist: Korean artist needs the ko item");
    Check([JPTAppleChooseArtistName(@[@"1", @"2"], pool, def)[0] isEqualToString:@"ツユ"], @"artist: several paired artists, the first valid one");

    // Bracket display
    JPTLanguagePrefs *bracket = P(@[@"zh-Hans", @"ja"], NO); bracket.bracket = YES; JPTSetPrefs(bracket);
    JPTRecordArtistAlternates(@"spotify:artist:k", @[@"鹿江罗奈", @"カノエラナ"]);
    Check([JPTBracketArtistName(@"spotify:artist:k", @"カノエラナ", @"KanoeRana") isEqualToString:@"カノエラナ (鹿江罗奈)"], @"bracket: other CJK name first");
    NSString *once = JPTBracketArtistName(@"spotify:artist:k", @"カノエラナ", @"KanoeRana");
    Check([JPTBracketArtistName(@"spotify:artist:k", once, @"KanoeRana") isEqualToString:once], @"bracket: applying twice gives the same name");
    Check([JPTBracketArtistName(@"spotify:artist:t", @"ツユ", @"TUYU") isEqualToString:@"ツユ (TUYU)"], @"bracket: Latin name when no other CJK name and no Han");
    Check([JPTBracketArtistName(@"spotify:artist:m", @"米津玄師", @"Kenshi Yonezu") isEqualToString:@"米津玄師"], @"bracket: no Latin name after Han");
    JPTRecordArtistAlternates(@"spotify:artist:y", @[@"米津玄师"]);
    Check([JPTBracketArtistName(@"spotify:artist:y", @"米津玄師", @"Kenshi Yonezu") isEqualToString:@"米津玄師"], @"bracket: Simplified and Traditional count as the same");
    Check([JPTBracketArtistName(@"spotify:artist:e", @"えなこ", @"えなこ") isEqualToString:@"えなこ"], @"bracket: nothing when the shown name is the same");
    NSString *native = @"福賀くるみ（CV：鈴木愛奈）";
    Check([JPTBracketArtistName(@"spotify:artist:cv", native, @"Kurumi") isEqual:native], @"bracket: preserve fullwidth voice credit");
    Check([JPTBracketArtistName(@"spotify:artist:t", @"ツユ（TUYU）", @"TUYU") isEqual:@"ツユ（TUYU）"], @"bracket: do not rewrite or duplicate a matching fullwidth suffix");
    Check([JPTBracketArtistName(@"spotify:artist:t", @"ツユ (TUYU)", @"TUYU") isEqual:@"ツユ (TUYU)"], @"bracket: Latin note is idempotent");
    Check([JPTBracketArtistName(@"spotify:artist:n", @"かな（live）", @"Kana") isEqual:@"かな（live） (Kana)"], @"bracket: append after native fullwidth parentheses");
    Check([JPTBracketArtistName(@"spotify:artist:n", @"かな (live)", @"Kana (P)") isEqual:@"かな (live) (Kana (P))"], @"bracket: preserve parentheses in both names");
    Check([JPTBracketArtistName(@"spotify:artist:n", @"かな(live)", @"Kana") isEqual:@"かな(live) (Kana)"], @"bracket: keep unspaced native parentheses");
    Check([JPTBracketArtistName(@"spotify:artist:n", @"歌手 (Singer)", @"Singer") isEqual:@"歌手 (Singer)"], @"bracket: preserve a native matching Latin suffix after Han");
    Check([JPTBracketArtistName(@"spotify:artist:k", @"カノエラナ (KanoeRana)", @"KanoeRana") isEqual:@"カノエラナ (鹿江罗奈)"],
          @"bracket: a newly available CJK alternate still takes precedence");
    JPTSetPrefs(def);
    Check([JPTBracketArtistName(@"spotify:artist:t", @"ツユ", @"TUYU") isEqualToString:@"ツユ"], @"bracket: off by default");

    // Tagged songs win for untagged songs
    JPTRecordTaggedArtist(@"spotify:artist:ogura", @"小倉唯");
    JPTTrackInfo *untagged = T(@"Song", @[@"und"], 1); untagged.artists = [@[@[@"小仓唯", @"spotify:artist:ogura"]] mutableCopy];
    Check([[JPTDisplayArtists(untagged, nil).artists[0][0] description] isEqualToString:@"小倉唯"], @"tagged: an untagged song shows the name from a ja-tagged song");
    JPTSetPrefs(strict);
    Check([[JPTDisplayArtists(untagged, nil).artists[0][0] description] isEqualToString:@"小仓唯"], @"tagged: follow list on keeps the stored name");

    // JSON parsing
    NSData *songsJSON = JSON(@{@"data": @[@{@"id": @"1", @"attributes": @{@"name": @"ファンサ", @"isrc": @"tcjpd2585776", @"durationInMillis": @252000,
        @"audioLocale": @"ja", @"discNumber": @1, @"trackNumber": @1},
        @"relationships": @{@"artists": @{@"data": @[@{@"id": @"55"}]}, @"albums": @{@"data": @[@{@"attributes": @{@"name": @"ファンサ - Single", @"upc": @"123", @"trackCount": @1}}]}}}]});
    NSDictionary *parsed = JPTAppleParseSongs(songsJSON, @[@"TCJPD2585776", @"JPX000000009"]);
    JPTAppleSong *fansa = [parsed[@"TCJPD2585776"] firstObject];
    Check([fansa.name isEqualToString:@"ファンサ"] && fansa.duration == 252000 && [fansa.artistIDs isEqualToArray:@[@"55"]]
          && [fansa.albums[0][@"upc"] isEqualToString:@"123"] && [parsed[@"JPX000000009"] count] == 0, @"parse: songs with albums; missing ISRCs are empty");
    Check(!JPTAppleParseSongs([@"<html>" dataUsingEncoding:NSUTF8StringEncoding], @[@"X"]) && !JPTAppleParseSongs(JSON(@{@"errors": @[]}), @[@"X"]),
          @"parse: malformed bodies give nil");
    NSDictionary *artistJSON = JPTAppleParseArtists(JSON(@{@"data": @[@{@"id": @"55", @"attributes": @{@"name": @"ハコニワリリィ"},
        @"views": @{@"top-songs": @{@"data": @[@{@"attributes": @{@"audioLocale": @"ja"}}, @{@"attributes": @{}}]}}}]}));
    Check([artistJSON[@"55"][@"name"] isEqualToString:@"ハコニワリリィ"] && [artistJSON[@"55"][@"top"] isEqualToArray:@[@"ja", @""]], @"parse: artist with top-song locales");
    Check([JPTAppleTopLanguage(A(@"x", nil, @[@"zh-Hant-TW", @"yue", @"en"])) isEqualToString:@"zh"] && !JPTAppleTopLanguage(A(@"x", nil, @[@"en", @"en", @"ja"])),
          @"top language: at least half; yue counts as Chinese");

    // Rewrites: Apple results apply only as step d; Apple off is byte-identical
    JPTSetPrefs(def);
    NSString *trackURI = URI(@"track", 10), *albumURI = URI(@"album", 11);
    NSData *body = Response(@[Array(10, @[Entry(trackURI, Track(10, @"Fansa", @"Fansa", @[@"HaKoniwalily"], @"ja"))]),
                              Array(9, @[Entry(albumURI, Album(11, @"Fansa", @"123"))])]);
    NSData *baseline = JPTRewriteResponse(body, nil, @{}, [NSMutableDictionary dictionary], [NSMutableArray array]);
    Check(JPTCollectMetadata(body)[albumURI] && [[(JPTAlbumInfo *)JPTCollectMetadata(body)[albumURI] upc] isEqualToString:@"123"], @"album UPC is parsed from field 10");
    JPTRecordAppleTitle(trackURI, @"ファンサ (feat. ハコニワリリィ) [Cover]", albumURI, @"ファンサ - Single");
    NSData *withApple = JPTRewriteResponse(body, nil, @{}, [NSMutableDictionary dictionary], [NSMutableArray array]);
    NSDictionary *after = JPTCollectMetadata(withApple);
    Check([[after[trackURI] name] isEqualToString:@"ファンサ (feat. ハコニワリリィ) [Cover]"] && [[after[trackURI] originalTitle] isEqualToString:@"Fansa"]
          && [[after[trackURI] albumName] isEqualToString:@"ファンサ"], @"step d: full title and album name only; field 27 unchanged");
    Check([[after[albumURI] name] isEqualToString:@"ファンサ"] && [[after[albumURI] originalTitle] isEqualToString:@"Fansa"],
          @"step d: album entity renamed on the same URI, base title unchanged");
    JPTLanguagePrefs *off = P(@[@"zh-Hans", @"ja"], NO); off.apple = NO; JPTSetPrefs(off);
    NSData *appleOff = JPTRewriteResponse(body, nil, @{}, [NSMutableDictionary dictionary], [NSMutableArray array]);
    Check(baseline && [appleOff isEqualToData:baseline] && ![withApple isEqualToData:baseline],
          @"Apple off: output equals the response without Apple results");
    JPTSetPrefs(def);
    NSMutableDictionary *ownOriginal = [JPTCollectTracks(Response(@[Array(10, @[Entry(trackURI, Track(10, @"ファンサ本家", @"Fansa", @[@"ハコニワリリィ"], @"ja"))])])) mutableCopy];
    NSData *spotifyWins = JPTRewriteResponse(body, nil, ownOriginal, [NSMutableDictionary dictionary], [NSMutableArray array]);
    Check([[JPTCollectMetadata(spotifyWins)[trackURI] name] isEqualToString:@"ファンサ本家"], @"step d: a Spotify original wins over Apple");

    // An Apple album name goes only onto the IdentityTrait parent with the matched album URI; the URI never changes
    for (NSString *parentURI in @[albumURI, URI(@"album", 12)]) {
        NSMutableData *parent = [NSMutableData data], *value = [NSMutableData data], *wrapper = [NSMutableData data];
        JPTWriteString(parent, 1, @"Fansa"); JPTWriteString(parent, 2, parentURI);
        JPTWriteString(value, 2, @"Fansa"); JPTWriteData(value, 4, parent); JPTWriteData(wrapper, 1, value);
        JPTReader wr = JPTReaderMake(wrapper.bytes, wrapper.length); JPTField wf; BOOL wok; JPTNext(&wr, &wf, &wok);
        JPTTrackInfo *overlay = JPTPreferredInfoWithArtists(trackURI, JPTCollectTracks(body), @{}, @{});
        NSString *old = nil; NSData *rewritten = JPTRewriteIdentity(&wf, overlay, &old);
        JPTReader rr = JPTReaderMake(rewritten.bytes, rewritten.length); JPTField rf; BOOL rok; NSString *name = nil, *pname = nil, *puri = nil;
        while (JPTNext(&rr, &rf, &rok)) { if (rf.field == 2) name = JPTString(&rf); if (rf.field == 4) { pname = JPTSubString(&rf, 1); puri = JPTSubString(&rf, 2); } }
        BOOL same = [parentURI isEqualToString:albumURI];
        Check(overlay.appleAlbum && [name hasPrefix:@"ファンサ"] && [puri isEqualToString:parentURI]
              && [pname isEqualToString:same ? @"ファンサ" : @"Fansa"],
              same ? @"step d: IdentityTrait parent with the matched URI gets the Apple album name" : @"step d: another parent album keeps its name and URI");
    }

    printf("%lu checks, %lu failures\n", (unsigned long)checks, (unsigned long)failures);
    return failures ? 1 : 0;
} }
