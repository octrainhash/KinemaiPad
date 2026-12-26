# Kinema for iPad

Video player and torrent streamer for iPadOS 18 or later. Playback by mpv, torrents by TorrServer (on the iPad or on your PC), and motion smoothing written in Metal.

- `scripts/build.sh` builds the unsigned `Kinema.ipa` on a Mac. GitHub does this on every change and puts it in the `build-output` branch.
- `test/run.sh` runs the app's self-test in the iPad simulator, using generated videos only.
- `pc/Start Kinema PC Server.bat` runs TorrServer on Windows and shares it over Tailscale.
- `scripts/torrserver-restart.patch` is the one change made to TorrServer.

mpv and FFmpeg are LGPL and TorrServer is GPL 3.0. If you give the app to other people, those licences apply, including sharing the source.
