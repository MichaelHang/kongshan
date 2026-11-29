# Kongshan (空山)

[中文 README](README.md)

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white) ![Swift 5](https://img.shields.io/badge/Swift-5-orange?logo=swift) ![MIT](https://img.shields.io/badge/license-MIT-2F7D6A) ![Universal](https://img.shields.io/badge/Intel%20%2B%20Apple%20Silicon-universal-2F7D6A) ![Local only](https://img.shields.io/badge/network-none-7B6A55)

A native macOS player built for **listening to local music, quietly**.

> No discovery feed, no recommendations, no account, no network calls.
> Import a local folder, pick a record from the shelf, and let the music do the rest.

---

## Why Kongshan

- **Native and light** — SwiftUI + AppKit + AVAudioEngine, no Electron, no embedded browser.
- **A record shelf** — Browse your library like physical vinyl, in Songs / Albums / Artists modes. Pick one and its cover flies onto the turntable; the playing record stays highlighted.
- **Actually in the background** — A compact Mini card stays on desktop, with global Space / ⌘← / ⌘→ controls, media keys, and headphone remote support.
- **Lyrics, offline** — Same-name `.lrc` files first, UTF-8 with GB18030 / GBK fallback, current line highlighted in amber. Never fetched from the internet.
- **Plays what you have** — Formats AVFoundation can't open (ape / wma / ogg / opus, etc.) are transcoded to ALAC in the background by your local ffmpeg.
- **Easy on the eyes** — Restrained layout for vinyl, cover, lyrics, and transport; ambient glow follows the cover color; respects Reduce Motion.
- **Chinese-friendly** — Repairs GBK-mojibake metadata during scanning and indexing.
- **Entirely local** — Library, lyrics, and settings stay on your Mac. No account, no telemetry, no online dependencies.

---

## Features

### Library and record shelf

- Drag in files or folders for recursive scanning of tags, artwork, and duration; imported folders are remembered and rescanned incrementally on launch.
- Three browse modes: Songs / Albums / Artists, with drill-down into album and artist track lists.
- Search, sort, and click-to-play; the playing record is highlighted and raised.
- Remembers the last queue, current track, playback position, and volume.

### Playback, media center, and Mini card

- Three playback modes: repeat all / repeat one / shuffle.
- Integrates `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter`: Control Center, keyboard media keys, and headphone remote can all skip tracks and scrub.
- Mini card at 420×78: cover, title, play button, repeat-mode button, and a thin progress line along the bottom. Click the card to return to the main window.
- Playback continues after the main window closes; clicking the Dock icon in Mini mode does not resurrect the main window.
- Honors system Reduce Motion with heavily reduced animation.

### Lyrics

- Automatic same-name `.lrc` detection in the audio file's directory, UTF-8 first with GB18030 / GBK fallback.
- Main window splits vinyl and four lyric lines; the current line is highlighted, others fade, with a fade-in on track change.
- Parsed lyrics cached locally; no online lyric service.

### Artwork and transcoding

- Covers downsampled and cached at display size; non-square artwork cropped to a square.
- Unsupported formats are transcoded to ALAC (`.m4a`) in the background on first play, with the result cached and invalidated when the source changes.
- Already-cached tracks no longer require ffmpeg.

---

## Supported formats

| Category | Formats | Dependency |
| --- | --- | --- |
| Native | mp3 / m4a / m4r / aac / wav / aiff / aif / flac / mp4 / alac | None, played directly via AVAudioEngine |
| Transcoded | ape / wma / ogg / oga / opus / wv / tta / dsf / dff | Requires `ffmpeg` installed locally (CLI) |

ffmpeg lookup order: custom path in Settings → `/usr/local/bin`, `/opt/homebrew/bin`, `/opt/local/bin` → the `PATH` environment variable. Without ffmpeg, native formats still play; only transcoded formats become unavailable.

---

## Build from source

Requires **macOS 14.0+** and Xcode. No SwiftPM, XcodeGen, or other dependency managers.

```bash
git clone https://github.com/MichaelHang/kongshan.git
cd kongshan
open Kongshan.xcodeproj
```

Select the `Kongshan` scheme in Xcode and press ⌘R. Command-line build:

```bash
xcodebuild -project Kongshan.xcodeproj -scheme Kongshan -configuration Debug build
```

---

## Usage and shortcuts

- **Import music**: ⌘O, or drag files / folders into the main window. On first launch you are prompted to choose a music folder.
- **Record shelf**: ⌘K opens it; switch between Songs / Albums / Artists and click to play.
- **Mini card**: toggle via the button at the bottom right of the main window; click the card itself to return.
- **Lyrics**: place a same-name `.lrc` next to the audio file for automatic detection.

| Shortcut | Action |
| --- | --- |
| `Space` | Play / pause |
| `⌘←` / `⌘→` | Previous / next track |
| `⌘K` | Open the record shelf |
| `⌘O` | Import music |
| `Esc` | Close the record shelf |

---

## Data directory

Everything lives in `~/Library/Application Support/Kongshan/`:

```
Kongshan/
├── library.json        library index
├── playlists.json      playlists
├── settings.json       preferences and last playback state
├── covers/             downsampled cover cache
├── lyrics/             parsed lyrics cache
└── transcode/          transcoded ALAC cache
```

Index writes are atomic and keep a `.bak` backup, so one corrupt file cannot affect the others.

---

## Project structure

```
Kongshan/        App layer: SwiftUI views, window controllers, global state model
KongshanCore/    Domain layer: library scanning, metadata, playback, lyrics, transcoding, settings
Kongshan.xcodeproj
```

Playback is built on `AVAudioEngine` / `AVAudioPlayerNode`; the media center uses `MediaPlayer`.

---

## License

MIT License. See [LICENSE](LICENSE).
