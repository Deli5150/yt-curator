# YT Curator Privacy Policy

_Last updated: December 24, 2026_

YT Curator is a macOS app that runs entirely on your Mac. It has no servers, and its developer
receives none of your data.

## What the app accesses

- **Your YouTube account**: when you sign in, the app uses your Google sign-in session to read your
  playlists and the channels you choose, and to make the playlist changes you request. These
  requests go directly from your Mac to YouTube.
- **Google Sync (optional)**: if you turn it on, the app asks for the
  `https://www.googleapis.com/auth/drive.appdata` permission, plus your email address (`openid`,
  `email`) so it can show which account is syncing. With that permission the app can only read and
  write **its own hidden app-data folder** in your Google Drive. It can't see, open or change any
  other file in your Drive.

## What is stored, and where

- On your Mac: your saved channels, loadouts, selected playlist, completed videos, staged playlist
  edits, and the Google sign-in tokens, all in `~/Library/Application Support/YT Curator/`.
- In your Google Drive (only with Google Sync on): one file, `ytcurator-sync.json`, in the hidden
  app-data folder, holding your channels, loadouts, selected playlist and completed videos so your
  other Macs can use them.

Your data is never sent anywhere else, never sold or shared, and never used for advertising or to
train AI models. The app's use of information received from Google APIs follows the
[Google API Services User Data Policy](https://developers.google.com/terms/api-services-user-data-policy),
including the Limited Use requirements.

## Removing your data

- Turn off Google Sync in Settings, or sign out, to stop syncing and revoke the app's access.
- To delete the synced file, open [Google Drive](https://drive.google.com) → Settings → Manage apps →
  YT Curator → Options → **Delete hidden app data**. You can also remove the app's access at
  [myaccount.google.com/permissions](https://myaccount.google.com/permissions).
- Deleting the app and `~/Library/Application Support/YT Curator/` removes everything stored on your Mac.

## Contact

Questions: open an issue at [github.com/Deli5150/yt-curator](https://github.com/Deli5150/yt-curator/issues).
