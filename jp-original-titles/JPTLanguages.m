// Language list shared by the Spotify lookups, the Apple lookup and the rewrites (included by JPOriginalTitles.m).
// Each list item is both a Spotify Accept-Language and an Apple storefront. With the default list
// (zh-Hans, then ja) and "follow list order" on, the Spotify lookups are those used before the list existed.

@interface JPTLanguagePrefs : NSObject
@property (nonatomic, copy) NSArray<NSString *> *order;   // enabled items in user order, never empty
@property (nonatomic) BOOL apple, strictOrder, foreignTracks, bracket, transcriptions;
@end
@implementation JPTLanguagePrefs
@end

static NSString *const kJPTLanguageListKey = @"JPOriginalTitlesLanguageList";
static NSString *const kJPTAppleLookupKey = @"JPOriginalTitlesAppleLookup";
static NSString *const kJPTStrictOrderKey = @"JPOriginalTitlesStrictLanguageOrder";
static NSString *const kJPTForeignTracksKey = @"JPOriginalTitlesForeignLabelledTracks";
static NSString *const kJPTBracketNamesKey = @"JPOriginalTitlesBracketArtistNames";
static NSString *const kJPTTranscriptionsKey = @"JPOriginalTitlesAcceptTranscriptions";

// Host test builds keep the pre-list behaviour unless a test opts in, so the existing suites check equivalence.
#if (defined(JPT_TEST) || defined(JPT_MANAGEMENT_TEST)) && !defined(JPT_CURRENT_DEFAULTS)
static const BOOL kJPTDefaultApple = NO, kJPTDefaultStrict = YES;
#else
static const BOOL kJPTDefaultApple = YES, kJPTDefaultStrict = NO;
#endif

static NSArray<NSString *> *JPTLanguageCodes(void) { return @[@"zh-Hans", @"zh-TW", @"zh-HK", @"ja", @"ko"]; }
static NSArray<NSDictionary *> *JPTDefaultLanguageList(void) {
    return @[@{@"code": @"zh-Hans", @"enabled": @YES}, @{@"code": @"zh-TW", @"enabled": @NO},
             @{@"code": @"zh-HK", @"enabled": @NO}, @{@"code": @"ja", @"enabled": @YES}, @{@"code": @"ko", @"enabled": @NO}];
}
static BOOL JPTIsChineseCode(NSString *code) { return [code hasPrefix:@"zh"]; }

// A stored list is used only when it names every item once and enables at least one.
static NSArray<NSDictionary *> *JPTValidLanguageList(id stored) {
    if (![stored isKindOfClass:NSArray.class] || [stored count] != JPTLanguageCodes().count) return JPTDefaultLanguageList();
    NSMutableSet *seen = [NSMutableSet set]; BOOL any = NO;
    for (id item in stored) {
        if (![item isKindOfClass:NSDictionary.class]) return JPTDefaultLanguageList();
        NSString *code = item[@"code"]; id enabled = item[@"enabled"];
        if (![code isKindOfClass:NSString.class] || ![JPTLanguageCodes() containsObject:code] || [seen containsObject:code]
            || ![enabled isKindOfClass:NSNumber.class]) return JPTDefaultLanguageList();
        [seen addObject:code]; any |= [enabled boolValue];
    }
    return any ? stored : JPTDefaultLanguageList();
}

static JPTLanguagePrefs *JPTPrefsFromDefaults(NSUserDefaults *defaults) {
    JPTLanguagePrefs *prefs = [JPTLanguagePrefs new];
    NSMutableArray *order = [NSMutableArray array];
    for (NSDictionary *item in JPTValidLanguageList([defaults objectForKey:kJPTLanguageListKey]))
        if ([item[@"enabled"] boolValue]) [order addObject:item[@"code"]];
    prefs.order = order;
    prefs.apple = [defaults objectForKey:kJPTAppleLookupKey] ? [defaults boolForKey:kJPTAppleLookupKey] : kJPTDefaultApple;
    prefs.strictOrder = [defaults objectForKey:kJPTStrictOrderKey] ? [defaults boolForKey:kJPTStrictOrderKey] : kJPTDefaultStrict;
    prefs.foreignTracks = [defaults objectForKey:kJPTForeignTracksKey] ? [defaults boolForKey:kJPTForeignTracksKey] : YES;
    prefs.bracket = [defaults boolForKey:kJPTBracketNamesKey];
    prefs.transcriptions = [defaults boolForKey:kJPTTranscriptionsKey];
    return prefs;
}

static JPTLanguagePrefs *gJPTPrefs;
static JPTLanguagePrefs *JPTPrefs(void) {
    @synchronized (JPTLanguagePrefs.class) {
        if (!gJPTPrefs) gJPTPrefs = JPTPrefsFromDefaults(NSUserDefaults.standardUserDefaults);
        return gJPTPrefs;
    }
}
static void JPTSetPrefs(JPTLanguagePrefs *prefs) { @synchronized (JPTLanguagePrefs.class) { gJPTPrefs = prefs; } }

#pragma mark - Scripts

static BOOL JPTHasHan(NSString *s) {
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if ((c >= 0x3400 && c <= 0x4DBF) || (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0xF900 && c <= 0xFAFF)) return YES;
    }
    return NO;
}
static BOOL JPTHasHiragana(NSString *s) {
    for (NSUInteger i = 0; i < s.length; i++) { unichar c = [s characterAtIndex:i]; if (JPTIsHiraganaLetter(c)) return YES; }
    return NO;
}
static BOOL JPTHasKatakana(NSString *s) {
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (JPTIsKatakanaLetter(c)) return YES;
    }
    return NO;
}
static BOOL JPTHasHangul(NSString *s) {
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if ((c >= 0x1100 && c <= 0x11FF) || (c >= 0x3130 && c <= 0x318F) || (c >= 0xAC00 && c <= 0xD7AF)) return YES;
    }
    return NO;
}

// Keeps letters and digits only, without case, width, diacritics or Traditional/Simplified Han differences.
static NSString *JPTFoldName(NSString *s) {
    if (!s.length) return @"";
    NSString *t = [s stringByApplyingTransform:@"Hant-Hans" reverse:NO] ?: s;
    t = [t decomposedStringWithCompatibilityMapping].lowercaseString;
    NSMutableString *out = [NSMutableString stringWithCapacity:t.length];
    NSCharacterSet *keep = NSCharacterSet.alphanumericCharacterSet, *marks = NSCharacterSet.nonBaseCharacterSet;
    for (NSUInteger i = 0; i < t.length; i++) {
        unichar c = [t characterAtIndex:i];
        if ([keep characterIsMember:c] && ![marks characterIsMember:c]) [out appendFormat:@"%C", c];
    }
    return out;
}

#pragma mark - Track language (Spotify field 22)

typedef NS_ENUM(NSInteger, JPTTrackLanguage) { JPTTrackLanguageNone, JPTTrackLanguageJa, JPTTrackLanguageZh, JPTTrackLanguageKo, JPTTrackLanguageForeign };

static JPTTrackLanguage JPTTrackLanguageOf(NSArray<NSString *> *languages) {
    NSSet *set = [NSSet setWithArray:languages ?: @[]];
    if ([set containsObject:@"ja"]) return JPTTrackLanguageJa;
    for (NSString *code in @[@"zh", @"cmn", @"yue", @"zho"]) if ([set containsObject:code]) return JPTTrackLanguageZh;
    if ([set containsObject:@"ko"]) return JPTTrackLanguageKo;
    if (!set.count || [set containsObject:@"und"] || [set containsObject:@"zxx"]) return JPTTrackLanguageNone;
    return JPTTrackLanguageForeign;
}
static BOOL JPTIsTagged(JPTTrackLanguage lang) {
    return lang == JPTTrackLanguageJa || lang == JPTTrackLanguageZh || lang == JPTTrackLanguageKo;
}

static NSArray<NSString *> *JPTChineseItems(JPTLanguagePrefs *prefs) {
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *code in prefs.order) if (JPTIsChineseCode(code)) [items addObject:code];
    return items;
}

// Spotify title query: the item for the song's language when "follow list order" is off and that item is enabled,
// else the first list item. One query per track; no other language is tried.
static NSString *JPTTitleLanguage(NSArray<NSString *> *languages, JPTLanguagePrefs *prefs) {
    if (!prefs.strictOrder) {
        JPTTrackLanguage lang = JPTTrackLanguageOf(languages);
        if (lang == JPTTrackLanguageJa && [prefs.order containsObject:@"ja"]) return @"ja";
        if (lang == JPTTrackLanguageZh && JPTChineseItems(prefs).count) return JPTChineseItems(prefs).firstObject;
        if (lang == JPTTrackLanguageKo && [prefs.order containsObject:@"ko"]) return @"ko";
    }
    return prefs.order.firstObject;
}

// Spotify artist lookups: the song's language items first, then the rest of the list.
static NSArray<NSString *> *JPTArtistLanguageOrder(JPTTrackLanguage lang, JPTLanguagePrefs *prefs) {
    if (prefs.strictOrder || !JPTIsTagged(lang)) return prefs.order;
    NSMutableArray *head = [NSMutableArray array], *rest = [NSMutableArray array];
    for (NSString *code in prefs.order) {
        BOOL first = (lang == JPTTrackLanguageJa && [code isEqualToString:@"ja"]) || (lang == JPTTrackLanguageZh && JPTIsChineseCode(code))
            || (lang == JPTTrackLanguageKo && [code isEqualToString:@"ko"]);
        [first ? head : rest addObject:code];
    }
    [head addObjectsFromArray:rest];
    return head;
}

// Any Chinese item stands for every Chinese item (a Chinese client covers all of them).
static BOOL JPTLanguagesCompatible(NSString *a, NSString *b) {
    return [a isEqualToString:b] || (JPTIsChineseCode(a) && JPTIsChineseCode(b));
}
// The list item an Accept-Language header stands for, or nil.
static NSString *JPTClientItem(NSString *acceptLanguage) {
    NSString *client = [acceptLanguage ?: @"" lowercaseString];
    if ([client hasPrefix:@"zh"]) return @"zh-Hans";
    if ([client hasPrefix:@"ja"]) return @"ja";
    if ([client hasPrefix:@"ko"]) return @"ko";
    return nil;
}

// ja names may be transcriptions of foreign names: ja keeps kanji or hiragana names; ko keeps Hangul-only names for
// Korean songs. Chinese data keeps any CJK name.
static BOOL JPTAcceptsSpotifyName(NSString *name, NSString *code, BOOL korean, JPTLanguagePrefs *prefs) {
    if (!JPTHasCJK(name)) return NO;
    if (JPTIsChineseCode(code) || prefs.transcriptions) return YES;
    if (JPTHasHan(name) || JPTHasHiragana(name)) return YES;
    if ([code isEqualToString:@"ko"]) return !JPTHasKatakana(name) && korean;
    return NO;
}

// Artist URI -> name accepted in a language-tagged song (process memory; tagged songs win, plan section 3).
static NSMutableDictionary<NSString *, NSString *> *gTaggedArtistNames;
static void JPTRecordTaggedArtist(NSString *uri, NSString *name) {
    if (!uri.length || !JPTHasCJK(name)) return;
    @synchronized (JPTLanguagePrefs.class) {
        if (!gTaggedArtistNames) gTaggedArtistNames = [NSMutableDictionary dictionary];
        if (gTaggedArtistNames.count > 20000) [gTaggedArtistNames removeAllObjects];
        if (!gTaggedArtistNames[uri]) gTaggedArtistNames[uri] = name;
    }
}
static NSString *JPTTaggedArtist(NSString *uri) {
    if (JPTPrefs().strictOrder || !uri) return nil;
    @synchronized (JPTLanguagePrefs.class) { return gTaggedArtistNames[uri]; }
}

// Artist names embedded in TRACK_V4 fetched in `language` follow the artist rules of the URI's own first artist
// language: names from another language are dropped (the artist lookup supplies them), names from the same
// language must be acceptable. A dropped name becomes empty and is never written.
static void JPTSanitizeArtists(JPTTrackInfo *info, NSString *language) {
    if (!language.length || ![info isMemberOfClass:JPTTrackInfo.class] || !info.artists.count) return;
    JPTLanguagePrefs *prefs = JPTPrefs();
    JPTTrackLanguage lang = JPTTrackLanguageOf(info.performanceLanguages);
    BOOL compatible = JPTLanguagesCompatible(language, JPTArtistLanguageOrder(lang, prefs).firstObject);
    NSMutableArray *artists = [NSMutableArray array]; BOOL changed = NO;
    for (NSArray<NSString *> *artist in info.artists) {
        BOOL keep = !JPTHasCJK(artist[0]) || (compatible && JPTAcceptsSpotifyName(artist[0], language, lang == JPTTrackLanguageKo, prefs));
        if (keep && JPTHasCJK(artist[0]) && JPTIsTagged(lang) && !prefs.strictOrder) JPTRecordTaggedArtist(artist[1], artist[0]);
        [artists addObject:keep ? artist : @[@"", artist[1]]]; changed |= !keep;
    }
    if (changed) info.artists = artists;
}

#pragma mark - Apple results applied by the rewrites

// Track URI -> @[Apple full title, Apple album name or empty]; album URI -> Apple album name (process memory).
static NSMutableDictionary<NSString *, NSArray<NSString *> *> *gAppleTitles;
static NSMutableDictionary<NSString *, NSString *> *gAppleAlbums;

// Apple appends " - Single" or " - EP" to album names; the delivered name drops that suffix.
static NSString *JPTAppleAlbumDisplayName(NSString *name) {
    for (NSString *suffix in @[@" - Single", @" - EP"])
        if (name.length > suffix.length && [name hasSuffix:suffix]) return [name substringToIndex:name.length - suffix.length];
    return name;
}
static void JPTRecordAppleTitle(NSString *uri, NSString *name, NSString *albumURI, NSString *albumName) {
    if (!uri.length || !name.length) return;
    albumName = JPTAppleAlbumDisplayName(albumName);
    @synchronized (JPTLanguagePrefs.class) {
        if (!gAppleTitles) { gAppleTitles = [NSMutableDictionary dictionary]; gAppleAlbums = [NSMutableDictionary dictionary]; }
        gAppleTitles[uri] = @[name, albumName ?: @""];
        if (albumURI.length && albumName.length) gAppleAlbums[albumURI] = albumName;
    }
}
static NSArray<NSString *> *JPTAppleTitle(NSString *uri) {
    if (!JPTPrefs().apple || !uri) return nil;
    @synchronized (JPTLanguagePrefs.class) { return gAppleTitles[uri]; }
}
static NSString *JPTAppleAlbumName(NSString *albumURI) {
    if (!JPTPrefs().apple || !albumURI) return nil;
    @synchronized (JPTLanguagePrefs.class) { return gAppleAlbums[albumURI]; }
}

static JPTTrackInfo *JPTCopyInfo(JPTTrackInfo *info) {
    JPTTrackInfo *copy = [JPTTrackInfo new];
    copy.name = info.name; copy.originalTitle = info.originalTitle; copy.versionTitle = info.versionTitle;
    copy.albumName = info.albumName; copy.albumURI = info.albumURI; copy.canonicalURI = info.canonicalURI;
    copy.performanceLanguages = info.performanceLanguages; copy.isrc = info.isrc; copy.duration = info.duration;
    copy.number = info.number; copy.disc = info.disc; copy.artists = [info.artists mutableCopy] ?: [NSMutableArray array];
    copy.appleAlbum = info.appleAlbum;
    return copy;
}

// Step d: Apple supplies only the full title and the album name, never URIs, base/version titles or artists.
static JPTTrackInfo *JPTAppleOverlay(NSString *uri, JPTTrackInfo *info) {
    NSArray<NSString *> *apple = info && !JPTHasCJK(info.name) ? JPTAppleTitle(uri) : nil;
    if (!apple) return info;
    JPTTrackInfo *copy = JPTCopyInfo(info);
    copy.name = apple[0];
    if (!JPTHasCJK(info.albumName) && apple[1].length) { copy.albumName = apple[1]; copy.appleAlbum = YES; }
    return copy;
}

#pragma mark - Displayed artist names

// Artist URI -> valid CJK names in list order (process memory), and URI -> the Latin name Spotify showed.
static NSMutableDictionary<NSString *, NSArray<NSString *> *> *gArtistAlternates;
static NSMutableDictionary<NSString *, NSString *> *gArtistLatin;

static void JPTRecordArtistAlternates(NSString *uri, NSArray<NSString *> *names) {
    if (!uri || !names.count) return;
    @synchronized (JPTLanguagePrefs.class) {
        if (!gArtistAlternates) gArtistAlternates = [NSMutableDictionary dictionary];
        if (gArtistAlternates.count > 20000) [gArtistAlternates removeAllObjects];
        gArtistAlternates[uri] = [names copy];
    }
}
static void JPTRecordLatinArtist(NSString *uri, NSString *name) {
    if (![uri hasPrefix:@"spotify:artist:"] || !name.length || JPTHasCJK(name)) return;
    @synchronized (JPTLanguagePrefs.class) {
        if (!gArtistLatin) gArtistLatin = [NSMutableDictionary dictionary];
        if (gArtistLatin.count > 20000) [gArtistLatin removeAllObjects];
        gArtistLatin[uri] = name;
    }
}

// Prefer another CJK name, then Spotify's Latin name when the main name has no Han.
// A matching suffix can also be native or cached. Never reformat it or append it twice.
static NSString *JPTBracketArtistName(NSString *uri, NSString *name, NSString *latin) {
    if (!JPTPrefs().bracket || !JPTHasCJK(name)) return name;
    NSArray<NSString *> *alternates; NSString *known;
    @synchronized (JPTLanguagePrefs.class) { alternates = gArtistAlternates[uri] ?: @[]; known = gArtistLatin[uri]; }
    if (!latin.length || JPTHasCJK(latin)) latin = known;
    NSString *base = name;
    for (NSString *suffix in [alternates arrayByAddingObject:latin ?: @""]) {
        if (!suffix.length) continue;
        NSString *tail = [NSString stringWithFormat:@" (%@)", suffix];
        if ([name hasSuffix:tail] && name.length > tail.length) {
            NSString *prefix = [name substringToIndex:name.length - tail.length];
            if ([alternates containsObject:prefix] && ![alternates containsObject:name]) base = prefix;
            else return name;
            break;
        }
        if ([name hasSuffix:[NSString stringWithFormat:@"（%@）", suffix]]) return name;
    }
    NSString *note = nil, *folded = JPTFoldName(base);
    for (NSString *alternate in alternates) if (![JPTFoldName(alternate) isEqualToString:folded]) { note = alternate; break; }
    if (!note && !JPTHasHan(base) && latin.length && ![JPTFoldName(latin) isEqualToString:folded]) note = latin;
    return note ? [NSString stringWithFormat:@"%@ (%@)", base, note] : name;
}

// Name shown for an artist URI from the stored table: tagged-song names win, then the bracket rule.
static NSString *JPTArtistDisplayName(NSString *uri, NSString *stored, NSString *latin) {
    NSString *name = JPTTaggedArtist(uri) ?: stored;
    return name ? JPTBracketArtistName(uri, name, latin) : nil;
}

// Final artist names of a track about to be delivered; `own` holds the names Spotify sent.
static JPTTrackInfo *JPTDisplayArtists(JPTTrackInfo *info, JPTTrackInfo *own) {
    if (!info) return nil;
    JPTLanguagePrefs *prefs = JPTPrefs();
    if (!prefs.bracket && prefs.strictOrder) return info;
    BOOL untagged = !JPTIsTagged(JPTTrackLanguageOf(info.performanceLanguages));
    NSMutableArray *artists = [NSMutableArray array]; BOOL changed = NO;
    for (NSArray<NSString *> *artist in info.artists) {
        NSString *latin = nil, *name = artist[0];
        for (NSArray<NSString *> *mine in own.artists) if ([mine[1] isEqualToString:artist[1]] && !JPTHasCJK(mine[0])) latin = mine[0];
        NSString *tagged = untagged ? JPTTaggedArtist(artist[1]) : nil;
        if (tagged) name = tagged;
        name = JPTBracketArtistName(artist[1], name, latin) ?: @"";
        changed |= ![name isEqualToString:artist[0]];
        [artists addObject:@[name, artist[1]]];
    }
    if (!changed) return info;
    JPTTrackInfo *copy = JPTCopyInfo(info);
    copy.artists = artists;
    return copy;
}

#pragma mark - Settings

static NSString *JPTLanguageTitle(NSString *code) {
    return @{@"zh-Hans": @"简体中文", @"zh-TW": @"繁體中文（台灣）", @"zh-HK": @"繁體中文（香港）", @"ja": @"日本語", @"ko": @"한국어"}[code] ?: code;
}

// Saves one setting and applies it to new lookups at once.
static void JPTSaveLanguageSetting(NSUserDefaults *defaults, NSString *key, id value) {
    [defaults setObject:value forKey:key];
    [defaults synchronize];
    JPTSetPrefs(JPTPrefsFromDefaults(defaults));
}

// Spotify keeps names it already received, so every change preselects the metadata reset; the language settings
// also preselect the plugin cache, because stored artist names only ever change from Latin to CJK.
static BOOL JPTSettingPreselectsPluginReset(NSString *key) { return ![key isEqualToString:kJPTAppleLookupKey]; }

static NSString *JPTLanguageSummary(JPTLanguagePrefs *prefs) {
    NSMutableArray *titles = [NSMutableArray array];
    for (NSString *code in prefs.order) [titles addObject:JPTLanguageTitle(code)];
    return [titles componentsJoinedByString:@" → "];
}
