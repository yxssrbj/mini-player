# Mini Player

A notch "island" for macOS. It sits in the MacBook notch, stays out of the way, and expands when you hover over it.

## Features

- **Music (Spotify):** now playing, seek, volume, playlists and the queue. You can start any playlist without Spotify's window ever appearing. There's also a full-screen synced-lyrics mode (lyrics from [LRCLIB](https://lrclib.net)).
- **Focus timer:** a Pomodoro timer with focus and break modes, a minute ruler you drag to set the time, and a 6-month heatmap of finished sessions.
- **Calendar:** the day's events and reminders, a month grid, and quick add for events and reminders into the calendar or list you choose.
- **Notes:** browse your Apple Notes folders. Plain notes can be edited in the island. Formatted notes (headings, lists, pictures) are shown read-only.
- **Teleprompter:** a script that scrolls right under the camera. The island is hidden from screen sharing and recordings.
- **Sitting tracker:** counts the minutes you've been at the Mac and nudges you to move after 45. Walking away for 5 minutes resets it; so does clicking the walking figure in the notch when you stood up nearby.
- **Messages:** recent iMessage chats with contact names and photos. You can quote-reply to a message and send or paste images.

## Requirements

- macOS 14 or later. It's designed for MacBooks with a notch; on other screens it sits at the top centre.
- The Xcode command line tools (`xcode-select --install`).
- For music: the Spotify desktop app. Starting playback without the window appearing needs Spotify Premium.

## Build

```sh
./build.sh
open "Mini Player.app"
```

The app is ad-hoc signed and only for your own Mac. It isn't notarized, so build it yourself rather than downloading a copy.

To quit it, right-click the island and choose **Quit Mini Player**.

## Spotify setup (optional)

Playlists, the queue and hidden playback use the Spotify Web API, so you need your own Spotify app:

1. Create an app at https://developer.spotify.com/dashboard.
2. Add the redirect URI `miniplayer://callback` and choose **Web API**.
3. Put its Client ID in a file named `spotify-client-id` next to `build.sh`. You can also set `SPOTIFY_CLIENT_ID` when you build.
4. Rebuild, then click **Connect Spotify** in the island.

Sign-in uses PKCE, so there is no client secret. The refresh token is stored in your Keychain.

Without a Client ID, basic playback controls still work through AppleScript.

## Permissions

macOS asks for each of these the first time the feature that needs it is used:

| Permission | Used for |
| --- | --- |
| Automation (Spotify, Messages, Notes) | Playback controls, sending messages, reading and saving notes |
| Full Disk Access | Reading `~/Library/Messages/chat.db` (read-only) for the Messages tab |
| Contacts | Names and photos in Messages |
| Calendars, Reminders | The Calendar tab |
| Notifications | The sitting tracker's "time to move" nudge |

Everything stays on your Mac. The only network calls are:

- to Spotify, for your playlists, the queue and starting playback;
- to LRCLIB, sending only the song title, artist and length.

Because the build is ad-hoc signed, macOS treats every rebuild as a new app. You may need to grant permissions again after rebuilding.

## Tests

```sh
./tests/run.sh
```

## License

MIT, see [LICENSE](LICENSE).
