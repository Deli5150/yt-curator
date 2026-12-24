# Changelog

## Unreleased

- New Google Sync: your channels, loadouts, selected playlist and completed videos follow you across
  Macs. Sign-in now asks once for access to a hidden app folder in your Google Drive; existing users
  can turn it on from the cloud button in the sidebar or Settings → Google Sync.

## 1.0.3

- Fixes a crash when saving a loadout.
- Fixes updates getting stuck on "Installing…": the app now closes the update window, quits and
  relaunches on the new version by itself. (Updating *to* 1.0.3 from 1.0.2 can still hang one last
  time — press ⌘Q and it reopens on 1.0.3.)

## 1.0.2

- Fixes the playlist failing to load about a week after signing in ("Couldn't load this playlist").
  YouTube's session cookies expire after 7 days; YT Curator now renews them quietly in the background
  from your Google sign-in, and retries automatically if YouTube ever answers as signed out.
- New Reconnect button (playlist error, Playlist menu, Settings → Account) restores your YouTube
  session without signing out and back in.

## 1.0.1

- Your home feed loads at full speed when YT Curator is in the background or its window is hidden.
  macOS's App Nap was slowing a cold load down to about half a minute.
- README screenshots.

## 1.0.0

First native release: a SwiftUI port of the Glaze YT Curator app.

- Browse saved channels and loadouts; aggregated home feed (Videos / Live / Channels) with sort and Hide watched
- Stage playlist edits (add, remove, reorder) and Sync them to YouTube
- Drag videos onto the playlist, with Add to top / Add to bottom drop zones
- Asks before re-adding a video you already completed
- Import subscriptions, manage loadouts, follow channels from playlist rows
- Mini avatar rail when the sidebar is collapsed
- Imports channels and loadouts from the Glaze version on first launch
- Built-in updater (YT Curator → Check for Updates…)
