# Local Media Manager

A local media downloader with a Zig 0.17.0 main process, Electrobun 2.0.6, and Solid 2.0.3. Electrobun hosts the UI in the system WebView2 runtime on Windows. Vite uses Solid's native Rust JSX compiler at build time.

Paste a YouTube, YouTube Music, Spotify, or Instagram link to load its preview automatically. Choose Video or Audio when both are available, select a format, then download. In **Downloads**, each row shows its progress and actions.

The app lists the resolutions reported by the provider. Playlist items can have individual formats and resolutions. Video streams are copied when they are compatible with the selected container and encoded when required.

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

Downloads go to the Windows Downloads folder under `Local Media Manager`. Provider access and metadata availability depend on the source. Spotify access uses the local spotDL configuration, and Spotify's development-mode API can require a Premium app owner.

## Run locally

Use Windows x64 with WebView2, Node.js 22.12 or newer, pnpm, Zig 0.17.0, and Hutch 0.29.0. [FFmpeg and FFprobe](https://ffmpeg.org/download.html), Node, and Windows curl should be on PATH. Use a current yt-dlp installation with EJS for YouTube. The Zig host searches for the downloader executables in the app-specific `%LOCALAPPDATA%\LocalMediaManager\tools` directory, the default uv tool bin at `%USERPROFILE%\.local\bin`, and PATH.

```powershell
uv tool install 'yt-dlp[default]'
uv tool install gallery-dl
uv tool install spotdl --python 3.12
```

If spotDL needs Spotify authorization, configure it using its [local configuration](https://spotdl.github.io/spotify-downloader/usage/#config-file). If Hutch was installed without modifying PATH, run `$env:Path = "$env:USERPROFILE\.hutch\bin;" + $env:Path` in the shell where you package the app.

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

The installer ZIP is also available under `artifacts/`.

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
