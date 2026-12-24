# YT Curator

A native macOS app for curating a YouTube playlist. Browse the channels you follow (grouped into
loadouts), stage playlist edits — add, remove, reorder — and sync them to YouTube when you're ready.

YouTube access is unofficial: you sign in on the real Google page inside the app, and its session
cookies drive YouTube's internal web API (InnerTube). No API key is involved, and nothing leaves
your Mac except requests to YouTube, GitHub (update checks) and, if you turn it on, Google Drive.

**Google Sync** (optional) keeps your channels, loadouts, selected playlist and completed videos in
step across Macs. It's the one place an OAuth app is used: right after the YouTube sign-in, the same
window asks once for access to a hidden app-data folder in that account's Google Drive (the app
can't see your other Drive files). Unsynced playlist edits stay on the Mac they were made on.

![Home feed with the playlist panel](docs/screenshots/home.png)

The home feed aggregates the newest videos from your channels (or one loadout of them). Drag a
video onto the playlist on the right, reorder or remove items, then press **Sync**.

![A channel page with the full sidebar](docs/screenshots/channel.png)

Open the sidebar for your full channel list; collapsed, it becomes a rail of channel avatars.

## Install

1. Download `YT-Curator-<version>.dmg` from the [latest release](https://github.com/Deli5150/yt-curator/releases/latest) and open it.
2. Drag **YT Curator** onto the **Applications** shortcut.
3. The app is ad-hoc signed, not notarized, so open it the first time with right-click → **Open**
   (or run `xattr -dr com.apple.quarantine "/Applications/YT Curator.app"`).

Requires macOS 26 or later. After that, the app updates itself: **YT Curator → Check for Updates…**,
and it checks automatically every few hours (Settings → Updates).

## Build from source

Needs Xcode 26+.

```sh
swift build                 # debug build
swift test                  # parser + logic tests
scripts/bundle.sh --install # release build → build/YT Curator.app, copied to /Applications
```

### Google Sync OAuth client

Builds without a client still work; they just have no Google Sync. To enable it (one-time):

1. In the [Google Cloud console](https://console.cloud.google.com/), create a project and enable the
   **Google Drive API**.
2. **Google Auth Platform → Branding**: fill in the app name and support email. **Audience**: publish
   the app ("In production"). The scopes used (`openid`, `email`, `drive.appdata`) are non-sensitive,
   so no verification is needed, and in "Testing" mode Google expires the grant every 7 days.
3. **Clients → Create client → Desktop app**, then download its JSON.
4. Save it as `Config/google-oauth.json` (gitignored). `scripts/bundle.sh` bundles it into the app;
   for `swift run` builds, copy it to `~/Library/Application Support/YT Curator/google-oauth.json`.

`scripts/release.sh` refuses to release without it. A Desktop client's secret isn't confidential
(Google says so for installed apps), so shipping it inside the app is expected.

## Releasing

Add a `## <version>` section to `CHANGELOG.md`, commit, then run `scripts/release.sh <version>`.
It bumps `VERSION`, builds the app and its DMG, tags, pushes, and publishes the GitHub release that the
in-app updater installs from.

## Layout

- `Sources/YTCurator/YouTube` — sign-in (WKWebView), InnerTube transport with a rate-limit-aware
  request gate, and the parsers (the only code that knows YouTube's response shapes)
- `Sources/YTCurator/Store` — channels/loadouts store, staged edits, completed marks, feed cache
- `Sources/YTCurator/Sync` — Google Sync: OAuth, the Drive appData file, and the three-way merge
- `Sources/YTCurator/Features` — SwiftUI views and models
- `Sources/YTCurator/App` — app entry and the updater
