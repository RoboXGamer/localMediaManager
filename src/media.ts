export const sourceNames = {
  youtube: "YouTube",
  youtube_music: "YouTube Music",
  instagram: "Instagram",
  spotify: "Spotify",
} as const;

export const formats = { video: "Video or photo", mp3: "MP3", m4a: "M4A", flac: "FLAC" } as const;
export type Format = keyof typeof formats;
export type Browser = "chrome" | "edge" | "firefox" | "";
export type MediaKind = "video" | "photo" | "track";

export type Item = {
  key: string;
  title: string;
  kind: MediaKind;
  byline: string | null;
  thumbnail: string | null;
  duration: number | null;
};

export type Preview = {
  title: string;
  platform: keyof typeof sourceNames;
  source: string;
  collection: boolean;
  items: Item[];
};

export type MediaRecord = {
  key: string;
  title: string;
  byline: string | null;
  kind: MediaKind;
  format: Format;
  file: string;
  lyrics: string | null;
  note: string | null;
};

export type Playlist = { title: string; url: string; format: Format; file: string; count: number };
export type Library = { records: MediaRecord[]; playlists: Playlist[] };
export type Playback = { url: string; lyrics: string | null };
type Progress = { id: number; current: number; total: number; title: string };
type Sync = { playlist: Playlist; added: number; failed: number; first_error: string | null };
type Request = ({ action: "resolve"; url: string } | { action: "download"; url: string; key: string; format: Format }
  | { action: "sync"; url: string; format: Format }) & { browser: Browser | null }
  | { action: "library" }
  | { action: "playback"; key: string; format: Format };
type Reply = {
  id: number; preview?: Preview; record?: MediaRecord; failure?: string; library?: Library;
  playback?: Playback; sync?: Sync; destination?: string;
};

declare global {
  interface Window {
    __electrobunSendToHost?: (message: unknown) => void;
    receiveMediaReply?: (reply: Reply) => void;
    receiveMediaProgress?: (progress: Progress) => void;
  }
}

let nextId = 0;
let pending: { id: number; receive: (reply: Reply) => void; progress?: (event: Progress) => void } | undefined;
const timeouts = { resolve: 150_000, download: 2_200_000, sync: 2_200_000, playback: 120_000, library: 20_000 };

window.receiveMediaReply = reply => {
  if (pending?.id === reply.id) pending.receive(reply);
};
window.receiveMediaProgress = event => {
  if (pending?.id === event.id) pending.progress?.(event);
};

async function send(request: Request, progress?: (event: Progress) => void): Promise<Reply> {
  const bridge = window.__electrobunSendToHost;
  if (!bridge) throw new Error("Open the Windows desktop app to preview and download media.");
  if (pending) throw new Error("Wait for the current request to finish.");
  const id = ++nextId;
  return new Promise((resolve, reject) => {
    const expired = () => {
      pending = undefined;
      reject(new Error("The desktop downloader did not respond. Try again."));
    };
    let timeout = window.setTimeout(expired, timeouts[request.action]);
    pending = {
      id,
      progress: event => {
        window.clearTimeout(timeout);
        timeout = window.setTimeout(expired, timeouts[request.action]);
        progress?.(event);
      },
      receive: reply => {
        window.clearTimeout(timeout);
        pending = undefined;
        if (reply.failure) reject(new Error(reply.failure));
        else resolve(reply);
      },
    };
    try {
      bridge({ ...request, id });
    } catch (error) {
      window.clearTimeout(timeout);
      pending = undefined;
      reject(error);
    }
  });
}

export async function resolveMedia(url: string, browser: Browser): Promise<Preview> {
  const reply = await send({ action: "resolve", url, browser: browser || null });
  if (!reply.preview) throw new Error("The link returned no media.");
  return reply.preview;
}

export async function downloadMedia(url: string, item: Item, format: Format, browser: Browser): Promise<MediaRecord> {
  const reply = await send({ action: "download", url, key: item.key, format, browser: browser || null });
  if (!reply.record) throw new Error("The downloader did not return a file.");
  return reply.record;
}

export async function syncMedia(url: string, format: Format, browser: Browser, progress: (event: Progress) => void) {
  const reply = await send({ action: "sync", url, format, browser: browser || null }, progress);
  if (!reply.sync || !reply.library || !reply.preview) throw new Error("The playlist sync did not return a result.");
  return { result: reply.sync, library: reply.library, preview: reply.preview };
}

export async function loadLibrary() {
  const reply = await send({ action: "library" });
  if (!reply.library) throw new Error("The local library could not be loaded.");
  return { library: reply.library, destination: reply.destination };
}

export async function playMedia(record: MediaRecord) {
  const reply = await send({ action: "playback", key: record.key, format: record.format });
  if (!reply.playback) throw new Error("The file could not be opened for playback.");
  return reply.playback;
}
