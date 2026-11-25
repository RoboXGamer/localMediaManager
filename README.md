# Local Media Manager

A Windows desktop app for downloading video, audio, and images from links and playing the saved media offline. Preview a link, pick a format and quality, and follow its progress in the download queue.

## Download and run

1. Download the [Windows x64 portable ZIP](https://github.com/RoboXGamer/localMediaManager/releases/download/v0.0.1/LocalMediaManager-v0.0.1-windows-x64-portable.zip).
2. Extract the entire archive and run `LocalMediaManager\bin\launcher.exe`. It launches directly from the extracted folder.
3. Install the external tools for the sources you use, then reopen the app.

The desktop app uses the Microsoft Edge WebView2 Runtime. For downloads and media processing, put [FFmpeg and FFprobe](https://ffmpeg.org/download.html), Node.js 22.12 or newer, and Windows `curl.exe` on `PATH`. The provider tools can be installed separately with [uv](https://docs.astral.sh/uv/getting-started/installation/).

```powershell
uv tool install 'yt-dlp[default]'         # YouTube and YouTube Music
uv tool install gallery-dl               # Instagram photos and carousels
uv tool install spotdl --python 3.12      # Spotify track matching
```

The app discovers the provider tools in `%LOCALAPPDATA%\LocalMediaManager\tools`, `%USERPROFILE%\.local\bin`, and `PATH`. Downloaded files go into `Local Media Manager` in your Windows Downloads folder.

## What it does

Paste a YouTube, YouTube Music, Spotify, or Instagram link. The preview loads automatically, and you can pick video or audio where the source offers both. Playlist items can have individual formats and resolutions. The app copies compatible streams into the selected container and encodes when required.

| Media | Containers | Quality controls |
| --- | --- | --- |
| Video | MP4, MKV, WebM, MOV, original | Available source resolutions |
| Audio | MP3, M4A, FLAC, WAV, Opus, Ogg, AAC | Bitrate for lossy formats |
| Image | JPEG, PNG, WebP, original | Format |

Pausing the queue interrupts active subprocesses and holds waiting jobs. Resuming uses partial files when the downloader supports it. The scheduler persists queue settings, jobs, and history in app-scoped SQLite. It allows two transfers and one encoder at a time.

- **YouTube and YouTube Music** use yt-dlp for single videos, tracks, and lists.
- **Instagram** uses gallery-dl for photos and mixed carousels, with a yt-dlp video fallback. Browser sessions are off by default. Choose Chrome, Edge, or Firefox only when the source requires your sign-in.
- **Spotify** uses spotDL to resolve tracks, albums, and playlists, then match selected tracks against YouTube Music. The app keeps Spotify's title, artists, album, track and disc numbers, artwork, and available tags.
- **Audio post-processing** crops downloaded artwork to 1000 × 1000 and fetches available lyrics from LRCLIB. Synced lyrics are saved to `.lrc`. MP3 also gets an ID3v2.4 SYLT frame when timestamps are available.
- **Local library** watches the download folder and its subfolders for changes. It lists supported media and playlists on disk, including files added outside the app, and uses its app-scoped metadata index for titles and source links. Sync refreshes a source collection, skips files already on disk, and writes an ordered M3U8 under `Playlists`.

Provider access and metadata availability depend on the source. If spotDL needs Spotify authorization, see the [spotDL configuration guide](https://spotdl.github.io/spotify-downloader/usage/#config-file).

## Architecture

The Solid 2 and TypeScript UI is bundled by Vite and runs in Windows WebView2. Electrobun hosts the native Zig process and bridges UI commands to the download engine. SQLite stores queue settings, jobs, and history locally. The library reads media and playlists from disk and watches the download folder for changes.

## Build from source

Use Windows x64, Node.js 22.12 or newer, pnpm, Zig 0.17.0, and Hutch 0.29.0. The project pins Electrobun 2.0.6. If Hutch was installed without modifying `PATH`, run `$env:Path = "$env:USERPROFILE\.hutch\bin;" + $env:Path` before packaging.

```powershell
pnpm install --frozen-lockfile
pnpm check
pnpm dev
```

`pnpm dev` serves the Solid UI in a browser. Link resolution and downloads run through Zig in the packaged app.

```powershell
pnpm package
New-Item -ItemType Directory -Force build/portable | Out-Null
tar -xf artifacts/stable-win-x64-LocalMediaManager.tar.zst -C build/portable
& ./build/portable/LocalMediaManager/bin/launcher.exe
```

## Project layout

- `src/main.zig` starts the native event loop and opens a window with the bundled UI.
- `src/bridge.zig` dispatches UI commands through the local WebView bridge. `src/queue.zig` owns scheduling, job lifecycle, SQLite persistence, and serialized library writes.
- `src/router.zig` and `src/extractors.zig` canonicalize URLs and normalize provider data.
- `src/matcher.zig` resolves a Spotify track to a YouTube Music candidate through spotDL.
- `src/profile.zig`, `src/downloader.zig`, and `src/export.zig` select source streams, transfer them, and create and probe the requested file.
- `src/postprocess.zig` and `src/store.zig` handle artwork, tags, synced lyrics, playlist export, and the local library.
- `src/index.tsx`, `src/quality.tsx`, `src/downloads.tsx`, `src/library.tsx`, and `src/media.ts` implement the Solid downloader, format inspector, queue workspace, offline player, and bridge client.
- [Downloader design mockup](design/downloader-mockup.png) shows the selection and output layout.
- `build.zig`, `hutch.config.ts`, and `electrobun.config.ts` configure the native build and desktop package.
- `vite.config.ts` bundles the renderer so Electrobun can serve it from the app package.
