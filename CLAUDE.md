# YT Curator (native macOS)

SwiftUI port of the Glaze app at `~/Glaze/YT Curator/sources` (React + youtubei.js). Curates one
YouTube playlist: browse saved channels (grouped into loadouts), stage add/remove/reorder edits
locally, then Sync them to the real playlist. YouTube access is deliberately **unofficial**: no
Data API, no OAuth. Sign-in is the real Google page in a WKWebView; its cookies drive raw InnerTube
(`youtubei/v1/*`) calls with a SAPISIDHASH header.

## Build / run / release
- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build` / `swift test`
- `scripts/bundle.sh [--install]` → `build/YT Curator.app` (ad-hoc signed), optionally copied to `/Applications`.
- Swift 5 language mode + `BareSlashRegexLiterals`; macOS 26+ (Liquid Glass APIs).
- Version lives in `VERSION`. Release: add `## <v>` to CHANGELOG.md, commit, `scripts/release.sh <v>`
  (public repo Deli5150/yt-curator; asset `YT-Curator-<v>.dmg`).
- `App/Updater.swift`: checks GitHub Releases, verifies the DMG's sha256 digest, mounts it, swaps the .app,
  relaunches. End-to-end test without UI: copy the app somewhere, set its CFBundleShortVersionString
  lower, re-sign ad-hoc, run its binary with `YTCURATOR_AUTO_INSTALL_UPDATE=1`.

## Layout
- `YouTube/InnerTube.swift` — transport, WEB client context (version scraped from youtube.com, fallback
  constant), adaptive `RequestGate`: fast pace (6 concurrent, 80ms) until the first 429, then a 30s
  cooldown and the Glaze-era safe pace (2 concurrent, 300ms) for 10 minutes. Priority lane for
  user-initiated requests. Measured 2026-11-12: 249-channel cold feed 176.6s → 30.3s, no 429s.
  Home feed fetches 1 page per channel (FeedModel.maxPages).
- `YouTube/YouTubeClient.swift` — every endpoint + the sync algorithm. `YouTube/Parsers.swift` — the
  only code that knows response shapes. If YouTube changes shapes, only these two files should change.
- `Store/` — `AppStore` (app-data.json, same JSON shape as Glaze; imported from Glaze on first launch),
  `LocalState` (staged edits / completed / known-member baselines as JSON files), `FeedCache`, `VideoSort`.
- `Features/` — `AppModel` (+ `PlaylistModel`, `FeedModel`), views and sheets.
- `Sync/` — Google Sync, the **one OAuth exception** (Drive's appDataFolder has no cookie route).
  `GoogleAuth`: Desktop OAuth client from `Config/google-oauth.json` (gitignored, bundled by
  bundle.sh; dev fallback in Application Support), PKCE, scopes `openid email drive.appdata`.
  Consent runs in the YouTube sign-in window (`YouTubeSession.presentAuthorization`, same data store);
  the loopback redirect is intercepted by the web view's navigation delegate, nothing listens on it.
  Refresh token in `sync/google-token.json` (0600, not Keychain: ad-hoc signing re-prompts every update).
  `SyncEngine`: one `ytcurator-sync.json` in appDataFolder; pull → `SyncMerge` (three-way against
  `sync/sync-base.json`, the last agreed snapshot; no base = union) → apply → push only if changed,
  restarting if Drive's file `version` moved. Base advances only after a successful push. Triggers:
  launch, local change (3s debounce), every 5 min (NSBackgroundActivityScheduler: a Task.sleep loop
  stretched to 30-45 min under App Nap), app activation. Syncs channels, loadouts, active
  loadout, selected playlist, completed + known baselines; NOT staged edits. Signing out turns it off.

Data: `~/Library/Application Support/YT Curator/` (app-data.json, state/). Cache: `~/Library/Caches/com.delvison.ytcurator/`.

## InnerTube notes (carried over from the Glaze app's history)
- Channel tabs are browsed directly with tab params (`EgZ2aWRlb3PyBgQKAjoA` videos,
  `EgdzdHJlYW1z8gYECgJ6AA==` streams). A channel without a Live tab returns its Home tab selected →
  treat as an empty page, not an error.
- Force the "Latest" chip when a tab defaults to Popular, or recent uploads fall past the page budget.
- Items come as legacy renderers or `lockupViewModel`; parsers handle both. Continuations arrive in
  `onResponseReceivedActions` or `onResponseReceivedEndpoints`.
- Sync = remove (ACTION_REMOVE_VIDEO by setVideoId) → add (ACTION_ADD_VIDEO) → re-fetch to map
  videoIds to setVideoIds → **one ACTION_MOVE_VIDEO_AFTER per request** (batched moves only partially
  apply because YouTube evaluates them against the initial snapshot) → up to 3 verify passes.
- "The playlist does not exist." with `logged_in=0` means the youtube.com session cookies lapsed
  (Google gives them 7 days; the .google.com ones last ~13 months, and URLSession drops Set-Cookie
  so nothing renews them). `YouTubeSession.refreshSession` renews them from the Google session via
  a hidden passive sign-in: at launch, hourly when < 2 days remain, and once on a `.sessionExpired`
  response. With `logged_in=1` the alert is throttling: transient, retried.
- Fixtures in `Tests/YTCuratorTests/Fixtures` are real unauthenticated responses (mkbhd); refresh them
  when parsers break.
