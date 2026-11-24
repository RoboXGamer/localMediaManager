import { Collapsible, CollapsiblePanel, CollapsibleTrigger } from "@ui-sdk/solid/collapsible";
import { For, Show } from "solid-js";
import { containers, defaults, fileSize, type Actual, type AudioCodec, type Capabilities, type Codec, type Container, type OutputKind, type Profile, type Stream } from "./media";

const videoNames: Record<Codec, string> = { h264: "H.264 / AVC", hevc: "H.265 / HEVC", vp9: "VP9", av1: "AV1" };
const audioNames: Record<AudioCodec, string> = { aac: "AAC", mp3: "MP3", opus: "Opus", flac: "FLAC", pcm_s16le: "PCM signed 16-bit", vorbis: "Vorbis" };
const audioForContainer: Partial<Record<Container, AudioCodec>> = { mp3: "mp3", m4a: "aac", aac: "aac", flac: "flac", wav: "pcm_s16le", opus: "opus", ogg: "vorbis" };
const heights = [0, 144, 240, 360, 480, 720, 1080, 1440, 2160, 4320];
const fpsValues = [0, 24, 25, 30, 48, 50, 60, 120];
const rateValues = [0, 22050, 32000, 44100, 48000, 88200, 96000, 192000];
const videoOptions = (container: Container): Codec[] => container === "webm" ? ["vp9", "av1"] : container === "mkv" ? ["h264", "hevc", "vp9", "av1"] : ["h264", "hevc", "av1"];
const audioOptions = (kind: OutputKind, container: Container): AudioCodec[] =>
  kind === "audio" ? [audioForContainer[container] ?? "aac"] : container === "webm" ? ["opus", "vorbis"] :
    container === "mkv" ? ["aac", "opus", "flac", "mp3", "vorbis", "pcm_s16le"] : ["aac"];

function hasVideo(stream: Stream) { return !!stream.vcodec && stream.vcodec !== "none" && !!stream.height; }
function hasAudio(stream: Stream) { return !!stream.acodec && stream.acodec !== "none"; }

export function streamSpec(stream: Stream) {
  const size = stream.filesize ? fileSize(stream.filesize) : stream.filesize_approx ? `≈ ${fileSize(stream.filesize_approx)}` : null;
  return [
    stream.format_id, stream.ext?.toUpperCase(), stream.height ? `${stream.height}p` : null,
    stream.fps ? `${stream.fps} fps` : null, stream.dynamic_range, hasVideo(stream) ? stream.vcodec : null,
    hasAudio(stream) ? stream.acodec : null, stream.language, stream.audio_channels ? `${stream.audio_channels} ch` : null,
    stream.abr || stream.tbr ? `${Math.round(stream.abr || stream.tbr || 0)} kb/s` : null, size,
  ].filter(Boolean).join(" · ");
}

export function profileLabel(profile: Profile) {
  const container = profile.container.toUpperCase();
  const encoding = profile.mode === "remux" ? "Stream copy" : profile.kind === "video" ?
    videoNames[profile.video_codec] : profile.kind === "audio" ? audioNames[profile.audio_codec] : "Re-encode";
  const output = profile.mode === "source" ? "Source format" : encoding === container ? container : `${container} · ${encoding}`;
  const limit = profile.height || profile.max_height;
  const rate = profile.kind === "audio" && profile.mode === "encode" && profile.audio_codec !== "flac" && profile.audio_codec !== "pcm_s16le" ?
    profile.audio_vbr !== null ? `VBR ${profile.audio_vbr}` : profile.audio_kbps ? `${profile.audio_kbps} kb/s` : null : null;
  return [profile.kind === "audio" ? "Audio" : profile.kind === "image" ? "Image" : "Video", output,
    limit ? `${profile.height ? "" : "≤ "}${limit}p` : null, rate].filter(Boolean).join(" · ");
}

export function actualLabel(actual: Actual | null | undefined) {
  if (!actual?.streams.length) return "Unavailable";
  const parts = actual.streams.filter(stream => !stream.disposition?.attached_pic).map(stream => [
    stream.codec_name?.toUpperCase(), stream.width && stream.height ? `${stream.width} × ${stream.height}` : null,
    stream.sample_rate ? `${Number(stream.sample_rate) / 1000} kHz` : null, stream.channels ? `${stream.channels} ch` : null,
    stream.bit_rate ? `${Math.round(Number(stream.bit_rate) / 1000)} kb/s` : null,
    stream.avg_frame_rate && !["0/0", "0/1"].includes(stream.avg_frame_rate) ? `${stream.avg_frame_rate} fps` : null,
  ].filter(Boolean).join(" "));
  const size = actual.format?.size ? fileSize(Number(actual.format.size)) : null;
  const container = actual.format?.format_name;
  const duplicate = container && actual.streams.some(stream => stream.codec_name === container);
  return [duplicate ? null : container, ...parts, size].filter(Boolean).join(" · ") || "Unavailable";
}

function NumberField(props: { label: string; value: number; min?: number; max: number; disabled?: boolean; set: (value: number) => void }) {
  return <label>{props.label}<input type="number" value={props.value} min={props.min ?? 0} max={props.max} disabled={props.disabled}
    onChange={event => {
      const value = event.currentTarget.valueAsNumber;
      props.set(Number.isFinite(value) ? Math.max(props.min ?? 0, Math.min(props.max, Math.round(value))) : props.min ?? 0);
    }} /></label>;
}

export function ProfileEditor(props: {
  profile: Profile; set: (profile: Profile) => void; kinds: readonly OutputKind[]; capabilities?: Capabilities;
  load?: () => void; loading?: boolean; disabled?: boolean; batch?: boolean; embeddedAudio?: boolean;
}) {
  const update = (patch: Partial<Profile>) => props.set({ ...props.profile, ...patch });
  const video = () => props.capabilities?.streams.filter(hasVideo).reverse() ?? [];
  const audio = () => props.capabilities?.streams.filter(stream => hasAudio(stream) && !hasVideo(stream)).reverse() ?? [];
  const selectedVideo = () => video().find(stream => stream.format_id === props.profile.video_id);
  const selectedAudio = () => audio().find(stream => stream.format_id === props.profile.audio_id);
  const reencode = () => props.profile.mode === "encode";
  const isVideo = () => props.profile.kind === "video";
  const isAudio = () => props.profile.kind === "audio";
  const isImage = () => props.profile.kind === "image";
  const lossyAudio = () => props.profile.audio_codec !== "flac" && props.profile.audio_codec !== "pcm_s16le";
  function chooseContainer(container: Container) {
    const videos = videoOptions(container);
    const audios = audioOptions(props.profile.kind, container);
    update({
      container, video_codec: videos.includes(props.profile.video_codec) ? props.profile.video_codec : videos[0],
      audio_codec: audios.includes(props.profile.audio_codec) ? props.profile.audio_codec : audios[0],
      audio_vbr: null,
    });
  }

  return <fieldset class="quality-fields" disabled={props.disabled}>
    <legend>Output</legend>
    <div class="form-grid">
      <label>Media type<select value={props.profile.kind} onChange={event => props.set(defaults(event.currentTarget.value as OutputKind))}>
        <For each={props.kinds}>{kind => <option value={kind}>{kind === "video" ? "Video" : kind === "audio" ? "Audio" : "Image"}</option>}</For>
      </select></label>
      <label>Processing<select value={props.profile.mode} onChange={event => update({ mode: event.currentTarget.value as Profile["mode"] })}>
        <option value="source" disabled={isAudio() && props.embeddedAudio}>Source format</option>
        <Show when={!isImage()}><option value="remux">Remux (stream copy)</option></Show>
        <option value="encode">Re-encode</option>
      </select></label>
      <Show when={props.profile.mode !== "source"}>
        <label>Container<select value={props.profile.container} onChange={event => chooseContainer(event.currentTarget.value as Container)}>
          <For each={containers[props.profile.kind]}>{container => <option value={container}>{container.toUpperCase()}</option>}</For>
        </select></label>
      </Show>
      <Show when={isVideo()}>
        <label>Maximum source resolution<select value={String(props.profile.max_height)} disabled={!!props.profile.video_id}
          onChange={event => update({ max_height: Number(event.currentTarget.value) })}>
          <For each={heights}>{value => <option value={value}>{value ? `${value}p` : "Highest available"}</option>}</For>
        </select></label>
      </Show>
    </div>
    <div class="spec-pair">
      <div><strong>Source</strong><span>{selectedVideo() ? [streamSpec(selectedVideo()!), selectedAudio() ? streamSpec(selectedAudio()!) : null].filter(Boolean).join(" + ") : isImage() ? "Original image" :
        isAudio() ? selectedAudio() ? streamSpec(selectedAudio()!) : "Highest available audio stream" :
        props.profile.max_height ? `Best available ≤ ${props.profile.max_height}p` : "Highest available video"}</span></div>
      <div><strong>Output</strong><span>{profileLabel(props.profile)}</span></div>
    </div>
    <Collapsible class="advanced">
      <CollapsibleTrigger class="quiet">Advanced format settings</CollapsibleTrigger>
      <CollapsiblePanel class="advanced-panel">
        <Show when={!props.batch && !isImage() && props.load}>
          <button type="button" class="quiet" disabled={props.loading} onClick={() => props.load?.()}>
            {props.loading ? "Reading source formats…" : props.capabilities ? "Refresh source formats" : "List source formats"}
          </button>
        </Show>
        <Show when={!props.batch && !!props.capabilities?.streams.length}>
          <div class="form-grid">
            <Show when={isVideo()}>
              <label>Video stream<select value={props.profile.video_id} onChange={event => {
                const id = event.currentTarget.value;
                const stream = video().find(value => value.format_id === id);
                update({ video_id: id, audio_id: stream && hasAudio(stream) ? "" : props.profile.audio_id, source_url: id ? props.capabilities!.source_url : props.profile.audio_id ? props.capabilities!.source_url : "" });
              }}>
                <option value="">Automatic selection</option>
                <For each={video()}>{stream => <option value={stream.format_id}>{streamSpec(stream)}</option>}</For>
              </select></label>
            </Show>
            <label>Audio stream<select value={props.profile.audio_id} disabled={!!selectedVideo() && hasAudio(selectedVideo()!)}
              onChange={event => update({ audio_id: event.currentTarget.value, source_url: event.currentTarget.value || props.profile.video_id ? props.capabilities!.source_url : "" })}>
              <option value="">Automatic selection</option>
              <For each={audio()}>{stream => <option value={stream.format_id}>{streamSpec(stream)}</option>}</For>
            </select></label>
          </div>
        </Show>
        <Show when={isVideo()}>
          <label>Maximum source frame rate<select value={String(props.profile.max_fps)} disabled={!!props.profile.video_id}
            onChange={event => update({ max_fps: Number(event.currentTarget.value) })}>
            <For each={fpsValues}>{value => <option value={value}>{value ? `${value} fps` : "No cap"}</option>}</For>
          </select></label>
        </Show>
        <Show when={reencode()}>
          <div class="form-grid">
            <Show when={isVideo()}>
              <label>Video codec<select value={props.profile.video_codec} onChange={event => update({ video_codec: event.currentTarget.value as Codec, crf: 23 })}>
                <For each={videoOptions(props.profile.container)}>{codec => <option value={codec}>{videoNames[codec]}</option>}</For>
              </select></label>
              <NumberField label="Video bitrate (kb/s, 0 = CRF)" value={props.profile.video_kbps} max={200000} set={video_kbps => update({ video_kbps })} />
              <NumberField label="CRF (lower = higher quality)" value={props.profile.crf} max={["h264", "hevc"].includes(props.profile.video_codec) ? 51 : 63} disabled={props.profile.video_kbps > 0} set={crf => update({ crf })} />
              <label>Output frame rate<select value={String(props.profile.fps)} onChange={event => update({ fps: Number(event.currentTarget.value) })}>
                <For each={fpsValues}>{value => <option value={value}>{value ? `${value} fps` : "Source frame rate"}</option>}</For>
              </select></label>
            </Show>
            <Show when={!isAudio()}>
              <NumberField label="Output height (px, 0 = source)" value={props.profile.height} max={8640} set={height => update({ height })} />
            </Show>
            <Show when={isImage() && props.profile.container !== "png"}>
              <NumberField label="Image quality (1–100)" value={props.profile.image_quality} min={1} max={100} set={image_quality => update({ image_quality })} />
            </Show>
            <Show when={!isImage()}>
              <label>Audio codec<select value={props.profile.audio_codec} onChange={event => update({ audio_codec: event.currentTarget.value as AudioCodec, audio_vbr: null })}>
                <For each={audioOptions(props.profile.kind, props.profile.container)}>{codec => <option value={codec}>{audioNames[codec]}</option>}</For>
              </select></label>
              <Show when={props.profile.audio_codec === "mp3"}>
                <label>MP3 rate control<select value={props.profile.audio_vbr === null ? "bitrate" : "vbr"}
                  onChange={event => update({ audio_vbr: event.currentTarget.value === "vbr" ? 2 : null })}>
                  <option value="bitrate">Constant bitrate</option><option value="vbr">Variable bitrate (VBR)</option>
                </select></label>
              </Show>
              <Show when={lossyAudio()}>
                <Show when={props.profile.audio_vbr !== null} fallback={<NumberField label="Audio bitrate (kb/s)" value={props.profile.audio_kbps} max={1536} set={audio_kbps => update({ audio_kbps })} />}>
                  <NumberField label="MP3 VBR quality (0–9)" value={props.profile.audio_vbr ?? 2} max={9} set={audio_vbr => update({ audio_vbr })} />
                </Show>
              </Show>
              <label>Sample rate<select value={String(props.profile.sample_rate)} onChange={event => update({ sample_rate: Number(event.currentTarget.value) })}>
                <For each={rateValues}>{value => <option value={value}>{value ? `${value / 1000} kHz` : "Source sample rate"}</option>}</For>
              </select></label>
              <label>Channels<select value={String(props.profile.channels)} onChange={event => update({ channels: Number(event.currentTarget.value) })}>
                <option value="0">Source channels</option><option value="1">1 (mono)</option><option value="2">2 (stereo)</option>
                <option value="6">6 (5.1)</option><option value="8">8 (7.1)</option>
              </select></label>
            </Show>
          </div>
          <Show when={props.profile.audio_codec === "flac" && !isImage()}>
            <p class="field-hint">FLAC encodes the downloaded audio losslessly. Source codec and bitrate are shown separately.</p>
          </Show>
        </Show>
      </CollapsiblePanel>
    </Collapsible>
  </fieldset>;
}
