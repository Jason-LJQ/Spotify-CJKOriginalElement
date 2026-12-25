# CJK Original Element

An iOS plugin that restores original track, album and artist names in Spotify. See [Compatibility](#compatibility) for tested versions.

This repository contains prebuilt dylibs and installation instructions.

| Version               | Download | Features |
|-----------------------| --- | --- |
| v8.1.1, current release | [JPOriginalTitles.dylib](https://github.com/Jason-LJQ/Spotify-CJKOriginalElement/releases/download/v8.1.1/JPOriginalTitles.dylib) | Apple Music names for tracks, albums and artists, Apple Music title notes, a language list for name lookups, and a reorganized management page |
| v7.2                  | [JPOriginalTitles.dylib](https://github.com/Jason-LJQ/Spotify-CJKOriginalElement/releases/download/v7.2/JPOriginalTitles.dylib) | Original names, original metadata and artist names in Credits, SQLite storage and optional metadata refresh on upgrade |
| v6.3.3                | JPOriginalTitles.dylib] | Original names, artist links, search, associated-album matching and maintenance controls |
| v5                    | JPOriginalTitles.dylib | Original names in playlists, album pages, the player bar and queue |

## Screenshots

Playlist:

![Playlist](screenshots/playlist.jpeg)

Artist page:

![Artist page](screenshots/album.jpeg)

## How it works

The plugin rewrites metadata in Spotify's networking layer without changing the Spotify main binary.

- Shows names received before rewriting under **Original Metadata** in Credits. **Title**, **Artist** and **Album** appear only when a nonempty prior value was actually replaced. Equal values can share one native row with multiple labels. Ordinary track titles are not expanded.
- Shows changed song titles as **Original title｜Previous title** by default, joined by U+FF5C without spaces. Album names, and artist names outside Credits, show only the original name. The option can be turned off on the management page.
- Renames Credits contributors whose artist link has a learned original name, shown as **Original name｜Previous name** by default. Only the displayed name changes; roles, artist links and Follow are kept. A separate option on the management page shows only the original name.
- Restores track, album and artist names in IdentityTrait and client-requested TRACK_V4 metadata, including structured title fields.
- Replaces a delivered name only when a name without CJK text gains CJK text. Chinese, Latin-only and case-only differences from another release keep Spotify's values. Each artist is checked separately.
- Uses a track's canonical release when it supplies an original CJK name. Otherwise, it can follow a server-provided album association, an observed reverse canonical link or a sibling track’s canonical release. Indirect track matches require a unique ISRC with identical duration, disc and track number; reverse and sibling matches require a canonical link to the requested track or to its resolved, non-CJK canonical target. Sibling-release discovery runs only when the observed performance language is Japanese, undetermined, non-linguistic, or absent.
- Looks up artist names independently in the order of a configurable language list (Simplified Chinese, then Japanese by default; Traditional Chinese for Taiwan and Hong Kong and Korean are optional). Songs tagged as Japanese, Chinese or Korean use their own language first unless **Follow List Order** is on. Japanese names must contain kanji or hiragana; pure katakana names are rejected without language evidence.
- Optionally names tracks, albums and artists from Apple Music's public catalog (**Apple Music Lookup**, on by default) when Spotify's own data still has no CJK name. Tracks match by ISRC with a duration within 2 seconds; album names apply only to the matched album, without Apple's " - Single" or " - EP" suffix; artist names require matching Apple artist records. Album entries without a CJK name look up up to 25 of their own tracks, so album pages can show the Apple name on first load. Only display names change, never links or playback.
- Adds a title note to track and album names Spotify already sends in CJK (**Title Notes**, on by default, needs Apple Music): the first Apple Music name that differs, from the storefronts of the languages in use and then the US storefront, shown as **Name｜Note**. Each storefront's name must be in its own script (Han for Chinese, kana for Japanese, Hangul for Korean, no CJK for the US storefront, so romanizations count); names that differ only in Chinese glyph forms or by an added suffix are skipped. Album notes use the matching Apple album. Songs renamed by the plugin keep **Original｜Previous** instead.
- Resolves names on original-release artist entities before retaining the client's artist links, and applies learned names to artist entities, track contributors and search results. Playlist names remain user content.
- Handles plain and gzip metadata requests and removes old name-query etags so refreshed metadata can be rewritten.
- Processes large original-name lookups in batches, up to twelve requests at a time; concurrent responses share Apple Music requests already in flight. Request failures can retry in smaller batches, and incomplete responses retry only the affected entities. By default, verified changes are retained, while unresolved names and unparseable entries keep Spotify’s values. Failed items remain retryable; diagnostics record warnings when enabled.

Completed lookups without an unambiguous original name keep the available client value. The plugin does not guess replacements by title, change the app language or unlock region-restricted content.

## Compatibility

The v8.x series has been tested with:

| Spotify for iOS | EeveeSpotify | iOS |
| --- | --- | --- |
| 9.2.2 | 7.5.1 | 27.0.1 |
| 9.2.0 | 7.5.0 | 27.0.1 |

Other Spotify, EeveeSpotify and iOS versions have not been tested but may also work. The plugin checks the classes it hooks at launch and stays inactive if they are missing; the management page shows the hook status.

## Installation

Requires Spotify for iOS (see [Compatibility](#compatibility)) with a plugin loader that loads `Frameworks/*.dylib`.

1. Download the latest release.
2. Put `JPOriginalTitles.dylib` into `Payload/Spotify.app/Frameworks/` with mode 755, then repackage and install. Keep only one version of the plugin.
3. Open **Settings and privacy → CJK Original Element**, directly below **Eevee Settings**.

On first installation and once for each plugin version, a short prompt offers to clear cached data. Spotify metadata, playback resume state, login, preferences, Keychain and audio files are retained unless their reset is selected.

All dylibs are arm64, require iOS 14.0 or later, and are ad-hoc signed.

## Maintenance

The English management page has five sections. When a setting change needs cleared caches to show everywhere, a notice at the top offers **Clear Now…** or **Later**; nothing is selected or cleared without it.

- **Names**
  - **Language Priority**: languages in use, in order (drag to reorder, remove or add). Each item is a Spotify lookup language and an Apple Music storefront. The default is 简体中文 → 日本語.
  - **Apple Music** (on by default): when a track still has no CJK name after Spotify's lookups, the plugin sends its ISRC, and for artists the Apple artist IDs found from those songs, to Apple's public Apple Music catalog API (`amp-api.music.apple.com`) for the storefronts of the languages in use. With **Title Notes** on, ISRCs of tracks with CJK names are also sent, including to the US storefront. Requests use a public web token fetched from `music.apple.com` and carry no Spotify account data. Each response waits at most 5 seconds for Apple, or 8 seconds when it contains album entries (album entries also wait for Apple lookups already running for the same album); failures keep Spotify's values. Turning it off stops all Apple requests.
- **Display**
  - **Show Previous Titles** (on by default): changed songs show as Original｜Previous.
  - **Show Previous Credits Artists** (on by default): renamed Credits artists show as Original｜Previous. Affects only Credits.
  - **Artist Name Notes** (off by default): add another name in brackets after an artist name, such as ツユ (TUYU). Artists are then looked up in every language in use at once.
  - **Title Notes** (on by default, needs Apple Music): CJK track and album names add a note from Apple Music, shown as Name｜Note. Note requests never fail a response, including in strict mode.
- **Advanced → Matching Rules**
  - **Follow List Order** (off by default): always use the list order, even for songs tagged with another listed language.
  - **Songs Tagged in Other Languages** (on by default; shown only with a Chinese item, needs Apple Music): songs tagged English or another unlisted language accept only Chinese-storefront names containing Han characters from artists with Chinese, Japanese or Korean songs.
  - **Accept Transcriptions** (off by default): accept katakana-only and Hangul-only names without language evidence; Western artists and songs may then show transcriptions.
- **Maintenance → Clear Caches**: select caches, then tap **Apply and Close Spotify**. Spotify closes immediately; reopen it to run the selected resets.
- **About**: versions, hook status, database row counts and file size, the last reset, and **Diagnostics** (logging, strict mode, log export and log clearing).

Spotify caches the names and Credits it has received, so changed settings show on cached pages only after the metadata cache is cleared; language and name settings also leave learned artist names in the plugin cache.

**Strict Mode** is off by default and takes effect immediately. When enabled, a failed original-name lookup, an Apple Music lookup that fails or takes longer than its time limit (5 seconds, or 8 seconds with album entries), or an unparseable client response fails the request instead of delivering names without enhancement. This can cause pages or search results to fail to load. Search can still use cached names before a metadata request template is available.

| Cache | Effect |
| --- | --- |
| **Plugin Cache** | Clear original-name lookups, learned artist names, previous-metadata records and title notes. |
| **Spotify Metadata** | Clear `PersistentCache/Users/*/primary.ldb`. The library resyncs online; plugin data and playback resume state are retained unless selected separately. |
| **Playback Resume State** | Delete `PersistentCache/Users/*/context_player_state_restore` directly, without a backup. Clear the saved playback queue and position. |

Spotify metadata and playback resets are optional maintenance actions and run only when explicitly selected. Login, preferences, Keychain and audio files are retained.

## Limitations

- Original metadata is collected from fresh responses after installation; names already rewritten in Spotify’s cache cannot be recovered retrospectively. Existing Credits cache entries appear as stored until they refresh. The optional startup cleanup or the metadata reset control can fetch fresh data.
- Original-name lookup depends on server metadata and connectivity. Extra lookups can delay pages or search results. Unresolved names delivered after a failed lookup can remain in Spotify’s metadata cache until it refreshes. Strict mode does not repair already cached names; use the metadata reset option to fetch them again.
- Releases without a usable canonical link or unambiguous album match remain unchanged. Without an Apple Music name, standalone album-page titles follow only server-provided album associations. Some native album-navigation actions retain the client’s original album ID.
- Credits contributors are renamed only after the plugin has learned that artist's name from other metadata, and only when the contributor has an artist link. Credits Spotify cached earlier refresh after a metadata reset.
- Pure-katakana Japanese artist names may remain romanized unless Apple Music lookup finds a matching artist, and some other locale-dependent text may retain the client name.
- Album responses can be delayed while their Apple Music lookups run. Album-page titles that Spotify cached earlier keep the cached name until the metadata cache is cleared.
- Region-restricted original artist pages remain restricted; the plugin keeps the client's artist links.
- Spotify updates can change the internal classes and protocol fields used by the plugin.

## Disclaimer

Not affiliated with Spotify. For personal learning and research only. Follow your local laws and Spotify's terms of service.
