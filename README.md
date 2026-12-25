# Streamify

Streamify is a SwiftUI iOS app for finding, streaming and downloading movies and TV shows.

Or more correctly a vibecoded slop app that looks kinda cool

It needs iOS 15 or newer. Liquid Glass shows up on iOS 26, older versions get dark blur instead.

## What You Need

- A [TMDB API key](https://www.themoviedb.org/settings/api) for the library.
- An account at a debrid service, like [TorBox](https://torbox.app), for streaming and downloads. The streams are found with Torrentio.

The app asks for both on the first start and checks that they work.

Intro and credits times come from [IntroDB](https://introdb.app/).

## Screenshots

Home                             |  Movie card
:-------------------------------:|:-------------------------------:
![](screenshots/screenshot1.PNG) | ![](screenshots/screenshot2.PNG)

## Playback

Everything plays with mpv, using [edde746/MPVKit](https://github.com/edde746/MPVKit) because that fork supports HDR and Spatial Audio.

Videos are fetched over several connections at once, both for streaming and for downloads.

## Build

```bash
./scripts/xtool-build.sh          # builds xtool/Streamify.app
./scripts/xtool-build.sh --ipa    # also makes xtool/Streamify.ipa
./scripts/xtool-install.sh        # builds and installs over USB
```

These make optimized builds. For a quicker one while working on the code, add `--configuration debug` to the first.

This app was made to be built with xtool, of course you can generate an xcodeproj to make it build with Xcode as well (check out build workflow).

The script downloads the MPVKit files with curl first. On WSL, SwiftPM crashes when it does that itself:

```
FoundationNetworking/EasyHandle.swift: Fatal error:
'try!' expression unexpectedly raised an error: Error Domain=libcurl.Easy Code=43
```

## Code

- `Sources/Streamify` has the app, sorted by screen.
- `Core` has everything without a screen: the database, TMDB, Torrentio and the downloader. Its tests also run on Linux with `./scripts/test-core.sh`.

## Licence

Streamify is licensed under the [GPL-3.0](LICENSE), the same as the MPVKit fork it uses.
