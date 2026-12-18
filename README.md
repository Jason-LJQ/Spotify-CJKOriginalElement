# spotify-JPOriginalTitles

An iOS plugin that restores original track, album and artist names in Spotify. See [Compatibility](#compatibility) for tested versions.

This repository contains prebuilt dylibs and installation instructions.

| Version               | Download | Features |
|-----------------------| --- | --- |
| v7.x, current release | [JPOriginalTitles.dylib](https://github.com/Jason-LJQ/Spotify-JPOriginalTitles/releases/download/v7.2/JPOriginalTitles.dylib) | Original names, original metadata and artist names in Credits, SQLite storage and optional metadata refresh on upgrade |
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
- Optionally names tracks, albums and artists from Apple Music's public catalog (**Apple Music Lookup**, on by default) when Spotify's own data still has no CJK name. Tracks match by ISRC with the same duration, disc and track number; album names apply only to the matched album; artist names require matching Apple artist records. Only display names change, never links or playback.
- Resolves names on original-release artist entities before retaining the client's artist links, and applies learned names to artist entities, track contributors and search results. Playlist names remain user content.
- Handles plain and gzip metadata requests and removes old name-query etags so refreshed metadata can be rewritten.
- Processes large original-name lookups in batches with limited concurrency. Request failures can retry in smaller batches, and incomplete responses retry only the affected entities. By default, verified changes are retained, while unresolved names and unparseable entries keep Spotify’s values. Failed items remain retryable; diagnostics record warnings when enabled.

Completed lookups without an unambiguous original name keep the available client value. The plugin does not guess replacements by title, change the app language or unlock region-restricted content.

## Compatibility

The current release (v7.2) has been tested with:

| Spotify for iOS | EeveeSpotify | iOS |
| --- | --- | --- |
| 9.2.0 | 7.5.0 | 27.0.1 |
| 9.1.88 | 7.0.0 | 18.6.2 |

Other Spotify, EeveeSpotify and iOS versions have not been tested but may also work. The plugin checks the classes it hooks at launch and stays inactive if they are missing; the management page shows the hook status.

## Installation

Requires Spotify for iOS (see [Compatibility](#compatibility)) with a plugin loader that loads `Frameworks/*.dylib`.

1. Download the latest release.
2. Put `JPOriginalTitles.dylib` into `Payload/Spotify.app/Frameworks/` with mode 755, then repackage and install. Keep only one version of the plugin.
3. Open **Settings and privacy → Original Titles**, directly below **Eevee Settings**.

On first installation and once for each plugin version, a short prompt offers to clear cached data. Spotify metadata, playback resume state, login, preferences, Keychain and audio files are retained unless their reset is selected.

All dylibs are arm64, require iOS 14.0 or later, and are ad-hoc signed.

## Maintenance

The English management page includes versions, hook status, database row counts and file size, the title and Credits artist display switches, diagnostic logging, strict mode, log export and log clearing.  

**Show Original and Previous Song Titles** is on by default. New responses follow the switch immediately. Switching it selects **Reset Spotify Metadata and Library Index** and shows a notice; titles already cached by Spotify keep their previous display until that reset is applied. The reset is not forced: tap **Apply** to run it, or deselect it.

**Show Original and Previous Artist Names in Credits** is on by default and affects only Credits. Spotify also caches Credits, so switching it selects the same metadata reset.

The **Original Names** section holds the language settings:

- **Apple Music Lookup** (on by default): when a track still has no CJK name after Spotify's lookups, the plugin sends its ISRC, and for artists the Apple artist IDs found from those songs, to Apple's public Apple Music catalog API (`amp-api.music.apple.com`) for the storefronts of the enabled languages. Requests use a public web token fetched from `music.apple.com` and carry no Spotify account data. Each response waits at most 5 seconds for Apple; failures keep Spotify's values. Turning it off stops all Apple requests.
- **Languages**: drag to reorder and switch items on or off.
- **Follow List Order** (off by default): always use the list order, even for songs tagged with another listed language.
- **Check Songs Tagged in Other Languages** (on by default, needs a Chinese item): songs tagged as English or another unlisted language accept only Chinese-storefront names containing Han characters from artists with Chinese, Japanese or Korean songs.
- **Add Other Names in Brackets** (off by default): show another listed-language name, or the Latin name, after an artist name.
- **Accept Transcriptions** (off by default): accept katakana-only and Hangul-only names without language evidence; Western artists and songs may then show transcriptions.

Changing these settings selects the metadata reset, and the plugin-cache reset where learned artist names depend on them.

**Strict Mode** is off by default and takes effect immediately. When enabled, a failed original-name lookup or an unparseable client response fails the request instead of delivering names without enhancement. This can cause pages or search results to fail to load. Search can still use cached names before a metadata request template is available.

Select the required reset checkboxes, then tap **Apply**. Spotify closes immediately; reopen it to run the selected resets.

| Reset checkbox | Effect |
| --- | --- |
| **Reset Plugin Cache** | Clear original-name lookups, learned artist names and previous-metadata records. |
| **Reset Spotify Metadata and Library Index** | Clear `PersistentCache/Users/*/primary.ldb`. The library resyncs online; plugin data and playback resume state are retained unless selected separately. |
| **Reset Playback Resume State** | Delete `PersistentCache/Users/*/context_player_state_restore` directly, without a backup. Clear the saved playback queue and position. |

Spotify metadata and playback resets are optional maintenance actions and run only when explicitly selected. Login, preferences, Keychain and audio files are retained.

## Limitations

- Original metadata is collected from fresh responses after installation; names already rewritten in Spotify’s cache cannot be recovered retrospectively. Existing Credits cache entries appear as stored until they refresh. The optional startup cleanup or the metadata reset control can fetch fresh data.
- Original-name lookup depends on server metadata and connectivity. Extra lookups can delay pages or search results. Unresolved names delivered after a failed lookup can remain in Spotify’s metadata cache until it refreshes. Strict mode does not repair already cached names; use the metadata reset option to fetch them again.
- Releases without a usable canonical link or unambiguous album match remain unchanged. Standalone album-page titles follow only server-provided album associations. Some native album-navigation actions retain the client’s original album ID.
- Credits contributors are renamed only after the plugin has learned that artist's name from other metadata, and only when the contributor has an artist link. Credits Spotify cached earlier refresh after a metadata reset.
- Pure-katakana Japanese artist names may remain romanized unless Apple Music lookup finds a matching artist, and some other locale-dependent text may retain the client name.
- Album names found on Apple Music appear in track lists, search results and the player. A standalone album-page title usually keeps Spotify’s name, because the page’s album entry can arrive before its tracks are matched and is then cached by Spotify.
- Region-restricted original artist pages remain restricted; the plugin keeps the client's artist links.
- Spotify updates can change the internal classes and protocol fields used by the plugin.

## Disclaimer

Not affiliated with Spotify. For personal learning and research only. Follow your local laws and Spotify's terms of service.
