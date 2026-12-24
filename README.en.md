# Kongshan (空山)

[中文 README](README.md)

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white) ![Swift 5](https://img.shields.io/badge/Swift-5-orange?logo=swift) ![MIT](https://img.shields.io/badge/license-MIT-2F7D6A) ![Universal](https://img.shields.io/badge/Intel%20%2B%20Apple%20Silicon-universal-2F7D6A) ![Local only](https://img.shields.io/badge/network-none-7B6A55)

A native macOS player built for **listening to local music, quietly**.

> No discovery feed, no recommendations, no account, no network calls.
> Import a local folder, pick a record from the shelf, and let the music do the rest.

| Main window | Record shelf |
| --- | --- |
| ![Main window](docs/screenshot-main.png) | ![Record shelf](docs/screenshot-shelf.png) |

---

## Why Kongshan

- **Native and light** — SwiftUI + AppKit + AVAudioEngine, no Electron, no embedded browser.
- **A record shelf** — Browse your library like physical vinyl, in Songs / Albums / Artists modes. Pick one and its cover flies onto the turntable; the playing record stays highlighted.
- **Actually in the background** — A compact Mini card stays on desktop, with Space / ⌘← / ⌘→ shortcuts, plus global media keys and headphone remote support.
- **Lyrics, offline** — Same-name `.lrc` files first, UTF-8 with GB18030 / GBK fallback, current line highlighted in amber. Never fetched from the internet.
- **Plays what you have** — Formats AVFoundation can't open (ape / wma / ogg / opus, etc.) are transcoded to ALAC in the background by your local ffmpeg.
- **Easy on the eyes** — Restrained layout for vinyl, cover, lyrics, and transport; ambient glow follows the cover color; respects Reduce Motion.
- **Chinese-friendly** — Repairs GBK-mojibake metadata during scanning and indexing.
- **Entirely local** — Library, lyrics, and settings stay on your Mac. No account, no telemetry, no online dependencies.

---

## Features

### Library and record shelf

- Drag in files or folders for recursive scanning of tags, artwork, and duration; imported folders are remembered and rescanned incrementally on launch — unchanged files are never re-read.
- Three browse modes: Songs / Albums / Artists, with drill-down into album and artist track lists.
- Search and click-to-play; the playing record is highlighted and raised.
- Remembers the last queue, current track, playback position, and volume.

### Playback, media center, and Mini card

- Three playback modes: repeat all / repeat one / shuffle.
- Integrates `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter`: Control Center, keyboard media keys, and headphone remote can all skip tracks and scrub.
- Mini card at 420×78: cover, title, play button, repeat-mode button, and a thin progress line along the bottom. Click the card to return to the main window.
- Playback continues after the main window closes; clicking the Dock icon in Mini mode does not resurrect the main window.
- Unplugging headphones (or any output change) pauses playback at the current position.
- Honors system Reduce Motion.

### Lyrics

- Automatic same-name `.lrc` detection in the audio file's directory, UTF-8 first with GB18030 / GBK fallback.
- Main window splits vinyl and six lyric lines; the current line is highlighted, others fade with distance, and a fade-in plays on track change.
- No online lyric service.

### Artwork and transcoding

- Every cover is decoded once to 300 px into a single bounded cache shared app-wide; non-square artwork cropped to a square.
- Unsupported formats are transcoded to ALAC (`.m4a`) in the background as you play them, and the next few tracks in the queue are prewarmed; the cache trims itself and never exceeds 1 GB. Cached results are invalidated when the source changes.
- Durations for fallback formats (ape / wma / …) are read with ffprobe (installed alongside ffmpeg).
- Already-cached tracks no longer require ffmpeg.

---

## Supported formats

| Category | Formats | Dependency |
| --- | --- | --- |
| Native | mp3 / m4a / m4r / aac / wav / aiff / aif / flac / mp4 / alac | None, played directly via AVAudioEngine |
| Transcoded | ape / wma / ogg / oga / opus / wv / tta / dsf / dff | Requires `ffmpeg` installed locally (CLI) |

ffmpeg lookup order: `/usr/local/bin` → `/opt/homebrew/bin` → `/opt/local/bin` → the `PATH` environment variable. Without ffmpeg, native formats still play; only transcoded formats and fallback durations become unavailable.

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

- **Import music**: ⌘O, or drag files / folders into the main window.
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
├── covers/             cover cache (copies of embedded artwork)
├── lyrics/             lyrics cache (reserved, not written in this version)
└── transcode/          transcoded ALAC cache (auto-trimmed, 1 GB cap)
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
