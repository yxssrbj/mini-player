#!/bin/sh
# Builds "Mini Player.app" next to this script. Run: ./build.sh && open "Mini Player.app"
# Spotify features need your Client ID in a file named spotify-client-id (or $SPOTIFY_CLIENT_ID); see README.
set -e
cd "$(dirname "$0")"
APP="Mini Player.app"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/"
ID="${SPOTIFY_CLIENT_ID:-$(cat spotify-client-id 2>/dev/null || true)}"
if [ -n "$ID" ]; then
  plutil -replace SpotifyClientID -string "$(echo "$ID" | tr -d '[:space:]')" "$APP/Contents/Info.plist"
else
  echo "note: no Spotify Client ID set; the playlist, queue and hidden-playback features will ask for one" >&2
fi
swiftc -O -swift-version 5 *.swift -o "$APP/Contents/MacOS/MiniPlayer"
codesign --force --sign - "$APP"
