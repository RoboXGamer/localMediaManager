import { createSignal, For, Show } from "solid-js";
import { render } from "@solidjs/web";
import { downloadMedia, loadLibrary, playMedia, resolveMedia, sourceNames, syncMedia,
  type Browser, type Format, type Item, type Library, type MediaRecord, type Preview } from "./media";
import { LibraryView, Player, type Playing } from "./library";
import "./style.css";

function message(error: unknown) {
  return error instanceof Error ? error.message : "Something went wrong.";
}

function duration(seconds: number | null) {
  if (seconds === null) return "";
  const time = Math.floor(seconds);
  const remainder = String(time % 60).padStart(2, "0");
  const minutes = Math.floor(time / 60);
  return minutes >= 60
    ? `${Math.floor(minutes / 60)}:${String(minutes % 60).padStart(2, "0")}:${remainder}`
    : `${minutes}:${remainder}`;
}

function Thumbnail(props: { item: Item }) {
  const [failed, setFailed] = createSignal(false);
  return <span class={`thumbnail ${props.item.kind}`}>
    <Show when={props.item.thumbnail && !failed()} fallback={<span aria-hidden="true">▶</span>}>
      <img src={props.item.thumbnail ?? ""} alt="" loading="lazy" referrerpolicy="no-referrer" onError={() => setFailed(true)} />
    </Show>
  </span>;
}

function App() {
  const [url, setUrl] = createSignal("");
  const [preview, setPreview] = createSignal<Preview>();
  const [format, setFormat] = createSignal<Format>("video");
  const [selected, setSelected] = createSignal<Item[]>([]);
  const [status, setStatus] = createSignal("");
  const [failure, setFailure] = createSignal("");
  const [files, setFiles] = createSignal<MediaRecord[]>([]);
  const [busy, setBusy] = createSignal(false);
  const [section, setSection] = createSignal<"download" | "library">("download");
  const [browser, setBrowser] = createSignal<Browser>("");
  const [library, setLibrary] = createSignal<Library>({ records: [], playlists: [] });
  const [playing, setPlaying] = createSignal<Playing>();
  const [destination, setDestination] = createSignal("");
  let input!: HTMLInputElement;

  async function refreshLibrary() {
    const result = await loadLibrary();
    setLibrary(result.library);
    setDestination(result.destination ?? "");
  }

  if (window.__electrobunSendToHost) {
    setBusy(true);
    void refreshLibrary().catch(error => setFailure(message(error))).finally(() => setBusy(false));
  }

  async function inspect(event: SubmitEvent) {
    event.preventDefault();
    const link = url().trim();
    if (!link || busy()) return;
    setBusy(true);
    setFailure("");
    setStatus("Resolving link…");
    setPreview(undefined);
    setFiles([]);
    try {
      const result = await resolveMedia(link, browser());
      setPreview(result);
      setSelected([...result.items]);
      setFormat(result.platform === "spotify" || result.platform === "youtube_music" ? "mp3" : "video");
      setStatus("");
    } catch (error) {
      setFailure(message(error));
      setStatus("");
    } finally {
      setBusy(false);
    }
  }

  async function download() {
    const items = selected();
    const source = preview()?.source;
    if (!items.length || busy() || !source) return;
    const output = format();
    setBusy(true);
    setFailure("");
    let errors = 0;
    let firstFailure = "";
    try {
      for (const [index, item] of items.entries()) {
        setStatus(`Downloading ${index + 1} of ${items.length} · ${item.title}`);
        try {
          const record = await downloadMedia(source, item, output, browser());
          setFiles(previous => [...previous.filter(file => file.file !== record.file), record]);
          setSelected(previous => previous.filter(value => value !== item));
        } catch (error) {
          errors++;
          firstFailure ||= message(error);
        }
      }
      const saved = items.length - errors;
      setStatus(saved ? `Saved ${saved} ${saved === 1 ? "file" : "files"}.` : "");
      if (errors) setFailure(items.length === 1 ? firstFailure : `${errors} of ${items.length} failed. ${firstFailure}`);
      await refreshLibrary();
    } catch (error) {
      setFailure(message(error));
    } finally {
      setBusy(false);
    }
  }

  async function sync(url: string, output: Format) {
    if (busy()) return;
    setBusy(true);
    setFailure("");
    setStatus("Refreshing the source playlist…");
    try {
      const updated = await syncMedia(url, output, browser(), progress =>
        setStatus(`Syncing ${progress.current} of ${progress.total} · ${progress.title}`),
      );
      setLibrary(updated.library);
      if (preview()?.source === url) {
        setPreview(updated.preview);
        setSelected(updated.preview.items.filter(item => !updated.library.records.some(record => {
          const itemFormat = item.kind === "track" && output === "video" ? "mp3" : output;
          return record.key === item.key && record.format === itemFormat;
        })));
      }
      const { result } = updated;
      setStatus(`Synced ${result.playlist.count} files · ${result.added} added. M3U8 saved in Playlists.`);
      if (result.failed) setFailure(`${result.failed} items could not be synced. ${result.first_error ?? ""}`);
    } catch (error) {
      setStatus("");
      setFailure(message(error));
      await refreshLibrary().catch(() => undefined);
    } finally {
      setBusy(false);
    }
  }

  async function play(record: MediaRecord) {
    if (busy()) return;
    setBusy(true);
    setFailure("");
    try {
      setPlaying({ record, media: await playMedia(record) });
    } catch (error) {
      setFailure(message(error));
    } finally {
      setBusy(false);
    }
  }

  function toggle(item: Item, checked: boolean) {
    setSelected(previous => checked ? [...previous, item] : previous.filter(value => value !== item));
  }

  const saveLocation = () => destination() || "Downloads / Local Media Manager";
  const audioFiles = () => library().records.filter(record => record.format !== "video");
  const adjacent = (file: MediaRecord, step: number) => {
    const records = audioFiles();
    const index = records.findIndex(record => record.file === file.file);
    return index === -1 ? undefined : records[index + step];
  };

  return <div class="app">
    <header class="appbar">
      <div class="brand">
        <span class="brand-icon" aria-hidden="true"><i /></span>
        <span>Local Media Manager</span>
      </div>
      <nav aria-label="Workspace">
        <button type="button" aria-current={section() === "download" ? "page" : undefined}
          onClick={() => { setSection("download"); queueMicrotask(() => input.focus()); }}>
          Downloader
        </button>
        <button type="button" aria-current={section() === "library" ? "page" : undefined}
          onClick={() => setSection("library")}>Local library</button>
      </nav>
      <div class="local-indicator"><span aria-hidden="true" /> Saved on this device</div>
    </header>

    <main class="workspace">
      <Show when={section() === "download"} fallback={<LibraryView library={library()} busy={busy()} play={play}
        sync={playlist => void sync(playlist.url, playlist.format)} />}>
      <header class="heading"><h1>Downloader</h1></header>

      <section class="intake" aria-labelledby="link-label">
        <form onSubmit={inspect}>
          <label id="link-label" for="link">Media link</label>
          <div class="input-row">
            <input id="link" ref={input} type="url" required maxlength={4096} autocomplete="off" spellcheck={false}
              placeholder="https://…" value={url()} disabled={busy()} onInput={event => setUrl(event.currentTarget.value)} />
            <button class="primary" type="submit" disabled={busy() || !url().trim()}>Preview link <span aria-hidden="true">→</span></button>
          </div>
        </form>
        <div class="source-bar">
          <ul class="sources" aria-label="Supported sources">
            <For each={Object.entries(sourceNames)}>{([id, name]) =>
              <li class={preview()?.platform === id ? "source-active" : ""}>{name}</li>}
            </For>
          </ul>
          <details class="session-options">
          <summary>Browser session</summary>
            <div class="session-panel">
              <label for="browser-session">Use cookies from</label>
              <select id="browser-session" value={browser()} disabled={busy()} onChange={event => setBrowser(event.currentTarget.value as Browser)}>
                <option value="">No browser session</option><option value="chrome">Chrome</option>
                <option value="edge">Microsoft Edge</option><option value="firefox">Firefox</option>
              </select>
              <p>Choose a browser only when the source requires your sign-in.</p>
            </div>
          </details>
        </div>
      </section>

      <Show when={status()}><p class="notice" role="status">{status()}</p></Show>
      <Show when={failure()}><p class="notice error" role="alert">{failure()}</p></Show>

      <Show when={preview()} fallback={<div class="work-grid">
        <section class="results empty">
          <span class="empty-icon" aria-hidden="true"><i /></span>
          <h2>Preview media</h2>
          <p>Paste a link to see the videos, photos, or tracks you can save.</p>
        </section>
        <aside class="output">
          <h2>Save location</h2>
          <p class="path" title={saveLocation()}>{saveLocation()}</p>
        </aside>
      </div>}>
        {result => <div class="work-grid"><section class="results" aria-labelledby="result-title">
          <header class="result-header">
            <div>
              <h2 id="result-title">{result().title}</h2>
              <span class="source-label">{sourceNames[result().platform]} · {result().items.length} {result().items.length === 1 ? "item" : "items"}</span>
            </div>
            <Show when={result().items.length > 1}>
              <button class="quiet" type="button" disabled={busy()} onClick={() => setSelected(
                selected().length === result().items.length ? [] : [...result().items],
              )}>{selected().length === result().items.length ? "Deselect all" : "Select all"}</button>
            </Show>
          </header>
          <ul class="items">
            <For each={result().items}>{item => <li>
              <label class="item">
                <input type="checkbox" checked={selected().includes(item)} disabled={busy()}
                  onChange={event => toggle(item, event.currentTarget.checked)} />
                <Thumbnail item={item} />
                <span class="item-info"><strong>{item.title}</strong>
                  <small>{item.byline || (item.kind === "photo" ? "Photo" : item.kind === "track" ? "Track" : "Video")}</small>
                </span>
                <span class="item-time">{duration(item.duration)}</span>
              </label>
            </li>}</For>
          </ul>
        </section>
        <aside class="output" aria-label="Download settings">
            <h2>Save selected</h2>
            <p class="selection-count">{selected().length} {selected().length === 1 ? "item" : "items"} selected</p>
            <Show when={result().platform !== "instagram"} fallback={<span class="format">Original media</span>}>
            <label class="format">Format
              <select disabled={busy()} value={format()} onChange={event => setFormat(event.currentTarget.value as Format)}>
                <Show when={result().platform !== "spotify"}><option value="video">Video</option></Show>
                <option value="mp3">MP3 audio</option><option value="m4a">M4A audio</option><option value="flac">FLAC audio</option>
              </select>
            </label>
            </Show>
            <div class="save-to"><span>Save to</span><p class="path" title={saveLocation()}>{saveLocation()}</p></div>
            <div class="result-actions">
            <button class="primary download" type="button" disabled={busy() || !selected().length} onClick={download}>
              Download {selected().length || ""} {selected().length === 1 ? "item" : "items"}
            </button>
            <Show when={result().collection && result().platform !== "instagram"}>
              <button class="quiet" type="button" disabled={busy()} onClick={() => void sync(result().source, format())}>Sync full list</button>
            </Show>
            </div>
        </aside></div>}
      </Show>

      <Show when={files().length}>
        <section class="saved" aria-labelledby="saved-heading">
          <h2 id="saved-heading">Saved files</h2>
          <ul><For each={files()}>{file => <li title={file.file}>
            <span>{file.file.split(/[\\/]/).at(-1)}</span>
            <button class="quiet" type="button" disabled={busy()} onClick={() => void play(file)}>{file.kind === "photo" ? "View" : "Play"}</button>
          </li>}</For></ul>
        </section>
      </Show>
      </Show>
      <Show when={section() === "library"}>
        <Show when={status()}><p class="notice" role="status">{status()}</p></Show>
        <Show when={failure()}><p class="notice error" role="alert">{failure()}</p></Show>
      </Show>
    </main>
    <Show when={playing()} keyed>{current => <Player playing={current} close={() => setPlaying(undefined)}
      previous={adjacent(current.record, -1)} next={adjacent(current.record, 1)} busy={busy()} play={play} />}</Show>
  </div>;
}

render(() => <App />, document.getElementById("app")!);
