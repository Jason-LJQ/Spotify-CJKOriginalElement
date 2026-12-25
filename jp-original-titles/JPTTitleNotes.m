// Title notes display (v8.1): a track or album name that still equals the Spotify name a note was chosen for is
// delivered as Name｜Note. Display only, after capture: stored names, links and playback stay untouched.

static NSString *JPTNotedName(NSString *uri, NSString *name) {
    if (!name.length) return nil;
    NSArray<NSString *> *record = JPTTitleNoteRecord(uri);
    if (![record[0] isEqualToString:name] || !record[1].length) return nil;
    return [NSString stringWithFormat:@"%@\uFF5C%@", name, record[1]];
}

// TRACK_V4 (title 2, album 3 {1 gid, 2 name}), IdentityTrait (name 2, track parent 4 {1 name, 2 URI}) and ALBUM_V4 (name 2).
static NSData *JPTNoteValue(uint64_t kind, NSString *uri, const uint8_t *p, size_t len) {
    NSMutableData *out = [NSMutableData dataWithCapacity:len + 64];
    JPTReader r = JPTReaderMake(p, len); JPTField f; BOOL ok, changed = NO;
    BOOL track = [uri hasPrefix:@"spotify:track:"];
    while (JPTNext(&r, &f, &ok)) {
        NSData *replacement = nil;
        if (f.wire == 2 && f.field == 2) {
            NSString *noted = JPTNotedName(uri, JPTString(&f));
            if (noted) { JPTWriteString(out, 2, noted); changed = YES; continue; }
        } else if (f.wire == 2 && f.field == 3 && kind == kKindTrackV4) {
            NSString *name = nil, *album = nil;
            if (JPTParseEntity(f.data, f.len, &name, &album, @"spotify:album:")) {
                NSString *noted = JPTNotedName(album, name);
                if (noted) replacement = JPTReplaceString(f.data, f.len, 2, noted, NULL);
            }
        } else if (f.wire == 2 && f.field == 4 && kind == kKindIdentityTrait && track) {
            NSString *noted = JPTNotedName(JPTSubString(&f, 2), JPTSubString(&f, 1));
            if (noted) replacement = JPTReplaceString(f.data, f.len, 1, noted, NULL);
        }
        if (replacement) { JPTWriteData(out, f.field, replacement); changed = YES; }
        else JPTWriteRaw(out, &f);
    }
    return ok && changed ? out : nil;
}

// nil when nothing changes or parsing fails.
static NSData *JPTPresentResponseNotes(NSData *body) {
    NSMutableData *out = [NSMutableData dataWithCapacity:body.length + 256];
    JPTReader r = JPTReaderMake(body.bytes, body.length); JPTField f; BOOL ok, changed = NO;
    while (JPTNext(&r, &f, &ok)) {
        uint64_t kind = (f.field == 2 && f.wire == 2) ? JPTArrayKind(&f) : 0;
        if (kind != kKindTrackV4 && kind != kKindIdentityTrait && kind != kKindAlbumV4) { JPTWriteRaw(out, &f); continue; }
        NSMutableData *array = [NSMutableData dataWithCapacity:f.len + 256];
        JPTReader ar = JPTReaderMake(f.data, f.len); JPTField af; BOOL aok;
        while (JPTNext(&ar, &af, &aok)) {
            NSString *uri = nil; uint64_t status = 0; JPTField value = {0};
            NSData *entry = nil;
            if (af.field == 3 && af.wire == 2 && JPTParseEntry(&af, &uri, &status, &value) && status == 200) {
                NSData *noted = JPTNoteValue(kind, uri, value.data, value.len);
                entry = noted ? JPTRewriteEntry(&af, noted) : nil;
            }
            if (entry) { JPTWriteData(array, 3, entry); changed = YES; }
            else JPTWriteRaw(array, &af);
        }
        if (!aok) return nil;
        JPTWriteData(out, 2, array);
    }
    return ok && changed ? out : nil;
}

// Search entities {1 URI, 2 name}; a track's album reference is 5 {3 {1 URI, 2 name}}.
static NSData *JPTNoteSearchEntity(NSString *uri, const uint8_t *p, size_t len) {
    if (![uri hasPrefix:@"spotify:track:"] && ![uri hasPrefix:@"spotify:album:"]) return nil;
    NSMutableData *out = [NSMutableData dataWithCapacity:len + 64];
    JPTReader r = JPTReaderMake(p, len); JPTField f; BOOL ok, changed = NO;
    while (JPTNext(&r, &f, &ok)) {
        if (f.wire == 2 && f.field == 2) {
            NSString *noted = JPTNotedName(uri, JPTString(&f));
            if (noted) { JPTWriteString(out, 2, noted); changed = YES; continue; }
        } else if (f.wire == 2 && f.field == 5 && [uri hasPrefix:@"spotify:track:"]) {
            NSMutableData *track = [NSMutableData dataWithCapacity:f.len + 64];
            JPTReader tr = JPTReaderMake(f.data, f.len); JPTField tf; BOOL tok, renamed = NO;
            while (JPTNext(&tr, &tf, &tok)) {
                NSString *noted = tf.wire == 2 && tf.field == 3 ? JPTNotedName(JPTSubString(&tf, 1), JPTSubString(&tf, 2)) : nil;
                NSData *album = noted ? JPTReplaceString(tf.data, tf.len, 2, noted, NULL) : nil;
                if (album) { JPTWriteData(track, 3, album); renamed = YES; }
                else JPTWriteRaw(track, &tf);
            }
            if (!tok) return nil;
            if (renamed) { JPTWriteData(out, 5, track); changed = YES; continue; }
        }
        JPTWriteRaw(out, &f);
    }
    return ok && changed ? out : nil;
}

static NSData *JPTPresentSearchNotes(NSData *body) {
    if (!JPTIsMessage(body.bytes, body.length)) return nil;
    return JPTWalkSearch(body.bytes, body.length, 0, ^NSData *(NSString *uri, const uint8_t *p, size_t len) {
        return JPTNoteSearchEntity(uri, p, len);
    });
}

// Notes need Apple Music lookup, which chose them.
static NSData *JPTPresentNotes(NSData *body, BOOL search) {
    if (!JPTTitleNotesEnabled() || !JPTPrefs().apple || !body.length) return body;
    return (search ? JPTPresentSearchNotes(body) : JPTPresentResponseNotes(body)) ?: body;
}
