export const sourceNames = { youtube: "YouTube", youtube_music: "YouTube Music", instagram: "Instagram", spotify: "Spotify" } as const;
export const formats = { video: "Video or photo", mp3: "MP3", m4a: "M4A", flac: "FLAC" } as const;
export type Format = keyof typeof formats;
export type Browser = "chrome" | "edge" | "firefox" | "";
export type MediaKind = "video" | "photo" | "track";
export type OutputKind = "video" | "audio" | "image";
export type Codec = "h264" | "hevc" | "vp9" | "av1";
export type AudioCodec = "aac" | "mp3" | "opus" | "flac" | "pcm_s16le" | "vorbis";
export const containers = { video: ["mp4", "mkv", "webm", "mov"], audio: ["mp3", "m4a", "flac", "wav", "opus", "ogg", "aac"], image: ["jpg", "png", "webp"] } as const;
export type Container = (typeof containers)[OutputKind][number];
export type Profile = {
  kind: OutputKind; mode: "source" | "remux" | "encode" | "auto"; container: Container;
  video_codec: Codec; audio_codec: AudioCodec; video_id: string; audio_id: string; source_url: string;
  max_height: number; max_fps: number; height: number; fps: number; crf: number; video_kbps: number;
  audio_kbps: number; audio_vbr: number | null; sample_rate: number; channels: number; image_quality: number;
};

export function defaults(kind: OutputKind): Profile {
  return {
    kind, mode: kind === "audio" ? "encode" : "source",
    container: kind === "audio" ? "mp3" : kind === "image" ? "jpg" : "mp4",
    video_codec: "h264", audio_codec: kind === "audio" ? "mp3" : "aac",
    video_id: "", audio_id: "", source_url: "", max_height: 0, max_fps: 0,
    height: 0, fps: 0, crf: 23, video_kbps: 0, audio_kbps: 192,
    audio_vbr: null, sample_rate: 0, channels: 0, image_quality: 90,
  };
}

export type Stream = {
  format_id: string; ext: string | null; vcodec: string | null; acodec: string | null;
  width: number | null; height: number | null; fps: number | null; dynamic_range: string | null;
  language: string | null; audio_channels: number | null; abr: number | null; tbr: number | null;
  filesize: number | null; filesize_approx: number | null;
};
export type Capabilities = { source_url: string; streams: Stream[] };
export type Actual = {
  format: { format_name: string | null; size: string | null } | null;
  streams: Array<{
    codec_type: string | null; codec_name: string | null; width: number | null; height: number | null;
    avg_frame_rate: string | null; bit_rate: string | null; sample_rate: string | null; channels: number | null;
    disposition: { attached_pic: number } | null;
  }>;
};
export type Item = {
  key: string; title: string; kind: MediaKind; byline: string | null; thumbnail: string | null;
  duration: number | null; gallery: boolean;
};
export type Preview = { title: string; platform: keyof typeof sourceNames; source: string; collection: boolean; items: Item[]; capabilities: Capabilities | null };
export type MediaRecord = {
  key: string; title: string; byline: string | null; kind: MediaKind; format: Format; file: string;
  lyrics: string | null; note: string | null; profile: Profile | null; actual: Actual | null; source_info: Actual | null;
};
export type Playlist = { title: string; url: string; format: Format; file: string; count: number; profile: Profile | null };
export type Library = { records: MediaRecord[]; playlists: Playlist[] };
export type Playback = { url: string; lyrics: string | null };
export type JobState = "queued" | "running" | "completed" | "failed" | "cancelled" | "interrupted";
export type Job = {
  id: number; order: number; batch: number | null; source: string; platform: Preview["platform"];
  item: Item; settings: Profile; browser: Browser | null; state: JobState; error_text: string | null; record: MediaRecord | null;
  history_removed: boolean;
  progress: { stage: "waiting_for_download" | "resolving" | "downloading" | "waiting_for_encoder" | "converting" | "tagging"; bytes: number; total: number | null; estimated: boolean; speed: number | null; eta: number | null; fraction: number | null } | null;
};
export type Snapshot = {
  revision: number; paused: boolean; default_profile: Profile | null; jobs: Job[];
  batches: Array<{ id: number; title: string; playlist: Playlist | null; error_text: string | null }>;
};
export const emptySnapshot: Snapshot = { revision: 0, paused: false, default_profile: null, jobs: [], batches: [] };
type QueueAction = "queue_toggle" | "queue_profile" | "job_retry" | "job_cancel" | "job_reorder" | "job_remove_history";
type Request = {
  action: QueueAction | "resolve" | "inspect" | "enqueue" | "sync" | "library" | "playback" | "queue_snapshot";
  url?: string; key?: string; job?: number; jobs?: number[]; direction?: number; browser?: Browser | null;
  profile?: Profile; format?: Format; selection?: Array<{ key: string; profile?: Profile }>;
};
type Reply = { id: number; preview?: Preview; failure?: string; library?: Library; playback?: Playback; destination?: string; queue_state?: Snapshot; capabilities?: Capabilities; added?: number };
declare global {
  interface Window {
    __electrobunSendToHost?: (message: unknown) => void;
    receiveMediaReply?: (reply: Reply) => void;
    receiveLibraryChange?: () => void;
  }
}
let nextId = 0;
const pending = new Map<number, (reply: Reply) => void>();
window.receiveMediaReply = reply => pending.get(reply.id)?.(reply);

async function send(request: Request): Promise<Reply> {
  const bridge = window.__electrobunSendToHost;
  if (!bridge) throw new Error("Open the Windows desktop app to use the download engine.");
  const id = ++nextId;
  return new Promise((resolve, reject) => {
    const timeout = window.setTimeout(() => {
      pending.delete(id);
      reject(new Error("The desktop engine did not respond."));
    }, request.action === "inspect" ? 330_000 : ["resolve", "sync"].includes(request.action) ? 155_000 : 20_000);
    pending.set(id, reply => {
      window.clearTimeout(timeout);
      pending.delete(id);
      if (reply.failure) reject(new Error(reply.failure));
      else resolve(reply);
    });
    try { bridge({ ...request, id }); }
    catch (error) { window.clearTimeout(timeout); pending.delete(id); reject(error); }
  });
}

export async function resolveMedia(url: string, browser: Browser) {
  const result = (await send({ action: "resolve", url, browser: browser || null })).preview;
  if (!result) throw new Error("The link returned no media.");
  return result;
}

export async function inspectMedia(url: string, key: string, browser: Browser, job?: number) {
  const result = (await send({ action: "inspect", url, key, job, browser: browser || null })).capabilities;
  if (!result) throw new Error("The source did not report stream information.");
  return result;
}

export async function enqueueMedia(request: Omit<Request, "action">, sync = false) {
  const result = await send({ ...request, action: sync ? "sync" : "enqueue", browser: request.browser || null });
  return { added: result.added ?? 0, snapshot: result.queue_state };
}

export async function queueState() {
  const result = (await send({ action: "queue_snapshot" })).queue_state;
  if (!result) throw new Error("Could not load the download queue.");
  return result;
}

export async function queueCommand(action: QueueAction, fields: Omit<Request, "action">) {
  return (await send({ ...fields, action })).queue_state;
}

export async function loadLibrary() {
  const result = await send({ action: "library" });
  if (!result.library) throw new Error("Could not load the local library.");
  return { library: result.library, destination: result.destination };
}

export async function playMedia(record: MediaRecord) {
  const result = (await send({ action: "playback", key: record.key, format: record.format })).playback;
  if (!result) throw new Error("Could not open the file for playback.");
  return result;
}

export function fileSize(size: number) {
  if (!Number.isFinite(size) || size < 0) return "Unavailable";
  if (size < 1024) return `${size} B`;
  if (size < 1024 ** 2) return `${(size / 1024).toFixed(1)} KiB`;
  if (size < 1024 ** 3) return `${(size / 1024 ** 2).toFixed(1)} MiB`;
  return `${(size / 1024 ** 3).toFixed(2)} GiB`;
}
