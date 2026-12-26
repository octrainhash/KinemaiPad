# Kinema for iPad

A new iPad app based on Kinema's icon and components: VLC playback, TorrServer running on the device, and smooth motion made with Metal.

## Get the IPA
1. Put this folder in a **private** GitHub repository.
2. The "Build IPA" action runs by itself. When it finishes, open it and download `Kinema-ipa`.
3. Unzip it, then install `Kinema.ipa` from Windows with Sideloadly and your Apple ID.

On a Mac with Xcode, run `./scripts/build.sh` instead. The result is `build/Kinema.ipa`.

Needs iPadOS 18 or later.

## Sound during smooth motion
Smooth motion only adds pictures. VLC's audio resampler, which speeds sound up to catch up after buffering, is turned off, and the audio delay is fixed before playback starts.

## Licences
VLCKit is LGPL 2.1 and TorrServer is GPL 3.0. If you give the app to other people, those licences apply, including sharing the source.

While Kinema is open, TorrServer can also be reached by other devices on the same Wi-Fi at port 8090.
