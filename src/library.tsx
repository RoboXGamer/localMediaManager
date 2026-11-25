import Cancel01Icon from "@hugeicons/core-free-icons/Cancel01Icon";
import Image01Icon from "@hugeicons/core-free-icons/Image01Icon";
import MusicNote01Icon from "@hugeicons/core-free-icons/MusicNote01Icon";
import NextIcon from "@hugeicons/core-free-icons/NextIcon";
import PauseIcon from "@hugeicons/core-free-icons/PauseIcon";
import PlayIcon from "@hugeicons/core-free-icons/PlayIcon";
import PreviousIcon from "@hugeicons/core-free-icons/PreviousIcon";
import Video01Icon from "@hugeicons/core-free-icons/Video01Icon";
import { createMemo, createSignal, For, Match, Show, Switch } from "solid-js";
import { Icon } from "./icon";
import { formats, type Library, type MediaRecord, type Playback, type Playlist } from "./media";
import { profileLabel } from "./quality";

export type Playing = { record: MediaRecord; media: Playback };
export const isAudioRecord = (record: MediaRecord) => record.profile ? record.profile.kind === "audio" : record.kind === "track" || record.format !== "video";
const extension = (file: string) => file.split(".").at(-1)?.toUpperCase();

function timestamp(seconds: number) {
  const whole = Math.max(0, Math.floor(seconds));
  return `${Math.floor(whole / 60)}:${String(whole % 60).padStart(2, "0")}`;
}

function parseLyrics(lyrics: string) {
  const offset = Number(lyrics.match(/\[offset:([+-]?\d+)\]/i)?.[1] ?? 0) / 1000;
  return lyrics.split(/\r?\n/).flatMap(row => {
    const timestamps = [...row.matchAll(/\[(\d+):(\d+(?:\.\d+)?)\]/g)];
    const text = row.replace(/^(?:\[\d+:\d+(?:\.\d+)?\])+\s*/, "").trim();
    return timestamps.map(match => ({ at: Number(match[1]) * 60 + Number(match[2]) + offset, text }));
  }).sort((a, b) => a.at - b.at);
}

export function Player(props: { playing: Playing; close: () => void; previous?: MediaRecord; next?: MediaRecord; busy: boolean; play: (record: MediaRecord) => void }) {
  const [time, setTime] = createSignal(0);
  const [duration, setDuration] = createSignal(0);
  const [paused, setPaused] = createSignal(true);
  const [failure, setFailure] = createSignal("");
  const lines = createMemo(() => parseLyrics(props.playing.media.lyrics ?? ""));
  const caption = () => lines().filter(line => line.at <= time()).at(-1)?.text ?? "";
  const fail = () => setFailure("This file could not be played by the Windows WebView.");
  let audio!: HTMLAudioElement;
  const isAudio = () => isAudioRecord(props.playing.record);
  function toggle() {
    if (audio.paused) void audio.play().catch(fail);
    else audio.pause();
  }
  return <section class="player" aria-label="Offline player">
    <Show when={isAudio() && lines().length}><p class="lyric">{caption() || "Synced lyrics"}</p></Show>
    <Show when={failure()}><p class="notice error" role="alert">{failure()}</p></Show>
    <div class="player-bar">
      <div class="now-playing">
        <span class="player-icon"><Icon icon={isAudio() ? MusicNote01Icon : props.playing.record.kind === "photo" ? Image01Icon : Video01Icon} /></span>
        <div><h2>{props.playing.record.title}</h2><span>{props.playing.record.byline || "Local file"}</span></div>
      </div>
      <Show when={isAudio()}>
        <audio ref={audio} src={props.playing.media.url} autoplay preload="metadata" onError={fail}
          onLoadedMetadata={event => setDuration(Number.isFinite(event.currentTarget.duration) ? event.currentTarget.duration : 0)}
          onTimeUpdate={event => setTime(event.currentTarget.currentTime)}
          onPlay={() => setPaused(false)} onPause={() => setPaused(true)} onEnded={() => setPaused(true)} />
        <div class="transport">
          <button class="icon-button" type="button" title="Previous track" aria-label="Previous track" disabled={props.busy || !props.previous}
            onClick={() => { if (props.previous) props.play(props.previous); }}><Icon icon={PreviousIcon} /></button>
          <button class="play-toggle" type="button" aria-label={paused() ? "Play" : "Pause"} onClick={toggle}><Icon icon={paused() ? PlayIcon : PauseIcon} /></button>
          <button class="icon-button" type="button" title="Next track" aria-label="Next track" disabled={props.busy || !props.next}
            onClick={() => { if (props.next) props.play(props.next); }}><Icon icon={NextIcon} /></button>
        </div>
        <div class="timeline">
          <span>{timestamp(time())}</span>
          <input type="range" aria-label="Playback position" min={0} max={duration() || 1} step={0.1} value={time()} disabled={!duration()}
            onInput={event => { audio.currentTime = event.currentTarget.valueAsNumber; setTime(audio.currentTime); }} />
          <span>{timestamp(duration())}</span>
        </div>
      </Show>
      <button class="icon-button close-player" type="button" aria-label="Close player" title="Close player" onClick={props.close}><Icon icon={Cancel01Icon} /></button>
    </div>
    <Show when={!isAudio()}><div class="player-body">
      <Switch>
        <Match when={props.playing.record.kind === "photo"}>
          <img src={props.playing.media.url} alt={props.playing.record.title} onError={fail} />
        </Match>
        <Match when={true}>
          <video src={props.playing.media.url} controls autoplay onError={fail} />
        </Match>
      </Switch>
    </div></Show>
  </section>;
}

export function LibraryView(props: { library: Library; busy: boolean; play: (record: MediaRecord) => void; sync: (playlist: Playlist) => void }) {
  const [search, setSearch] = createSignal("");
  const results = () => props.library.records.filter(record =>
    `${record.title} ${record.byline ?? ""}`.toLowerCase().includes(search().trim().toLowerCase()),
  ).reverse();
  return <>
    <header class="heading"><h1>Local library</h1></header>
    <section class="intake library-search">
      <label for="media-search">Search saved files</label>
      <input id="media-search" type="search" value={search()} placeholder="Title or artist" onInput={event => setSearch(event.currentTarget.value)} />
    </section>
    <div class="work-grid library-grid">
    <section class="results" aria-label="Saved media">
      <header class="result-header">
        <div><h2>Saved media</h2><span class="source-label">{results().length} {results().length === 1 ? "file" : "files"}</span></div>
      </header>
      <ul class="record-list">
        <For each={results()} fallback={<li class="record">No matching media in your local library.</li>}>
          {record => <li class="record">
            <div>
              <strong>{record.title}</strong>
              <small>{record.byline ? `${record.byline} · ` : ""}{record.profile ? profileLabel(record.profile) : extension(record.file)}{record.lyrics ? " · Synced lyrics" : ""}</small>
              <Show when={record.note}><small>{record.note}</small></Show>
            </div>
            <button class="quiet" type="button" disabled={props.busy} onClick={() => props.play(record)}>{record.kind === "photo" ? "View" : "Play"}</button>
          </li>}
        </For>
      </ul>
    </section>
      <section class="results" aria-labelledby="playlists-heading">
        <header class="result-header"><h2 id="playlists-heading">Playlists</h2></header>
        <ul class="record-list"><For each={props.library.playlists} fallback={<li class="record">No playlists yet.</li>}>
          {playlist => <li class="record">
            <div><strong>{playlist.title}</strong><small>{playlist.count} {playlist.count === 1 ? "file" : "files"} · {playlist.url ? `${playlist.profile ? profileLabel(playlist.profile) : formats[playlist.format]} · ` : ""}{extension(playlist.file)}</small></div>
            <Show when={playlist.url}><button class="quiet" type="button" disabled={props.busy} onClick={() => props.sync(playlist)}>Sync again</button></Show>
          </li>}
        </For></ul>
      </section>
    </div>
  </>;
}
