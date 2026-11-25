import MusicNote01Icon from "@hugeicons/core-free-icons/MusicNote01Icon";
import Video01Icon from "@hugeicons/core-free-icons/Video01Icon";
import { createMemo, For, Show } from "solid-js";
import { Icon } from "./icon";
import { containers, defaults, type AudioCodec, type Capabilities, type Codec, type Container, type OutputKind, type Profile } from "./media";

const videoNames: Record<Codec, string> = { h264: "H.264 / AVC", hevc: "H.265 / HEVC", vp9: "VP9", av1: "AV1" };
const audioNames: Record<AudioCodec, string> = { aac: "AAC", mp3: "MP3", opus: "Opus", flac: "FLAC", pcm_s16le: "PCM signed 16-bit", vorbis: "Vorbis" };
const audioForContainer: Partial<Record<Container, AudioCodec>> = { mp3: "mp3", m4a: "aac", aac: "aac", flac: "flac", wav: "pcm_s16le", opus: "opus", ogg: "vorbis" };
const mediaNames = { video: "Video", audio: "Audio", image: "Image" };

export function downloadProfile(kind: OutputKind): Profile {
  return { ...defaults(kind), mode: kind === "video" ? "auto" : kind === "audio" ? "encode" : "source" };
}
export function profileLabel(profile: Profile) {
  const container = profile.container.toUpperCase();
  const encoding = profile.mode === "remux" ? "Stream copy" : profile.kind === "video" ?
    videoNames[profile.video_codec] : profile.kind === "audio" ? audioNames[profile.audio_codec] : "Re-encode";
  const output = profile.mode === "source" ? "Original" : profile.mode === "auto" ? container : encoding === container ? container : `${container} · ${encoding}`;
  const limit = profile.height || profile.max_height;
  const rate = profile.kind === "audio" && profile.mode === "encode" && profile.audio_codec !== "flac" && profile.audio_codec !== "pcm_s16le" ?
    profile.audio_vbr !== null ? `VBR ${profile.audio_vbr}` : profile.audio_kbps ? `${profile.audio_kbps} kb/s` : null : null;
  return [profile.kind === "audio" ? "Audio" : profile.kind === "image" ? "Image" : "Video", output,
    limit ? `${profile.height ? "" : "≤ "}${limit}p` : null, rate].filter(Boolean).join(" · ");
}

export function DownloadOptions(props: {
  profile: Profile; set: (profile: Profile) => void; kinds: readonly OutputKind[]; capabilities?: Capabilities; loading?: boolean; disabled?: boolean;
}) {
  const update = (patch: Partial<Profile>) => props.set({ ...props.profile, ...patch });
  const resolutions = createMemo(() => {
    const labels = new Map<number, string>();
    for (const stream of props.capabilities?.streams ?? []) {
      if (!stream.height || stream.height > 8640 || !stream.vcodec || stream.vcodec === "none") continue;
      labels.set(stream.height, stream.width && stream.width < stream.height ? `${stream.width} × ${stream.height}` : `${stream.height}p`);
    }
    return [...labels.entries()].sort(([a], [b]) => b - a);
  });
  const format = () => props.profile.mode === "source" ? "original" : props.profile.container;
  const lossy = () => props.profile.kind === "audio" && props.profile.mode !== "source" &&
    props.profile.container !== "flac" && props.profile.container !== "wav";
  const rates = () => {
    const choices = props.profile.container === "ogg" ? [96, 128, 192, 256] : [96, 128, 192, 256, 320];
    const current = props.profile.audio_kbps;
    return current && !choices.includes(current) ? [...choices, current].sort((a, b) => a - b) : choices;
  };

  function chooseFormat(value: string) {
    const kind = props.profile.kind;
    if (value === "original") {
      update({ mode: "source", video_id: "", audio_id: "", source_url: "" });
      return;
    }
    const container = value as Container;
    update({
      container, mode: kind === "video" ? "auto" : "encode",
      video_codec: container === "webm" ? "vp9" : "h264",
      audio_codec: kind === "audio" ? audioForContainer[container] ?? "aac" : container === "webm" ? "opus" : "aac",
      video_id: "", audio_id: "", source_url: "", height: 0, fps: 0, max_fps: 0, crf: 23, video_kbps: 0,
      audio_kbps: 192, audio_vbr: null, sample_rate: 0, channels: 0, image_quality: 90,
    });
  }

  return <fieldset class="download-options" disabled={props.disabled} aria-label="Download format">
    <Show when={props.kinds.length > 1}>
      <div class="media-switch" role="radiogroup" aria-label="Media type">
        <For each={props.kinds}>{kind => <label class="media-key">
          <input type="radio" name="download-media-type" value={kind} checked={props.profile.kind === kind}
            onChange={() => props.set(downloadProfile(kind))} />
          <span><Icon icon={kind === "video" ? Video01Icon : MusicNote01Icon} />{mediaNames[kind]}</span>
        </label>}</For>
      </div>
    </Show>
    <div class="download-selects">
      <label>Format<select value={format()} onChange={event => chooseFormat(event.currentTarget.value)}>
        <Show when={props.profile.kind !== "audio" || props.profile.mode === "source"}><option value="original">Original</option></Show>
        <For each={containers[props.profile.kind]}>{container => <option value={container}>{container === "jpg" ? "JPEG" : container.toUpperCase()}</option>}</For>
      </select></label>
      <Show when={props.profile.kind === "video" && (props.loading || resolutions().length || props.profile.max_height)}>
        <label>Quality<select value={String(props.profile.max_height)} disabled={props.loading || !resolutions().length}
          onChange={event => update({ max_height: Number(event.currentTarget.value), height: 0, video_id: "", audio_id: "", source_url: "" })}>
          <option value="0">{props.loading ? "Checking…" : "Best available"}</option>
          <Show when={props.profile.max_height && !resolutions().some(([height]) => height === props.profile.max_height)}>
            <option value={props.profile.max_height}>Up to {props.profile.max_height}p</option>
          </Show>
          <For each={resolutions()}>{([height, label]) => <option value={height}>{label}</option>}</For>
        </select></label>
      </Show>
      <Show when={lossy()}>
        <label>Bitrate<select value={props.profile.audio_vbr !== null ? "vbr" : String(props.profile.audio_kbps)} onChange={event => update({ audio_kbps: Number(event.currentTarget.value), audio_vbr: null })}>
          <Show when={props.profile.audio_vbr !== null}><option value="vbr">VBR {props.profile.audio_vbr}</option></Show>
          <Show when={!props.profile.audio_kbps}><option value="0">Automatic</option></Show>
          <For each={rates()}>{rate => <option value={rate}>{rate} kb/s</option>}</For>
        </select></label>
      </Show>
    </div>
  </fieldset>;
}
