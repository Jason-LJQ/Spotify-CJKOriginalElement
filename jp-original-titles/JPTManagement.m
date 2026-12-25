// Included by JPOriginalTitles.m so maintenance can reuse the existing cache and hooks.
#ifndef JPT_MANAGEMENT_TEST
#import <UIKit/UIKit.h>
#endif
#import <stdatomic.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <limits.h>
#include "JPTStorage.m"

static NSString *const kJPTLoggingKey = @"JPOriginalTitlesLoggingEnabled";
static NSString *const kJPTResetRequestKey = @"JPOriginalTitlesResetRequest";
static NSString *const kJPTLastResetKey = @"JPOriginalTitlesLastReset";
static NSString *const kJPTMetadataPromptKey = @"JPOriginalTitlesMetadataPromptOffered";
static NSString *const kJPTBuild = @"v8.1.0";
static NSString *const kJPTBuildID = @"20261225-v810-exp";
// Each of the two log files keeps up to 5 MB, so the diagnostics stay within 10 MB.
static const NSUInteger kJPTLogLimit = 5 * 1024 * 1024;
static atomic_bool gJPTLogging;
static atomic_bool gJPTStrict;
static NSString *const kJPTStrictKey = @"JPOriginalTitlesStrictMode";
static BOOL JPTStrictMode(void) { return atomic_load(&gJPTStrict); }
static void JPTLoadStrictMode(NSUserDefaults *defaults) { atomic_store(&gJPTStrict, [defaults boolForKey:kJPTStrictKey]); }
static void JPTSetStrictMode(NSUserDefaults *defaults, BOOL enabled) {
    [defaults setBool:enabled forKey:kJPTStrictKey]; [defaults synchronize]; atomic_store(&gJPTStrict, enabled);
}
static NSString *JPTStrictSummary(void) { return [NSString stringWithFormat:@"Strict mode: %@", JPTStrictMode() ? @"on" : @"off"]; }
static atomic_bool gJPTCombineTitles;
static NSString *const kJPTCombineTitlesKey = @"JPOriginalTitlesCombineTitles";
static BOOL JPTCombineTitles(void) { return atomic_load(&gJPTCombineTitles); }
// Combined titles default on, matching the desktop extension.
static void JPTLoadCombineTitles(NSUserDefaults *defaults) {
    atomic_store(&gJPTCombineTitles, [defaults objectForKey:kJPTCombineTitlesKey] ? [defaults boolForKey:kJPTCombineTitlesKey] : YES);
}
static void JPTSetCombineTitles(NSUserDefaults *defaults, BOOL enabled) {
    [defaults setBool:enabled forKey:kJPTCombineTitlesKey]; [defaults synchronize]; atomic_store(&gJPTCombineTitles, enabled);
}
static atomic_bool gJPTCombineCreditArtists;
static NSString *const kJPTCombineCreditArtistsKey = @"JPOriginalTitlesCombineCreditArtists";
static BOOL JPTCombineCreditArtists(void) { return atomic_load(&gJPTCombineCreditArtists); }
// Credits artist names also default to new｜old.
static void JPTLoadCombineCreditArtists(NSUserDefaults *defaults) {
    atomic_store(&gJPTCombineCreditArtists, [defaults objectForKey:kJPTCombineCreditArtistsKey] ? [defaults boolForKey:kJPTCombineCreditArtistsKey] : YES);
}
static void JPTSetCombineCreditArtists(NSUserDefaults *defaults, BOOL enabled) {
    [defaults setBool:enabled forKey:kJPTCombineCreditArtistsKey]; [defaults synchronize]; atomic_store(&gJPTCombineCreditArtists, enabled);
}
static atomic_bool gJPTTitleNotes;
static NSString *const kJPTTitleNotesKey = @"JPOriginalTitlesTitleNotes";
static BOOL JPTTitleNotesEnabled(void) { return atomic_load(&gJPTTitleNotes); }
// Title notes default on, like combined titles; they need Apple Music lookup.
static void JPTLoadTitleNotes(NSUserDefaults *defaults) {
    atomic_store(&gJPTTitleNotes, [defaults objectForKey:kJPTTitleNotesKey] ? [defaults boolForKey:kJPTTitleNotesKey] : YES);
}
static void JPTSetTitleNotes(NSUserDefaults *defaults, BOOL enabled) {
    [defaults setBool:enabled forKey:kJPTTitleNotesKey]; [defaults synchronize]; atomic_store(&gJPTTitleNotes, enabled);
}
static BOOL gJPTManagementHookInstalled;

static dispatch_queue_t JPTLogQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("jpt.log", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static NSString *JPTLogPath(void) {
#ifdef JPT_MANAGEMENT_TEST
    return [[[NSProcessInfo processInfo] environment] objectForKey:@"JPT_TEST_LOG_PATH"];
#else
    return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
            stringByAppendingPathComponent:@"JPOriginalTitles.log"];
#endif
}

static NSData *JPTLogTail(NSString *path) {
    NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!file) return nil;
    NSData *data = nil;
    @try {
        unsigned long long size = [file seekToEndOfFile];
        [file seekToFileOffset:size > kJPTLogLimit ? size - kJPTLogLimit : 0];
        data = [file readDataOfLength:kJPTLogLimit];
        if (size > kJPTLogLimit) {
            const uint8_t *bytes = data.bytes;
            NSUInteger start = 0;
            while (start < data.length && bytes[start] != '\n') start++;
            if (start < data.length) start++;
            data = [data subdataWithRange:NSMakeRange(start, data.length - start)];
        }
    } @catch (NSException *exception) {
        data = nil;
    } @finally { [file closeFile]; }
    return data;
}

static void JPTLog(NSString *format, ...) {
    if (!atomic_load(&gJPTLogging)) return;
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (line.length > 16384) line = [[line substringToIndex:16384] stringByAppendingString:@" …"];
    NSData *data = [[NSString stringWithFormat:@"%@ %@\n", [NSDate date], line] dataUsingEncoding:NSUTF8StringEncoding];
    dispatch_async(JPTLogQueue(), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *path = JPTLogPath();
        NSUInteger size = [[fm attributesOfItemAtPath:path error:nil][NSFileSize] unsignedIntegerValue];
        if (size + data.length > kJPTLogLimit) {
            if (size > kJPTLogLimit && ![JPTLogTail(path) writeToFile:path atomically:YES]) return;
            NSString *previous = [path stringByAppendingString:@".1"];
            [fm removeItemAtPath:previous error:nil];
            if (![fm moveItemAtPath:path toPath:previous error:nil]) return;
        }
        NSFileHandle *file = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!file) { [data writeToFile:path atomically:YES]; return; }
        @try {
            [file seekToEndOfFile];
            [file writeData:data];
        } @catch (NSException *exception) {
            // A diagnostic write must never interrupt the host app.
        } @finally { [file closeFile]; }
    });
}

static NSString *JPTSelectionName(NSDictionary *reset) {
    NSMutableArray *names = [NSMutableArray array];
    if ([reset[@"plugin"] boolValue]) [names addObject:@"Plugin cache"];
    if ([reset[@"metadata"] boolValue]) [names addObject:@"Spotify metadata and library index"];
    if ([reset[@"playback"] boolValue]) [names addObject:@"Playback resume state"];
    if (!names.count && [reset[@"scope"] isKindOfClass:NSString.class]) {
        NSString *scope = reset[@"scope"];
        [names addObject:[scope isEqual:@"metadata"] ? @"Spotify metadata and library index"
            : [scope isEqual:@"playback"] ? @"Playback resume state" : @"Plugin cache"];
    }
    return [names componentsJoinedByString:@" + "];
}

static NSString *JPTLocalResetDate(id value) {
    NSDate *date = [value isKindOfClass:NSDate.class] ? value : nil;
    if (!date && [value isKindOfClass:NSString.class]) {
        NSDateFormatter *legacy = [NSDateFormatter new];
        legacy.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        legacy.dateFormat = @"yyyy-MM-dd HH:mm:ss Z";
        date = [legacy dateFromString:value];
    }
    if (!date) return @"Unknown time";
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateStyle = NSDateFormatterMediumStyle; formatter.timeStyle = NSDateFormatterMediumStyle;
    formatter.timeZone = NSTimeZone.defaultTimeZone;
    return [formatter stringFromDate:date];
}

static NSString *JPTResetSummary(void) {
    NSDictionary *last = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kJPTLastResetKey];
    if (!last) return @"No reset recorded";
    NSString *state = [last[@"success"] boolValue] ? @"Succeeded" : @"Failed";
    return [NSString stringWithFormat:@"%@ · %@ · %@ (%@ databases, %@ playback states removed)", JPTLocalResetDate(last[@"date"]),
        JPTSelectionName(last), state, last[@"removed"] ?: @0, last[@"playbackRemoved"] ?: @0];
}

#ifndef JPT_MANAGEMENT_TEST
static BOOL JPTDelegateHooked(NSString *name) {
    Class cls = NSClassFromString(name);
    return cls && [gDelegateClasses containsObject:cls];
}

static NSString *JPTUsersPath(void);
static BOOL JPTDatabaseIsOpen(void);

static NSString *JPTDiagnosticSummary(void) {
    NSMutableArray *lines = [NSMutableArray arrayWithObjects:@"CJK Original Element (JPOriginalTitles)", kJPTBuild,
        [@"Build: " stringByAppendingString:kJPTBuildID],
        [NSString stringWithFormat:@"Spotify %@ (%@)", [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?",
         [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?"],
        [NSString stringWithFormat:@"iOS %@", [UIDevice currentDevice].systemVersion],
        [NSString stringWithFormat:@"Settings hook: %@", gJPTManagementHookInstalled ? @"installed" : @"unavailable"], nil];
    for (NSString *name in @[@"SPTCoreURLSessionDataDelegate", @"Connectivity_HttpClientKit.HttpClientURLSession"]) {
        BOOL found = JPTDelegateHooked(name);
        [lines addObject:[NSString stringWithFormat:@"Delegate %@: %@", name, found ? @"hooked" : @"unavailable"]];
    }
    [lines addObject:JPTStrictSummary()];
    [lines addObject:[NSString stringWithFormat:@"Combined titles: %@", JPTCombineTitles() ? @"on" : @"off"]];
    [lines addObject:[NSString stringWithFormat:@"Combined Credits artists: %@", JPTCombineCreditArtists() ? @"on" : @"off"]];
    [lines addObject:[NSString stringWithFormat:@"Title notes: %@", JPTTitleNotesEnabled() ? @"on" : @"off"]];
    JPTLanguagePrefs *prefs = JPTPrefs();
    [lines addObject:[NSString stringWithFormat:@"Languages: %@ (%@)", JPTLanguageSummary(prefs), [prefs.order componentsJoinedByString:@","]]];
    [lines addObject:[NSString stringWithFormat:@"Apple Music lookup: %@; follow list order: %@; other-language songs: %@; brackets: %@; transcriptions: %@",
        prefs.apple ? @"on" : @"off", prefs.strictOrder ? @"on" : @"off", prefs.foreignTracks ? @"on" : @"off",
        prefs.bracket ? @"on" : @"off", prefs.transcriptions ? @"on" : @"off"]];
    [lines addObject:[NSString stringWithFormat:@"Logging: %@", atomic_load(&gJPTLogging) ? @"on" : @"off"]];
    [lines addObject:JPTStorageSummary()];
    [lines addObject:[@"Plugin database: " stringByAppendingString:JPTStoragePath()]];
    [lines addObject:[NSString stringWithFormat:@"In-memory original tracks: %lu", (unsigned long)JPTOriginalSnapshot().count]];
    NSString *users = JPTUsersPath();
    [lines addObject:[@"Metadata directory: " stringByAppendingString:users ?: @"unavailable"]];
    [lines addObject:[@"Foundation home: " stringByAppendingString:NSHomeDirectory() ?: @"unavailable"]];
    for (NSString *key in @[@"HOME", @"CFFIXED_USER_HOME", @"LC_HOME_PATH"]) {
        const char *value = getenv(key.UTF8String);
        if (value) [lines addObject:[NSString stringWithFormat:@"Environment %@: %s", key, value]];
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSUInteger count = 0;
    for (NSString *user in [fm contentsOfDirectoryAtPath:users error:nil])
        if ([fm fileExistsAtPath:[[users stringByAppendingPathComponent:user] stringByAppendingPathComponent:@"primary.ldb"]]) count++;
    [lines addObject:[NSString stringWithFormat:@"Current databases: %lu; database open: %@", (unsigned long)count, JPTDatabaseIsOpen() ? @"yes" : @"no"]];
    [lines addObject:JPTResetSummary()];
    NSDictionary *last = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kJPTLastResetKey];
    if (last[@"targets"]) [lines addObject:[NSString stringWithFormat:@"Startup database targets: %@; user directory exists: %@; database open: %@", last[@"targets"], last[@"usersExist"], last[@"databaseOpen"]]];
    if (last[@"errors"]) [lines addObject:[NSString stringWithFormat:@"Reset errors: %@", last[@"errors"]]];
    return [lines componentsJoinedByString:@"\n"];
}
#endif

static NSString *JPTUsersPath(void) {
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [support stringByAppendingPathComponent:@"PersistentCache/Users"];
}

// Inspect only the selected files before deleting them during startup.
static BOOL JPTResetFilesAreOpen(BOOL metadata, BOOL playback) {
    char path[PATH_MAX];
    for (int fd = 0, max = getdtablesize(); fd < max; fd++) {
        if (fcntl(fd, F_GETPATH, path) == 0
            && ((metadata && strstr(path, "/primary.ldb/"))
                || (playback && strstr(path, "/context_player_state_restore")))) return YES;
    }
    return NO;
}

static BOOL JPTDatabaseIsOpen(void) { return JPTResetFilesAreOpen(YES, NO); }

static BOOL JPTPlainDirectory(NSString *path) {
    struct stat info;
    return lstat(path.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode);
}

static void JPTProcessReset(NSString *users, NSUserDefaults *defaults) {
    // Obsolete queued maintenance is never replayed as a new selection.
    [defaults removeObjectForKey:@"JPOriginalTitlesPendingReset"];
    [defaults removeObjectForKey:@"JPOriginalTitlesArtistNames"];
    [defaults removeObjectForKey:@"JPOriginalTitlesCreditsPreviousMetadataV1"];
    [defaults removeObjectForKey:@"JPOriginalTitlesCacheVersion"];
    NSDictionary *request = [defaults dictionaryForKey:kJPTResetRequestKey];
    if (!request) { [defaults synchronize]; return; }
    BOOL metadata = [request[@"metadata"] boolValue], playback = [request[@"playback"] boolValue];
    BOOL plugin = [request[@"plugin"] boolValue];
    NSMutableArray *errors = [NSMutableArray array];
    NSUInteger removed = 0, playbackRemoved = 0;
    BOOL open = JPTResetFilesAreOpen(metadata, playback);
    if (metadata || playback) {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSError *enumerationError = nil;
        NSArray *entries = [fm contentsOfDirectoryAtPath:users error:&enumerationError];
        if (enumerationError && enumerationError.code != NSFileReadNoSuchFileError)
            [errors addObject:[NSString stringWithFormat:@"enumeration error %ld", (long)enumerationError.code]];
        if (open) [errors addObject:@"Selected Spotify cache already open; deletion skipped"];
        for (NSString *user in entries) {
            NSString *dir = [users stringByAppendingPathComponent:user];
            BOOL safeParent = !open && JPTPlainDirectory(users) && JPTPlainDirectory(dir);
            NSString *resume = [dir stringByAppendingPathComponent:@"context_player_state_restore"];
            NSError *error = nil;
            if (playback && [fm fileExistsAtPath:resume]) {
                struct stat info;
                BOOL safe = safeParent && lstat(resume.fileSystemRepresentation, &info) == 0 && S_ISREG(info.st_mode);
                if (safe && [fm removeItemAtPath:resume error:&error]) playbackRemoved++;
                else { [errors addObject:@"Playback state could not be removed"]; continue; }
            }
            NSString *db = [dir stringByAppendingPathComponent:@"primary.ldb"];
            if (metadata && [fm fileExistsAtPath:db]) {
                if (safeParent && JPTPlainDirectory(db) && [fm removeItemAtPath:db error:&error]) removed++;
                else [errors addObject:@"Spotify metadata could not be removed"];
            }
        }
    }
    if (plugin) {
        if (!JPTStorageClear()) [errors addObject:gJPTStorageError ?: @"Plugin cache could not be cleared"];
#ifndef JPT_MANAGEMENT_TEST
        else { @synchronized (JPTStorageLock()) { gJPTPreviousMetadataRecords = nil; } }
#endif
    }
    NSMutableDictionary *result = [request mutableCopy];
    result[@"date"] = [NSDate date]; result[@"success"] = @(errors.count == 0);
    result[@"removed"] = @(removed); result[@"playbackRemoved"] = @(playbackRemoved);
    result[@"errors"] = errors;
    [defaults setObject:result forKey:kJPTLastResetKey];
    [defaults removeObjectForKey:kJPTResetRequestKey];
    [defaults synchronize];
    JPTLog(@"startup reset %@: metadata %lu, playback %lu, errors %lu", JPTSelectionName(request),
        (unsigned long)removed, (unsigned long)playbackRemoved, (unsigned long)errors.count);
}

static BOOL JPTSaveResetRequest(NSUserDefaults *defaults, BOOL plugin, BOOL metadata, BOOL playback) {
    if (!plugin && !metadata && !playback) return NO;
    id previous = [defaults objectForKey:kJPTResetRequestKey];
    [defaults setObject:@{@"plugin": @(plugin), @"metadata": @(metadata), @"playback": @(playback)} forKey:kJPTResetRequestKey];
    if ([defaults synchronize]) return YES;
    if (previous) [defaults setObject:previous forKey:kJPTResetRequestKey];
    else [defaults removeObjectForKey:kJPTResetRequestKey];
    [defaults synchronize]; return NO;
}

static BOOL JPTMetadataPromptRequired(NSUserDefaults *defaults) {
    return ![[defaults objectForKey:kJPTMetadataPromptKey] isEqual:kJPTBuild]
        && ![defaults objectForKey:kJPTResetRequestKey];
}

static BOOL JPTMetadataPromptChoice(NSUserDefaults *defaults, BOOL confirm) {
    id previousVersion = [defaults objectForKey:kJPTMetadataPromptKey];
    id previousRequest = [defaults objectForKey:kJPTResetRequestKey];
    if (confirm) [defaults setObject:@{@"plugin": @YES, @"metadata": @YES, @"playback": @YES} forKey:kJPTResetRequestKey];
    [defaults setObject:kJPTBuild forKey:kJPTMetadataPromptKey];
    if ([defaults synchronize]) return YES;
    if (previousVersion) [defaults setObject:previousVersion forKey:kJPTMetadataPromptKey];
    else [defaults removeObjectForKey:kJPTMetadataPromptKey];
    if (previousRequest) [defaults setObject:previousRequest forKey:kJPTResetRequestKey];
    else [defaults removeObjectForKey:kJPTResetRequestKey];
    [defaults synchronize]; return NO;
}

#ifndef JPT_MANAGEMENT_TEST
static BOOL gJPTMetadataPromptScheduled;
static BOOL gJPTMetadataPromptPresenting;

static UIViewController *JPTActivePresenter(void) {
    UIViewController *host = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive || ![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows)
            if (window.isKeyWindow && !window.hidden) { host = window.rootViewController; break; }
        if (host) break;
    }
    while (host) {
        NSString *name = NSStringFromClass(host.class);
        if ([name containsString:@"Bluetooth"] && ([name containsString:@"Onboarding"]
            || [name containsString:@"Tutorial"] || [name containsString:@"Acquisition"])) return nil;
        if (host.presentedViewController && !host.presentedViewController.isBeingDismissed) host = host.presentedViewController;
        else if ([host isKindOfClass:UINavigationController.class]) host = ((UINavigationController *)host).visibleViewController;
        else if ([host isKindOfClass:UITabBarController.class]) host = ((UITabBarController *)host).selectedViewController;
        else {
            UIViewController *visible = nil;
            for (UIViewController *child in host.childViewControllers.reverseObjectEnumerator) {
                if (child.isViewLoaded && child.view.window && !child.view.hidden && child.view.alpha > 0) {
                    CGRect rect = [child.view convertRect:child.view.bounds toView:nil], screen = child.view.window.bounds;
                    UIView *hit = [child.view.window hitTest:CGPointMake(screen.size.width / 2, screen.size.height / 2) withEvent:nil];
                    if (rect.size.width > 0 && rect.size.height > 0 && rect.origin.x < screen.size.width
                        && rect.origin.y < screen.size.height && rect.origin.x + rect.size.width > 0
                        && rect.origin.y + rect.size.height > 0 && [hit isDescendantOfView:child.view]) { visible = child; break; }
                }
            }
            if (!visible) break;
            host = visible;
        }
    }
    return host.isViewLoaded && host.view.window && host.view.bounds.size.width >= 300
        && host.view.bounds.size.height >= 300 && !host.isBeingDismissed && !host.isBeingPresented ? host : nil;
}

static void JPTScheduleMetadataPrompt(void) {
    if (gJPTMetadataPromptScheduled || gJPTMetadataPromptPresenting || !JPTMetadataPromptRequired(NSUserDefaults.standardUserDefaults)) return;
    gJPTMetadataPromptScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.75 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        gJPTMetadataPromptScheduled = NO;
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        if (!JPTMetadataPromptRequired(defaults) || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
        UIViewController *host = JPTActivePresenter();
        if (!host || [host isKindOfClass:UIAlertController.class]) {
            JPTScheduleMetadataPrompt();
            return;
        }
        JPTLog(@"first-launch prompt presenter %@ bounds %@ window %@", NSStringFromClass(host.class),
               NSStringFromCGRect(host.view.bounds), NSStringFromCGRect(host.view.window.bounds));
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clear All Caches?"
            message:@"Clear cached data and playback state to improve accuracy? Spotify will close. Reopen it to continue."
            preferredStyle:UIAlertControllerStyleAlert];
        __weak UIAlertController *weakAlert = alert;
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
            JPTMetadataPromptChoice(defaults, NO);
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Confirm" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            if (!JPTMetadataPromptChoice(defaults, YES)) {
                UIAlertController *error = [UIAlertController alertControllerWithTitle:@"Reset Not Saved"
                    message:@"Spotify will stay open. You can retry from Settings and privacy → CJK Original Element."
                    preferredStyle:UIAlertControllerStyleAlert];
                [error addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [weakAlert dismissViewControllerAnimated:YES completion:^{ [host presentViewController:error animated:YES completion:nil]; }];
                return;
            }
            JPTLog(@"first-launch metadata reset saved; quitting");
            dispatch_sync(JPTLogQueue(), ^{});
            exit(EXIT_SUCCESS);
        }]];
        gJPTMetadataPromptPresenting = YES;
        void (^verify)(void) = ^{
            gJPTMetadataPromptPresenting = NO;
            if (!(alert.presentingViewController && alert.isViewLoaded && alert.view.window)) JPTScheduleMetadataPrompt();
        };
        [host presentViewController:alert animated:YES completion:verify];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (gJPTMetadataPromptPresenting) verify();
        });
    });
}

static void JPTInstallMetadataPrompt(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ JPTScheduleMetadataPrompt(); });
        }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ JPTScheduleMetadataPrompt(); });
}

static NSString *JPTLanguageDetail(NSString *code) {
    NSString *store = @{@"zh-Hans": @"China mainland", @"zh-TW": @"Taiwan", @"zh-HK": @"Hong Kong", @"ja": @"Japan", @"ko": @"South Korea"}[code];
    return [NSString stringWithFormat:@"Spotify %@ · Apple Music %@", code, store ?: @"?"];
}

static UITableViewCell *JPTCell(NSString *title, NSString *detail) {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = title; cell.detailTextLabel.text = detail;
    cell.textLabel.numberOfLines = 0; cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}
static UITableViewCell *JPTLinkCell(NSString *title, NSString *detail, NSString *identifier) {
    UITableViewCell *cell = JPTCell(title, detail);
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessibilityIdentifier = identifier;
    return cell;
}
static char kJPTSettingKey;
static UITableViewCell *JPTSwitchCell(NSString *title, NSString *detail, BOOL on, BOOL enabled, NSString *identifier,
                                      id target, SEL action, NSString *key) {
    UITableViewCell *cell = JPTCell(title, detail);
    cell.accessibilityIdentifier = identifier;
    UISwitch *toggle = [UISwitch new]; toggle.on = on; toggle.enabled = enabled; toggle.accessibilityIdentifier = identifier;
    if (key) objc_setAssociatedObject(toggle, &kJPTSettingKey, key, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [toggle addTarget:target action:action forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    if (!enabled) { cell.textLabel.textColor = [UIColor tertiaryLabelColor]; cell.detailTextLabel.textColor = [UIColor tertiaryLabelColor]; }
    return cell;
}

// Cache clears suggested by setting changes in this session of the management pages. Nothing is selected
// behind the user's back: the root page shows a banner, and the Clear Caches page shows the suggestions checked.
@interface JPTManagementState : NSObject
@property (nonatomic) BOOL suggestPlugin, suggestMetadata, bannerDismissed;
@end
@implementation JPTManagementState
@end

@interface JPTPage : UITableViewController
@property (nonatomic, strong) JPTManagementState *state;
@end
@implementation JPTPage
- (instancetype)initWithState:(JPTManagementState *)state {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) self.state = state;
    return self;
}
- (void)viewDidLoad { [super viewDidLoad]; self.view.backgroundColor = [UIColor systemGroupedBackgroundColor]; }
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self.tableView reloadData]; }
- (void)message:(NSString *)title body:(NSString *)body {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:body preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
// Spotify keeps names it already received; the language settings also leave stored plugin names behind.
- (void)suggestPlugin:(BOOL)plugin {
    self.state.suggestMetadata = YES;
    if (plugin) self.state.suggestPlugin = YES;
    self.state.bannerDismissed = NO;
}
- (void)nameSettingChanged:(UISwitch *)toggle {
    NSString *key = objc_getAssociatedObject(toggle, &kJPTSettingKey);
    JPTSaveLanguageSetting([NSUserDefaults standardUserDefaults], key, @(toggle.on));
    [self suggestPlugin:JPTSettingPreselectsPluginReset(key)];
    [self.tableView reloadData];
}
@end

// Language list: items in use (drag to reorder, remove) and items not used (tap to add); one item stays in use.
@interface JPTLanguageListController : JPTPage
@property (nonatomic, strong) NSMutableArray<NSString *> *used, *unused;
@end
@implementation JPTLanguageListController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Language Priority";
    self.used = [NSMutableArray array]; self.unused = [NSMutableArray array];
    for (NSDictionary *item in JPTValidLanguageList([NSUserDefaults.standardUserDefaults objectForKey:kJPTLanguageListKey]))
        [[item[@"enabled"] boolValue] ? self.used : self.unused addObject:item[@"code"]];
    self.tableView.editing = YES;
    self.tableView.allowsSelectionDuringEditing = YES;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return section ? self.unused.count : self.used.count; }
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section { return section ? @"Not Used" : @"In Use"; }
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section) return self.unused.count ? @"Tap to add a language." : nil;
    return @"Names come from the first language that has one. Songs tagged with a language use it first, unless Follow List Order is on.";
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)index {
    NSString *code = (index.section ? self.unused : self.used)[index.row];
    UITableViewCell *cell = JPTCell(JPTLanguageTitle(code), JPTLanguageDetail(code));
    if (index.section) cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessibilityIdentifier = [@"jpt.language." stringByAppendingString:code];
    cell.accessibilityValue = index.section ? @"Not used" : [NSString stringWithFormat:@"In use, position %ld", (long)index.row + 1];
    return cell;
}
- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)index {
    if (index.section) return UITableViewCellEditingStyleInsert;
    return self.used.count > 1 ? UITableViewCellEditingStyleDelete : UITableViewCellEditingStyleNone;
}
- (NSString *)tableView:(UITableView *)tableView titleForDeleteConfirmationButtonForRowAtIndexPath:(NSIndexPath *)index { return @"Remove"; }
- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)index { return index.section == 0; }
- (NSIndexPath *)tableView:(UITableView *)tableView targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)from toProposedIndexPath:(NSIndexPath *)to {
    return to.section == 0 ? to : [NSIndexPath indexPathForRow:self.used.count - 1 inSection:0];
}
- (void)save {
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *code in self.used) [items addObject:@{@"code": code, @"enabled": @YES}];
    for (NSString *code in self.unused) [items addObject:@{@"code": code, @"enabled": @NO}];
    JPTSaveLanguageSetting(NSUserDefaults.standardUserDefaults, kJPTLanguageListKey, items);
    [self suggestPlugin:YES];
}
- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    NSString *code = self.used[from.row];
    [self.used removeObjectAtIndex:from.row]; [self.used insertObject:code atIndex:to.row];
    [self save];
    dispatch_async(dispatch_get_main_queue(), ^{ [tableView reloadData]; });
}
- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)index {
    if (style == UITableViewCellEditingStyleDelete && index.section == 0 && self.used.count > 1) {
        [self.unused addObject:self.used[index.row]]; [self.used removeObjectAtIndex:index.row];
    } else if (style == UITableViewCellEditingStyleInsert && index.section == 1) {
        [self.used addObject:self.unused[index.row]]; [self.unused removeObjectAtIndex:index.row];
    } else return;
    [self save];
    [tableView reloadData];
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)index {
    [tableView deselectRowAtIndexPath:index animated:YES];
    if (index.section == 1) [self tableView:tableView commitEditingStyle:UITableViewCellEditingStyleInsert forRowAtIndexPath:index];
}
@end

@interface JPTMatchingRulesController : JPTPage
@end
@implementation JPTMatchingRulesController
- (void)viewDidLoad { [super viewDidLoad]; self.title = @"Matching Rules"; }
- (BOOL)showsForeign { return JPTChineseItems(JPTPrefs()).count > 0; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return self.showsForeign ? 3 : 2; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return 1; }
- (NSInteger)kindOf:(NSInteger)section { return section == 0 ? 0 : self.showsForeign && section == 1 ? 1 : 2; }
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    NSInteger kind = [self kindOf:section];
    if (kind == 0) return @"When off, songs tagged Japanese, Chinese or Korean look up their own language first. When on and Chinese comes first, Japanese artists may show Chinese names.";
    if (kind == 1) return JPTPrefs().apple
        ? @"Only names with Han characters from Chinese storefronts, by artists who also have Chinese, Japanese or Korean songs. Western songs are left as they are."
        : @"Needs Apple Music, which is off.";
    return @"Names written only in katakana or Hangul are then taken without language evidence, so Western artists and songs may show transcriptions such as テイラー・スウィフト.";
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)index {
    JPTLanguagePrefs *prefs = JPTPrefs();
    NSInteger kind = [self kindOf:index.section];
    if (kind == 0) return JPTSwitchCell(@"Follow List Order", @"Use the list order for every song.", prefs.strictOrder, YES,
                                        @"jpt.names.strict", self, @selector(nameSettingChanged:), kJPTStrictOrderKey);
    if (kind == 1) return JPTSwitchCell(@"Songs Tagged in Other Languages", @"Chinese names for songs tagged English or another language.",
                                        prefs.foreignTracks, prefs.apple, @"jpt.names.foreign", self, @selector(nameSettingChanged:), kJPTForeignTracksKey);
    return JPTSwitchCell(@"Accept Transcriptions", @"Accept katakana-only and Hangul-only names.", prefs.transcriptions, YES,
                         @"jpt.names.transcriptions", self, @selector(nameSettingChanged:), kJPTTranscriptionsKey);
}
@end

@interface JPTClearCachesController : JPTPage
@property (nonatomic) BOOL plugin, metadata, playback;
@end
@implementation JPTClearCachesController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Clear Caches";
    self.plugin = self.state.suggestPlugin; self.metadata = self.state.suggestMetadata;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return section ? 1 : 3; }
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section) return @"Spotify closes when you apply. Reopen it to finish clearing. Login, settings and downloaded audio are kept.";
    return self.state.suggestPlugin || self.state.suggestMetadata
        ? @"Checked for your recent setting changes. Metadata must resync online and may drop unsynced offline changes. Playback state has no backup."
        : @"Metadata must resync online and may drop unsynced offline changes. Playback state has no backup.";
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)index {
    if (index.section) {
        BOOL any = self.plugin || self.metadata || self.playback;
        UITableViewCell *cell = JPTCell(@"Apply and Close Spotify", nil);
        cell.textLabel.textColor = any ? [UIColor systemRedColor] : [UIColor tertiaryLabelColor];
        cell.selectionStyle = any ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
        cell.accessibilityIdentifier = @"jpt.apply";
        if (!any) cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
        return cell;
    }
    NSArray *titles = @[@"Plugin Cache", @"Spotify Metadata", @"Playback Resume State"];
    NSArray *details = @[@"Stored artist names, previous names and title notes.", @"Names and library index Spotify has cached.", @"Saved queue and position."];
    BOOL selected = index.row == 0 ? self.plugin : index.row == 1 ? self.metadata : self.playback;
    UITableViewCell *cell = JPTCell(titles[index.row], details[index.row]);
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = selected ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.accessibilityIdentifier = @[@"jpt.reset.plugin", @"jpt.reset.metadata", @"jpt.reset.playback"][index.row];
    cell.accessibilityValue = selected ? @"Selected" : @"Not selected";
    if (selected) cell.accessibilityTraits |= UIAccessibilityTraitSelected;
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)index {
    [tableView deselectRowAtIndexPath:index animated:YES];
    if (index.section) { [self apply]; return; }
    if (index.row == 0) self.plugin = !self.plugin;
    if (index.row == 1) self.metadata = !self.metadata;
    if (index.row == 2) self.playback = !self.playback;
    [tableView reloadData];
}
- (void)apply {
    if (!self.plugin && !self.metadata && !self.playback) return;
    if (!JPTSaveResetRequest([NSUserDefaults standardUserDefaults], self.plugin, self.metadata, self.playback)) {
        [self message:@"Apply Failed" body:@"The request could not be saved. Spotify stays open."]; return;
    }
    JPTLog(@"Apply: selected caches saved; quitting");
    dispatch_sync(JPTLogQueue(), ^{});
    exit(EXIT_SUCCESS);
}
@end

@interface JPTDiagnosticsController : JPTPage
@end
@implementation JPTDiagnosticsController
- (void)viewDidLoad { [super viewDidLoad]; self.title = @"Diagnostics"; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return section == 2 ? 2 : 1; }
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return @"Off by default. Logs may include track names and URIs, never tokens or full responses. Two files of up to 1 MB are kept.";
    if (section == 1) return @"When a name lookup fails or Apple Music takes over 5 seconds, the page fails to load instead of showing names without enhancement.";
    return nil;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)index {
    if (index.section == 0) return JPTSwitchCell(@"Diagnostic Logging", nil, atomic_load(&gJPTLogging), YES, @"jpt.logging", self, @selector(loggingChanged:), nil);
    if (index.section == 1) return JPTSwitchCell(@"Strict Mode", @"Fail pages when a lookup fails.", JPTStrictMode(), YES, @"jpt.strict", self, @selector(strictChanged:), nil);
    UITableViewCell *cell = JPTCell(index.row ? @"Clear Logs" : @"Export Diagnostics", nil);
    cell.textLabel.textColor = [UIColor systemBlueColor];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessibilityIdentifier = index.row ? @"jpt.clearLogs" : @"jpt.export";
    return cell;
}
- (void)loggingChanged:(UISwitch *)toggle {
    [[NSUserDefaults standardUserDefaults] setBool:toggle.on forKey:kJPTLoggingKey];
    [[NSUserDefaults standardUserDefaults] synchronize]; atomic_store(&gJPTLogging, toggle.on);
    if (toggle.on) JPTLog(@"diagnostics enabled\n%@", JPTDiagnosticSummary());
}
- (void)strictChanged:(UISwitch *)toggle { JPTSetStrictMode([NSUserDefaults standardUserDefaults], toggle.on); }
- (void)exportFrom:(UITableViewCell *)cell {
    NSString *summary = JPTDiagnosticSummary();
    dispatch_async(JPTLogQueue(), ^{
        NSString *path = JPTLogPath();
        NSMutableString *text = [[summary stringByAppendingString:@"\n\nLogs may contain listening information.\n"] mutableCopy];
        for (NSString *file in @[[path stringByAppendingString:@".1"], path]) {
            NSData *data = JPTLogTail(file);
            NSString *log = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
            if (log.length) [text appendFormat:@"\n--- %@ ---\n%@", file.lastPathComponent, log];
        }
        if ([text rangeOfString:@"--- JPOriginalTitles.log"].location == NSNotFound) [text appendString:@"\nNo recorded logs. Enable diagnostics and reproduce the issue first.\n"];
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"jpt-diagnostics-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        NSError *error = nil;
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&error];
        NSURL *url = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"JPOriginalTitles-diagnostics.txt"]];
        BOOL ok = !error && [text writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!ok) { [[NSFileManager defaultManager] removeItemAtPath:dir error:nil]; [self message:@"Export Failed" body:@"Unable to write the diagnostic file. Please retry."]; return; }
            UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
            share.popoverPresentationController.sourceView = cell; share.popoverPresentationController.sourceRect = cell.bounds;
            share.completionWithItemsHandler = ^(UIActivityType type, BOOL completed, NSArray *items, NSError *shareError) { [[NSFileManager defaultManager] removeItemAtPath:dir error:nil]; };
            [self presentViewController:share animated:YES completion:nil];
        });
    });
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)index {
    [tableView deselectRowAtIndexPath:index animated:YES];
    if (index.section != 2) return;
    if (index.row == 0) { [self exportFrom:[tableView cellForRowAtIndexPath:index]]; return; }
    dispatch_async(JPTLogQueue(), ^{
        [[NSFileManager defaultManager] removeItemAtPath:JPTLogPath() error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:[JPTLogPath() stringByAppendingString:@".1"] error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{ [self message:@"Logs Cleared" body:@"The logging setting is unchanged."]; });
    });
}
@end

typedef NS_ENUM(NSInteger, JPTRootSection) { JPTRootBanner, JPTRootNames, JPTRootDisplay, JPTRootAdvanced, JPTRootMaintenance, JPTRootAbout };

@interface JPTManagementController : JPTPage
@end
@implementation JPTManagementController
- (instancetype)init { return [super initWithState:[JPTManagementState new]]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"CJK Original Element";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Done" style:UIBarButtonItemStylePlain target:self action:@selector(close)];
}
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
- (BOOL)showsBanner { return (self.state.suggestPlugin || self.state.suggestMetadata) && !self.state.bannerDismissed; }
- (NSArray<NSNumber *> *)sections {
    NSMutableArray *sections = [NSMutableArray array];
    if (self.showsBanner) [sections addObject:@(JPTRootBanner)];
    [sections addObjectsFromArray:@[@(JPTRootNames), @(JPTRootDisplay), @(JPTRootAdvanced), @(JPTRootMaintenance), @(JPTRootAbout)]];
    return sections;
}
- (JPTRootSection)kindOf:(NSInteger)section { return [self.sections[section] integerValue]; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return self.sections.count; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch ([self kindOf:section]) {
        case JPTRootBanner: return 1;
        case JPTRootNames: return 2;
        case JPTRootDisplay: return 4;
        case JPTRootAdvanced: return 1;
        case JPTRootMaintenance: return 1;
        case JPTRootAbout: return 5;
    }
    return 0;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @{@(JPTRootNames): @"Names", @(JPTRootDisplay): @"Display", @(JPTRootAdvanced): @"Advanced",
             @(JPTRootMaintenance): @"Maintenance", @(JPTRootAbout): @"About"}[@([self kindOf:section])];
}
- (UITableViewCell *)bannerCell {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.backgroundColor = [[UIColor systemYellowColor] colorWithAlphaComponent:0.18];
    UILabel *label = [UILabel new];
    label.text = @"Some changes show everywhere only after clearing caches.";
    label.numberOfLines = 0; label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    UIButton *clear = [UIButton buttonWithType:UIButtonTypeSystem], *later = [UIButton buttonWithType:UIButtonTypeSystem];
    [clear setTitle:@"Clear Now…" forState:UIControlStateNormal]; clear.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    [later setTitle:@"Later" forState:UIControlStateNormal];
    clear.accessibilityIdentifier = @"jpt.banner.clear"; later.accessibilityIdentifier = @"jpt.banner.later";
    [clear addTarget:self action:@selector(openClear) forControlEvents:UIControlEventTouchUpInside];
    [later addTarget:self action:@selector(dismissBanner) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[clear, later, [UIView new]]];
    buttons.spacing = 24;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[label, buttons]];
    stack.axis = UILayoutConstraintAxisVertical; stack.spacing = 6;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:stack];
    UILayoutGuide *margins = cell.contentView.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[[stack.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor], [stack.topAnchor constraintEqualToAnchor:margins.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:margins.bottomAnchor]]];
    cell.accessibilityIdentifier = @"jpt.banner";
    return cell;
}
- (void)openClear {
    [self.navigationController pushViewController:[[JPTClearCachesController alloc] initWithState:self.state] animated:YES];
}
- (void)dismissBanner { self.state.bannerDismissed = YES; [self.tableView reloadData]; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)index {
    JPTLanguagePrefs *prefs = JPTPrefs();
    switch ([self kindOf:index.section]) {
        case JPTRootBanner: return [self bannerCell];
        case JPTRootNames:
            if (index.row == 0) return JPTLinkCell(@"Language Priority", JPTLanguageSummary(prefs), @"jpt.languages");
            return JPTSwitchCell(@"Apple Music", @"Fill in names Spotify does not have.", prefs.apple, YES, @"jpt.names.apple",
                                 self, @selector(nameSettingChanged:), kJPTAppleLookupKey);
        case JPTRootDisplay:
            if (index.row == 0) return JPTSwitchCell(@"Show Previous Titles", @"Changed songs show as Original｜Previous.",
                                                     JPTCombineTitles(), YES, @"jpt.combineTitles", self, @selector(combineTitlesChanged:), nil);
            if (index.row == 1) return JPTSwitchCell(@"Show Previous Credits Artists", @"Renamed Credits artists show as Original｜Previous.",
                                                     JPTCombineCreditArtists(), YES, @"jpt.combineCreditArtists", self, @selector(combineCreditArtistsChanged:), nil);
            if (index.row == 2) return JPTSwitchCell(@"Artist Name Notes", @"Add another name in brackets, as in ツユ (TUYU).", prefs.bracket, YES,
                                 @"jpt.names.bracket", self, @selector(nameSettingChanged:), kJPTBracketNamesKey);
            return JPTSwitchCell(@"Title Notes", @"Song and album names Spotify already shows in CJK add an Apple Music name, as in 祝福｜The Blessing.",
                                 JPTTitleNotesEnabled(), prefs.apple, @"jpt.titleNotes", self, @selector(titleNotesChanged:), nil);
        case JPTRootAdvanced: {
            NSMutableArray *on = [NSMutableArray array];
            if (prefs.strictOrder) [on addObject:@"Follow List Order"];
            if (prefs.foreignTracks && prefs.apple && JPTChineseItems(prefs).count) [on addObject:@"Other Languages"];
            if (prefs.transcriptions) [on addObject:@"Transcriptions"];
            return JPTLinkCell(@"Matching Rules", on.count ? [on componentsJoinedByString:@" · "] : @"Defaults", @"jpt.matching");
        }
        case JPTRootMaintenance: return JPTLinkCell(@"Clear Caches", @"Spotify closes when you apply.", @"jpt.clear");
        case JPTRootAbout: break;
    }
    if (index.row == 4) return JPTLinkCell(@"Diagnostics", [NSString stringWithFormat:@"Logging %@ · Strict mode %@",
        atomic_load(&gJPTLogging) ? @"on" : @"off", JPTStrictMode() ? @"on" : @"off"], @"jpt.diagnostics");
    NSString *title = @[@"Version", @"Network Hooks", @"Plugin Cache", @"Last Reset"][index.row], *detail = nil;
    if (index.row == 0) detail = [NSString stringWithFormat:@"%@ · %@ · Spotify %@", kJPTBuild, kJPTBuildID, [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?"];
    if (index.row == 1) detail = [NSString stringWithFormat:@"Core %@ · HttpClient %@", JPTDelegateHooked(@"SPTCoreURLSessionDataDelegate") ? @"installed" : @"unavailable", JPTDelegateHooked(@"Connectivity_HttpClientKit.HttpClientURLSession") ? @"installed" : @"unavailable"];
    if (index.row == 2) detail = JPTStorageSummary();
    if (index.row == 3) detail = JPTResetSummary();
    return JPTCell(title, detail);
}
- (void)combineTitlesChanged:(UISwitch *)toggle {
    JPTSetCombineTitles([NSUserDefaults standardUserDefaults], toggle.on);
    [self suggestPlugin:NO]; [self.tableView reloadData];
}
- (void)titleNotesChanged:(UISwitch *)toggle {
    JPTSetTitleNotes([NSUserDefaults standardUserDefaults], toggle.on);
    [self suggestPlugin:NO]; [self.tableView reloadData];
}
- (void)combineCreditArtistsChanged:(UISwitch *)toggle {
    JPTSetCombineCreditArtists([NSUserDefaults standardUserDefaults], toggle.on);
    [self suggestPlugin:NO]; [self.tableView reloadData];
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)index {
    [tableView deselectRowAtIndexPath:index animated:YES];
    JPTRootSection kind = [self kindOf:index.section];
    UIViewController *next = nil;
    if (kind == JPTRootNames && index.row == 0) next = [[JPTLanguageListController alloc] initWithState:self.state];
    if (kind == JPTRootAdvanced) next = [[JPTMatchingRulesController alloc] initWithState:self.state];
    if (kind == JPTRootMaintenance) next = [[JPTClearCachesController alloc] initWithState:self.state];
    if (kind == JPTRootAbout && index.row == 4) next = [[JPTDiagnosticsController alloc] initWithState:self.state];
    if (next) [self.navigationController pushViewController:next animated:YES];
}
@end

@interface JPTManagementEntry : NSObject
@property (nonatomic, weak) UIViewController *host;
@property (nonatomic, weak) UIBarButtonItem *gear;
@property (nonatomic, weak) UIButton *eeveeRow;
@property (nonatomic, weak) UIButton *titleRow;
- (void)open;
- (void)openEevee;
@end
@implementation JPTManagementEntry
- (void)openEevee {
    UIControl *control = [self.gear.customView isKindOfClass:[UIControl class]] ? (UIControl *)self.gear.customView : nil;
    [control sendActionsForControlEvents:UIControlEventTouchUpInside];
}
- (void)open {
    if (!self.host || self.host.presentedViewController) return;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:[JPTManagementController new]];
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    UINavigationBarAppearance *appearance = [UINavigationBarAppearance new];
    [appearance configureWithOpaqueBackground]; appearance.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    appearance.titleTextAttributes = @{NSForegroundColorAttributeName: [UIColor labelColor]};
    nav.navigationBar.standardAppearance = appearance; nav.navigationBar.scrollEdgeAppearance = appearance; nav.navigationBar.compactAppearance = appearance;
    nav.navigationBar.tintColor = [UIColor labelColor];
    [self.host presentViewController:nav animated:YES completion:nil];
}
@end

static char kJPTEntryKey;
static UICollectionView *JPTSettingsCollection(UIView *view) {
    if ([view isKindOfClass:[UICollectionView class]]) return (UICollectionView *)view;
    for (UIView *child in view.subviews) { UICollectionView *found = JPTSettingsCollection(child); if (found) return found; }
    return nil;
}
static UIButton *JPTSettingsRow(NSString *title, NSString *identifier, JPTManagementEntry *entry, SEL action) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    button.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 42);
    button.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
    [button setTitle:title forState:UIControlStateNormal]; [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    button.accessibilityIdentifier = identifier; button.accessibilityLabel = title;
    button.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [button addTarget:entry action:action forControlEvents:UIControlEventTouchUpInside];
    UIImageView *arrow = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]];
    arrow.tag = 0x4a5054;
    arrow.tintColor = [UIColor secondaryLabelColor]; arrow.frame = CGRectMake(0, 26, 12, 16);
    arrow.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin; [button addSubview:arrow];
    return button;
}
static void JPTInsertManagementEntry(UIViewController *host) {
    UICollectionView *collection = JPTSettingsCollection(host.view);
    if (!collection || collection.bounds.size.width <= 0) return;
    JPTManagementEntry *entry = objc_getAssociatedObject(collection, &kJPTEntryKey);
    CGFloat height = 68;
    if (!entry) {
        UIBarButtonItem *gear = nil;
        for (UIBarButtonItem *item in host.navigationItem.rightBarButtonItems) if (item.tag == 1337) { gear = item; break; }
        UIView *existing = [collection viewWithTag:1338];
        if (!existing && ![gear.customView isKindOfClass:[UIControl class]]) return;
        entry = [JPTManagementEntry new]; entry.host = host; entry.gear = gear;
        objc_setAssociatedObject(collection, &kJPTEntryKey, entry, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UIButton *eevee = (UIButton *)existing;
        if (!eevee) { eevee = JPTSettingsRow(@"Eevee Settings", @"jpt.eevee", entry, @selector(openEevee)); [collection addSubview:eevee]; }
        entry.eeveeRow = eevee;
        UIButton *titles = JPTSettingsRow(@"CJK Original Element", @"jpt.management", entry, @selector(open));
        [collection addSubview:titles]; entry.titleRow = titles;
        // Reserve only our additional rows, once per collection-view instance.
        CGFloat added = existing ? height : height * 2;
        UIEdgeInsets inset = collection.contentInset; inset.top += added; collection.contentInset = inset;
        UIEdgeInsets indicators = collection.verticalScrollIndicatorInsets; indicators.top += added; collection.verticalScrollIndicatorInsets = indicators;
        CGPoint offset = collection.contentOffset; offset.y -= added; [collection setContentOffset:offset animated:NO];
        JPTLog(@"inline settings entries installed; existing Eevee row %d, gear %d", existing != nil, gear != nil);
    }
    entry.host = host;
    entry.eeveeRow.frame = CGRectMake(0, -height * 2, collection.bounds.size.width, height);
    entry.titleRow.frame = CGRectMake(0, -height, collection.bounds.size.width, height);
    UIView *eeveeArrow = [entry.eeveeRow viewWithTag:0x4a5054];
    UIView *titleArrow = [entry.titleRow viewWithTag:0x4a5054];
    eeveeArrow.frame = CGRectMake(collection.bounds.size.width - 28, 26, 12, 16);
    titleArrow.frame = CGRectMake(collection.bounds.size.width - 28, 26, 12, 16);
}
static void JPTInstallManagementHook(void) {
    Class cls = NSClassFromString(@"_TtC21Settings_PlatformImpl26SettingsListViewController");
    SEL selector = NSSelectorFromString(@"viewDidAppear:");
    Method method = cls ? JPTOwnMethod(cls, selector) : NULL;
    if (method) {
        IMP original = method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(UIViewController *host, BOOL animated) {
            ((void (*)(id, SEL, BOOL))original)(host, selector, animated);
            UICollectionView *collection = JPTSettingsCollection(host.view);
            BOOL inserted = collection && !objc_getAssociatedObject(collection, &kJPTEntryKey);
            JPTInsertManagementEntry(host);
            if (inserted) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    JPTInsertManagementEntry(host);
                    UICollectionView *current = JPTSettingsCollection(host.view);
                    if (objc_getAssociatedObject(current, &kJPTEntryKey))
                        [current setContentOffset:CGPointMake(current.contentOffset.x, -current.adjustedContentInset.top) animated:NO];
                });
            }
        }));
        gJPTManagementHookInstalled = YES;
    }
    JPTLog(@"settings hook %@", gJPTManagementHookInstalled ? @"installed" : @"unavailable");
}

__attribute__((constructor)) static void JPTInit(void) {
    @autoreleasepool {
        atomic_store(&gJPTLogging, [[NSUserDefaults standardUserDefaults] boolForKey:kJPTLoggingKey]);
        JPTLoadStrictMode([NSUserDefaults standardUserDefaults]);
        JPTLoadCombineTitles([NSUserDefaults standardUserDefaults]);
        JPTLoadCombineCreditArtists([NSUserDefaults standardUserDefaults]);
        JPTLoadTitleNotes([NSUserDefaults standardUserDefaults]);
        JPTProcessReset(JPTUsersPath(), [NSUserDefaults standardUserDefaults]);
        JPTInitializeNetwork(); JPTInstallManagementHook(); JPTInstallMetadataPrompt();
    }
}
#endif
