import { createMemo, createSignal, For, Match, Show, Switch } from "solid-js";
import { formats, type Library, type MediaRecord, type Playback, type Playlist } from "./media";
import { profileLabel } from "./quality";

export type Playing = { record: MediaRecord; media: Playback };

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
  const isAudio = () => props.playing.record.profile ? props.playing.record.profile.kind === "audio" : props.playing.record.format !== "video";
  function toggle() {
    if (audio.paused) void audio.play().catch(fail);
    else audio.pause();
  }
  return <section class="player" aria-label="Offline player">
    <Show when={isAudio() && lines().length}><p class="lyric">{caption() || "Synced lyrics"}</p></Show>
    <Show when={failure()}><p class="notice error" role="alert">{failure()}</p></Show>
    <div class="player-bar">
      <div class="now-playing">
        <span class="player-icon" aria-hidden="true">{isAudio() ? "♫" : "▷"}</span>
        <div><h2>{props.playing.record.title}</h2><span>{props.playing.record.byline || "Local file"}</span></div>
      </div>
      <Show when={isAudio()}>
        <audio ref={audio} src={props.playing.media.url} autoplay preload="metadata" onError={fail}
          onLoadedMetadata={event => setDuration(Number.isFinite(event.currentTarget.duration) ? event.currentTarget.duration : 0)}
          onTimeUpdate={event => setTime(event.currentTarget.currentTime)}
          onPlay={() => setPaused(false)} onPause={() => setPaused(true)} onEnded={() => setPaused(true)} />
        <div class="transport">
          <button class="icon-button" type="button" title="Previous track" aria-label="Previous track" disabled={props.busy || !props.previous}
            onClick={() => { if (props.previous) props.play(props.previous); }}>‹</button>
          <button class="play-toggle" type="button" aria-label={paused() ? "Play" : "Pause"} onClick={toggle}>{paused() ? "▶" : "Ⅱ"}</button>
          <button class="icon-button" type="button" title="Next track" aria-label="Next track" disabled={props.busy || !props.next}
            onClick={() => { if (props.next) props.play(props.next); }}>›</button>
        </div>
        <div class="timeline">
          <span>{timestamp(time())}</span>
          <input type="range" aria-label="Playback position" min={0} max={duration() || 1} step={0.1} value={time()} disabled={!duration()}
            onInput={event => { audio.currentTime = event.currentTarget.valueAsNumber; setTime(audio.currentTime); }} />
          <span>{timestamp(duration())}</span>
        </div>
      </Show>
      <button class="icon-button close-player" type="button" aria-label="Close player" title="Close player" onClick={props.close}>×</button>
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
              <small>{record.byline ? `${record.byline} · ` : ""}{record.profile ? profileLabel(record.profile) : record.kind === "photo" ? "Photo" : formats[record.format]}{record.lyrics ? " · Synced lyrics" : ""}</small>
              <Show when={record.note}><small>{record.note}</small></Show>
            </div>
            <button class="quiet" type="button" disabled={props.busy} onClick={() => props.play(record)}>{record.kind === "photo" ? "View" : "Play"}</button>
          </li>}
        </For>
      </ul>
    </section>
      <section class="results" aria-labelledby="playlists-heading">
        <header class="result-header"><h2 id="playlists-heading">Synced playlists</h2></header>
        <ul class="record-list"><For each={props.library.playlists} fallback={<li class="record">No synced playlists yet.</li>}>
          {playlist => <li class="record">
            <div><strong>{playlist.title}</strong><small>{playlist.count} files · {playlist.profile ? profileLabel(playlist.profile) : formats[playlist.format]} · M3U8</small></div>
            <button class="quiet" type="button" disabled={props.busy} onClick={() => props.sync(playlist)}>Sync again</button>
          </li>}
        </For></ul>
      </section>
    </div>
  </>;
}
