// Apple Music name rules (plan section 3): parsing amp-api JSON and choosing titles, album names and artist
// names. Pure functions only, so host tests can run them; requests live in JPTAppleNames.m.

@interface JPTAppleSong : NSObject
@property (nonatomic, copy) NSString *name, *isrc, *locale;
@property (nonatomic) double duration;            // milliseconds
@property (nonatomic) NSInteger disc, number;
@property (nonatomic, copy) NSArray<NSString *> *artistIDs;
@property (nonatomic, copy) NSArray<NSDictionary *> *albums;   // {name, upc, trackCount}
@end
@implementation JPTAppleSong
@end

@interface JPTAppleArtist : NSObject
@property (nonatomic, copy) NSString *english;                     // l=en-US
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *names;   // list item -> name
@property (nonatomic, copy) NSArray<NSString *> *topLocales;        // audioLocale of the Japan top songs
@property (nonatomic) BOOL hasTop;
@end
@implementation JPTAppleArtist
@end

// List item -> @[storefront, l]
static NSArray<NSString *> *JPTAppleStore(NSString *code) {
    static NSDictionary *stores;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        stores = @{@"zh-Hans": @[@"cn", @"zh-Hans-CN"], @"zh-TW": @[@"tw", @"zh-Hant-TW"], @"zh-HK": @[@"hk", @"zh-Hant-HK"],
                   @"ja": @[@"jp", @"ja"], @"ko": @[@"kr", @"ko"], @"us": @[@"us", @"en-US"]};
    });
    return stores[code];
}

static NSString *JPTJSONString(id value) { return [value isKindOfClass:NSString.class] ? value : nil; }
static NSDictionary *JPTJSONDict(id value) { return [value isKindOfClass:NSDictionary.class] ? value : nil; }
static NSArray *JPTJSONArray(id value) { return [value isKindOfClass:NSArray.class] ? value : nil; }

// songs?filter[isrc]= response -> ISRC -> songs; every requested ISRC gets an entry (empty when Apple has none).
// Returns nil for a malformed body.
static NSDictionary<NSString *, NSArray<JPTAppleSong *> *> *JPTAppleParseSongs(NSData *body, NSArray<NSString *> *isrcs) {
    NSDictionary *root = body.length ? JPTJSONDict([NSJSONSerialization JSONObjectWithData:body options:0 error:nil]) : nil;
    NSArray *data = root ? JPTJSONArray(root[@"data"]) : nil;
    if (!data) return nil;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *isrc in isrcs) out[isrc.uppercaseString] = [NSMutableArray array];
    for (id item in data) {
        NSDictionary *attributes = JPTJSONDict(JPTJSONDict(item)[@"attributes"]);
        NSString *isrc = JPTJSONString(attributes[@"isrc"]).uppercaseString, *name = JPTJSONString(attributes[@"name"]);
        if (!isrc || !name) continue;
        JPTAppleSong *song = [JPTAppleSong new];
        song.name = name; song.isrc = isrc; song.locale = JPTJSONString(attributes[@"audioLocale"]);
        song.duration = [attributes[@"durationInMillis"] isKindOfClass:NSNumber.class] ? [attributes[@"durationInMillis"] doubleValue] : -1e9;
        song.disc = [attributes[@"discNumber"] isKindOfClass:NSNumber.class] ? [attributes[@"discNumber"] integerValue] : 0;
        song.number = [attributes[@"trackNumber"] isKindOfClass:NSNumber.class] ? [attributes[@"trackNumber"] integerValue] : 0;
        NSDictionary *relationships = JPTJSONDict(JPTJSONDict(item)[@"relationships"]);
        NSMutableArray *artists = [NSMutableArray array], *albums = [NSMutableArray array];
        for (id artist in JPTJSONArray(JPTJSONDict(relationships[@"artists"])[@"data"]))
            if (JPTJSONString(JPTJSONDict(artist)[@"id"])) [artists addObject:JPTJSONDict(artist)[@"id"]];
        for (id album in JPTJSONArray(JPTJSONDict(relationships[@"albums"])[@"data"])) {
            NSDictionary *a = JPTJSONDict(JPTJSONDict(album)[@"attributes"]);
            if (!a) continue;
            [albums addObject:@{@"name": JPTJSONString(a[@"name"]) ?: @"", @"upc": JPTJSONString(a[@"upc"]) ?: @"",
                                @"trackCount": [a[@"trackCount"] isKindOfClass:NSNumber.class] ? a[@"trackCount"] : @0}];
        }
        song.artistIDs = artists; song.albums = albums;
        if (!out[isrc]) out[isrc] = [NSMutableArray array];
        [out[isrc] addObject:song];
    }
    return out;
}

// artists?ids= response -> Apple artist ID -> @{name, top (array of audioLocale, present only with views=top-songs)}.
static NSDictionary<NSString *, NSDictionary *> *JPTAppleParseArtists(NSData *body) {
    NSDictionary *root = body.length ? JPTJSONDict([NSJSONSerialization JSONObjectWithData:body options:0 error:nil]) : nil;
    NSArray *data = root ? JPTJSONArray(root[@"data"]) : nil;
    if (!data) return nil;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (id item in data) {
        NSString *identifier = JPTJSONString(JPTJSONDict(item)[@"id"]);
        NSString *name = JPTJSONString(JPTJSONDict(JPTJSONDict(item)[@"attributes"])[@"name"]);
        if (!identifier || !name) continue;
        NSMutableDictionary *entry = [@{@"name": name} mutableCopy];
        NSDictionary *top = JPTJSONDict(JPTJSONDict(JPTJSONDict(item)[@"views"])[@"top-songs"]);
        if (top) {
            NSMutableArray *locales = [NSMutableArray array];
            for (id song in JPTJSONArray(top[@"data"]))
                [locales addObject:JPTJSONString(JPTJSONDict(JPTJSONDict(song)[@"attributes"])[@"audioLocale"]) ?: @""];
            entry[@"top"] = locales;
        }
        out[identifier] = entry;
    }
    return out;
}

#pragma mark - Languages

// audioLocale -> ja / zh / ko / other primary subtag, nil when absent
static NSString *JPTAppleLanguage(NSString *locale) {
    if (!locale.length) return nil;
    NSString *primary = [locale componentsSeparatedByString:@"-"].firstObject.lowercaseString;
    if ([primary isEqualToString:@"zh"] || [primary isEqualToString:@"yue"] || [primary isEqualToString:@"cmn"]) return @"zh";
    return primary;
}

// Whether at least half of the artist's top songs are in one of `languages` (ja, zh, ko; zh includes yue).
static BOOL JPTAppleSingsIn(JPTAppleArtist *artist, NSArray<NSString *> *languages) {
    NSArray *top = artist.topLocales;
    if (!top.count) return NO;
    NSUInteger count = 0;
    for (NSString *locale in top) if ([languages containsObject:JPTAppleLanguage(locale) ?: @""]) count++;
    return 2 * count >= top.count;
}
// The single language at least half of the artist's top songs are in (ja, zh or ko), else nil. Orders names only.
static NSString *JPTAppleTopLanguage(JPTAppleArtist *artist) {
    for (NSString *language in @[@"ja", @"zh", @"ko"]) if (JPTAppleSingsIn(artist, @[language])) return language;
    return nil;
}
// Whether any artist of the song mainly sings in `language` (title checks for katakana and Hangul names).
static BOOL JPTAppleSongArtistSings(JPTAppleSong *song, NSDictionary<NSString *, JPTAppleArtist *> *artists, NSString *language) {
    for (NSString *identifier in song.artistIDs) if (JPTAppleSingsIn(artists[identifier], @[language])) return YES;
    return NO;
}
// Artist language used by the artist-name rule: hiragana in the Japanese name also makes a Japanese artist.
static NSString *JPTAppleMainLanguage(JPTAppleArtist *artist) {
    if (JPTHasHiragana(artist.names[@"ja"])) return @"ja";
    return JPTAppleTopLanguage(artist);
}

#pragma mark - Titles

// Entry gate and storefront order for a title; nil when the track does not enter.
static NSArray<NSString *> *JPTAppleTitleStores(NSArray<NSString *> *languages, JPTLanguagePrefs *prefs) {
    JPTTrackLanguage lang = JPTTrackLanguageOf(languages);
    NSArray *chinese = JPTChineseItems(prefs);
    if (lang == JPTTrackLanguageZh && !chinese.count) return nil;
    if (lang == JPTTrackLanguageKo && ![prefs.order containsObject:@"ko"]) return nil;
    if (lang == JPTTrackLanguageForeign) return prefs.foreignTracks && chinese.count ? chinese : nil;
    if (prefs.strictOrder || lang == JPTTrackLanguageNone) return prefs.order;
    if (lang == JPTTrackLanguageJa) return [prefs.order containsObject:@"ja"] ? @[@"ja"] : @[];
    if (lang == JPTTrackLanguageZh) return [prefs.order containsObject:@"ja"] ? [chinese arrayByAddingObject:@"ja"] : chinese;
    return @[@"ko"];
}
// Artist entry uses the same gate, without foreign-labelled tracks.
static BOOL JPTAppleArtistEntry(NSArray<NSString *> *languages, JPTLanguagePrefs *prefs) {
    return JPTTrackLanguageOf(languages) != JPTTrackLanguageForeign && JPTAppleTitleStores(languages, prefs) != nil;
}

// Title body: the text before the first bracket or separator.
static NSString *JPTAppleTitleBody(NSString *name) {
    static NSRegularExpression *separator;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        separator = [NSRegularExpression regularExpressionWithPattern:
            @"\\s*[\\(\\[（【「『〈《［｛]|\\s+[-–—~～|／/:：]\\s+|\\s*[～〜]"
            options:0 error:nil];
    });
    NSTextCheckingResult *hit = [separator firstMatchInString:name options:0 range:NSMakeRange(0, name.length)];
    NSString *body = hit ? [name substringToIndex:hit.range.location] : name;
    return body.length ? body : name;
}

// A name written only in katakana (Hangul) needs Japanese (Korean) evidence from the song or any of its artists.
static BOOL JPTApplePhoneticOK(NSString *name, JPTAppleSong *song, NSDictionary<NSString *, JPTAppleArtist *> *artists, JPTLanguagePrefs *prefs) {
    if (JPTHasHan(name) || JPTHasHiragana(name)) return YES;
    if (prefs.transcriptions) return JPTHasCJK(name);
    NSString *songLanguage = JPTAppleLanguage(song.locale);
    if (JPTHasKatakana(name)) return [songLanguage isEqualToString:@"ja"] || JPTAppleSongArtistSings(song, artists, @"ja");
    if (JPTHasHangul(name)) return [songLanguage isEqualToString:@"ko"] || JPTAppleSongArtistSings(song, artists, @"ko");
    return NO;
}

static BOOL JPTAppleDurationMatches(JPTAppleSong *song, JPTTrackInfo *info) {
    return fabs(song.duration - (double)(info.duration / 2)) <= 2000;
}

// Qualified candidates of one storefront for a Spotify track.
static NSArray<JPTAppleSong *> *JPTAppleTitleCandidates(NSArray<JPTAppleSong *> *songs, JPTTrackInfo *info,
                                                        NSDictionary<NSString *, JPTAppleArtist *> *artists, JPTLanguagePrefs *prefs) {
    NSString *base = (info.originalTitle.length ? info.originalTitle : info.name).lowercaseString ?: @"";
    NSMutableArray *out = [NSMutableArray array];
    for (JPTAppleSong *song in songs) {
        NSString *name = song.name;
        if (!JPTAppleDurationMatches(song, info) || !JPTHasCJK(name) || !JPTHasCJK(JPTAppleTitleBody(name))) continue;
        if (base.length && [name.lowercaseString hasPrefix:base]) continue;
        if (JPTApplePhoneticOK(name, song, artists, prefs)) [out addObject:song];
    }
    return out;
}

// Same-UPC album first, then the most common name, then the first.
static JPTAppleSong *JPTApplePick(NSArray<JPTAppleSong *> *candidates, NSString *upc) {
    NSMutableArray *same = [NSMutableArray array];
    if (upc.length) for (JPTAppleSong *song in candidates) for (NSDictionary *album in song.albums)
        if ([album[@"upc"] isEqualToString:upc]) { [same addObject:song]; break; }
    NSArray *pool = same.count ? same : candidates;
    NSCountedSet *counts = [NSCountedSet set];
    for (JPTAppleSong *song in pool) [counts addObject:song.name];
    JPTAppleSong *best = nil;
    for (JPTAppleSong *song in pool) if (!best || [counts countForObject:song.name] > [counts countForObject:best.name]) best = song;
    return best;
}

// Whether any artist of the song sings ja, zh, yue or ko songs (foreign-labelled and untagged tracks).
static BOOL JPTAppleCJKArtist(JPTAppleSong *song, NSDictionary<NSString *, JPTAppleArtist *> *artists) {
    for (NSString *identifier in song.artistIDs) for (NSString *locale in artists[identifier].topLocales) {
        NSString *language = JPTAppleLanguage(locale);
        if ([language isEqualToString:@"ja"] || [language isEqualToString:@"zh"] || [language isEqualToString:@"ko"]) return YES;
    }
    return NO;
}

// Album name for an adopted song: the same-UPC album, else the unique album with the Spotify track count that has
// the song at the Spotify disc and position. It must have CJK text and not start with the Spotify base title.
static NSString *JPTAppleMatchedAlbum(JPTAppleSong *song, JPTTrackInfo *info, NSString *upc, NSUInteger trackCount) {
    NSString *name = nil;
    if (upc.length) for (NSDictionary *album in song.albums) if ([album[@"upc"] isEqualToString:upc]) { name = album[@"name"]; break; }
    if (!name.length && trackCount) {
        NSMutableArray *matches = [NSMutableArray array];
        if (song.disc == (NSInteger)(info.disc / 2) && song.number == (NSInteger)(info.number / 2))
            for (NSDictionary *album in song.albums) if ([album[@"trackCount"] unsignedIntegerValue] == trackCount) [matches addObject:album];
        if (matches.count == 1) name = matches[0][@"name"];
    }
    return name.length ? name : nil;
}
static NSString *JPTAppleAlbumFor(JPTAppleSong *song, JPTTrackInfo *info, NSString *upc, NSUInteger trackCount, NSString *albumBase) {
    NSString *name = JPTAppleMatchedAlbum(song, info, upc, trackCount);
    if (!JPTHasCJK(name)) return nil;
    if (albumBase.length && [name.lowercaseString hasPrefix:albumBase.lowercaseString]) return nil;
    return name;
}

// Title choice over the storefronts in order; songsByStore maps list item -> songs for this ISRC.
// Returns @[song, list item] or nil.
static NSArray *JPTAppleChooseTitle(JPTTrackInfo *info, NSArray<NSString *> *stores, NSDictionary<NSString *, NSArray<JPTAppleSong *> *> *songsByStore,
                                    NSDictionary<NSString *, JPTAppleArtist *> *artists, NSString *upc, JPTLanguagePrefs *prefs) {
    JPTTrackLanguage language = JPTTrackLanguageOf(info.performanceLanguages);
    BOOL foreign = language == JPTTrackLanguageForeign;
    // Untagged tracks (und, zxx or missing) also need a CJK artist, so instrumental and classical recordings stay
    BOOL checkArtist = foreign || language == JPTTrackLanguageNone;
    for (NSString *store in stores) {
        NSArray *candidates = JPTAppleTitleCandidates(songsByStore[store], info, artists, prefs);
        // Foreign-labelled tracks take Han names only; the artist check applies to the song picked
        if (foreign) candidates = [candidates filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(JPTAppleSong *song, NSDictionary *bindings) {
            return JPTHasHan(song.name); }]];
        if (!candidates.count) continue;
        JPTAppleSong *song = JPTApplePick(candidates, upc);
        if (checkArtist && !JPTAppleCJKArtist(song, artists)) continue;
        return @[song, store];
    }
    return nil;
}

#pragma mark - Title notes

// Storefronts for title notes: the enabled language list, then the US storefront, always last.
static NSArray<NSString *> *JPTNoteStores(JPTLanguagePrefs *prefs) { return [prefs.order ?: @[] arrayByAddingObject:@"us"]; }

// A storefront's name fits when its title body is in that item's script: Chinese items need Han without kana,
// Japanese needs kana, Korean needs Hangul, and the US storefront needs no CJK at all (romanizations count).
static BOOL JPTNoteScriptFits(NSString *item, NSString *name) {
    NSString *body = JPTAppleTitleBody(name ?: @"");
    if (JPTIsChineseCode(item)) return JPTHasHan(body) && !JPTHasHiragana(body) && !JPTHasKatakana(body);
    if ([item isEqualToString:@"ja"]) return JPTHasHiragana(body) || JPTHasKatakana(body);
    if ([item isEqualToString:@"ko"]) return JPTHasHangul(body);
    return JPTFoldName(body).length && !JPTHasCJK(body);
}

// A note must add a name: not the Spotify name in other glyphs, nor that name with extra text, nor the same title body.
static BOOL JPTNoteIsNew(NSString *base, NSString *name) {
    NSString *a = JPTFoldName(base), *b = JPTFoldName(name);
    if (!a.length || !b.length || [a hasPrefix:b] || [b hasPrefix:a]) return NO;
    return ![JPTFoldName(JPTAppleTitleBody(base)) isEqualToString:JPTFoldName(JPTAppleTitleBody(name))];
}

// First fitting new name in storefront order. A storefront not answered before any note makes the choice
// incomplete (*complete = NO), so a later storefront never stands in for an earlier one.
static NSString *JPTChooseNote(NSString *base, JPTTrackInfo *info, NSArray<NSString *> *stores,
                               NSDictionary<NSString *, NSArray<JPTAppleSong *> *> *songsByStore, NSString *upc,
                               NSUInteger trackCount, BOOL album, BOOL *complete) {
    *complete = YES;
    if (album && !upc.length && !trackCount) { *complete = NO; return nil; }
    for (NSString *store in stores) {
        NSArray<JPTAppleSong *> *songs = songsByStore[store];
        if (!songs) { *complete = NO; return nil; }
        NSMutableArray *candidates = [NSMutableArray array];
        for (JPTAppleSong *song in songs) if (JPTAppleDurationMatches(song, info)) [candidates addObject:song];
        if (!candidates.count) continue;
        NSString *name = nil;
        if (!album) name = JPTApplePick(candidates, upc).name;
        else {
            JPTAppleSong *first = JPTApplePick(candidates, upc);
            [candidates removeObject:first]; [candidates insertObject:first atIndex:0];
            for (JPTAppleSong *song in candidates) if ((name = JPTAppleAlbumDisplayName(JPTAppleMatchedAlbum(song, info, upc, trackCount)))) break;
        }
        if (name && JPTNoteScriptFits(store, name) && JPTNoteIsNew(base, name)) return name;
    }
    return nil;
}

#pragma mark - Artists

static BOOL JPTAppleArtistNameValid(JPTAppleArtist *artist, NSString *code, JPTLanguagePrefs *prefs) {
    NSString *name = artist.names[code];
    if (!JPTHasCJK(name) || [JPTFoldName(name) isEqualToString:JPTFoldName(artist.english)]) return NO;
    if (prefs.transcriptions) return YES;
    // A CJK artist: hiragana in the Japanese name, or ja, zh, yue and ko together at least half of the top songs
    BOOL hiragana = JPTHasHiragana(artist.names[@"ja"]);
    if (!hiragana && !JPTAppleSingsIn(artist, @[@"ja", @"zh", @"ko"])) return NO;
    if (!JPTHasHan(name) && !JPTHasHiragana(name)) {
        if (JPTHasKatakana(name) && !hiragana && !JPTAppleSingsIn(artist, @[@"ja"])) return NO;
        if (JPTHasHangul(name) && !JPTAppleSingsIn(artist, @[@"ko"])) return NO;
    }
    return YES;
}

// Spotify artist name -> Apple artists of the evidence songs with the same English name.
static NSArray<NSString *> *JPTApplePairArtist(NSString *spotifyName, NSArray<JPTAppleSong *> *evidence,
                                              NSDictionary<NSString *, JPTAppleArtist *> *artists) {
    NSMutableOrderedSet *candidates = [NSMutableOrderedSet orderedSet];
    for (JPTAppleSong *song in evidence) [candidates addObjectsFromArray:song.artistIDs];
    NSArray *sorted = [candidates.array sortedArrayUsingSelector:@selector(compare:)];
    NSString *folded = JPTFoldName(spotifyName);
    NSMutableArray *matched = [NSMutableArray array];
    for (NSString *identifier in sorted) {
        NSString *english = artists[identifier].english;
        if (english.length && folded.length && [JPTFoldName(english) isEqualToString:folded]) [matched addObject:identifier];
    }
    return matched;
}

// Name for paired Apple artists: by the artist's main language when "follow list order" is off, else list order.
// Returns @[name, alternates in list order] or nil.
static NSArray *JPTAppleChooseArtistName(NSArray<NSString *> *identifiers, NSDictionary<NSString *, JPTAppleArtist *> *artists,
                                        JPTLanguagePrefs *prefs) {
    NSArray *chinese = JPTChineseItems(prefs);
    for (NSString *identifier in identifiers) {
        JPTAppleArtist *artist = artists[identifier];
        if (!artist) continue;
        NSString *main = JPTAppleMainLanguage(artist);
        NSArray *sequence;
        if (prefs.strictOrder || !main) sequence = prefs.order;
        else if ([main isEqualToString:@"ja"]) sequence = [prefs.order containsObject:@"ja"] ? @[@"ja"] : @[];
        else if ([main isEqualToString:@"zh"]) sequence = [prefs.order containsObject:@"ja"] ? [chinese arrayByAddingObject:@"ja"] : chinese;
        else sequence = [prefs.order containsObject:@"ko"] ? @[@"ko"] : @[];
        NSString *name = nil;
        for (NSString *code in sequence) if (JPTAppleArtistNameValid(artist, code, prefs)) { name = artist.names[code]; break; }
        if (!name) continue;
        NSMutableArray *alternates = [NSMutableArray array];
        for (NSString *code in prefs.order) if (JPTAppleArtistNameValid(artist, code, prefs)) [alternates addObject:artist.names[code]];
        return @[name, alternates];
    }
    return nil;
}
