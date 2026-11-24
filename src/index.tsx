import "@ui-sdk/core/web.css";
import { createSignal, For, onCleanup, Show } from "solid-js";
import { render } from "@solidjs/web";
import { emptySnapshot, enqueueMedia, inspectMedia, loadLibrary, playMedia, queueCommand, queueState, resolveMedia, sourceNames,
  type Browser, type Capabilities, type Item, type Library, type MediaRecord, type OutputKind, type Playlist, type Preview, type Profile, type Scope, type Snapshot } from "./media";
import { LibraryView, Player, type Playing } from "./library";
import { DownloadOptions, downloadProfile } from "./quality";
import { Downloads, Sidebar } from "./downloads";
import "./style.css";

const mediaKinds = { video: ["video", "audio"], track: ["audio"], photo: ["image"] } as const;
const browserNames = { chrome: "Chrome", edge: "Microsoft Edge", firefox: "Firefox" } as const;
const detailsText = (error: unknown) => error instanceof Error ? error.message : "The desktop engine could not complete the request.";

function mediaLink(value: string) {
  const candidate = value.trim();
  if (/^(?:(?:www\.|m\.|music\.)?youtube\.com|youtu\.be|open\.spotify\.com|(?:www\.)?instagram\.com)\//i.test(candidate)) {
    return `https://${candidate}`;
  }
  return candidate.replace(/^http:\/\//i, "https://");
}

function duration(seconds: number | null) {
  if (seconds === null) return "";
  const value = Math.floor(seconds);
  return `${Math.floor(value / 60)}:${String(value % 60).padStart(2, "0")}`;
}

function Thumbnail(props: { item: Item }) {
  const [failed, setFailed] = createSignal(false);
  return <span class={`thumbnail ${props.item.kind}`}>
    <Show when={props.item.thumbnail && !failed()} fallback={<span aria-hidden="true">{props.item.kind === "photo" ? "▧" : "▷"}</span>}>
      <img src={props.item.thumbnail ?? ""} alt="" loading="lazy" referrerpolicy="no-referrer" onError={() => setFailed(true)} />
    </Show>
  </span>;
}

function App() {
  const [section, setSection] = createSignal<"new" | "downloads" | "library">("new");
  const [scope, setScope] = createSignal<Scope>("all");
  const [snapshot, setSnapshot] = createSignal<Snapshot>(emptySnapshot);
  const [library, setLibrary] = createSignal<Library>({ records: [], playlists: [] });
  const [playing, setPlaying] = createSignal<Playing>();
  const [url, setUrl] = createSignal("");
  const [browser, setBrowser] = createSignal<Browser>("");
  const [preview, setPreview] = createSignal<Preview>();
  const [selected, setSelected] = createSignal<Set<string>>(new Set());
  const [profile, setProfile] = createSignal<Profile>(downloadProfile("video"));
  const [overrides, setOverrides] = createSignal<Record<string, Profile>>({});
  const [editingKey, setEditingKey] = createSignal<string>();
  const [capabilities, setCapabilities] = createSignal<Record<string, Capabilities>>({});
  const [busy, setBusy] = createSignal(false);
  const [loadingPreview, setLoadingPreview] = createSignal(false);
  const [reading, setReading] = createSignal<Set<string>>(new Set());
  const [error, setError] = createSignal("");
  const [status, setStatus] = createSignal("");
  let input!: HTMLInputElement;
  let pollInFlight = false;
  let previewTimer: number | undefined;
  let requestVersion = 0;
  let requestedLink = "";
  onCleanup(() => window.clearTimeout(previewTimer));

  async function updateLibrary() {
    const result = await loadLibrary();
    setLibrary(result.library);
  }

  function applySnapshot(next: Snapshot | undefined) {
    if (!next || next.revision < snapshot().revision) return;
    const revised = next.revision !== snapshot().revision;
    setSnapshot(next);
    if (revised) void updateLibrary().catch(() => undefined);
  }

  if (window.__electrobunSendToHost) {
    void updateLibrary().catch(failure => setError(detailsText(failure)));
    const tick = async () => {
      if (pollInFlight) return;
      pollInFlight = true;
      try { applySnapshot(await queueState()); }
      catch (failure) { setError(detailsText(failure)); }
      finally { pollInFlight = false; }
    };
    void tick();
    const timer = window.setInterval(() => void tick(), 900);
    onCleanup(() => window.clearInterval(timer));
  }

  const defaultKind = (result: Preview): OutputKind => result.items.every(item => item.kind === "photo") ? "image" :
    result.platform === "spotify" || result.platform === "youtube_music" ? "audio" : "video";
  const availableKinds = (result: Preview): readonly OutputKind[] => result.items.every(item => item.kind === "photo") ? ["image"] :
    result.platform === "spotify" ? ["audio"] : ["video", "audio"];

  function navigate(next: "new" | "library") {
    setSection(next);
    setError("");
    setStatus("");
    if (next === "new") queueMicrotask(() => input?.focus());
    if (next === "library" && window.__electrobunSendToHost) void updateLibrary().catch(failure => setError(detailsText(failure)));
  }

  function open(scope: Scope) {
    setScope(scope);
    setSection("downloads");
    setError("");
  }

  async function command(...args: Parameters<typeof queueCommand>) {
    setError("");
    try { applySnapshot(await queueCommand(...args)); }
    catch (failure) { setError(detailsText(failure)); }
  }

  function changeLink(value: string, immediate = false) {
    window.clearTimeout(previewTimer);
    const link = mediaLink(value);
    if (url() !== value || requestedLink !== link) {
      setUrl(value);
      setPreview(undefined);
      setLoadingPreview(false);
      setOverrides({});
      setEditingKey(undefined);
      setCapabilities({});
      setReading(new Set<string>());
      requestedLink = "";
      requestVersion++;
    }
    if (!link || link === requestedLink) return;
    setError("");
    setStatus("");
    if (immediate) void inspect(link);
    else if (/^https:\/\/[^/\s]+\/\S+/i.test(link)) {
      previewTimer = window.setTimeout(() => void inspect(link), 480);
    }
  }

  async function inspect(link: string) {
    const version = ++requestVersion;
    const session = browser();
    requestedLink = link;
    setLoadingPreview(true);
    try {
      const result = await resolveMedia(link, session);
      if (version !== requestVersion) return;
      setProfile(downloadProfile(defaultKind(result)));
      setPreview(result);
      setSelected(new Set(result.items.map(item => item.key)));
      const item = result.items[0];
      if (!result.collection && item?.kind === "video" && !item.gallery && !result.capabilities) void loadStreams(result, item);
    } catch (failure) {
      if (version === requestVersion) {
        requestedLink = "";
        setError(detailsText(failure));
      }
    } finally {
      if (version === requestVersion) setLoadingPreview(false);
    }
  }

  async function loadStreams(result: Preview, item: Item) {
    if (item.kind !== "video" || item.gallery || result.capabilities || capabilities()[item.key] || reading().has(item.key)) return;
    setReading(previous => new Set([...previous, item.key]));
    try {
      const resultStreams = await inspectMedia(result.source, item.key, browser());
      if (preview() === result) setCapabilities(previous => ({ ...previous, [item.key]: resultStreams }));
    } catch {
      // The automatic quality remains usable if the provider does not list its formats.
    } finally {
      if (preview() === result) setReading(previous => new Set([...previous].filter(key => key !== item.key)));
    }
  }

  function toggle(key: string, checked: boolean) {
    setSelected(previous => {
      const next = new Set(previous);
      if (checked) next.add(key);
      else next.delete(key);
      return next;
    });
  }

  async function add(result: Preview) {
    if (busy() || !selected().size) return;
    setBusy(true);
    setStatus("");
    setError("");
    try {
      const reply = await enqueueMedia({
        url: result.source, browser: browser(), profile: profile(),
        selection: [...selected()].map(key => ({ key, profile: overrides()[key] })),
      });
      applySnapshot(reply.snapshot);
      setStatus(reply.added ? `${reply.added} ${reply.added === 1 ? "download" : "downloads"} queued.` : "The selected downloads are already queued.");
      if (reply.added && preview() === result) setSelected(new Set<string>());
    } catch (failure) { setError(detailsText(failure)); }
    finally { setBusy(false); }
  }

  async function sync(url: string, settings: Profile | null, legacy?: Playlist["format"]) {
    if (busy()) return;
    setBusy(true);
    setError("");
    setStatus("Refreshing playlist…");
    try {
      const reply = await enqueueMedia({ url, browser: browser(), profile: settings ?? undefined, format: legacy }, true);
      applySnapshot(reply.snapshot);
      open("all");
      setStatus(`${reply.added} playlist items queued. The M3U8 is written once the queue finishes the batch.`);
    } catch (failure) { setStatus(""); setError(detailsText(failure)); }
    finally { setBusy(false); }
  }

  async function play(record: MediaRecord) {
    setError("");
    try { setPlaying({ record, media: await playMedia(record) }); }
    catch (failure) { setError(detailsText(failure)); }
  }

  function adjacent(file: MediaRecord, step: number) {
    const audio = library().records.filter(record => record.profile?.kind === "audio" || record.format !== "video");
    const index = audio.findIndex(record => record.file === file.file);
    return index === -1 ? undefined : audio[index + step];
  }

  return <div class="app transfer-app">
    <div class="workspace-shell">
      <Sidebar section={section()} scope={scope()} snapshot={snapshot()} navigate={navigate} open={open} />
      <main class="workspace">
        <Show when={status()}><p class="notice workspace-notice" role="status">{status()}</p></Show>
        <Show when={error()}><p class="notice error workspace-notice" role="alert">{error()}</p></Show>
        <Show when={section() === "downloads"}><Downloads snapshot={snapshot()} scope={scope()} command={command} play={play} /></Show>
        <Show when={section() === "library"}><LibraryView library={library()} busy={busy()} play={play} sync={playlist => void sync(playlist.url, playlist.profile, playlist.format)} /></Show>
        <Show when={section() === "new"}>
          <header class="heading intake-heading">
            <h1>New download</h1>
            <details class="session-options">
              <summary>Browser session</summary>
              <div class="session-panel">
                <label for="browser-session">Use cookies from</label>
                <select id="browser-session" value={browser()} disabled={busy()} onChange={event => {
                  setBrowser(event.currentTarget.value as Browser);
                  requestedLink = "";
                  changeLink(url(), true);
                }}>
                  <option value="">No browser session</option>
                  <For each={Object.entries(browserNames)}>{([id, name]) => <option value={id}>{name}</option>}</For>
                </select>
              </div>
            </details>
          </header>
          <form class="link-intake" aria-label="Media link" onSubmit={event => { event.preventDefault(); changeLink(url(), true); }}>
            <svg viewBox="0 0 24 24" aria-hidden="true" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">
              <path d="M10 13a4 4 0 0 0 6 0l4-4a4 4 0 0 0-6-6l-2 2m2 6a4 4 0 0 0-6 0l-4 4a4 4 0 0 0 6 6l2-2" />
            </svg>
            <input id="link" ref={input} type="text" inputmode="url" aria-label="Paste a media link" maxlength={4096} autofocus
              autocomplete="off" spellcheck={false} placeholder="Paste a media link" value={url()}
              onInput={event => changeLink(event.currentTarget.value)}
              onPaste={event => {
                const clipboard = event.clipboardData?.getData("text").trim();
                if (!clipboard) return;
                const link = clipboard.match(/https?:\/\/[^\s<>"]+/i)?.[0] ?? clipboard;
                event.preventDefault();
                changeLink(link.slice(0, 4096), true);
              }} />
            <Show when={loadingPreview()}><span class="link-spinner" role="status" aria-label="Loading preview" /></Show>
            <Show when={url()}><button class="icon-button" type="button" aria-label="Clear link" title="Clear link"
              onClick={() => { changeLink(""); input.focus(); }}>×</button></Show>
          </form>
          <Show when={!url()}><p class="supported-sources">YouTube · YouTube Music · Spotify · Instagram</p></Show>
          <Show when={preview()} keyed>{value => {
            const one = () => !value.collection ? value.items[0] : undefined;
            const item = () => value.items.find(row => row.key === editingKey()) ?? one();
            const selectedCount = () => value.items.filter(row => selected().has(row.key)).length;
            const settings = () => {
              const active = item();
              if (!active || !editingKey()) return profile();
              return overrides()[active.key] ?? ((mediaKinds[active.kind] as readonly OutputKind[]).includes(profile().kind) ? profile() : downloadProfile(mediaKinds[active.kind][0]));
            };
            return <div class="work-grid preview-grid">
              <section class="results media-preview" aria-label="Media preview">
                <Show when={one()} fallback={<>
                  <header class="result-header">
                    <div><h2>{value.title}</h2><span class="source-label">{sourceNames[value.platform]} · {selectedCount()}/{value.items.length} selected</span></div>
                    <Show when={value.items.length > 1}><button class="quiet" type="button" disabled={busy()} onClick={() =>
                      setSelected(selectedCount() === value.items.length ? new Set<string>() : new Set(value.items.map(row => row.key)))}>
                      {selectedCount() === value.items.length ? "Deselect all" : "Select all"}
                    </button></Show>
                  </header>
                  <ul class="items"><For each={value.items}>{row => <li class={editingKey() === row.key ? "editing-item" : ""}>
                    <div class="preview-row">
                      <label class="item"><input type="checkbox" aria-label={row.title} checked={selected().has(row.key)} disabled={busy()} onChange={event => toggle(row.key, event.currentTarget.checked)} />
                        <Thumbnail item={row} /><span class="item-info"><strong>{row.title}</strong><small>{row.byline}</small></span>
                        <span class="item-time">{duration(row.duration)}</span></label>
                      <button type="button" class="icon-button customize" title="Item format" aria-label={`Format for ${row.title}`}
                        aria-pressed={editingKey() === row.key ? "true" : "false"} disabled={busy()} onClick={() => {
                          if (editingKey() === row.key) setEditingKey(undefined);
                          else { setEditingKey(row.key); void loadStreams(value, row); }
                        }}>
                        <svg viewBox="0 0 24 24" width="17" height="17" aria-hidden="true" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round">
                          <path d="M4 7h8m4 0h4M4 17h4m4 0h8m-8-3v6m4-16v6" />
                        </svg>
                      </button>
                    </div>
                  </li>}</For></ul>
                </>}>{row => <div class="single-media">
                  <Thumbnail item={row()} />
                  <div>
                    <h2>{row().title}</h2>
                    <p>{[row().byline, sourceNames[value.platform], duration(row().duration)].filter(Boolean).join(" · ")}</p>
                  </div>
                </div>}</Show>
              </section>
              <aside class="output export-panel" aria-label="Download options">
                <Show when={editingKey()}>
                  <div class="item-edit-header">
                    <p title={item()?.title}>{item()?.title}</p>
                    <button class="icon-button" type="button" title="Done" aria-label="Close item format" onClick={() => setEditingKey(undefined)}>✓</button>
                  </div>
                </Show>
                <DownloadOptions profile={settings()} kinds={item() ? mediaKinds[item()!.kind] : availableKinds(value)}
                  set={next => {
                    const active = item();
                    if (active && editingKey()) setOverrides(previous => ({ ...previous, [active.key]: next }));
                    else setProfile(next);
                  }}
                  disabled={busy()} capabilities={value.capabilities ?? (item() ? capabilities()[item()!.key] : undefined)}
                  loading={!!item() && reading().has(item()!.key)} />
                <Show when={editingKey() && item() && overrides()[item()!.key]}>
                  <button class="text-button" type="button" onClick={() => {
                    const key = editingKey()!;
                    setOverrides(previous => { const next = { ...previous }; delete next[key]; return next; });
                    setEditingKey(undefined);
                  }}>Use playlist settings</button>
                </Show>
                <div class="result-actions">
                  <button class="primary download" type="button" disabled={busy() || !selectedCount()} onClick={() => void add(value)}>
                    {value.collection ? `Download selected (${selectedCount()})` : "Download"}
                  </button>
                  <Show when={value.collection && value.platform !== "instagram"}>
                    <button class="text-button" type="button" disabled={busy()} onClick={() => void sync(value.source, profile())}>Sync playlist</button>
                  </Show>
                </div>
              </aside>
            </div>;
          }}</Show>
        </Show>
      </main>
    </div>
    <Show when={playing()} keyed>{current => <Player playing={current} close={() => setPlaying(undefined)}
      previous={adjacent(current.record, -1)} next={adjacent(current.record, 1)} busy={false} play={play} />}</Show>
  </div>;
}

render(() => <App />, document.getElementById("app")!);
